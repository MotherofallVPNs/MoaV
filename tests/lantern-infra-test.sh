#!/bin/bash
# Lantern as a MoaV-native lantern-box bearer (infrastructure).
#
# What must stay true, each one a way this could quietly go wrong:
#   - the image is built like sing-box's: a debian base, the lantern-box release
#     tarball fetched through fetch-verified.sh, pins for both architectures, and
#     nothing left of the retired lantern-server-manager sidecar;
#   - the version is the same in .env.example, docker-compose.yml and the
#     Dockerfile, and the checksum tooling and Renovate follow lantern-box;
#   - compose publishes the VPN ports and nothing else (there is no admin API),
#     and keeps lantern-box's GeoIP host null-routed;
#   - the config MoaV authors renders from the template, serves every protocol
#     it claims to, and the real lantern-box binary accepts it (with egress
#     isolation applied, as it runs);
#   - the entrypoint runs lantern-box itself as PID 1, never logs a key, and its
#     health check fails when lantern-box is gone or an inbound is not listening;
#   - `moav doctor lantern` is quiet when disabled and fails on a container that
#     is down, unhealthy, rejecting its config or publishing an extra port.
#
# No Docker and no image build: docker is a stub. The lantern-box binary is
# downloaded once (pinned sha256, cached); without network that part SKIPs,
# except in CI where it must run.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMPOSE="$ROOT/docker-compose.yml"
DOCKERFILE="$ROOT/dockerfiles/Dockerfile.lantern"
ENTRY="$ROOT/scripts/lantern-entrypoint.sh"
SUMS="$ROOT/dockerfiles/checksums/lantern-box.sha256"
TEMPLATE="$ROOT/configs/lantern/server.template.json"
PROTOCOLS="shadowsocks samizdat reflex hysteria2 algeneva"
pass=0; fail=0
ok()   { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }
skip() { printf '  SKIP  %s\n' "$1"; }
check() { if "${@:2}" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fi; }

echo "lantern native lantern-box bearer"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
# shellcheck source=scripts/lib/common.sh
source "$ROOT/scripts/lib/common.sh"   # get_env_val
# The server keys moved to the provisioning library the entrypoint sources
# (scripts/lib/lantern.sh), so bootstrap and `moav user add` mint the same ones.
LIB="$ROOT/scripts/lib/lantern.sh"
# shellcheck source=scripts/lib/lantern.sh
source "$LIB"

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

# --- 1. image: verified lantern-box, no manager -----------------------------------
check "the image is built on debian:bookworm-slim, like sing-box's" grep -qx 'FROM debian:bookworm-slim' "$DOCKERFILE"
[ "$(grep -cE '^FROM ' "$DOCKERFILE")" = 1 ] && ok "one base image, no upstream Lantern image" || bad "more than one FROM"
check "lantern-box is fetched through fetch-verified.sh with lantern-box.sha256" \
    sh -c "grep -q 'source=dockerfiles/checksums/lantern-box.sha256' '$DOCKERFILE' && grep -q 'fetch-verified.sh fetch /pins/lantern-box.sha256' '$DOCKERFILE'"
check "the download is the lantern-box release tarball for the build's architecture" \
    grep -qF 'https://github.com/getlantern/lantern-box/releases/download/v${LANTERN_VERSION}/lantern-box_${LANTERN_VERSION}_linux_${ARCH}.tar.gz' "$DOCKERFILE"
check "only the binary is taken out of the tarball" grep -qF 'tar -xzf lantern-box.tar.gz lantern-box &&' "$DOCKERFILE"
check "the build fails if the binary does not run on the base image" grep -qF 'lantern-box --help >/dev/null' "$DOCKERFILE"
check "lantern-box may bind low ports without root (setcap, as sing-box)" \
    grep -qxF 'RUN setcap cap_net_admin,cap_net_bind_service=+ep /usr/local/bin/lantern-box' "$DOCKERFILE"
check "the config template is baked into the image" \
    grep -qxF 'COPY configs/lantern/server.template.json /usr/local/share/moav/lantern/server.template.json' "$DOCKERFILE"
check "copied scripts get explicit modes (umask 077 checkouts)" \
    grep -q 'chmod 755 /entrypoint.sh && chmod 644 /egress-isolation.sh' "$DOCKERFILE"
check "the image records its lantern-box version, for moav doctor" \
    grep -q 'sh.moav.lantern.version="${LANTERN_VERSION}"' "$DOCKERFILE"
expose="$(grep -E '^EXPOSE ' "$DOCKERFILE")"
[ "$expose" = "EXPOSE 8446/tcp 8446/udp 8447/tcp 8448/tcp 8449/udp 8450/tcp" ] \
    && ok "EXPOSE lists the VPN ports only" || bad "EXPOSE is '$expose'"

leftovers="$(grep -nE 'lantern-server-manager|LANTERN_IMAGE|getlantern/lantern-server|fury\.list|/app/server|9445|api-port|LANTERN_API' \
    "$DOCKERFILE" "$ENTRY" "$COMPOSE" "$ROOT/.env.example" "$ROOT/lib/doctor.sh" "$ROOT/lib/update.sh" \
    "$ROOT/scripts/update-checksums.sh" "$ROOT/.github/renovate.json" 2>/dev/null \
    | grep -vE 'lib/doctor\.sh:.*retired manager|lib/install\.sh' || true)"
[ -z "$leftovers" ] && ok "nothing of the lantern-server-manager sidecar is left (image, API port, pins)" \
    || { bad "manager leftovers:"; sed 's/^/        /' <<<"$leftovers"; }
[ ! -e "$ROOT/dockerfiles/checksums/lantern.sha256" ] && ok "the manager's pin file is gone" \
    || bad "dockerfiles/checksums/lantern.sha256 still exists"

ver="$(get_env_val LANTERN_VERSION "$ROOT/.env.example")"
[ -n "$ver" ] && ok ".env.example sets LANTERN_VERSION ($ver)" || bad ".env.example has no LANTERN_VERSION"
for arch in amd64 arm64; do
    grep -qE "^[0-9a-f]{64}  ${ver}/lantern-box_${ver}_linux_${arch}\.tar\.gz$" "$SUMS" \
        && ok "sha256 pinned for lantern-box $ver linux/$arch" || bad "no sha256 pin for $ver linux/$arch"
done
malformed="$(grep -nvE '^(#.*|[0-9a-f]{64}  [0-9.]+/lantern-box_[0-9.]+_(linux|darwin)_(amd64|arm64)\.tar\.gz)$' "$SUMS" || true)"
[ -z "$malformed" ] && ok "every pin line is <sha256>  <version>/<lantern-box asset>" || bad "malformed pin lines: $malformed"
grep -qxF "ARG LANTERN_VERSION=$ver" "$DOCKERFILE" && ok "Dockerfile default matches .env.example" \
    || bad "Dockerfile ARG LANTERN_VERSION differs from .env.example ($ver)"
has "LANTERN_VERSION: \\\$\\{LANTERN_VERSION:-${ver}\\}" && ok "compose default matches .env.example" \
    || bad "compose LANTERN_VERSION default differs from .env.example ($ver)"
for arch in amd64 arm64; do
    grep -qxF "file lantern-box LANTERN_VERSION \$GH/getlantern/lantern-box/releases/download/v{v}/lantern-box_{v}_linux_${arch}.tar.gz" \
        "$ROOT/scripts/update-checksums.sh" \
        && ok "update-checksums.sh refreshes the linux/$arch pin from the lantern-box release" \
        || bad "update-checksums.sh has no lantern-box linux/$arch entry"
done
python3 - "$ROOT/.github/renovate.json" <<'PY' && ok "Renovate tracks getlantern/lantern-box releases for LANTERN_VERSION" \
                                            || bad "Renovate's LANTERN_VERSION rule does not track getlantern/lantern-box"
import json, sys
rules = [m for m in json.load(open(sys.argv[1]))["customManagers"] if any("LANTERN_VERSION" in s for s in m["matchStrings"])]
ok = len(rules) == 1 and rules[0]["depNameTemplate"] == "getlantern/lantern-box" \
    and rules[0]["datasourceTemplate"] == "github-releases" and rules[0]["extractVersionTemplate"] == "^v(?<version>.+)$"
sys.exit(0 if ok else 1)
PY

# --- 2. compose service ---------------------------------------------------------
[ -n "$LANTERN_BLOCK" ] && ok "compose has a lantern service" || bad "no lantern service in docker-compose.yml"
has '^    container_name: moav-lantern$' && ok "container_name is moav-lantern" || bad "container_name is not moav-lantern"
has '^    restart: unless-stopped$' && ok "restart: unless-stopped (compose restarts lantern-box, nothing else does)" \
    || bad "restart policy is not unless-stopped"
profiles="$(awk '/^    profiles:/ { f = 1; next } f && /^      - / { print $2; next } f { exit }' <<<"$LANTERN_BLOCK" | tr '\n' ' ')"
[ "$profiles" = "lantern all " ] && ok "profile-gated: lantern, all" || bad "profiles are '$profiles'"

# Published ports: exactly the VPN ports, same number on both sides, no host bind.
published="$(awk '/^    ports:/ { f = 1; next } f && /^      - / { print $2; next } f && /^      #/ { next } f { exit }' <<<"$LANTERN_BLOCK" | tr -d '"' | sort | tr '\n' ' ')"
want_ports="$(printf '%s\n' \
    '${PORT_LANTERN:-8446}:${PORT_LANTERN:-8446}/tcp' \
    '${PORT_LANTERN:-8446}:${PORT_LANTERN:-8446}/udp' \
    '${PORT_LANTERN_SAMIZDAT:-8447}:${PORT_LANTERN_SAMIZDAT:-8447}/tcp' \
    '${PORT_LANTERN_REFLEX:-8448}:${PORT_LANTERN_REFLEX:-8448}/tcp' \
    '${PORT_LANTERN_HYSTERIA2:-8449}:${PORT_LANTERN_HYSTERIA2:-8449}/udp' \
    '${PORT_LANTERN_ALGENEVA:-8450}:${PORT_LANTERN_ALGENEVA:-8450}/tcp' | sort | tr '\n' ' ')"
[ "$published" = "$want_ports" ] && ok "compose publishes the six VPN port mappings and nothing else (no API port)" \
    || bad "published ports are: $published"

has '^      - \./configs/lantern:/config$' && ok "configs/lantern is mounted read-write at /config" \
    || bad "configs/lantern is not mounted at /config"
for e in 'ENABLE_LANTERN=\$\{ENABLE_LANTERN:-false\}' 'LANTERN_PROTOCOLS=\$\{LANTERN_PROTOCOLS:-\}' \
         'LANTERN_MASQUERADE_HOST=\$\{LANTERN_MASQUERADE_HOST:-\}' 'REALITY_TARGET=\$\{REALITY_TARGET:-\}' \
         'EGRESS_ISOLATION=\$\{EGRESS_ISOLATION:-on\}' 'PORT_LANTERN=\$\{PORT_LANTERN:-8446\}' \
         'PORT_LANTERN_SAMIZDAT=\$\{PORT_LANTERN_SAMIZDAT:-8447\}' 'PORT_LANTERN_REFLEX=\$\{PORT_LANTERN_REFLEX:-8448\}' \
         'PORT_LANTERN_HYSTERIA2=\$\{PORT_LANTERN_HYSTERIA2:-8449\}' 'PORT_LANTERN_ALGENEVA=\$\{PORT_LANTERN_ALGENEVA:-8450\}'; do
    has "^      - ${e}\$" && ok "env: ${e//\\/}" || bad "env missing: ${e//\\/}"
done
has '^      - "lanterngeo\.lantern\.io:(127\.0\.0\.1|0\.0\.0\.0)"$' \
    && ok "lantern-box's GeoIP host (Lantern-run) resolves to nowhere" \
    || bad "lanterngeo.lantern.io is not null-routed: lantern-box contacts Lantern on every start"
has 'Removing this line re-allows the fetch' && ok "the null-route says what it is and what removing it does" \
    || bad "the GeoIP null-route has no explanation"
has 'test: \["CMD", "/entrypoint.sh", "healthcheck"\]' && ok "healthcheck runs the entrypoint's own probe" || bad "no healthcheck"
has '^      - ALL$' && has '^    read_only: true$' && has 'no-new-privileges:true' \
    && ok "hardened: cap_drop ALL, read-only rootfs, no-new-privileges" || bad "hardening is incomplete"
caps="$(awk '/^    cap_add:/ { f = 1; next } f && /^      - / { print $2; next } f { exit }' <<<"$LANTERN_BLOCK" | sort | tr '\n' ' ')"
[ "$caps" = "CHOWN DAC_OVERRIDE NET_ADMIN NET_BIND_SERVICE SETGID SETUID " ] \
    && ok "cap_add is what the entrypoint needs to drop to the moav user and filter egress" || bad "cap_add is '$caps'"
nets="$(awk '/^    networks:/ { f = 1; next } f && /^      - / { print $2; next } f { exit }' <<<"$LANTERN_BLOCK" | tr '\n' ' ')"
[ "$nets" = "moav_net " ] && ok "on moav_net only (never the management network)" || bad "networks are '$nets'"

boot="$(service_block bootstrap)"
grep -qxF '      - ENABLE_LANTERN=${ENABLE_LANTERN:-false}' <<<"$boot" \
    && grep -qxF '      - PORT_LANTERN=${PORT_LANTERN:-8446}' <<<"$boot" \
    && ok "bootstrap receives ENABLE_LANTERN and PORT_LANTERN" || bad "bootstrap env lacks ENABLE_LANTERN / PORT_LANTERN"

# --- 3. .env.example, .gitignore, roster ------------------------------------------
[ "$(get_env_val ENABLE_LANTERN "$ROOT/.env.example")" = false ] && ok "ENABLE_LANTERN defaults to false" || bad "ENABLE_LANTERN is not false in .env.example"
for pair in PORT_LANTERN=8446 PORT_LANTERN_SAMIZDAT=8447 PORT_LANTERN_REFLEX=8448 PORT_LANTERN_HYSTERIA2=8449 PORT_LANTERN_ALGENEVA=8450; do
    [ "$(get_env_val "${pair%%=*}" "$ROOT/.env.example")" = "${pair#*=}" ] && ok "$pair" || bad "${pair%%=*} is not ${pair#*=} in .env.example"
done
grep -q '^#\?PORT_LANTERN_API=' "$ROOT/.env.example" && bad ".env.example still has PORT_LANTERN_API" \
    || ok "PORT_LANTERN_API is gone from .env.example"
dups="$(grep -E '^PORT_[A-Z0-9_]+=(8446|8447|8448|8449|8450)$' "$ROOT/.env.example" | grep -vcE '^PORT_LANTERN(_[A-Z0-9]+)?=')"
[ "$dups" = 0 ] && ok "8446-8450 are used by no other PORT_ variable" || bad "8446-8450 collide with another PORT_ variable"
grep -qE '^# Options: .*\blantern\b' "$ROOT/.env.example" && ok "DEFAULT_PROFILES lists the lantern profile" \
    || bad "the DEFAULT_PROFILES options do not list lantern"

if git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1; then
    for f in keys.env config.json cert.pem key.pem reflex-client.pem reflex-client.key crash.log; do
        git -C "$ROOT" check-ignore -q "configs/lantern/$f" \
            && ok "configs/lantern/$f is ignored" || bad "configs/lantern/$f is NOT ignored (it holds secrets)"
    done
    for f in .gitkeep server.template.json; do
        git -C "$ROOT" check-ignore -q "configs/lantern/$f" \
            && bad "configs/lantern/$f is ignored" || ok "configs/lantern/$f stays tracked"
    done
else
    skip ".gitignore checks (not a git checkout)"
fi
[ -f "$ROOT/configs/lantern/.gitkeep" ] && ok "configs/lantern/.gitkeep exists" || bad "configs/lantern/.gitkeep is missing"

python3 - "$ROOT/data/protocols.json" <<'PY' && ok "protocols.json: lantern row, ports 8446-8450, off by default, multi-protocol blurb" \
                                              || bad "protocols.json lantern row is missing or wrong"
import json, sys
rows = [p for p in json.load(open(sys.argv[1]))["protocols"] if p["id"] == "lantern"]
ok = len(rows) == 1 and rows[0]["port"] == "8446-8450" and rows[0]["default_on"] is False \
    and rows[0]["anchor"] == "lantern" and rows[0]["seo"] == "Lantern" \
    and all(w in rows[0]["blurb"] for w in ("lantern-box", "Samizdat", "Reflex", "experimental")) \
    and "manager" not in rows[0]["blurb"]
sys.exit(0 if ok else 1)
PY

# --- 4. entrypoint: static ----------------------------------------------------------
check "entrypoint parses" bash -n "$ENTRY"
[ -x "$ENTRY" ] && ok "entrypoint is executable" || bad "entrypoint is not executable"
check "entrypoint: set -euo pipefail" grep -qx 'set -euo pipefail' "$ENTRY"
check "entrypoint: idles when ENABLE_LANTERN is not true" grep -q 'Lantern disabled, idling' "$ENTRY"
check "entrypoint: the idle loop stops on SIGTERM" grep -qxF "    trap 'exit 0' TERM INT" "$ENTRY"
check "entrypoint: everything it writes is owner-only (umask 077)" grep -qx 'umask 077' "$ENTRY"
last="$(grep -vE '^[[:space:]]*(#|$)' "$ENTRY" | tail -4 | tr -s ' \n' ' ')"
[[ "$last" == 'exec setpriv --reuid=moav --regid=moav --init-groups '*' lantern-box "${run_args[@]}" ' ]] \
    && ok "lantern-box is exec'd as PID 1, as the moav user" || bad "the entrypoint does not end by exec'ing lantern-box: $last"
check "lantern-box is started with 'run --config' on the runtime copy" grep -qxF 'run_args=(run --config "$RUNTIME_CONFIG")' "$ENTRY"
supervised="$(grep -vE '^[[:space:]]*#' "$ENTRY" | grep -E '&[[:space:]]*$|kill -TERM 1|[[:space:]]serve[[:space:]]|[[:space:]]init -d' || true)"
[ -z "$supervised" ] && ok "no supervisor loop, no manager: lantern-box is the only process" \
    || bad "the entrypoint still supervises a child (manager-era block): $supervised"
line_of() { grep -nF -- "$1" "$ENTRY" | head -1 | cut -d: -f1; }
before() { local a b; a="$(line_of "$1")"; b="$(line_of "$2")"; [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; }
check "egress isolation is applied before the config is validated" \
    before 'egress_singbox "$RUNTIME_CONFIG"' 'check_out="$(lantern-box check --config "$RUNTIME_CONFIG"'
check "the config is validated before lantern-box starts" \
    before 'check_out="$(lantern-box check --config "$RUNTIME_CONFIG"' 'exec setpriv'
check "a config lantern-box rejects stops the container" \
    sh -c "grep -A3 -F 'if ! check_out=\"\$(lantern-box check --config \"\$RUNTIME_CONFIG\"' '$ENTRY' | grep -qx '    exit 1'"
check "entrypoint installs the UDP backstop" grep -qF 'egress_udp_backstop' "$ENTRY"
check "the GeoIP lookup is switched off on the command line too" grep -qF 'run_args+=(--geo-city-url "" --geo-isp-url "")' "$ENTRY"
check "no OTLP endpoint is inherited (telemetry stays off)" grep -qF 'unset OTEL_EXPORTER_OTLP_ENDPOINT' "$ENTRY"
leaks="$(grep -nE '^[[:space:]]*(echo|printf) .*\$\{?LANTERN_(SS_PSK|SS_USER_PSK|SAMIZDAT_PRIVATE_KEY|SAMIZDAT_SHORT_ID|PASSWORD|REFLEX_TOKEN)' "$ENTRY" \
    | grep -v '>> "\$KEYS_FILE"' || true)"
[ -z "$leaks" ] && ok "no key or credential is written to the log" || bad "the entrypoint prints a secret: $leaks"
check "the entrypoint sources the provisioning library (baked in at /lantern.sh)" \
    sh -c "grep -qxF 'LANTERN_LIB=\"\${LANTERN_LIB:-/lantern.sh}\"' '$ENTRY' && grep -qxF '. \"\$LANTERN_LIB\"' '$ENTRY'"
check "the image carries the library, world-readable under any umask" \
    sh -c "grep -qxF 'COPY scripts/lib/lantern.sh /lantern.sh' '$DOCKERFILE' && grep -qE 'chmod 644 .*/lantern\.sh' '$DOCKERFILE'"
check "a library change rebuilds lantern (it is baked into the image)" \
    grep -qE 'scripts/lib/lantern\.sh\) +svc="lantern"' "$ROOT/lib/update.sh"
check "the users are rendered into the config before it is validated" \
    before 'lantern_config_sync "$CONFIG_FILE" "$CONFIG_DIR"' 'check_out="$(lantern-box check --config "$RUNTIME_CONFIG"'

# --- 5. entrypoint: its own functions, run for real ---------------------------------
# Pull one function out of the entrypoint.
fn() { sed -n "/^$1() {/,/^}\$/p" "$ENTRY"; }
for f in protocol_port port_listening config_listeners render_config; do
    [ -n "$(fn "$f")" ] || bad "entrypoint has no $f function"
    eval "$(fn "$f")"
done
for f in lantern_load_keys _lantern_ensure_key lantern_ensure_keys lantern_config_sync; do
    declare -F "$f" >/dev/null || bad "the provisioning library has no $f function"
done
rand_hex() { _lantern_rand_hex "$1"; }
PORT_LANTERN=8446 PORT_LANTERN_SAMIZDAT=8447 PORT_LANTERN_REFLEX=8448 PORT_LANTERN_HYSTERIA2=8449 PORT_LANTERN_ALGENEVA=8450
all_known=1
for p in $PROTOCOLS; do protocol_port "$p" >/dev/null || all_known=0; done
[ "$all_known" = 1 ] && ! protocol_port water >/dev/null 2>&1 \
    && ok "protocol_port knows the five served protocols and refuses others" || bad "protocol_port is wrong"
[ "$(grep -E '^LANTERN_ALL_PROTOCOLS=' "$ENTRY")" = "LANTERN_ALL_PROTOCOLS=\"$PROTOCOLS\"" ] \
    && [ "$(grep -E '^LANTERN_ALL_PROTOCOLS=' "$LIB")" = "LANTERN_ALL_PROTOCOLS=\"$PROTOCOLS\"" ] \
    && ok "LANTERN_ALL_PROTOCOLS is the five served protocols (entrypoint and library)" || bad "LANTERN_ALL_PROTOCOLS differs from this test's list"
# The default set: what an empty LANTERN_PROTOCOLS serves. ALGeneva has no TLS
# (user name, password and destination hosts in clear text), so it is opt-in:
# known and accepted when named, never served by default.
DEFAULT_PROTOCOLS="shadowsocks samizdat reflex hysteria2"
[ "$(grep -E '^LANTERN_DEFAULT_PROTOCOLS=' "$ENTRY")" = "LANTERN_DEFAULT_PROTOCOLS=\"$DEFAULT_PROTOCOLS\"" ] \
    && [ "$(grep -E '^LANTERN_DEFAULT_PROTOCOLS=' "$LIB")" = "LANTERN_DEFAULT_PROTOCOLS=\"$DEFAULT_PROTOCOLS\"" ] \
    && ok "LANTERN_DEFAULT_PROTOCOLS is the four TLS/encrypted protocols, without algeneva (entrypoint and library)" \
    || bad "LANTERN_DEFAULT_PROTOCOLS is not exactly: $DEFAULT_PROTOCOLS"
grep -qxF 'LANTERN_PROTOCOLS="${LANTERN_PROTOCOLS:-$LANTERN_DEFAULT_PROTOCOLS}"' "$ENTRY" \
    && grep -qF 'local want=" ${LANTERN_PROTOCOLS:-$LANTERN_DEFAULT_PROTOCOLS} "' "$LIB" \
    && ! grep -qF -- ':-$LANTERN_ALL_PROTOCOLS' "$ENTRY" "$LIB" \
    && ok "an empty LANTERN_PROTOCOLS falls back to the default set, not to every protocol (entrypoint and library)" \
    || bad "an empty LANTERN_PROTOCOLS does not fall back to LANTERN_DEFAULT_PROTOCOLS"
[ "$(unset LANTERN_PROTOCOLS; lantern_protocols)" = "$DEFAULT_PROTOCOLS" ] && [ "$(LANTERN_PROTOCOLS="" lantern_protocols)" = "$DEFAULT_PROTOCOLS" ] \
    && ok "empty LANTERN_PROTOCOLS selects exactly: $DEFAULT_PROTOCOLS (no algeneva)" \
    || bad "empty LANTERN_PROTOCOLS selects: $(unset LANTERN_PROTOCOLS; lantern_protocols)"
[ "$(LANTERN_PROTOCOLS="$PROTOCOLS" lantern_protocols)" = "$PROTOCOLS" ] && [ "$(LANTERN_PROTOCOLS="algeneva" lantern_protocols)" = "algeneva" ] \
    && ok "algeneva is still served when LANTERN_PROTOCOLS names it (opt-in)" || bad "naming algeneva in LANTERN_PROTOCOLS does not select it"
# An unknown token must fail the library here (moav check / provisioning),
# naming the bad token, not be silently dropped into a smaller served set.
if LANTERN_PROTOCOLS="samizdat wobble" lantern_protocols >/dev/null 2>"$TMP/lp.err"; then
    bad "the library accepts an unknown LANTERN_PROTOCOLS token instead of rejecting it"
elif grep -qF -- "unknown protocol 'wobble'" "$TMP/lp.err"; then
    ok "the library rejects an unknown LANTERN_PROTOCOLS token, naming it (not a silent drop)"
else
    bad "the library rejects the unknown token but does not name it: $(tail -1 "$TMP/lp.err")"
fi

# Server keys: minted once, kept, parsed (never sourced).
KEYS_FILE="$TMP/keys.env"
unset LANTERN_PASSWORD LANTERN_SS_PSK
_lantern_ensure_key "$KEYS_FILE" LANTERN_PASSWORD _lantern_rand_hex 24
first="$LANTERN_PASSWORD"
[[ "$first" =~ ^[0-9a-f]{48}$ ]] && grep -qx "LANTERN_PASSWORD=$first" "$KEYS_FILE" \
    && ok "a missing key is generated and recorded in keys.env" || bad "_lantern_ensure_key did not record a key"
_lantern_ensure_key "$KEYS_FILE" LANTERN_PASSWORD _lantern_rand_hex 24
[ "$LANTERN_PASSWORD" = "$first" ] && [ "$(grep -c '^LANTERN_PASSWORD=' "$KEYS_FILE")" = 1 ] \
    && ok "an existing key is never rotated" || bad "ensure_key replaced an existing key"
printf '%s\n' 'LANTERN_SS_PSK=YWJjZGVmZ2hpamtsbW5vcA==' 'EVIL=$(touch '"$TMP"'/pwned)' 'LANTERN_X=`touch '"$TMP"'/pwned`' >> "$KEYS_FILE"
unset LANTERN_PASSWORD LANTERN_SS_PSK LANTERN_X EVIL
lantern_load_keys "$TMP"
[ "${LANTERN_PASSWORD:-}" = "$first" ] && [ "${LANTERN_SS_PSK:-}" = 'YWJjZGVmZ2hpamtsbW5vcA==' ] \
    && ok "keys.env is read back on the next start" || bad "lantern_load_keys did not restore the keys"
[ ! -e "$TMP/pwned" ] && [ -z "${EVIL:-}" ] && [ -z "${LANTERN_X:-}" ] \
    && ok "keys.env is parsed, not sourced: a line with shell syntax is ignored" || bad "lantern_load_keys executed or accepted a hostile line"

# Health check: lantern-box is PID 1 and every inbound is bound.
PROC_DIR="$TMP/proc"; mkdir -p "$PROC_DIR/net" "$PROC_DIR/1"
cat > "$PROC_DIR/net/tcp" <<'EOF'
  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
   0: 0B00007F:9C49 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 1 1 0 100 0 0 10 0
   1: 0100007F:20FF 0100007F:D431 01 00000000:00000000 00:00000000 00000000   999        0 2 1 0 20 4 30 10 -1
EOF
cat > "$PROC_DIR/net/tcp6" <<'EOF'
  sl  local_address                         remote_address                        st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode
   0: 00000000000000000000000000000000:20FE 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000   999        0 3 1 0 100 0 0 10 0
EOF
cat > "$PROC_DIR/net/udp6" <<'EOF'
   sl  local_address                         remote_address                        st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode ref pointer drops
 2101: 00000000000000000000000000000000:2101 00000000000000000000000000000000:0000 07 00000000:00000000 00:00000000 00000000   999        0 4 2 0 0
EOF
port_listening tcp 8446 && ok "listening: a dual-stack TCP listener (tcp6) counts" || bad "listening: 8446/tcp on :: is missed"
port_listening tcp 8447 && bad "listening: an established connection on 8447 counts as a listener" \
    || ok "listening: a connection that is not in LISTEN does not count"
port_listening tcp 8448 && bad "listening: reports a port nothing is bound to" || ok "listening: an unbound TCP port is down"
port_listening udp 8449 && ok "listening: a bound UDP port counts" || bad "listening: 8449/udp is missed"
port_listening udp 8446 && bad "listening: a TCP listener satisfies the UDP check" || ok "listening: TCP and UDP are checked separately"

cat > "$TMP/running.json" <<'EOF'
{"inbounds": [{"type": "shadowsocks", "listen_port": 8446}, {"type": "samizdat", "listen_port": 8447},
              {"type": "hysteria2", "listen_port": 8449}, {"type": "algeneva", "listen_port": 8450}]}
EOF
[ "$(config_listeners "$TMP/running.json" | tr '\n' ' ')" = "tcp 8446 udp 8446 tcp 8447 udp 8449 tcp 8450 " ] \
    && ok "listeners: Shadowsocks is TCP+UDP, Hysteria2 is UDP, the rest TCP" || bad "config_listeners: $(config_listeners "$TMP/running.json" | tr '\n' ' ')"

healthcheck() { LANTERN_PROC_DIR="$PROC_DIR" LANTERN_RUNTIME_DIR="$TMP/run" ENABLE_LANTERN="${1:-true}" bash "$ENTRY" healthcheck >/dev/null 2>&1; }
mkdir -p "$TMP/run"
echo '{"inbounds": [{"type": "shadowsocks", "listen_port": 8446}, {"type": "hysteria2", "listen_port": 8449}]}' > "$TMP/run/config.json"
echo lantern-box > "$PROC_DIR/1/comm"
printf '%s\n' ' sl local rem st' ' 1: 00000000000000000000000000000000:20FE 00000000000000000000000000000000:0000 07' >> "$PROC_DIR/net/udp6"
healthcheck && ok "healthcheck: lantern-box is PID 1 and every inbound is bound -> healthy" || bad "healthcheck fails on a healthy bearer"
echo bash > "$PROC_DIR/1/comm"
healthcheck && bad "healthcheck: passes when PID 1 is not lantern-box" || ok "healthcheck: PID 1 is not lantern-box -> unhealthy"
healthcheck false && ok "healthcheck: an idling (disabled) container is healthy" || bad "healthcheck fails on a disabled container"
echo lantern-box > "$PROC_DIR/1/comm"
echo '{"inbounds": [{"type": "shadowsocks", "listen_port": 8446}, {"type": "reflex", "listen_port": 8448}]}' > "$TMP/run/config.json"
healthcheck && bad "healthcheck: passes with an inbound that is not listening" || ok "healthcheck: an inbound that is not listening -> unhealthy"
rm -f "$TMP/run/config.json"
healthcheck && bad "healthcheck: passes with no runtime config" || ok "healthcheck: no runtime config -> unhealthy"

# Bad settings stop the container before anything is written.
refuses() {   # <label> <message> <VAR=value...>
    local label="$1" want="$2" out; shift 2
    out="$(env ENABLE_LANTERN=true LANTERN_CONFIG_DIR="$TMP/nowrite" "$@" bash "$ENTRY" 2>&1)"
    if [ $? -ne 0 ] && grep -qF -- "$want" <<<"$out" && [ ! -e "$TMP/nowrite" ]; then ok "$label"; else bad "$label: $(tail -1 <<<"$out")"; fi
}
refuses "an unknown protocol in LANTERN_PROTOCOLS is an error" "unknown protocol 'water'" "LANTERN_PROTOCOLS=samizdat water"
refuses "an out-of-range port is an error" "invalid port '70000'" PORT_LANTERN_REFLEX=70000
refuses "two protocols on one port is an error" "port 8446 is set for two Lantern protocols" "LANTERN_PROTOCOLS=$PROTOCOLS" PORT_LANTERN_ALGENEVA=8446
refuses "two default protocols on one port is an error (LANTERN_PROTOCOLS empty)" "port 8446 is set for two Lantern protocols" LANTERN_PROTOCOLS= PORT_LANTERN_REFLEX=8446
refuses "a cover site that is not a bare host name is an error" "must be a bare host name" "LANTERN_MASQUERADE_HOST=https://example.com/x"
refuses "an invalid log level is an error" "invalid LANTERN_LOG_LEVEL" LANTERN_LOG_LEVEL=chatty

# --- 6. the config MoaV authors ------------------------------------------------------
check "the template is valid JSON" jq -e . "$TEMPLATE"
[ "$(jq -r '[.inbounds[].tag | sub("-in$"; "")] | join(" ")' "$TEMPLATE")" = "$PROTOCOLS" ] \
    && ok "the template has one inbound per served protocol" || bad "template inbounds differ from: $PROTOCOLS"
[ "$(jq -r '.inbounds[] | select(.type == "hysteria2") | has("obfs")' "$TEMPLATE")" = false ] \
    && ok "Hysteria2 has no salamander obfs (Hysteria2X clients need it off)" || bad "the Hysteria2 inbound sets obfs"
jq -e '[.inbounds[] | select(.type == "algeneva" or .type == "hysteria2" or .type == "shadowsocks") | .users | length > 0] | all' "$TEMPLATE" >/dev/null \
    && jq -e '.inbounds[] | select(.type == "samizdat") | .short_ids | length > 0' "$TEMPLATE" >/dev/null \
    && jq -e '.inbounds[] | select(.type == "reflex") | .auth_tokens | length > 0' "$TEMPLATE" >/dev/null \
    && ok "every inbound requires a credential (no open proxy)" || bad "an inbound in the template has no credential"
jq -e '.inbounds[] | select(.type == "samizdat") | .masquerade_domain' "$TEMPLATE" >/dev/null \
    && jq -e '.inbounds[] | select(.type == "reflex") | .silence_timeout and .masquerade_upstream' "$TEMPLATE" >/dev/null \
    && jq -e '.inbounds[] | select(.type == "hysteria2") | .masquerade' "$TEMPLATE" >/dev/null \
    && ok "Samizdat, Reflex and Hysteria2 hand probes to the cover site" || bad "an inbound has no masquerade"

# Every placeholder in the template is one the entrypoint exports.
exported="$(sed -n '/^export LANTERN_LOG_LEVEL/,/^$/p' "$ENTRY" | tr -s ' \\\n' '\n' | sed 's/=.*//' | grep -E '^[A-Z_0-9]+$' | sort -u)"
unknown=""
for name in $(grep -oE '\$\{[A-Z0-9_]+\}' "$TEMPLATE" | tr -d '${}' | sort -u); do
    grep -qx "$name" <<<"$exported" || unknown="$unknown $name"
done
[ -z "$unknown" ] && ok "every template placeholder is exported by the entrypoint" || bad "placeholders the entrypoint does not set:$unknown"

# Fixture values of the right shape (the entrypoint mints the real ones).
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
    -keyout "$TMP/key.pem" -out "$TMP/cert.pem" -days 1 -subj "/CN=dl.google.com" >/dev/null 2>&1
export LANTERN_LOG_LEVEL=warn LANTERN_MASQUERADE_HOST=dl.google.com \
       PORT_LANTERN PORT_LANTERN_SAMIZDAT PORT_LANTERN_REFLEX PORT_LANTERN_HYSTERIA2 PORT_LANTERN_ALGENEVA \
       LANTERN_CERT_FILE="$TMP/cert.pem" LANTERN_KEY_FILE="$TMP/key.pem"
export LANTERN_SS_PSK LANTERN_SS_USER_PSK LANTERN_SAMIZDAT_PRIVATE_KEY LANTERN_SAMIZDAT_SHORT_ID LANTERN_REFLEX_TOKEN LANTERN_PASSWORD
LANTERN_SS_PSK="$(printf '1234567890123456' | base64)"; LANTERN_SS_USER_PSK="$(printf 'abcdefghijklmnop' | base64)"
LANTERN_SAMIZDAT_PRIVATE_KEY="$(rand_hex 32)"; LANTERN_SAMIZDAT_SHORT_ID="$(rand_hex 8)"
LANTERN_REFLEX_TOKEN="$(rand_hex 32)"; LANTERN_PASSWORD="$(rand_hex 24)"

rendered="$TMP/config.json"
if render_config "$TEMPLATE" "$PROTOCOLS" > "$rendered" 2>"$TMP/render.err"; then
    ok "the template renders with every protocol"
else
    bad "render_config failed: $(cat "$TMP/render.err")"
fi
grep -q '\${' "$rendered" && bad "the rendered config still has a placeholder" || ok "no placeholder is left in the rendered config"
[ "$(jq -c '[.inbounds[] | [.type, .listen_port]]' "$rendered")" = '[["shadowsocks",8446],["samizdat",8447],["reflex",8448],["hysteria2",8449],["algeneva",8450]]' ] \
    && ok "five inbounds on their own ports, as numbers" || bad "rendered inbounds: $(jq -c '[.inbounds[] | [.type, .listen_port]]' "$rendered")"
[ "$(jq -r '.log.level' "$rendered")" = warn ] && ok "log level warn by default (no per-connection destination lines)" || bad "log level is not warn"
[ "$(jq -r '.inbounds[1].masquerade_domain + " " + .inbounds[2].masquerade_upstream + " " + .inbounds[3].masquerade' "$rendered")" \
    = "dl.google.com dl.google.com:443 https://dl.google.com" ] && ok "the cover site is filled into each masquerade" || bad "masquerade values are wrong"

[ "$(render_config "$TEMPLATE" "samizdat hysteria2" 2>/dev/null | jq -c '[.inbounds[].type]')" = '["samizdat","hysteria2"]' ] \
    && ok "LANTERN_PROTOCOLS keeps only the named inbounds" || bad "protocol selection does not filter the inbounds"
render_config "$TEMPLATE" "" >/dev/null 2>&1 && bad "rendering with no protocol succeeds" || ok "rendering with no protocol left is an error"
( unset LANTERN_PASSWORD; render_config "$TEMPLATE" "$PROTOCOLS" >/dev/null 2>&1 ) \
    && bad "a placeholder with no value renders as an empty credential" || ok "a placeholder with no value is an error, never an empty credential"

# As it runs: egress isolation applied to the rendered config.
# shellcheck source=scripts/lib/egress-isolation.sh
source "$ROOT/scripts/lib/egress-isolation.sh"
cp "$rendered" "$TMP/runtime.json"
if EGRESS_ISOLATION=on egress_singbox "$TMP/runtime.json" >/dev/null 2>&1 \
   && jq -e --arg cidr "10.0.0.0/8" '[.route.rules[] | select(.action == "reject") | .ip_cidr[]] | index($cidr)' "$TMP/runtime.json" >/dev/null; then
    ok "egress isolation adds its reject rule to the Lantern config"
else
    bad "egress_singbox did not add the reject rule"
fi
[ "$(jq -c '[.route.rules[].action]' "$TMP/runtime.json")" = '["sniff","hijack-dns","resolve","reject"]' ] \
    && ok "the reject rule follows the sniff/hijack-dns preamble" || bad "route rules are $(jq -c '[.route.rules[].action]' "$TMP/runtime.json")"

# --- 7. the real lantern-box binary accepts it --------------------------------------
os="$(uname -s | tr '[:upper:]' '[:lower:]')"; arch="$(uname -m)"
case "$arch" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) arch="" ;; esac
case "$os" in linux|darwin) : ;; *) os="" ;; esac
bin=""
if [ -z "$os" ] || [ -z "$arch" ]; then
    skip "lantern-box check (no release binary for $(uname -s)/$(uname -m))"
else
    asset="lantern-box_${ver}_${os}_${arch}.tar.gz"
    url="https://github.com/getlantern/lantern-box/releases/download/v${ver}/${asset}"
    cache="${LANTERN_BIN_CACHE:-/tmp/lantern-box-bin-cache}"; mkdir -p "$cache"
    bin="$cache/lantern-box-${ver}-${os}-${arch}"
    if [ ! -x "$bin" ]; then
        # Same pinned-sha256 download the Dockerfile uses; 4 = download failed.
        dl="$(mktemp -d)"; rc=4
        for _ in 1 2 3; do
            sh "$ROOT/dockerfiles/fetch-verified.sh" fetch "$SUMS" "$ver" "$url" "$dl/lantern-box.tar.gz" >"$dl/fetch.log" 2>&1; rc=$?
            [ "$rc" -eq 4 ] || break
            sleep 2
        done
        if [ "$rc" -eq 0 ] && grep -q 'MOAV-CHECKSUM-UNPINNED' "$dl/fetch.log"; then
            bad "no sha256 pin for $asset: the test binary would run unverified"; bin=""
        elif [ "$rc" -eq 0 ]; then
            tar -xzf "$dl/lantern-box.tar.gz" -C "$dl" lantern-box && cp "$dl/lantern-box" "$bin" && chmod +x "$bin"
        elif [ "$rc" -eq 4 ] && [ -z "${CI:-}" ]; then
            skip "lantern-box check (no network to fetch $asset; the static checks above still ran)"; bin=""
        elif [ "$rc" -eq 4 ]; then
            bad "could not download $url"; bin=""
        else
            bad "lantern-box $ver tarball failed its pinned sha256 check"; bin=""
        fi
        rm -rf "$dl"
    fi
fi

if [ -n "$bin" ] && [ -x "$bin" ]; then
    "$bin" --help >/dev/null 2>&1 && ok "lantern-box $ver binary runs" || bad "the lantern-box binary does not run"
    help="$("$bin" run --help 2>&1)"
    grep -q -- '--config' <<<"$help" && grep -q -- '--geo-city-url' <<<"$help" && grep -q -- '--geo-isp-url' <<<"$help" \
        && ok "lantern-box run has the --config and GeoIP flags the entrypoint passes" \
        || bad "lantern-box run lacks --config / --geo-city-url / --geo-isp-url"

    # `check` binds some listeners while it builds them, so use ephemeral
    # loopback ports, as the entrypoint's own `check` mode does.
    lb_check() {   # <config> ; output in $TMP/check.err
        local dir; dir="$(mktemp -d "$TMP/check.XXXXXX")"
        jq '.inbounds |= map(.listen = "127.0.0.1" | .listen_port = 0)' "$1" > "$dir/config.json"
        ( cd "$dir" && "$bin" check --config "$dir/config.json" ) >"$TMP/check.err" 2>&1
    }
    if lb_check "$TMP/runtime.json"; then
        ok "lantern-box $ver accepts the rendered config with egress isolation applied (all five protocols)"
    else
        bad "lantern-box check failed:"; sed 's/^/        /' "$TMP/check.err"
    fi
    lb_check "$rendered" && ok "lantern-box $ver accepts the rendered config as authored" \
        || { bad "lantern-box check failed on the authored config:"; sed 's/^/        /' "$TMP/check.err"; }
    for p in $PROTOCOLS; do
        render_config "$TEMPLATE" "$p" > "$TMP/one.json" 2>/dev/null && lb_check "$TMP/one.json" \
            && ok "lantern-box accepts the $p inbound on its own" \
            || { bad "lantern-box rejects the $p inbound:"; sed 's/^/        /' "$TMP/check.err"; }
    done
    # The gate must be able to fail: a schema error is caught.
    jq '.inbounds[1].private_key = "not-a-key"' "$rendered" > "$TMP/badkey.json"
    lb_check "$TMP/badkey.json" && bad "lantern-box check accepts a malformed Samizdat key" \
        || ok "lantern-box check rejects a malformed Samizdat key"
    jq '.inbounds[2].auth_tokens = []' "$rendered" > "$TMP/notoken.json"
    lb_check "$TMP/notoken.json" && bad "lantern-box check accepts Reflex with no client" \
        || ok "lantern-box check rejects Reflex with no client (why the bootstrap credential exists)"
    jq '.inbounds[4].bogus_field = true' "$rendered" > "$TMP/unknown.json"
    lb_check "$TMP/unknown.json" && bad "lantern-box check accepts an unknown field" \
        || ok "lantern-box check rejects an unknown field"
fi

# --- 8. CLI wiring + doctor ---------------------------------------------------------
check "profile_enabled knows lantern (default false)" \
    grep -qE 'lantern\) +\[\[ "\$\(get_env_val "ENABLE_LANTERN" +"\$env_file" "false"\)" == "true" \]\]' "$ROOT/lib/service.sh"
check "LANTERN_VERSION change queues a lantern rebuild" grep -qF 'LANTERN_VERSION) services_to_rebuild+=("lantern")' "$ROOT/lib/update.sh"
check "an egress-isolation.sh change rebuilds lantern" \
    grep -qE 'scripts/lib/egress-isolation\.sh\) svc=".* lantern"' "$ROOT/lib/update.sh"
check "a config template change rebuilds lantern (it is baked into the image)" \
    grep -qF 'configs/lantern/server.template.json) svc="lantern"' "$ROOT/lib/update.sh"
[[ "$TEMPLATE" == *.template ]] && bad "the template ends in .template: moav update would ask for a re-bootstrap" \
    || ok "the template name does not trigger the re-bootstrap prompt (*.template)"
check "uninstall --wipe removes Lantern's keys and config" \
    sh -c "grep -qF 'configs/lantern/\$_lantern_file' '$ROOT/lib/install.sh' && grep -q 'for _lantern_file in keys.env config.json' '$ROOT/lib/install.sh'"
check "doctor registers the lantern check" grep -qE '^    "lantern:' "$ROOT/lib/doctor.sh"
check "bash completion offers the lantern profile and service" \
    sh -c "grep -E '^    local profiles=' '$ROOT/completions/moav.bash' | grep -qw lantern && grep -E '^    local services=' '$ROOT/completions/moav.bash' | grep -qw lantern"

CO="$TMP/checkout"
mkdir -p "$CO/scripts/lib" "$CO/dockerfiles" "$TMP/bin"
cp "$ROOT/scripts/update-checksums.sh" "$CO/scripts/"
cp "$ROOT/scripts/lib/common.sh" "$CO/scripts/lib/"
cp -R "$ROOT/dockerfiles/checksums" "$CO/dockerfiles/"
cp "$DOCKERFILE" "$CO/dockerfiles/"
cp "$ROOT/.env.example" "$CO/.env.example"

# docker stub: `inspect` prints $INSPECT (empty = no such container), `port`
# prints $PORTS, `exec` prints $CHECK_OUT and exits $CHECK_RC.
cat > "$TMP/bin/docker" <<'STUB'
#!/bin/bash
case "$1" in
  inspect) [ -n "${INSPECT:-}" ] || exit 1; printf '%s\n' "$INSPECT" ;;
  port)    printf '%s\n' "${PORTS:-}" ;;
  exec)    printf '%s\n' "${CHECK_OUT:-shadowsocks samizdat reflex hysteria2 algeneva}"; exit "${CHECK_RC:-0}" ;;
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
GOOD="running|healthy|$ver"
VPN_PORTS=$'8446/tcp -> 0.0.0.0:8446\n8446/tcp -> [::]:8446\n8446/udp -> 0.0.0.0:8446\n8447/tcp -> 0.0.0.0:8447\n8448/tcp -> 0.0.0.0:8448\n8449/udp -> 0.0.0.0:8449\n8450/tcp -> 0.0.0.0:8450'

set_env false
out="$(INSPECT="" doctor)"
expect "doctor: disabled is a quiet pass, nothing else is checked" 0 'Lantern disabled'
grep -q 'not running' <<<"$out" && bad "doctor: a disabled Lantern is reported as down"

set_env true
out="$(INSPECT="$GOOD" PORTS="$VPN_PORTS" doctor)"
expect "doctor: healthy container, valid config, VPN ports only -> pass" 0 'Only the VPN ports are published (no admin API)'
grep -q 'fetches lantern-box through the checksum check' <<<"$out" && grep -q "lantern-box $ver has a pinned checksum" <<<"$out" \
    && grep -q "Running image carries lantern-box $ver" <<<"$out" \
    && grep -q 'Config is valid; serving: shadowsocks samizdat reflex hysteria2 algeneva' <<<"$out" \
    && ok "doctor: reports the verified fetch, the checksum pin, the running version and what is served" \
    || bad "doctor pass output: $(tr '\n' ' ' <<<"$out")"

out="$(INSPECT="" doctor)";                                              expect "doctor: enabled with no container -> fail" 1 'enabled but not running'
out="$(INSPECT="restarting|none|$ver" doctor)";                          expect "doctor: crash-looping -> fail" 1 'crash-looping'
out="$(INSPECT="running|unhealthy|$ver" PORTS="$VPN_PORTS" doctor)";     expect "doctor: unhealthy -> fail" 1 'running but unhealthy'
out="$(INSPECT="running|starting|$ver" PORTS="$VPN_PORTS" doctor)";      expect "doctor: health check starting -> warn" 2 'still starting'
out="$(INSPECT="running|healthy|" PORTS="$VPN_PORTS" doctor)"
expect "doctor: an image with no lantern-box version label (the manager sidecar) -> fail" 1 'not the native lantern-box image'
out="$(INSPECT="running|healthy|0.0.1" PORTS="$VPN_PORTS" doctor)"
expect "doctor: image built for another version -> warn" 2 '.env asks for'
out="$(INSPECT="$GOOD" PORTS="$VPN_PORTS" CHECK_RC=1 CHECK_OUT="configuration check failed: initialize inbound[1]: short_ids must contain at least one element" doctor)"
expect "doctor: lantern-box rejects its config -> fail, with the reason" 1 'short_ids must contain at least one element'
out="$(INSPECT="$GOOD" PORTS="$VPN_PORTS" CHECK_RC=2 CHECK_OUT="" doctor)"
expect "doctor: config not checkable yet -> warn" 2 'could not be checked'
out="$(INSPECT="$GOOD" PORTS="$VPN_PORTS"$'\n9445/tcp -> 127.0.0.1:9445' doctor)"
expect "doctor: the retired manager API port still published -> fail" 1 'Unexpected published port(s): 9445/tcp'
out="$(INSPECT="$GOOD" PORTS="$VPN_PORTS"$'\n9090/tcp -> 0.0.0.0:9090\n9090/tcp -> [::]:9090' doctor)"
expect "doctor: any other published port -> fail, named once" 1 'Unexpected published port(s): 9090/tcp (Lantern'
out="$(INSPECT="$GOOD" PORTS="" doctor)";                               expect "doctor: nothing published -> warn" 2 'No port is published'

sed -i.bak 's/^PORT_LANTERN_SAMIZDAT=.*/PORT_LANTERN_SAMIZDAT=443/' "$CO/.env"; rm -f "$CO/.env.bak"
out="$(INSPECT="$GOOD" PORTS="${VPN_PORTS//8447/443}" doctor)"
expect "doctor: a PORT_LANTERN_* moved in .env is still a VPN port" 0 'Only the VPN ports are published'
set_env true

printf 'lantern|MOAV-CHECKSUM-MISMATCH artifact=x version=%s pins=lantern-box.sha256 expected=aaaa actual=bbbb\n' "$ver" > "$CO/.moav_build.blocked"
out="$(INSPECT="$GOOD" PORTS="$VPN_PORTS" doctor)";                      expect "doctor: image held back by a checksum mismatch -> fail" 1 'did not match its pinned checksum'
rm -f "$CO/.moav_build.blocked"

sed -i.bak 's/^LANTERN_VERSION=.*/LANTERN_VERSION=9.9.9/' "$CO/.env"; rm -f "$CO/.env.bak"
out="$(INSPECT="running|healthy|9.9.9" PORTS="$VPN_PORTS" doctor)"
expect "doctor: a LANTERN_VERSION with no pin -> warn, not fail" 2 'no pinned checksum'

set_env true
sed -i.bak 's/fetch-verified.sh fetch/curl -fsSL/' "$CO/dockerfiles/Dockerfile.lantern"; rm -f "$CO/dockerfiles/Dockerfile.lantern.bak"
out="$(INSPECT="$GOOD" PORTS="$VPN_PORTS" doctor)"
expect "doctor: a Dockerfile that skips the checksum check -> fail" 1 'does not fetch lantern-box through fetch-verified.sh'

echo ""
if [ "$fail" -gt 0 ]; then echo "FAILED ($fail failed, $pass passed)"; exit 1; fi
echo "PASSED ($pass checks)"
