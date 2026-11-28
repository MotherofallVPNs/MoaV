#!/bin/bash
# A checksum problem never fails a whole build, start or install:
#   - a mismatch with a pin holds back only that image (recorded, reported, left
#     out of `moav start` with whatever depends on it, unless an earlier image exists);
#   - a version with no pin warns and builds;
#   - the client image skips an optional tool on a mismatch.
# Plus the `moav update` monitoring-version sync and the arm64 monitoring builds.
# Offline: compose_build and docker are stubs.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pass=0; fail=0
ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }

echo "checksum soft-fail: one image held back, the rest builds and starts"

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
CO="$TMP/checkout"
mkdir -p "$CO/scripts/lib" "$CO/dockerfiles" "$TMP/bin"
cp "$ROOT/scripts/update-checksums.sh" "$CO/scripts/"
cp "$ROOT/scripts/lib/common.sh" "$CO/scripts/lib/"
cp -R "$ROOT/dockerfiles/checksums" "$CO/dockerfiles/"
cp "$ROOT/.env.example" "$CO/.env.example"
cp "$ROOT/.env.example" "$CO/.env"

# docker stub: a compose config where d depends on b and e on d; images from $IMAGES.
cat > "$TMP/bin/docker" <<'STUB'
#!/bin/bash
case "$*" in
  *"config --format json"*)
    printf '%s' '{"name":"moav","services":{"a":{"build":{}},"b":{"build":{}},"c":{"build":{}},'
    printf '%s' '"d":{"build":{},"depends_on":{"b":{"condition":"service_started"}}},'
    printf '%s' '"e":{"image":"x/e:1","depends_on":{"d":{}}}}}' ;;
  *"config --services"*) printf 'a\nb\nc\nd\ne\n' ;;
  "image inspect "*) [[ " ${IMAGES:-} " == *" ${3} "* ]] ;;
  "compose ps"*) printf '%s\n' ${RUNNING:-} ;;
  *) exit 0 ;;
esac
STUB
chmod +x "$TMP/bin/docker"

# Runs <code> with the real libs and a stub compose_build: services in
# $FAIL_SUM fail with the helper's mismatch line, those in $FAIL_OTHER fail plainly.
run() {
    PATH="$TMP/bin:$PATH" SCRIPT_DIR="$CO" bash -c '
        set -euo pipefail   # as moav.sh runs
        cd "$SCRIPT_DIR"
        # shellcheck disable=SC1091
        source "$0/scripts/lib/common.sh"; source "$0/lib/common.sh"
        # shellcheck disable=SC1091
        source "$0/lib/build.sh"; source "$0/lib/service.sh"; source "$0/lib/doctor.sh"
        : "${RED:=}" "${GREEN:=}" "${YELLOW:=}" "${BLUE:=}" "${CYAN:=}" "${WHITE:=}" "${DIM:=}" "${NC:=}"
        compose_build() {
            local a seen=0 svcs=() s
            for a in "$@"; do
                if [[ $seen == 1 && $a != --* ]]; then svcs+=("$a"); fi
                if [[ $a == build ]]; then seen=1; fi
            done
            for s in ${svcs[@]+"${svcs[@]}"}; do
                if [[ " ${FAIL_SUM:-} " == *" $s "* ]]; then
                    echo "#9 0.51 MOAV-CHECKSUM-MISMATCH artifact=$s.tar.gz version=1.0 pins=$s.sha256 expected=aaaa actual=bbbb"
                    return 1
                fi
                if [[ " ${FAIL_OTHER:-} " == *" $s "* ]]; then echo "network down"; return 1; fi
            done
            # A whole-profile build (no names) fails if anything in it would.
            if [[ ${#svcs[@]} -eq 0 && -n "${FAIL_SUM:-}${FAIL_OTHER:-}" ]]; then return 1; fi
            return 0
        }
        eval "$1"' "$ROOT" "$1" 2>&1 | sed $'s/\x1b\\[[0-9;]*m//g'
}
BLOCKED="$CO/.moav_build.blocked"

# --- 1. build_isolated --------------------------------------------------------
out=$(FAIL_SUM="b" run 'r=0; build_isolated "--profile all" "" a b c || r=$?; echo "rc=$r"')
if grep -q '^rc=0$' <<<"$out" && [[ "$(cut -d'|' -f1 "$BLOCKED" 2>/dev/null)" == "b" ]] \
   && grep -q 'CHECKSUM MISMATCH: 1 image(s) NOT built' <<<"$out" \
   && grep -q 'b: artifact=b.tar.gz version=1.0 pins=b.sha256 expected=aaaa actual=bbbb' <<<"$out"; then
    ok "a mismatch holds back that one image: exit 0, recorded, reported with artifact/version/expected/actual"
else
    bad "mismatch on b: $(tr '\n' ' ' <<<"$out")"
fi

out=$(FAIL_SUM="b" FAIL_OTHER="c" run 'r=0; build_isolated "--profile all" "" a b c || r=$?; echo "rc=$r"')
grep -q '^rc=1$' <<<"$out" && grep -q 'Build failed for: c' <<<"$out" \
    && ok "a failure that is not a checksum still fails the build" \
    || bad "other failure: $(tr '\n' ' ' <<<"$out")"

out=$(FAIL_SUM="b" run 'r=0; build_isolated "--profile all" "" || r=$?; echo "rc=$r"')
grep -q '^rc=0$' <<<"$out" && [[ "$(cut -d'|' -f1 "$BLOCKED")" == "b" ]] \
    && ok "a whole-profile build is isolated per service too" \
    || bad "profile build: $(tr '\n' ' ' <<<"$out")"

out=$(run 'r=0; build_isolated "--profile all" "" b || r=$?; echo "rc=$r"')
grep -q '^rc=0$' <<<"$out" && [[ ! -e "$BLOCKED" ]] \
    && ok "the next successful build of that service clears it" \
    || bad "not cleared: $(cat "$BLOCKED" 2>/dev/null)"

# --- 2. moav start leaves out what cannot run ---------------------------------
printf 'b|MOAV-CHECKSUM-MISMATCH artifact=b.tar.gz version=1.0 pins=b.sha256 expected=aaaa actual=bbbb\n' > "$BLOCKED"
out=$(run 'build_blocked_unavailable "--profile all"')
[[ "$out" == "b d e" ]] && ok "blocked with no earlier image: left out, with its dependents (b d e)" \
    || bad "unavailable set: '$out'"
out=$(IMAGES="moav-b" run 'build_blocked_unavailable "--profile all"')
[[ -z "$out" ]] && ok "blocked but an earlier image exists: it keeps running on that" || bad "with image: '$out'"
out=$(run 'compose_up_services "--profile all" "$SCRIPT_DIR/.env"')
[[ "$out" == "a c" ]] && ok "compose_up_services starts everything else (a c)" || bad "up services: '$out'"
out=$(run 'compose_up_enabled "--profile all" "$SCRIPT_DIR/.env"')
grep -q 'Not starting (image held back by a checksum mismatch): b d e' <<<"$out" \
    && ok "moav start says which services it left out and why" || bad "start message: $(tr '\n' ' ' <<<"$out")"

# --- 3. reporting ---------------------------------------------------------------
out=$(run 'r=0; doctor_check_checksums || r=$?; echo "rc=$r"')
grep -q '^rc=1$' <<<"$out" && grep -q 'b — unavailable: image held back' <<<"$out" \
    && grep -q 'expected=aaaa actual=bbbb' <<<"$out" \
    && ok "doctor checksums: FAIL naming the service, the hashes and the fix" || bad "doctor: $(tr '\n' ' ' <<<"$out")"
out=$(RUNNING="b" run 'doctor_check_checksums')
grep -q 'still running its previous image' <<<"$out" && ok "doctor: a blocked service still running says so" \
    || bad "doctor running: $(tr '\n' ' ' <<<"$out")"
out=$(run 'status_json' | sed -n 's/.*"checksum_blocked": \(.*\),/\1/p')
[[ "$out" == '["b"]' ]] && ok "status --json: checksum_blocked" || bad "status json: '$out'"
rm -f "$BLOCKED"

# --- 4. unpinned versions warn, never fail --------------------------------------
out=$(run 'r=0; doctor_check_checksums || r=$?; echo "rc=$r"')
grep -q '^rc=0$' <<<"$out" && ok "doctor: clean with the .env.example versions" || bad "clean doctor: $(tr '\n' ' ' <<<"$out")"
sed -i.bak 's/^SINGBOX_VERSION=.*/SINGBOX_VERSION=1.14.3/; s/^DNSTT_VERSION=.*/DNSTT_VERSION=v1.0.0/' "$CO/.env"
sed -i.bak '/^GOOSERELAY_VERSION=/d' "$CO/.env"
out=$(run 'checksum_unpinned_versions')
[[ "$out" == $'dnstt v1.0.0\nsing-box 1.14.3' ]] \
    && ok "unpinned versions in .env listed per component (a version .env leaves out is skipped)" \
    || bad "unpinned list: '$out'"
out=$(run 'r=0; doctor_check_checksums || r=$?; echo "rc=$r"')
grep -q '^rc=2$' <<<"$out" && grep -q 'they build, unverified' <<<"$out" \
    && ok "doctor: unpinned is a warning, not a failure" || bad "doctor unpinned: $(tr '\n' ' ' <<<"$out")"
out=$(run 'checksum_unpinned_warning')
grep -q 'UNVERIFIED' <<<"$out" && grep -q 'sing-box 1.14.3' <<<"$out" \
    && ok "moav build warns about them up front" || bad "build warning: $(tr '\n' ' ' <<<"$out")"
cp "$ROOT/.env.example" "$CO/.env"

# --- 5. Dockerfiles -------------------------------------------------------------
client="$ROOT/dockerfiles/Dockerfile.client"
if ! grep -q 'exit "$rc"' "$client" && [ "$(grep -c 'checksum mismatch, SKIPPED (optional' "$client")" -eq 4 ]; then
    ok "client image: the four optional tools skip on a mismatch instead of stopping the build"
else
    bad "client image: an optional tool can still stop the build"
fi
hard=""
for f in prometheus grafana node-exporter; do
    grep -qE '^ARG TARGETARCH=' "$ROOT/dockerfiles/Dockerfile.$f" && hard="$hard $f"
    grep -q 'ARCH="${TARGETARCH:-' "$ROOT/dockerfiles/Dockerfile.$f" || hard="$hard $f(no-fallback)"
done
[ -z "$hard" ] && ok "monitoring Dockerfiles take BuildKit's TARGETARCH (arm64 hosts get arm64)" \
    || bad "TARGETARCH hard-coded:$hard"
md="$ROOT/dockerfiles/Dockerfile.masterdns"
if grep -q 'checksums/masterdns.sha256' "$md" && ! grep -q 'SHA256SUMS' "$md" \
   && grep -q "^ARG MASTERDNS_VERSION=$(sed -n 's/^MASTERDNS_VERSION=//p' "$ROOT/.env.example")$" "$md"; then
    ok "MasterDNS: repo-pinned, no same-origin SHA256SUMS.txt, Dockerfile default = .env.example"
else
    bad "MasterDNS is not repo-pinned the same way as the rest"
fi

# --- 6. moav update syncs the monitoring versions -------------------------------
printf 'PROMETHEUS_VERSION=3.16.0\nGRAFANA_VERSION=13.3.2\nNODE_EXPORTER_VERSION=1.13.1\nCADVISOR_VERSION=0.61.1\n' > "$CO/.env.example"
printf 'PROMETHEUS_VERSION=3.0.0\nIMAGE_PROMETHEUS=moav-prometheus:local\nGRAFANA_VERSION=12.0.0\nNODE_EXPORTER_VERSION=1.13.1\nCADVISOR_VERSION=0.50.0\nIMAGE_CADVISOR=moav-cadvisor:local\n' > "$CO/.env"
out=$(MOAV_NONINTERACTIVE=1 PATH="$TMP/bin:$PATH" SCRIPT_DIR="$CO" bash -c '
    # shellcheck disable=SC1091
    source "$0/scripts/lib/common.sh"; source "$0/lib/common.sh"; source "$0/lib/update.sh"
    check_component_versions >/dev/null 2>&1 </dev/null
    echo "rebuild=${POST_UPDATE_REBUILD_SERVICES:-}"' "$ROOT" 2>&1)
if grep -qx 'PROMETHEUS_VERSION=3.16.0' "$CO/.env" && grep -qx 'GRAFANA_VERSION=13.3.2' "$CO/.env" \
   && grep -qx 'CADVISOR_VERSION=0.61.1' "$CO/.env" && grep -qx 'rebuild=prometheus cadvisor' <<<"$out"; then
    ok "moav update syncs the monitoring versions; queues a rebuild only for locally built images"
else
    bad "monitoring sync: $(tr '\n' ' ' <<<"$out") / $(tr '\n' ' ' < "$CO/.env")"
fi

echo ""
if [ "$fail" -gt 0 ]; then echo "FAILED ($fail failed, $pass passed)"; exit 1; fi
echo "PASSED ($pass checks)"
