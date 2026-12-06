#!/bin/bash
set -euo pipefail

# =============================================================================
# Lantern sidecar entrypoint
# Runs lantern-server-manager in self-hosted "serve" mode. The manager owns the
# live peer list (sing-box-config.json) and starts lantern-box on the VPN port;
# MoaV drives it through its REST API, published on the host's loopback only.
# =============================================================================

CONFIG_DIR="/config"
SERVER_JSON="$CONFIG_DIR/server.json"
SINGBOX_JSON="$CONFIG_DIR/sing-box-config.json"
CERT_FILE="$CONFIG_DIR/cert.pem"
KEY_FILE="$CONFIG_DIR/key.pem"
MANAGER="/app/server"

ENABLE_LANTERN="${ENABLE_LANTERN:-false}"
PORT_LANTERN="${PORT_LANTERN:-8446}"
# Container-side API port. Compose maps it to 127.0.0.1 on the host.
LANTERN_API_PORT="${LANTERN_API_PORT:-9445}"

# True while a live lantern-box exists. The manager never reaps the lantern-box
# it replaces or loses, so a dead one stays behind as a zombie with the same
# name: `pgrep -x` would count it as running.
lantern_box_alive() {
    ps -eo stat=,comm= | awk '$1 !~ /^Z/ && $2 == "lantern-box" { found = 1 } END { exit !found }'
}

# `docker compose` healthcheck: the API answers and lantern-box is alive. An
# idling (disabled) container is healthy by definition.
if [[ "${1:-}" == "healthcheck" ]]; then
    [[ "$ENABLE_LANTERN" == "true" ]] || exit 0
    curl -fsS --max-time 5 --cacert "$CERT_FILE" \
        "https://127.0.0.1:${LANTERN_API_PORT}/api/v1/health" >/dev/null || exit 1
    lantern_box_alive || exit 1
    exit 0
fi

echo "================================================"
echo "  MoaV Lantern (lantern-server-manager sidecar)"
echo "================================================"

# Opt-in. When disabled, idle quietly instead of crash-looping
# (the service ships in the lantern/all profiles).
if [[ "$ENABLE_LANTERN" != "true" ]]; then
    echo "[lantern] ENABLE_LANTERN is not 'true' — Lantern disabled, idling."
    echo "[lantern] Set ENABLE_LANTERN=true in .env to activate."
    while true; do sleep 3600; done
fi

for _port in "$PORT_LANTERN" "$LANTERN_API_PORT"; do
    if ! [[ "$_port" =~ ^[0-9]+$ ]] || [[ "$_port" -lt 1 || "$_port" -gt 65535 ]]; then
        echo "[lantern] ERROR: invalid port '$_port' (PORT_LANTERN / LANTERN_API_PORT)"
        exit 1
    fi
done

# The manager skips firewalld and systemd when these are set, and starts
# lantern-box itself from the data directory.
export NO_FIREWALLD=true NO_SYSTEMD=true

# Everything in /config is a secret (HMAC secret, admin token, user passwords).
# The manager writes sing-box-config.json 0644; the umask makes that 0600.
umask 077
if [[ ! -d "$CONFIG_DIR" || ! -w "$CONFIG_DIR" ]]; then
    echo "[lantern] ERROR: $CONFIG_DIR is not a writable directory (mount ./configs/lantern there)"
    exit 1
fi

# The manager prints its root link (admin token, valid for centuries) and a QR
# of it on every start. Neither may reach `docker logs`: MoaV reads the token
# from server.json. Its once-a-minute self-check dials the public IP on the API
# port, which is loopback-only here by design, so that line is noise.
scrub_logs() {
    sed -u \
        -e 's/\(token=\)[A-Za-z0-9._%~+-]*/\1[redacted]/g' \
        -e '/▀\|▄\|█/d' \
        -e '/Connectivity check failed/d'
}

# Write $1 through jq with the remaining arguments, keeping its mode.
json_edit() {
    local file="$1"; shift
    jq "$@" "$file" > "$file.tmp" && mv -f "$file.tmp" "$file"
}

# --- API certificate ---------------------------------------------------------
# The API is only reachable on the host's loopback, so a self-signed
# certificate kept beside the config is enough: host scripts pin it with
# --cacert. Renewed when it is missing, unreadable or within 30 days of expiry.
if ! openssl x509 -in "$CERT_FILE" -noout -checkend 2592000 >/dev/null 2>&1 || [[ ! -s "$KEY_FILE" ]]; then
    echo "[lantern] Generating the API certificate (self-signed, loopback only)..."
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -keyout "$KEY_FILE.tmp" -out "$CERT_FILE.tmp" -days 3650 \
        -subj "/CN=moav-lantern" \
        -addext "subjectAltName=IP:127.0.0.1,DNS:localhost,DNS:lantern,DNS:moav-lantern" \
        >/dev/null 2>&1 || { echo "[lantern] ERROR: could not generate the API certificate"; exit 1; }
    mv -f "$KEY_FILE.tmp" "$KEY_FILE"
    mv -f "$CERT_FILE.tmp" "$CERT_FILE"
fi
chmod 600 "$KEY_FILE"
chmod 644 "$CERT_FILE"

# --- First start: let the manager mint its secrets ---------------------------
# `init` writes server.json (HMAC secret + admin token) and then
# sing-box-config.json. A half-finished init has no users yet, so start over.
if [[ ! -s "$SERVER_JSON" || ! -s "$SINGBOX_JSON" ]]; then
    echo "[lantern] No configuration yet — initialising..."
    rm -f "$SERVER_JSON" "$SINGBOX_JSON"
    "$MANAGER" init -d "$CONFIG_DIR" \
        --api-port "$LANTERN_API_PORT" --vpn-port "$PORT_LANTERN" 2>&1 | scrub_logs
    if [[ ! -s "$SERVER_JSON" || ! -s "$SINGBOX_JSON" ]]; then
        echo "[lantern] ERROR: initialisation did not write $SERVER_JSON and $SINGBOX_JSON"
        exit 1
    fi
fi
chmod 600 "$SERVER_JSON" "$SINGBOX_JSON"

# --- Keep the stored config in step with .env --------------------------------
# The ports and the public address live in the manager's files, not in flags,
# once they exist. SERVER_IP (when set) wins over the address the manager
# detected, which is what it hands to clients in their connect config.
json_edit "$SERVER_JSON" --argjson port "$LANTERN_API_PORT" '.port = $port'
json_edit "$SINGBOX_JSON" --argjson port "$PORT_LANTERN" '.inbounds[0].listen_port = $port'
if [[ -n "${SERVER_IP:-}" ]]; then
    json_edit "$SERVER_JSON" --arg ip "$SERVER_IP" '.external_ip = $ip'
fi
EXTERNAL_IP="$(jq -r '.external_ip // ""' "$SERVER_JSON")"
if [[ -z "$EXTERNAL_IP" || "$EXTERNAL_IP" == "0.0.0.0" ]]; then
    echo "[lantern] WARNING: no public address known; set SERVER_IP in .env so client configs point at this server"
fi

# --- Egress isolation --------------------------------------------------------
# Applied to the manager's own config: it round-trips route rules when it adds
# or revokes a user. The previous block rule is removed first so a restart does
# not stack copies and EGRESS_ISOLATION=off takes effect. Fatal on failure: an
# exit must not come up unfiltered.
# shellcheck disable=SC1091  # baked into the image by Dockerfile.lantern
. /egress-isolation.sh
if ! json_edit "$SINGBOX_JSON" --arg cidrs "$EGRESS_BLOCK_V4 $EGRESS_BLOCK_V6" '
        ($cidrs | split(" ")) as $block
        | if (.route.rules | type) == "array"
          then .route.rules |= map(select((.action == "reject" and .ip_cidr == $block) | not))
          else . end' \
   || ! egress_singbox "$SINGBOX_JSON"; then
    echo "[lantern] ERROR: could not apply egress isolation (EGRESS_ISOLATION=off bypasses)"
    exit 1
fi
chmod 600 "$SINGBOX_JSON"
# Kernel backstop for multi-destination UDP. Not fatal: an odd kernel must not
# take the sidecar down, and the route rules above still hold for TCP.
egress_udp_backstop \
    || echo "[lantern] WARNING: UDP egress backstop not installed; UDP isolation rests on route rules alone"

# lantern-box logs a telemetry notice on every run; show its output only when
# the check fails.
echo "[lantern] Validating configuration..."
if ! check_out="$(lantern-box check --config "$SINGBOX_JSON" 2>&1)"; then
    echo "[lantern] ERROR: lantern-box rejects $SINGBOX_JSON"
    printf '%s\n' "$check_out" | scrub_logs
    exit 1
fi
echo "[lantern] Configuration valid"

echo "[lantern] Configuration:"
echo "  - Data dir:  $CONFIG_DIR"
echo "  - VPN port:  $PORT_LANTERN/tcp"
echo "  - API port:  $LANTERN_API_PORT (published on the host's 127.0.0.1 only)"
echo "  - Public IP: ${EXTERNAL_IP:-unknown}"
echo "  - Admin token: in $SERVER_JSON (never logged)"

# The manager starts lantern-box but does not restart it if it dies. Stop the
# manager when lantern-box has been gone for two checks in a row (it is briefly
# absent while the manager reloads it), so `restart: unless-stopped` brings
# both back. Runs as a child of the manager once `exec` replaces this shell.
(
    while sleep 30; do
        lantern_box_alive && continue
        sleep 10
        lantern_box_alive && continue
        echo "[lantern] lantern-box is not running — restarting the sidecar"
        kill -TERM 1
        exit 0
    done
) &

echo "[lantern] Starting lantern-server-manager..."
exec "$MANAGER" serve -d "$CONFIG_DIR" \
    --api-port "$LANTERN_API_PORT" --vpn-port "$PORT_LANTERN" \
    --cert "$CERT_FILE" --key "$KEY_FILE" \
    > >(scrub_logs) 2>&1
