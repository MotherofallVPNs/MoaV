#!/bin/bash
# Regression test: upgrading an install that still carries Slipstream must
# retire it cleanly and tell the operator exactly once.
#
# Slipstream (upstream slipstream-rust, archived) was removed from MoaV in
# 2.6.0. cleanup_removed_slipstream runs in the update/apply path and must:
#   - never fail the update (always return 0),
#   - remove only the slipstream container/image, never the shared moav_state
#     volume or anything else,
#   - leave a leftover ENABLE_SLIPSTREAM / SLIPSTREAM_* in .env untouched
#     (just ignored), and
#   - print the one-time "removed, use MasterDNS/dnstt" notice only when the
#     install actually carried Slipstream, and only once (guarded by a marker).
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pass=0; fail=0
ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }

echo "Slipstream removal / upgrade-behaviour tests"

# --- static: the removal is complete across the tree ------------------------
# No compose service, image build, entrypoint or provisioning lib may survive.
for f in docker-compose.yml dockerfiles/Dockerfile.slipstream \
         scripts/slipstream-entrypoint.sh scripts/lib/slipstream.sh; do
    case "$f" in
        docker-compose.yml)
            grep -qiE '(^| )slipstream:|container_name:.*slipstream|SLIPSTREAM' "$ROOT/$f" \
                && bad "docker-compose.yml still mentions slipstream" \
                || ok "docker-compose.yml has no slipstream service/vars" ;;
        *)
            [[ -e "$ROOT/$f" ]] && bad "$f still exists — should be deleted" \
                                || ok "$f is gone" ;;
    esac
done

# The flag must not resurface in any enablement list across lib/ and scripts/.
if git -C "$ROOT" grep -lI 'ENABLE_SLIPSTREAM\|SLIPSTREAM_' -- 'lib/*.sh' 'scripts/*.sh' 'scripts/lib/*.sh' \
     | grep -vq 'lib/update.sh\|lib/apply.sh'; then
    bad "an unexpected lib/scripts file still references the removed Slipstream flags:"
    git -C "$ROOT" grep -lI 'ENABLE_SLIPSTREAM\|SLIPSTREAM_' -- 'lib/*.sh' 'scripts/*.sh' 'scripts/lib/*.sh' \
        | grep -v 'lib/update.sh\|lib/apply.sh' | sed 's/^/        /'
else
    ok "only the cleanup path (lib/update.sh) references the retired flags"
fi

# --- dynamic: cleanup_removed_slipstream behaviour --------------------------
# Colour vars the log helpers interpolate (always set in production).
# shellcheck disable=SC2034
RED=''; GREEN=''; YELLOW=''; BLUE=''; CYAN=''; WHITE=''; DIM=''; NC=''
# lib/update.sh references SCRIPT_DIR at source time (APPLY_PENDING_FILE).
# shellcheck disable=SC2034
SCRIPT_DIR="$ROOT"
# shellcheck disable=SC1091
source "$ROOT/scripts/lib/common.sh" >/dev/null 2>&1 || true
# shellcheck disable=SC1091
source "$ROOT/lib/common.sh" >/dev/null 2>&1 || true
# shellcheck disable=SC1091
source "$ROOT/lib/update.sh" >/dev/null 2>&1

type cleanup_removed_slipstream >/dev/null 2>&1 \
    && ok "cleanup_removed_slipstream is defined" \
    || { bad "cleanup_removed_slipstream not found in lib/update.sh"; echo "  $pass passed, $fail failed"; exit 1; }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

# A fake docker that records its calls and can pretend a container/image exists.
# bash has no closures, so the stub reads globals set by make_docker before each
# run rather than captured locals.
DOCKER_LOG=""; DOCKER_NAMES=""; DOCKER_IMAGES=""
docker() {
    echo "$*" >> "$DOCKER_LOG"
    case "$*" in
        "ps -a --format "*)    printf '%s\n' $DOCKER_NAMES ;;
        "image ls --format "*) printf '%s\n' $DOCKER_IMAGES ;;
        *) return 0 ;;
    esac
}
make_docker() {  # <logfile> <names-output> <images-output>
    DOCKER_LOG="$1"; DOCKER_NAMES="$2"; DOCKER_IMAGES="$3"
    : > "$DOCKER_LOG"
}

# 1. Leftover .env flags, no container/image: notice printed, .env untouched,
#    marker dropped, exit 0.
d1="$TMP/d1"; mkdir -p "$d1"
printf 'ENABLE_SLIPSTREAM=true\nSLIPSTREAM_SUBDOMAIN=s\nENABLE_DNSTT=true\n' > "$d1/.env"
before=$(cat "$d1/.env")
make_docker "$TMP/d1.log" "" ""
out=$(SCRIPT_DIR="$d1" cleanup_removed_slipstream 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok "leftover-env: returns 0" || bad "leftover-env: returned $rc"
grep -qi 'removed from MoaV' <<<"$out" && ok "leftover-env: prints the removal notice" \
    || bad "leftover-env: no removal notice"
grep -qi 'MasterDNS\|dnstt' <<<"$out" && ok "leftover-env: points at MasterDNS/dnstt" \
    || bad "leftover-env: no replacement guidance"
[[ "$(cat "$d1/.env")" == "$before" ]] && ok "leftover-env: .env left byte-for-byte untouched" \
    || bad "leftover-env: .env was modified"
[[ -f "$d1/.moav_slipstream_removed" ]] && ok "leftover-env: marker created" \
    || bad "leftover-env: no marker created"

# 2. Second run is silent (marker guard), still exit 0.
out=$(SCRIPT_DIR="$d1" cleanup_removed_slipstream 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok "second-run: returns 0" || bad "second-run: returned $rc"
[[ -z "$out" ]] && ok "second-run: prints nothing (one-time notice)" \
    || bad "second-run: re-printed the notice: $out"

# 3. A clean install (no flags, no container/image): silent, no marker.
d3="$TMP/d3"; mkdir -p "$d3"
printf 'ENABLE_DNSTT=true\nENABLE_MASTERDNS=true\n' > "$d3/.env"
make_docker "$TMP/d3.log" "" ""
out=$(SCRIPT_DIR="$d3" cleanup_removed_slipstream 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok "clean-install: returns 0" || bad "clean-install: returned $rc"
[[ -z "$out" ]] && ok "clean-install: prints nothing" || bad "clean-install: unexpected output: $out"
[[ ! -f "$d3/.moav_slipstream_removed" ]] && ok "clean-install: no marker created" \
    || bad "clean-install: marker created for an install that never had Slipstream"

# 4. A leftover container/image is force-removed; nothing else is touched.
d4="$TMP/d4"; mkdir -p "$d4"
: > "$d4/.env"
make_docker "$TMP/d4.log" "moav-slipstream moav-dnstt" "moav-slipstream moav-xray"
out=$(SCRIPT_DIR="$d4" cleanup_removed_slipstream 2>&1); rc=$?
[[ $rc -eq 0 ]] && ok "leftover-container: returns 0" || bad "leftover-container: returned $rc"
grep -qx 'rm -f moav-slipstream' "$TMP/d4.log" \
    && ok "leftover-container: slipstream container force-removed" \
    || bad "leftover-container: did not remove moav-slipstream container"
grep -q 'image rm -f moav-slipstream' "$TMP/d4.log" \
    && ok "leftover-image: slipstream image removed" \
    || bad "leftover-image: did not remove slipstream image"
# It must never touch the shared state volume or any non-slipstream resource.
grep -qi 'volume' "$TMP/d4.log" \
    && bad "leftover-container: touched a docker volume — must never remove moav_state" \
    || ok "leftover-container: never touches a docker volume"
grep -E 'rm -f moav-dnstt|image rm -f moav-xray' "$TMP/d4.log" \
    && bad "leftover-container: removed a non-slipstream container/image" \
    || ok "leftover-container: leaves every non-slipstream resource alone"

unset -f docker

echo ""
echo "  $pass passed, $fail failed"
[[ $fail -eq 0 ]]
