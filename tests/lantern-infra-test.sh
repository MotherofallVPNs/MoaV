#!/bin/bash
# Lantern sidecar infrastructure (PR1 of the Lantern integration).
#
# What must stay true, each one a way this could quietly go wrong:
#   - the upstream image is pinned by digest and the manager binary goes through
#     fetch-verified.sh, with pins for both architectures;
#   - the version is the same in .env.example, docker-compose.yml, the
#     Dockerfile and the pinned image tag;
#   - the manager's admin API is published on the host's loopback only;
#   - the entrypoint keeps the admin token and its QR out of the logs, applies
#     egress isolation before the manager starts, and does not mistake a zombie
#     lantern-box for a running one (the manager never reaps the one it
#     replaces, so `pgrep -x` reported a dead tunnel as healthy);
#   - `moav doctor lantern` is quiet when disabled and fails on a container
#     that is down, unhealthy, built from another digest or exposing the API.
#
# Hermetic: no Docker, no network. docker is a stub.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMPOSE="$ROOT/docker-compose.yml"
DOCKERFILE="$ROOT/dockerfiles/Dockerfile.lantern"
ENTRY="$ROOT/scripts/lantern-entrypoint.sh"
SUMS="$ROOT/dockerfiles/checksums/lantern.sha256"
pass=0; fail=0
ok()   { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }
skip() { printf '  SKIP  %s\n' "$1"; }
check() { if "${@:2}" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fi; }

echo "lantern sidecar infrastructure"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
# shellcheck source=scripts/lib/common.sh
source "$ROOT/scripts/lib/common.sh"   # get_env_val

# Print one compose service block. Service keys are the only 2-space-indented names.
service_block() {
    awk -v want="  $1:" '
        $0 == want { inblock = 1; next }
        inblock && /^  [a-zA-Z0-9_-]+:$/ { exit }
        inblock { print }
    ' "$COMPOSE"
}
LANTERN_BLOCK="$(service_block lantern)"
has() { grep -qE -- "$1" <<<"$LANTERN_BLOCK"; }

# --- 1. image pin + checksum ----------------------------------------------------
image="$(awk '/^ARG LANTERN_IMAGE=/ { sub(/^ARG LANTERN_IMAGE=/, ""); print; exit }' "$DOCKERFILE")"
[[ "$image" =~ ^getlantern/lantern-server-manager:v[0-9.]+@sha256:[0-9a-f]{64}$ ]] \
    && ok "the upstream image is pinned by tag and sha256 digest" \
    || bad "LANTERN_IMAGE is not <repo>:v<version>@sha256:<64 hex>: '$image'"
check "the Dockerfile builds FROM that pin" grep -qxF 'FROM ${LANTERN_IMAGE}' "$DOCKERFILE"
[ "$(grep -cE '^FROM ' "$DOCKERFILE")" = 1 ] && ok "no second, unpinned base image" || bad "more than one FROM"
check "the manager binary is fetched through fetch-verified.sh with lantern.sha256" \
    sh -c "grep -q 'source=dockerfiles/checksums/lantern.sha256' '$DOCKERFILE' && grep -q 'fetch-verified.sh fetch /pins/lantern.sha256' '$DOCKERFILE'"
check "the verified binary is what gets installed" grep -q 'install -m 0755 lantern-server-manager /app/server' "$DOCKERFILE"
check "Lantern's apt source is removed before apt runs (lantern-box stays the pinned build)" \
    sh -c "grep -n 'fury.list\|apt-get update' '$DOCKERFILE' | head -1 | grep -q 'rm -f /etc/apt/sources.list.d/fury.list'"
check "copied scripts get explicit modes (umask 077 checkouts)" \
    grep -q 'chmod 755 /entrypoint.sh && chmod 644 /egress-isolation.sh' "$DOCKERFILE"
check "the image records what it was built from, for moav doctor" \
    sh -c "grep -q 'sh.moav.lantern.upstream-image=\"\${LANTERN_IMAGE}\"' '$DOCKERFILE' && grep -q 'sh.moav.lantern.version=\"\${LANTERN_VERSION}\"' '$DOCKERFILE'"

ver="$(get_env_val LANTERN_VERSION "$ROOT/.env.example")"
[ -n "$ver" ] && ok ".env.example sets LANTERN_VERSION ($ver)" || bad ".env.example has no LANTERN_VERSION"
for arch in amd64 arm64; do
    grep -qE "^[0-9a-f]{64}  ${ver}/lantern-server-manager_${ver}_linux_${arch}\.tar\.gz$" "$SUMS" \
        && ok "sha256 pinned for $ver linux/$arch" || bad "no sha256 pin for $ver linux/$arch"
done
grep -qxF "ARG LANTERN_VERSION=$ver" "$DOCKERFILE" && ok "Dockerfile default matches .env.example" \
    || bad "Dockerfile ARG LANTERN_VERSION differs from .env.example ($ver)"
has "LANTERN_VERSION: \\\$\\{LANTERN_VERSION:-${ver}\\}" && ok "compose default matches .env.example" \
    || bad "compose LANTERN_VERSION default differs from .env.example ($ver)"
[[ "$image" == *":v${ver}@"* ]] && ok "the pinned image tag is the same version" \
    || bad "the pinned image tag is not v$ver: $image"

# --- 2. compose service ---------------------------------------------------------
[ -n "$LANTERN_BLOCK" ] && ok "compose has a lantern service" || bad "no lantern service in docker-compose.yml"
has '^    container_name: moav-lantern$' && ok "container_name is moav-lantern" || bad "container_name is not moav-lantern"
profiles="$(awk '/^    profiles:/ { f = 1; next } f && /^      - / { print $2; next } f { exit }' <<<"$LANTERN_BLOCK" | tr '\n' ' ')"
[ "$profiles" = "lantern all " ] && ok "profile-gated: lantern, all" || bad "profiles are '$profiles'"
has '^      - "\$\{PORT_LANTERN:-8446\}:\$\{PORT_LANTERN:-8446\}/tcp"$' \
    && ok "VPN port 8446/tcp, same number on both sides" || bad "VPN port mapping is not PORT_LANTERN:PORT_LANTERN/tcp"

# The admin API: every published mapping of 9445 must be bound to 127.0.0.1.
api_ports="$(grep -E '^      - ".*:9445(/tcp)?"$' <<<"$LANTERN_BLOCK")"
if [ -n "$api_ports" ] && ! grep -vqE '^      - "127\.0\.0\.1:' <<<"$api_ports"; then
    ok "manager API is published on 127.0.0.1 only"
else
    bad "manager API is missing or published beyond loopback: $(tr -s ' ' <<<"$api_ports")"
fi
has '^      - "127\.0\.0\.1:\$\{PORT_LANTERN_API:-9445\}:9445/tcp"$' \
    && ok "API host port defaults to 9445" || bad "API mapping is not 127.0.0.1:\${PORT_LANTERN_API:-9445}:9445/tcp"
# The loopback check above must be able to fail.
grep -vqE '^      - "127\.0\.0\.1:' <<<'      - "9445:9445/tcp"' \
    && ok "the loopback check rejects a bare 9445:9445 mapping" || bad "the loopback check cannot fail"

has '^      - \./configs/lantern:/config$' && ok "configs/lantern is mounted read-write at /config" \
    || bad "configs/lantern is not mounted at /config"
for e in 'ENABLE_LANTERN=\$\{ENABLE_LANTERN:-false\}' 'NO_FIREWALLD=true' 'NO_SYSTEMD=true' \
         'EGRESS_ISOLATION=\$\{EGRESS_ISOLATION:-on\}' 'PORT_LANTERN=\$\{PORT_LANTERN:-8446\}'; do
    has "^      - ${e}\$" && ok "env: ${e//\\/}" || bad "env missing: ${e//\\/}"
done
has '^      - "lanterngeo\.lantern\.io:127\.0\.0\.1"$' \
    && ok "lantern-box's GeoIP host (Lantern-run) resolves to nowhere" \
    || bad "lanterngeo.lantern.io is not null-routed: lantern-box contacts Lantern on every start"
has 'test: \["CMD", "/entrypoint.sh", "healthcheck"\]' && ok "healthcheck runs the entrypoint's own probe" || bad "no healthcheck"
has '^      - ALL$' && has '^    read_only: true$' && has 'no-new-privileges:true' \
    && ok "hardened: cap_drop ALL, read-only rootfs, no-new-privileges" || bad "hardening is incomplete"
nets="$(awk '/^    networks:/ { f = 1; next } f && /^      - / { print $2; next } f { exit }' <<<"$LANTERN_BLOCK" | tr '\n' ' ')"
[ "$nets" = "moav_net " ] && ok "on moav_net only (never the management network)" || bad "networks are '$nets'"

boot="$(service_block bootstrap)"
grep -qxF '      - ENABLE_LANTERN=${ENABLE_LANTERN:-false}' <<<"$boot" \
    && grep -qxF '      - PORT_LANTERN=${PORT_LANTERN:-8446}' <<<"$boot" \
    && ok "bootstrap receives ENABLE_LANTERN and PORT_LANTERN" || bad "bootstrap env lacks ENABLE_LANTERN / PORT_LANTERN"

# --- 3. .env.example, .gitignore, roster ------------------------------------------
[ "$(get_env_val ENABLE_LANTERN "$ROOT/.env.example")" = false ] && ok "ENABLE_LANTERN defaults to false" || bad "ENABLE_LANTERN is not false in .env.example"
[ "$(get_env_val PORT_LANTERN "$ROOT/.env.example")" = 8446 ] && ok "PORT_LANTERN=8446" || bad "PORT_LANTERN is not 8446"
[ "$(get_env_val PORT_LANTERN_API "$ROOT/.env.example")" = 9445 ] && ok "PORT_LANTERN_API=9445" || bad "PORT_LANTERN_API is not 9445"
dups="$(grep -E '^PORT_[A-Z0-9_]+=(8446|9445)$' "$ROOT/.env.example" | grep -vcE '^PORT_LANTERN(_API)?=')"
[ "$dups" = 0 ] && ok "8446 and 9445 are used by no other PORT_ variable" || bad "8446/9445 collide with another PORT_ variable"

if git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1; then
    for f in server.json sing-box-config.json cert.pem key.pem crash.log; do
        git -C "$ROOT" check-ignore -q "configs/lantern/$f" \
            && ok "configs/lantern/$f is ignored" || bad "configs/lantern/$f is NOT ignored (it holds secrets)"
    done
    git -C "$ROOT" check-ignore -q "configs/lantern/.gitkeep" \
        && bad "configs/lantern/.gitkeep is ignored" || ok "configs/lantern/.gitkeep stays tracked"
else
    skip ".gitignore checks (not a git checkout)"
fi
[ -f "$ROOT/configs/lantern/.gitkeep" ] && ok "configs/lantern/.gitkeep exists" || bad "configs/lantern/.gitkeep is missing"

python3 - "$ROOT/data/protocols.json" <<'PY' && ok "protocols.json: lantern row, port 8446/tcp, off by default" \
                                              || bad "protocols.json lantern row is missing or wrong"
import json, sys
rows = [p for p in json.load(open(sys.argv[1]))["protocols"] if p["id"] == "lantern"]
ok = len(rows) == 1 and rows[0]["port"] == "8446/tcp" and rows[0]["default_on"] is False \
    and rows[0]["anchor"] == "lantern" and rows[0]["seo"] == "Lantern"
sys.exit(0 if ok else 1)
PY

# --- 4. entrypoint ----------------------------------------------------------------
check "entrypoint parses" bash -n "$ENTRY"
[ -x "$ENTRY" ] && ok "entrypoint is executable" || bad "entrypoint is not executable"
check "entrypoint: set -euo pipefail" grep -qx 'set -euo pipefail' "$ENTRY"
check "entrypoint: exports NO_FIREWALLD and NO_SYSTEMD" grep -qx 'export NO_FIREWALLD=true NO_SYSTEMD=true' "$ENTRY"
check "entrypoint: idles when ENABLE_LANTERN is not true" grep -q 'Lantern disabled, idling' "$ENTRY"
check "entrypoint: files the manager writes are owner-only (umask 077)" grep -qx 'umask 077' "$ENTRY"
serve="$(sed -n '/^exec "\$MANAGER" serve/,$p' "$ENTRY")"
for flag in '-d "$CONFIG_DIR"' '--api-port "$LANTERN_API_PORT"' '--vpn-port "$PORT_LANTERN"' \
            '--cert "$CERT_FILE"' '--key "$KEY_FILE"' '> >(scrub_logs) 2>&1'; do
    grep -qF -- "$flag" <<<"$serve" && ok "serve: $flag" || bad "serve command lacks: $flag"
done
line_of() { grep -nF -- "$1" "$ENTRY" | head -1 | cut -d: -f1; }
before() { local a b; a="$(line_of "$1")"; b="$(line_of "$2")"; [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; }
check "egress isolation is applied before the config is validated and served" \
    before 'egress_singbox "$SINGBOX_JSON"' 'lantern-box check --config "$SINGBOX_JSON"'
check "the config is validated before the manager starts" \
    before 'lantern-box check --config "$SINGBOX_JSON"' 'exec "$MANAGER" serve'
check "entrypoint installs the UDP backstop" grep -qF 'egress_udp_backstop' "$ENTRY"
check "the init output goes through the scrubber too" grep -qE '^ +--api-port .* 2>&1 \| scrub_logs$' "$ENTRY"

# Pull one function out of the entrypoint and run it for real.
fn() { sed -n "/^$1() {\$/,/^}\$/p" "$ENTRY"; }

if sed --version 2>/dev/null | grep -q GNU; then
    eval "$(fn scrub_logs)"
    jwt="eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhZG1pbiJ9.s3cr3t-sig_Nature"
    out="$(printf '%s\n' \
        "lantern://private-server?exp=1&ip=203.0.113.7&port=9445&token=$jwt" \
        "█▀▀▀▀▀█ ▄▀ █▀▀▀▀▀█" \
        "ERRO Connectivity check failed. Please check the configuration" \
        "INFO NO_FIREWALLD is set, not opening ports" | scrub_logs)"
    grep -q 'token=\[redacted\]' <<<"$out" && ! grep -qF "eyJ" <<<"$out" \
        && ok "scrubber: the admin token never reaches the log" || bad "scrubber leaks the token: $out"
    grep -q '█\|▀\|▄' <<<"$out" && bad "scrubber: QR rows (which encode the token) pass through" \
        || ok "scrubber: QR rows are dropped"
    grep -q 'Connectivity check failed' <<<"$out" && bad "scrubber: the by-design self-check failure is logged" \
        || ok "scrubber: the loopback-only self-check noise is dropped"
    grep -qx 'INFO NO_FIREWALLD is set, not opening ports' <<<"$out" \
        && ok "scrubber: ordinary lines pass unchanged" || bad "scrubber ate an ordinary line"
else
    skip "scrubber behaviour (needs GNU sed, as in the image)"
fi

eval "$(fn lantern_box_alive)"
ps() { printf '%s\n' "$PS_OUT"; }
PS_OUT=$'Ssl  server\nZ    lantern-box\nSl   lantern-box'
lantern_box_alive && ok "liveness: a running lantern-box counts" || bad "liveness: a running lantern-box is missed"
PS_OUT=$'Ssl  server\nZ    lantern-box\nZ    lantern-box'
lantern_box_alive && bad "liveness: zombie lantern-box processes count as running" \
    || ok "liveness: zombies alone mean lantern-box is down"
PS_OUT=$'Ssl  server\nS    sleep'
lantern_box_alive && bad "liveness: reports alive with no lantern-box at all" || ok "liveness: no process means down"
unset -f ps
grep -vE '^[[:space:]]*#' "$ENTRY" | grep -q 'pgrep' && bad "entrypoint uses pgrep (it counts zombies)" \
    || ok "entrypoint does not use pgrep"

# --- 5. CLI wiring + doctor ---------------------------------------------------------
check "profile_enabled knows lantern (default false)" \
    grep -qE 'lantern\) +\[\[ "\$\(get_env_val "ENABLE_LANTERN" +"\$env_file" "false"\)" == "true" \]\]' "$ROOT/lib/service.sh"
check "LANTERN_VERSION change queues a lantern rebuild" grep -qF 'LANTERN_VERSION) services_to_rebuild+=("lantern")' "$ROOT/lib/update.sh"
check "an egress-isolation.sh change rebuilds lantern" \
    grep -qE 'scripts/lib/egress-isolation\.sh\) svc=".* lantern"' "$ROOT/lib/update.sh"
check "uninstall --wipe removes the manager's secrets" grep -qF 'configs/lantern/$_lantern_file' "$ROOT/lib/install.sh"
check "doctor registers the lantern check" grep -qE '^    "lantern:' "$ROOT/lib/doctor.sh"

CO="$TMP/checkout"
mkdir -p "$CO/scripts/lib" "$CO/dockerfiles" "$TMP/bin"
cp "$ROOT/scripts/update-checksums.sh" "$CO/scripts/"
cp "$ROOT/scripts/lib/common.sh" "$CO/scripts/lib/"
cp -R "$ROOT/dockerfiles/checksums" "$CO/dockerfiles/"
cp "$DOCKERFILE" "$CO/dockerfiles/"
cp "$ROOT/.env.example" "$CO/.env.example"

# docker stub: `inspect` prints $INSPECT (empty = no such container), `port` prints $PORTS.
cat > "$TMP/bin/docker" <<'STUB'
#!/bin/bash
case "$1" in
  inspect) [ -n "${INSPECT:-}" ] || exit 1; printf '%s\n' "$INSPECT" ;;
  port)    printf '%s\n' "${PORTS:-}" ;;
  *)       exit 0 ;;
esac
STUB
chmod +x "$TMP/bin/docker"

doctor() {   # prints the check's output, then rc=<n>
    PATH="$TMP/bin:$PATH" SCRIPT_DIR="$CO" bash -c '
        set -euo pipefail   # as moav.sh runs
        cd "$SCRIPT_DIR"
        # shellcheck disable=SC1091
        source "$0/scripts/lib/common.sh"; source "$0/lib/common.sh"
        # shellcheck disable=SC1091
        source "$0/lib/build.sh"; source "$0/lib/service.sh"; source "$0/lib/doctor.sh"
        : "${RED:=}" "${GREEN:=}" "${YELLOW:=}" "${BLUE:=}" "${CYAN:=}" "${WHITE:=}" "${DIM:=}" "${NC:=}"
        r=0; doctor_check_lantern || r=$?; echo "rc=$r"' "$ROOT" 2>&1 | sed $'s/\x1b\\[[0-9;]*m//g'
}
expect() {   # <label> <rc> <pattern> ; reads $out
    if grep -q "^rc=$2\$" <<<"$out" && grep -q -- "$3" <<<"$out"; then ok "$1"
    else bad "$1: $(tr '\n' ' ' <<<"$out")"; fi
}
set_env() { cp "$ROOT/.env.example" "$CO/.env"; sed -i.bak "s/^ENABLE_LANTERN=.*/ENABLE_LANTERN=$1/" "$CO/.env"; rm -f "$CO/.env.bak"; }
GOOD="running|healthy|$image|$ver"

set_env false
out="$(INSPECT="" doctor)"
expect "doctor: disabled is a quiet pass, nothing else is checked" 0 'Lantern disabled'
grep -q 'not running' <<<"$out" && bad "doctor: a disabled Lantern is reported as down"

set_env true
out="$(INSPECT="$GOOD" PORTS="127.0.0.1:9445" doctor)"
expect "doctor: healthy container on the pinned digest, API on loopback -> pass" 0 'published on the host.s loopback only'
grep -q 'pinned by digest' <<<"$out" && grep -q 'has a pinned checksum' <<<"$out" \
    && grep -q 'built from the pinned upstream digest' <<<"$out" \
    && ok "doctor: reports the digest pin, the checksum pin and the built-from digest" \
    || bad "doctor pass output: $(tr '\n' ' ' <<<"$out")"

out="$(INSPECT="" doctor)";                                              expect "doctor: enabled with no container -> fail" 1 'enabled but not running'
out="$(INSPECT="restarting|none|$image|$ver" doctor)";                   expect "doctor: crash-looping -> fail" 1 'crash-looping'
out="$(INSPECT="running|unhealthy|$image|$ver" PORTS="127.0.0.1:9445" doctor)"; expect "doctor: unhealthy -> fail" 1 'running but unhealthy'
out="$(INSPECT="running|starting|$image|$ver" PORTS="127.0.0.1:9445" doctor)";  expect "doctor: health check starting -> warn" 2 'still starting'
other="getlantern/lantern-server-manager:v0.0.1@sha256:$(printf '%064d' 0)"
out="$(INSPECT="running|healthy|$other|$ver" PORTS="127.0.0.1:9445" doctor)"
expect "doctor: image built from another upstream digest -> fail" 1 'not built from the upstream digest'
out="$(INSPECT="running|healthy|$image|0.0.1" PORTS="127.0.0.1:9445" doctor)"
expect "doctor: image built for another version -> warn" 2 '.env asks for'
out="$(INSPECT="$GOOD" PORTS=$'0.0.0.0:9445\n[::]:9445' doctor)"
expect "doctor: API published on every interface -> fail" 1 'published beyond loopback'
out="$(INSPECT="$GOOD" PORTS="" doctor)";                               expect "doctor: API not published -> warn" 2 'not published'

printf 'lantern|MOAV-CHECKSUM-MISMATCH artifact=x version=%s pins=lantern.sha256 expected=aaaa actual=bbbb\n' "$ver" > "$CO/.moav_build.blocked"
out="$(INSPECT="$GOOD" PORTS="127.0.0.1:9445" doctor)";                  expect "doctor: image held back by a checksum mismatch -> fail" 1 'did not match its pinned checksum'
rm -f "$CO/.moav_build.blocked"

sed -i.bak 's/^LANTERN_VERSION=.*/LANTERN_VERSION=9.9.9/' "$CO/.env"; rm -f "$CO/.env.bak"
out="$(INSPECT="running|healthy|$image|9.9.9" PORTS="127.0.0.1:9445" doctor)"
expect "doctor: a LANTERN_VERSION with no pin -> warn, not fail" 2 'no pinned checksum'

set_env true
sed -i.bak 's/^\(ARG LANTERN_IMAGE=.*\)@sha256:.*/\1/' "$CO/dockerfiles/Dockerfile.lantern"; rm -f "$CO/dockerfiles/Dockerfile.lantern.bak"
out="$(INSPECT="$GOOD" PORTS="127.0.0.1:9445" doctor)"
expect "doctor: an upstream image without a digest -> fail" 1 'not pinned by digest'

echo ""
if [ "$fail" -gt 0 ]; then echo "FAILED ($fail failed, $pass passed)"; exit 1; fi
echo "PASSED ($pass checks)"
