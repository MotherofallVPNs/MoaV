#!/bin/bash
set -euo pipefail

# =============================================================================
# Lantern entrypoint: a MoaV-native lantern-box bearer
# lantern-box is sing-box plus Lantern's evasion protocols. MoaV runs the
# upstream binary directly, as it runs sing-box: it authors the server config,
# validates it and execs `lantern-box run` as PID 1. There is no manager, no
# admin API and nothing here contacts Lantern's network.
# =============================================================================

CONFIG_DIR="${LANTERN_CONFIG_DIR:-/config}"
KEYS_FILE="$CONFIG_DIR/keys.env"
# The config MoaV authored (no egress rules), kept for `moav doctor lantern`
# and for provisioning. Rewritten on every start.
CONFIG_FILE="$CONFIG_DIR/config.json"
CERT_FILE="$CONFIG_DIR/cert.pem"
KEY_FILE="$CONFIG_DIR/key.pem"
REFLEX_CLIENT_CERT="$CONFIG_DIR/reflex-client.pem"
REFLEX_CLIENT_KEY="$CONFIG_DIR/reflex-client.key"
TEMPLATE="${LANTERN_TEMPLATE:-/usr/local/share/moav/lantern/server.template.json}"
# What lantern-box runs: a copy on tmpfs it can read as the moav user, with
# egress isolation applied. lantern-box also keeps crash.log beside its config.
RUNTIME_DIR="${LANTERN_RUNTIME_DIR:-/tmp/lantern}"
RUNTIME_CONFIG="$RUNTIME_DIR/config.json"
PROC_DIR="${LANTERN_PROC_DIR:-/proc}"

ENABLE_LANTERN="${ENABLE_LANTERN:-false}"
# Every protocol the template can serve, and the ones to serve. Hysteria2X is
# client-side only: its server is the stock hysteria2 inbound, without obfs.
# TODO(PR2): WATER. The inbound downloads its WASM transport while the config
#   is built (so `check` and every start need the URL), has no client auth of
#   its own, and MoaV has to pick, pin (hashsum) and host a module for both
#   sides first. Its schema parses; it is not served until that exists.
# TODO(PR2): the client-side halves, which belong in the user bundle: the
#   hysteria2x, samizdat, reflex and algeneva outbounds, the Outline smart
#   dialer (outbound only) and AmneziaWG (an endpoint, needs keys and a tun).
LANTERN_ALL_PROTOCOLS="shadowsocks samizdat reflex hysteria2 algeneva"
LANTERN_PROTOCOLS="${LANTERN_PROTOCOLS:-$LANTERN_ALL_PROTOCOLS}"
LANTERN_LOG_LEVEL="${LANTERN_LOG_LEVEL:-warn}"
LANTERN_MASQUERADE_HOST="${LANTERN_MASQUERADE_HOST:-}"
PORT_LANTERN="${PORT_LANTERN:-8446}"
PORT_LANTERN_SAMIZDAT="${PORT_LANTERN_SAMIZDAT:-8447}"
PORT_LANTERN_REFLEX="${PORT_LANTERN_REFLEX:-8448}"
PORT_LANTERN_HYSTERIA2="${PORT_LANTERN_HYSTERIA2:-8449}"
PORT_LANTERN_ALGENEVA="${PORT_LANTERN_ALGENEVA:-8450}"

# The port a protocol listens on.
protocol_port() {
    case "$1" in
        shadowsocks) echo "$PORT_LANTERN" ;;
        samizdat)    echo "$PORT_LANTERN_SAMIZDAT" ;;
        reflex)      echo "$PORT_LANTERN_REFLEX" ;;
        hysteria2)   echo "$PORT_LANTERN_HYSTERIA2" ;;
        algeneva)    echo "$PORT_LANTERN_ALGENEVA" ;;
        *)           return 1 ;;
    esac
}

# True when something in this network namespace is bound to <tcp|udp> <port>.
# Read from /proc: connecting instead would make Samizdat and Reflex forward a
# probe to their cover site on every health check.
port_listening() {
    local hex files=() f
    hex="$(printf '%04X' "$2")"
    for f in "$PROC_DIR/net/$1" "$PROC_DIR/net/${1}6"; do
        [[ -r "$f" ]] && files+=("$f")
    done
    [[ ${#files[@]} -gt 0 ]] || return 1
    # Fields: slot, local address:port, remote address:port, state. 0A is LISTEN.
    awk -v port=":$hex" -v net="$1" '
        FNR > 1 && substr($2, length($2) - 4) == port && (net == "udp" || $4 == "0A") { found = 1 }
        END { exit !found }' "${files[@]}"
}

# "<tcp|udp> <port>" for every listener of the config in $1.
config_listeners() {
    jq -r '.inbounds[]
        | (if .type == "hysteria2" then ["udp"]
           elif .type == "shadowsocks" then ["tcp", "udp"]
           else ["tcp"] end)[] as $net
        | "\($net) \(.listen_port)"' "$1"
}

# `docker compose` healthcheck: lantern-box is PID 1 and every inbound it was
# given is bound. An idling (disabled) container is healthy by definition.
if [[ "${1:-}" == "healthcheck" ]]; then
    [[ "$ENABLE_LANTERN" == "true" ]] || exit 0
    [[ "$(cat "$PROC_DIR/1/comm" 2>/dev/null)" == "lantern-box" ]] || exit 1
    [[ -s "$RUNTIME_CONFIG" ]] || exit 1
    listeners="$(config_listeners "$RUNTIME_CONFIG")" || exit 1
    [[ -n "$listeners" ]] || exit 1
    while read -r _net _port; do
        port_listening "$_net" "$_port" || exit 1
    done <<< "$listeners"
    exit 0
fi

# `moav doctor lantern`: does lantern-box accept the config it is running?
# `check` binds some listeners (Samizdat's) while it builds them, so it would
# collide with the live ones: it gets a copy on ephemeral loopback ports.
# Prints the inbound types on success. Exit 2: nothing to check yet.
if [[ "${1:-}" == "check" ]]; then
    [[ -s "$RUNTIME_CONFIG" ]] || exit 2
    scratch="$(mktemp -d "${TMPDIR:-/tmp}/lantern-check.XXXXXX")"
    trap 'rm -rf "$scratch"' EXIT
    jq '.inbounds |= map(.listen = "127.0.0.1" | .listen_port = 0)' "$RUNTIME_CONFIG" > "$scratch/config.json" || exit 1
    if ! check_out="$(lantern-box check --config "$scratch/config.json" 2>&1)"; then
        printf '%s\n' "$check_out" | grep -v 'telemetry disabled\|no proxy-info\|meter provider' || true
        exit 1
    fi
    jq -r '[.inbounds[].type] | join(" ")' "$RUNTIME_CONFIG"
    exit 0
fi

echo "================================================"
echo "  MoaV Lantern (native lantern-box bearer)"
echo "================================================"

# Opt-in. When disabled, idle quietly instead of crash-looping
# (the service ships in the lantern/all profiles).
if [[ "$ENABLE_LANTERN" != "true" ]]; then
    echo "[lantern] ENABLE_LANTERN is not 'true' — Lantern disabled, idling."
    echo "[lantern] Set ENABLE_LANTERN=true in .env to activate."
    # bash as PID 1 ignores SIGTERM unless it is trapped: without this,
    # `docker stop` waits out its timeout and kills the container.
    trap 'exit 0' TERM INT
    while true; do sleep 3600 & wait $!; done
fi

# --- What to serve -----------------------------------------------------------
# Each protocol must be one the template has, and no two may share a port.
enabled_protocols=""
seen_ports=" "
for _proto in $LANTERN_PROTOCOLS; do
    if ! _port="$(protocol_port "$_proto")"; then
        echo "[lantern] ERROR: unknown protocol '$_proto' in LANTERN_PROTOCOLS (known: $LANTERN_ALL_PROTOCOLS)"
        exit 1
    fi
    [[ " $enabled_protocols " == *" $_proto "* ]] && continue
    if ! [[ "$_port" =~ ^[0-9]+$ ]] || [[ "$_port" -lt 1 || "$_port" -gt 65535 ]]; then
        echo "[lantern] ERROR: invalid port '$_port' for $_proto (PORT_LANTERN*)"
        exit 1
    fi
    if [[ "$seen_ports" == *" $_port "* ]]; then
        echo "[lantern] ERROR: port $_port is set for two Lantern protocols (PORT_LANTERN* must differ)"
        exit 1
    fi
    seen_ports+="$_port "
    enabled_protocols="${enabled_protocols:+$enabled_protocols }$_proto"
done
if [[ -z "$enabled_protocols" ]]; then
    echo "[lantern] ERROR: LANTERN_PROTOCOLS names no protocol (known: $LANTERN_ALL_PROTOCOLS)"
    exit 1
fi
case "$LANTERN_LOG_LEVEL" in
    trace|debug|info|warn|error|fatal|panic) ;;
    *) echo "[lantern] ERROR: invalid LANTERN_LOG_LEVEL '$LANTERN_LOG_LEVEL'"; exit 1 ;;
esac

# The cover site Samizdat, Reflex and Hysteria2 hand probes to. It follows
# REALITY_TARGET unless set, so one address answers as one site on every port.
if [[ -z "$LANTERN_MASQUERADE_HOST" ]]; then
    LANTERN_MASQUERADE_HOST="${REALITY_TARGET:-}"
    LANTERN_MASQUERADE_HOST="${LANTERN_MASQUERADE_HOST%%:*}"
    LANTERN_MASQUERADE_HOST="${LANTERN_MASQUERADE_HOST:-dl.google.com}"
fi
if ! [[ "$LANTERN_MASQUERADE_HOST" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then
    echo "[lantern] ERROR: LANTERN_MASQUERADE_HOST must be a bare host name, got '$LANTERN_MASQUERADE_HOST'"
    exit 1
fi

# Everything in /config is a secret (keys, credentials, the rendered config).
umask 077
if [[ ! -d "$CONFIG_DIR" || ! -w "$CONFIG_DIR" ]]; then
    echo "[lantern] ERROR: $CONFIG_DIR is not a writable directory (mount ./configs/lantern there)"
    exit 1
fi
if [[ ! -s "$TEMPLATE" ]]; then
    echo "[lantern] ERROR: config template not found at $TEMPLATE"
    exit 1
fi

# --- Server keys -------------------------------------------------------------
# Minted once and kept in keys.env; a key that is missing is added, the others
# are never rotated (clients hold them). The file is parsed, not sourced.
rand_hex() { head -c "$1" /dev/urandom | od -An -tx1 | tr -d ' \n'; }
rand_b64() { head -c "$1" /dev/urandom | base64 | tr -d '\n'; }

load_keys() {
    local line
    [[ -f "$KEYS_FILE" ]] || return 0
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" =~ ^(LANTERN_[A-Z0-9_]+)=([A-Za-z0-9+/=_-]*)$ ]]; then
            printf -v "${BASH_REMATCH[1]}" '%s' "${BASH_REMATCH[2]}"
        fi
    done < "$KEYS_FILE"
}

# Set $1 from keys.env, or mint it with the command in "${@:2}" and record it.
ensure_key() {
    local name="$1" value; shift
    [[ -n "${!name:-}" ]] && return 0
    value="$("$@")"
    [[ -n "$value" ]] || { echo "[lantern] ERROR: could not generate $name"; exit 1; }
    printf -v "$name" '%s' "$value"
    printf '%s=%s\n' "$name" "$value" >> "$KEYS_FILE"
}

# An X25519 key pair for Samizdat, as "<private hex> <public hex>".
x25519_keypair() {
    local der="$RUNTIME_DIR/x25519.der" priv pub
    openssl genpkey -algorithm X25519 -outform DER -out "$der" 2>/dev/null || return 1
    priv="$(tail -c 32 "$der" | od -An -tx1 | tr -d ' \n')"
    pub="$(openssl pkey -inform DER -in "$der" -pubout -outform DER 2>/dev/null | tail -c 32 | od -An -tx1 | tr -d ' \n')"
    rm -f "$der"
    [[ ${#priv} -eq 64 && ${#pub} -eq 64 ]] || return 1
    echo "$priv $pub"
}

# A self-signed P-256 certificate, written only when the pair is missing or
# unreadable: clients may pin it, so it is never renewed behind their back.
ensure_cert() { # <cert> <key> <common name>
    if openssl x509 -in "$1" -noout >/dev/null 2>&1 && [[ -s "$2" ]]; then
        return 0
    fi
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -keyout "$2.tmp" -out "$1.tmp" -days 3650 -subj "/CN=$3" >/dev/null 2>&1 \
        || { echo "[lantern] ERROR: could not generate ${1##*/}"; exit 1; }
    mv -f "$2.tmp" "$2"
    mv -f "$1.tmp" "$1"
}

rm -rf "$RUNTIME_DIR"
mkdir -p "$RUNTIME_DIR"

load_keys
[[ -f "$KEYS_FILE" ]] || echo "[lantern] No server keys yet — generating them in ${KEYS_FILE}..."
# Shadowsocks-2022 (aes-128): a 16-byte server key and a 16-byte user key.
ensure_key LANTERN_SS_PSK rand_b64 16
ensure_key LANTERN_SS_USER_PSK rand_b64 16
if [[ -z "${LANTERN_SAMIZDAT_PRIVATE_KEY:-}" || -z "${LANTERN_SAMIZDAT_PUBLIC_KEY:-}" ]]; then
    _pair="$(x25519_keypair)" || { echo "[lantern] ERROR: could not generate the Samizdat key pair"; exit 1; }
    LANTERN_SAMIZDAT_PRIVATE_KEY="${_pair% *}"
    LANTERN_SAMIZDAT_PUBLIC_KEY="${_pair#* }"
    # A fresh pair replaces whatever half was there.
    if [[ -f "$KEYS_FILE" ]]; then
        grep -v '^LANTERN_SAMIZDAT_\(PRIVATE\|PUBLIC\)_KEY=' "$KEYS_FILE" > "$KEYS_FILE.tmp" || true
        mv -f "$KEYS_FILE.tmp" "$KEYS_FILE"
    fi
    printf 'LANTERN_SAMIZDAT_PRIVATE_KEY=%s\nLANTERN_SAMIZDAT_PUBLIC_KEY=%s\n' \
        "$LANTERN_SAMIZDAT_PRIVATE_KEY" "$LANTERN_SAMIZDAT_PUBLIC_KEY" >> "$KEYS_FILE"
fi
# The bootstrap credential. Samizdat and Reflex refuse to start with no client
# at all, so the server always carries this one; nobody holds it until the
# operator hands it out, and provisioning adds real users beside it.
ensure_key LANTERN_SAMIZDAT_SHORT_ID rand_hex 8
ensure_key LANTERN_PASSWORD rand_hex 24
chmod 600 "$KEYS_FILE"

ensure_cert "$CERT_FILE" "$KEY_FILE" "$LANTERN_MASQUERADE_HOST"
# Reflex reverses TLS: the client presents this certificate and the server
# admits it by its SHA-256 fingerprint.
ensure_cert "$REFLEX_CLIENT_CERT" "$REFLEX_CLIENT_KEY" "$LANTERN_MASQUERADE_HOST"
LANTERN_REFLEX_TOKEN="$(openssl x509 -in "$REFLEX_CLIENT_CERT" -outform DER 2>/dev/null | sha256sum | cut -d' ' -f1)"
if ! [[ "$LANTERN_REFLEX_TOKEN" =~ ^[0-9a-f]{64}$ ]] || [[ ! -s "$REFLEX_CLIENT_KEY" ]]; then
    echo "[lantern] ERROR: could not fingerprint $REFLEX_CLIENT_CERT"
    exit 1
fi
chmod 600 "$CERT_FILE" "$KEY_FILE" "$REFLEX_CLIENT_CERT" "$REFLEX_CLIENT_KEY"

# --- Author the server config ------------------------------------------------
# Fill the template's ${NAME} placeholders from the environment, keep the
# inbounds named in $2 and turn the ports into numbers. A placeholder with no
# value is an error, never an empty string.
render_config() { # <template> <protocols> ; the config goes to stdout
    jq --arg protocols "$2" '
        ($protocols | split(" ") | map(select(length > 0))) as $keep
        | walk(if type == "string"
               then gsub("\\$\\{(?<name>[A-Z0-9_]+)\\}";
                         (env[.name] // "") as $value
                         | if $value == "" then error("no value for " + .name) else $value end)
               else . end)
        | .inbounds |= map(select((.tag | sub("-in$"; "")) as $name | $keep | index($name)))
        | .inbounds |= map(.listen_port |= tonumber)
        | if (.inbounds | length) == 0 then error("no inbound left to serve") else . end
    ' "$1"
}

export LANTERN_LOG_LEVEL LANTERN_MASQUERADE_HOST \
       PORT_LANTERN PORT_LANTERN_SAMIZDAT PORT_LANTERN_REFLEX PORT_LANTERN_HYSTERIA2 PORT_LANTERN_ALGENEVA \
       LANTERN_SS_PSK LANTERN_SS_USER_PSK LANTERN_SAMIZDAT_PRIVATE_KEY LANTERN_SAMIZDAT_SHORT_ID \
       LANTERN_REFLEX_TOKEN LANTERN_PASSWORD
export LANTERN_CERT_FILE="$CERT_FILE" LANTERN_KEY_FILE="$KEY_FILE"

if ! render_config "$TEMPLATE" "$enabled_protocols" > "$CONFIG_FILE.tmp"; then
    rm -f "$CONFIG_FILE.tmp"
    echo "[lantern] ERROR: could not render the server config from $TEMPLATE"
    exit 1
fi
mv -f "$CONFIG_FILE.tmp" "$CONFIG_FILE"
chmod 600 "$CONFIG_FILE"

# --- Runtime copy ------------------------------------------------------------
# lantern-box runs as the moav user and cannot read the root-owned /config, so
# it gets its own copy of the config and the certificate on tmpfs.
cp "$CERT_FILE" "$RUNTIME_DIR/cert.pem"
cp "$KEY_FILE" "$RUNTIME_DIR/key.pem"
jq --arg cert "$RUNTIME_DIR/cert.pem" --arg key "$RUNTIME_DIR/key.pem" '
    .inbounds |= map(
        (if has("cert_path") then .cert_path = $cert | .key_path = $key else . end)
        | (if .tls.certificate_path? then .tls.certificate_path = $cert | .tls.key_path = $key else . end))
' "$CONFIG_FILE" > "$RUNTIME_CONFIG"

# Egress isolation is applied to the runtime copy (before validation), so a
# toggle change applies when `moav restart` recreates the container. Fatal on
# failure: an exit must not come up unfiltered.
# shellcheck disable=SC1091  # baked into the image by Dockerfile.lantern
. /egress-isolation.sh
if ! egress_singbox "$RUNTIME_CONFIG"; then
    echo "[lantern] ERROR: could not apply egress isolation (EGRESS_ISOLATION=off bypasses)"
    exit 1
fi
# Kernel backstop for multi-destination UDP. Not fatal: an odd kernel must not
# take the bearer down, and the route rules above still hold for TCP.
egress_udp_backstop \
    || echo "[lantern] WARNING: UDP egress backstop not installed; UDP isolation rests on route rules alone"

# lantern-box reports nothing unless an OTLP endpoint is set; make sure none is
# inherited. It still builds an exporter aimed at localhost:4318, where nothing
# listens, and logs the failed upload once a minute: stretch that interval.
unset OTEL_EXPORTER_OTLP_ENDPOINT OTEL_EXPORTER_OTLP_METRICS_ENDPOINT \
      OTEL_EXPORTER_OTLP_TRACES_ENDPOINT OTEL_EXPORTER_OTLP_LOGS_ENDPOINT DATACAP_URL
export OTEL_METRIC_EXPORT_INTERVAL=2147483647

# lantern-box prints its telemetry notice on every run; show the output of the
# check only when it fails.
echo "[lantern] Validating configuration..."
if ! check_out="$(lantern-box check --config "$RUNTIME_CONFIG" 2>&1)"; then
    echo "[lantern] ERROR: lantern-box rejects the server config"
    printf '%s\n' "$check_out"
    exit 1
fi
echo "[lantern] Configuration valid"
chown -R moav:moav "$RUNTIME_DIR"

echo "[lantern] Serving (cover site: $LANTERN_MASQUERADE_HOST):"
while read -r _net _port; do
    _tag="$(jq -r --argjson port "$_port" '[.inbounds[] | select(.listen_port == $port) | .type] | first' "$RUNTIME_CONFIG")"
    echo "  - $_tag on $_port/$_net"
done < <(config_listeners "$RUNTIME_CONFIG")
echo "[lantern] Keys and the bootstrap credential are in ./configs/lantern (never logged)"

# lantern-box downloads GeoIP databases from lanterngeo.lantern.io on start, to
# tag its metrics by client country. Nothing here uses them and a self-hosted
# server should not announce itself, so the lookup is switched off. Compose
# also resolves that host to nowhere, which covers a release without the flags.
run_args=(run --config "$RUNTIME_CONFIG")
run_help="$(lantern-box run --help 2>&1 || true)"
if grep -q -- '--geo-city-url' <<< "$run_help" && grep -q -- '--geo-isp-url' <<< "$run_help"; then
    run_args+=(--geo-city-url "" --geo-isp-url "")
else
    echo "[lantern] NOTE: this lantern-box has no --geo-city-url flag; the GeoIP host is still null-routed by compose"
fi

# Run lantern-box as non-root
echo "[lantern] Starting lantern-box..."
cd "$RUNTIME_DIR"
exec setpriv --reuid=moav --regid=moav --init-groups \
    --inh-caps=+net_admin,+net_bind_service \
    --ambient-caps=+net_admin,+net_bind_service \
    lantern-box "${run_args[@]}"
