#!/bin/bash
set -euo pipefail

# =============================================================================
# MoaV Bootstrap Script
# Initializes the stack on first run: generates keys, creates users, configs
# =============================================================================

source /app/lib/common.sh
source /app/lib/keys.sh
source /app/lib/sing-box.sh
source /app/lib/xray.sh
source /app/lib/wireguard.sh
source /app/lib/amneziawg.sh
source /app/lib/dnstt.sh
source /app/lib/slipstream.sh
source /app/lib/masterdns.sh
source /app/lib/gooserelay.sh
source /app/lib/telemt.sh
source /app/lib/lantern.sh
source /app/lib/sync.sh
source /app/lib/provision.sh   # shared "materialize every user" path (see A8)

# ---------------------------------------------------------------------------
# state <-> .env desync guards (E4-4)
#
# Generated secrets live in state/keys, but docker-compose injects them into
# this container as env vars from .env (usually EMPTY, since the values are not
# in .env). Any render that reads the empty env var instead of state silently
# blanks the secret. PR #152 was exactly this for the Reality short_id: an
# empty rendered short_id rejected EVERY Reality client, with no error anywhere.
# ---------------------------------------------------------------------------

# Re-load the whole generated-secret class from state, right before a render, so
# state (the source of truth) wins over a shadowing empty .env value. Uniform
# across reality/clash/cdn/ss — not just reality, which was the only one #152
# covered. Safe to call repeatedly.
load_state_secrets() {
    [[ -f "$STATE_DIR/keys/reality.env"   ]] && source "$STATE_DIR/keys/reality.env"
    [[ -f "$STATE_DIR/keys/clash-api.env" ]] && source "$STATE_DIR/keys/clash-api.env"
    [[ -f "$STATE_DIR/keys/cdn.env"       ]] && source "$STATE_DIR/keys/cdn.env"
    [[ -f "$STATE_DIR/keys/xdns.env"      ]] && source "$STATE_DIR/keys/xdns.env"
    [[ -f "$STATE_DIR/keys/shadowsocks-server.psk" ]] && \
        SS_SERVER_PSK=$(cat "$STATE_DIR/keys/shadowsocks-server.psk" 2>/dev/null)
    [[ -f "$STATE_DIR/keys/snell-server.psk" ]] && \
        SNELL_SERVER_PSK=$(cat "$STATE_DIR/keys/snell-server.psk" 2>/dev/null)
    export REALITY_SHORT_ID REALITY_PRIVATE_KEY REALITY_PUBLIC_KEY \
           CLASH_API_SECRET HYSTERIA2_OBFS_PASSWORD CDN_WS_PATH SS_SERVER_PSK \
           SNELL_SERVER_PSK XDNS_VLESS_DECRYPTION XDNS_VLESS_ENCRYPTION 2>/dev/null || true
}

# Fail LOUDLY if a render dropped the Reality identity that state holds. Compares
# the state short_id / private key against the rendered file: if state has a
# value (so this install uses Reality) but the render does not contain it, the
# secret desynced and every client would be rejected. Aborting a bootstrap is
# strictly better than serving a config that silently rejects everyone.
# No false positive on a deliberate empty-short_id setup: state would be empty
# too, and we skip.
assert_reality_in_render() {
    local cfg="$1"
    [[ "${ENABLE_REALITY:-true}" == "true" ]] || return 0
    [[ -f "$cfg" && -f "$STATE_DIR/keys/reality.env" ]] || return 0
    local sid pk
    sid=$(source "$STATE_DIR/keys/reality.env"; printf '%s' "${REALITY_SHORT_ID:-}")
    pk=$(source "$STATE_DIR/keys/reality.env"; printf '%s' "${REALITY_PRIVATE_KEY:-}")
    # Check the short_id is a MEMBER of a reality short_id/shortIds array, not a
    # bare substring (an 8-hex id inside a UUID/key gives a false PASS). Use jq,
    # not grep: the rendered config is pretty-printed, so the array spans lines
    # ("short_id": [\n  "id"\n]) and a line-based regex can't match it. jq is
    # available in the bootstrap container; the grep is a no-jq fallback that
    # accepts the tiny false-pass risk over a false abort.
    local sid_present=""
    if [[ -n "$sid" ]]; then
        if command -v jq >/dev/null 2>&1; then
            jq -e --arg s "$sid" '[.inbounds[]? | (.tls.reality.short_id // .streamSettings.realitySettings.shortIds // empty)[]?] | any(. == $s)' "$cfg" >/dev/null 2>&1 && sid_present=yes
        else
            grep -qF -- "$sid" "$cfg" && sid_present=yes
        fi
    fi
    if [[ -n "$sid" && -z "$sid_present" ]]; then
        log_error "FATAL: Reality short_id from state is absent in $cfg."
        log_error "  The render read an empty value instead of state — every Reality client"
        log_error "  would be rejected (PR #152 class). Not writing a silently-broken config."
        exit 1
    fi
    if [[ -n "$pk" ]] && ! grep -qF -- "$pk" "$cfg"; then
        log_error "FATAL: Reality private key from state is absent in $cfg — Reality would not authenticate."
        exit 1
    fi
}

log_info "Starting MoaV bootstrap..."

# -----------------------------------------------------------------------------
# Validate required environment variables
# -----------------------------------------------------------------------------
required_vars=(
    "INITIAL_USERS"
)

for var in "${required_vars[@]}"; do
    if [[ -z "${!var:-}" ]]; then
        log_error "Required environment variable $var is not set"
        exit 1
    fi
done

# Check if DOMAIN is required (needed for TLS-based protocols)
# Domain is required if ANY of: Reality, Trojan, Hysteria2, or dnstt is enabled
# Note: Reality works without a domain (uses REALITY_TARGET for TLS camouflage)
# Note: Admin UI works without domain using self-signed certificates
# Note: Telegram MTProxy works without domain (IP only + fake-TLS)
domain_required=false
[[ "${ENABLE_TROJAN:-true}" == "true" ]] && domain_required=true
[[ "${ENABLE_ANYTLS:-false}" == "true" ]] && domain_required=true
[[ "${ENABLE_HYSTERIA2:-true}" == "true" ]] && domain_required=true
[[ "${ENABLE_DNSTT:-true}" == "true" ]] && domain_required=true
[[ "${ENABLE_SLIPSTREAM:-false}" == "true" ]] && domain_required=true
[[ "${ENABLE_MASTERDNS:-true}" == "true" ]] && domain_required=true
[[ "${ENABLE_TRUSTTUNNEL:-true}" == "true" ]] && domain_required=true

if [[ "$domain_required" == "true" ]] && [[ -z "${DOMAIN:-}" ]]; then
    log_error "DOMAIN is required when TLS-cert protocols are enabled"
    log_error ""
    log_error "Option 1: Set a domain in .env"
    log_error "  DOMAIN=your-domain.com"
    log_error ""
    log_error "Option 2: Run in domainless mode"
    log_error "  Disable cert-based protocols (Reality, XHTTP, Shadowsocks-2022,"
    log_error "  WireGuard, AmneziaWG, Telegram, Admin, Conduit, Snowflake still"
    log_error "  work without a domain):"
    log_error "    ENABLE_TROJAN=false"
    log_error "    ENABLE_ANYTLS=false"
    log_error "    ENABLE_HYSTERIA2=false"
    log_error "    ENABLE_DNSTT=false"
    log_error "    ENABLE_SLIPSTREAM=false"
    log_error "    ENABLE_MASTERDNS=false"
    log_error "    ENABLE_TRUSTTUNNEL=false"
    log_error ""
    log_error "  Or run: moav domainless"
    exit 1
fi

# Domainless mode notice — list derived from ENABLE_* so toggles stay accurate.
if [[ -z "${DOMAIN:-}" ]]; then
    _domainless_protos="Reality"
    [[ "${ENABLE_XHTTP:-true}"     == "true" ]] && _domainless_protos="$_domainless_protos, XHTTP"
    [[ "${ENABLE_SS:-true}"        == "true" ]] && _domainless_protos="$_domainless_protos, Shadowsocks-2022"
    [[ "${ENABLE_SNELL:-true}"    == "true" ]] && _domainless_protos="$_domainless_protos, Snell"
    [[ "${ENABLE_WIREGUARD:-true}" == "true" ]] && _domainless_protos="$_domainless_protos, WireGuard"
    [[ "${ENABLE_AMNEZIAWG:-true}" == "true" ]] && _domainless_protos="$_domainless_protos, AmneziaWG"
    [[ "${ENABLE_TELEMT:-true}"    == "true" ]] && _domainless_protos="$_domainless_protos, Telegram MTProxy"
    [[ "${ENABLE_ADMIN_UI:-true}"  == "true" ]] && _domainless_protos="$_domainless_protos, Admin"
    [[ "${ENABLE_CONDUIT:-true}"   == "true" ]] && _domainless_protos="$_domainless_protos, Conduit"
    [[ "${ENABLE_SNOWFLAKE:-true}" == "true" ]] && _domainless_protos="$_domainless_protos, Snowflake"
    [[ "${ENABLE_GOOSERELAY:-false}" == "true" ]] && _domainless_protos="$_domainless_protos, GooseRelay"
    log_info "Running in domainless mode ($_domainless_protos)"

fi

# Self-signed certificate for the admin dashboard — generated in EVERY mode, not
# just domainless. It is a FALLBACK, never a preference: admin/main.py checks
# certs/live/ (Let's Encrypt) first and only uses this if none is present.
#
# Previously this lived inside the domainless branch above, so a DOMAIN install
# whose certbot had not yet succeeded — every fresh install for its first
# minutes, and any install with a DNS or rate-limit problem — had no cert at all
# and the admin panel fell back to plaintext HTTP, sending the operator's
# HTTP-Basic credential (also the Grafana password) over the wire.
# Generate self-signed certificate for admin UI (if not exists)
if [[ "${ENABLE_ADMIN_UI:-true}" == "true" ]]; then
    SELFSIGNED_DIR="/certs/selfsigned"
    if [[ ! -f "$SELFSIGNED_DIR/fullchain.pem" ]]; then
        log_info "Generating self-signed certificate for admin dashboard..."
        mkdir -p "$SELFSIGNED_DIR"
        openssl req -x509 -newkey rsa:4096 \
            -keyout "$SELFSIGNED_DIR/privkey.pem" \
            -out "$SELFSIGNED_DIR/fullchain.pem" \
            -days 365 -nodes \
            -subj "/CN=MoaV Admin" \
            2>/dev/null
        log_info "Self-signed certificate created (valid for 365 days)"
        log_info "Note: Browser will show security warning - this is expected"
    else
        log_info "Self-signed certificate already exists"
    fi
fi

# -----------------------------------------------------------------------------
# Detect server IP if not provided
# -----------------------------------------------------------------------------
if [[ -z "${SERVER_IP:-}" ]]; then
    log_info "SERVER_IP not set, detecting..."
    SERVER_IP=$(curl -s --max-time 5 https://api.ipify.org || curl -s --max-time 5 https://ifconfig.me || echo "")
    if [[ -z "$SERVER_IP" ]]; then
        log_error "Could not detect server IP. Please set SERVER_IP in .env"
        exit 1
    fi
    log_info "Detected server IP: $SERVER_IP"
fi

export SERVER_IP

# -----------------------------------------------------------------------------
# Detect server IPv6 if not provided or disabled
# -----------------------------------------------------------------------------
if [[ "${SERVER_IPV6:-}" == "disabled" ]]; then
    log_info "IPv6 explicitly disabled"
    SERVER_IPV6=""
elif [[ -z "${SERVER_IPV6:-}" ]]; then
    log_info "SERVER_IPV6 not set, detecting..."
    SERVER_IPV6=$(curl -6 -s --max-time 5 https://api6.ipify.org 2>/dev/null || curl -6 -s --max-time 5 https://ifconfig.me 2>/dev/null || echo "")
    if [[ -n "$SERVER_IPV6" ]]; then
        log_info "Detected server IPv6: $SERVER_IPV6"
    else
        log_info "No IPv6 detected (this is normal, IPv6 is optional)"
    fi
fi

export SERVER_IPV6

# -----------------------------------------------------------------------------
# Initialize state directory
# -----------------------------------------------------------------------------
export STATE_DIR="/state"
mkdir -p "$STATE_DIR"/{users,keys}

# Check if already bootstrapped
if [[ -f "$STATE_DIR/.bootstrapped" ]]; then
    # Repair key perms even when skipping the re-bootstrap: the call at the end
    # of this script is unreachable for existing installs.
    secure_state_keys "$STATE_DIR/keys"
    log_info "Already bootstrapped. To re-bootstrap, run:"
    log_info "  docker run --rm -v moav_moav_state:/state alpine:3.24 rm /state/.bootstrapped"
    log_info "  docker compose --profile setup run --rm bootstrap"
    exit 0
fi

# -----------------------------------------------------------------------------
# Generate Reality keys if not provided (only if Reality is enabled)
# -----------------------------------------------------------------------------
if [[ "${ENABLE_REALITY:-true}" == "true" ]]; then
    # Load existing Reality keys from state if available
    if [[ -f "$STATE_DIR/keys/reality.env" ]]; then
        log_info "Loading existing Reality keys from state..."
        source "$STATE_DIR/keys/reality.env"
    fi

    if [[ -z "${REALITY_PRIVATE_KEY:-}" ]]; then
        log_info "Generating Reality keypair..."
        REALITY_KEYS=$(sing-box generate reality-keypair)
        REALITY_PRIVATE_KEY=$(echo "$REALITY_KEYS" | grep "PrivateKey" | awk '{print $2}')
        REALITY_PUBLIC_KEY=$(echo "$REALITY_KEYS" | grep "PublicKey" | awk '{print $2}')
    else
        log_info "Reality private key already exists, skipping generation"
        # Only derive public key if it's missing (don't clobber existing value)
        if [[ -z "${REALITY_PUBLIC_KEY:-}" ]]; then
            log_info "Reality public key missing, deriving from private key..."
            # x25519 is the same curve as WireGuard's Curve25519 — convert base64url to base64,
            # derive via wg pubkey (available in bootstrap container), convert back to base64url
            REALITY_KEY_B64=$(echo "${REALITY_PRIVATE_KEY}==" | tr '_-' '/+' | head -c 44)
            REALITY_PUBLIC_KEY=$(echo "$REALITY_KEY_B64" | wg pubkey 2>/dev/null | tr '/+' '_-' | sed 's/=*$//' || echo "")
            if [[ -n "$REALITY_PUBLIC_KEY" ]]; then
                log_info "Derived Reality public key: ${REALITY_PUBLIC_KEY:0:10}..."
            else
                log_error "Failed to derive Reality public key! Client configs will be incomplete."
            fi
        fi
    fi

    if [[ -z "${REALITY_SHORT_ID:-}" ]]; then
        REALITY_SHORT_ID=$(openssl rand -hex 4)
    else
        log_info "Reality short ID already exists, skipping generation"
    fi

    # Save keys to state
    cat > "$STATE_DIR/keys/reality.env" <<EOF
REALITY_PRIVATE_KEY=$REALITY_PRIVATE_KEY
REALITY_PUBLIC_KEY=$REALITY_PUBLIC_KEY
REALITY_SHORT_ID=$REALITY_SHORT_ID
EOF

    log_info "Reality keys saved to $STATE_DIR/keys/reality.env"
else
    log_info "Reality is disabled, skipping key generation"
    REALITY_PUBLIC_KEY=""
    REALITY_SHORT_ID=""
fi

# -----------------------------------------------------------------------------
# Generate XDNS VLESS Encryption keypair. Xray >= 26.9 refuses a VLESS outbound
# with no TLS/encryption that dials a public IP, and xdns dials a public resolver
# / server over mKCP — so the VLESS layer carries its own encryption. One
# server-wide keypair, persisted in state and reused across re-bootstraps.
# -----------------------------------------------------------------------------
if [[ "${ENABLE_XDNS:-false}" == "true" ]]; then
    mkdir -p "$STATE_DIR/keys"
    [[ -f "$STATE_DIR/keys/xdns.env" ]] && source "$STATE_DIR/keys/xdns.env"
    if [[ -z "${XDNS_VLESS_DECRYPTION:-}" || -z "${XDNS_VLESS_ENCRYPTION:-}" ]]; then
        log_info "Generating XDNS VLESS Encryption keypair..."
        if _xdns_pair=$(keys_xdns_vless_pair); then
            printf '%s\n' "$_xdns_pair" > "$STATE_DIR/keys/xdns.env"
            eval "$_xdns_pair"
        else
            log_error "Failed to generate XDNS VLESS Encryption keypair (openssl X25519)"
        fi
    else
        log_info "XDNS VLESS Encryption keypair already exists, skipping generation"
    fi
    export XDNS_VLESS_DECRYPTION XDNS_VLESS_ENCRYPTION
fi

# -----------------------------------------------------------------------------
# Generate Clash API secret (only if sing-box protocols are enabled)
# -----------------------------------------------------------------------------
if [[ "${ENABLE_REALITY:-true}" == "true" ]] || [[ "${ENABLE_TROJAN:-true}" == "true" ]] || [[ "${ENABLE_HYSTERIA2:-true}" == "true" ]]; then
    # Load existing secrets from state if available
    if [[ -f "$STATE_DIR/keys/clash-api.env" ]]; then
        source "$STATE_DIR/keys/clash-api.env"
    fi

    if [[ -z "${CLASH_API_SECRET:-}" ]]; then
        CLASH_API_SECRET=$(pwgen -s 32 1)
        log_info "Generated new Clash API secret"
    else
        log_info "Clash API secret already exists, skipping generation"
    fi

    # Generate Hysteria2 obfuscation password (for bypassing QUIC blocking)
    if [[ -z "${HYSTERIA2_OBFS_PASSWORD:-}" ]]; then
        HYSTERIA2_OBFS_PASSWORD=$(pwgen -s 24 1)
        log_info "Generated Hysteria2 obfuscation password"
    else
        log_info "Hysteria2 obfuscation password already exists, skipping generation"
    fi

    # Save to state (0600: the root admin entrypoint reads it, not the app user)
    (umask 077 && cat > "$STATE_DIR/keys/clash-api.env" <<EOF
CLASH_API_SECRET=$CLASH_API_SECRET
HYSTERIA2_OBFS_PASSWORD=$HYSTERIA2_OBFS_PASSWORD
EOF
    )

    # Parse Reality target
    REALITY_TARGET_HOST=$(echo "${REALITY_TARGET:-dl.google.com:443}" | cut -d: -f1)
    REALITY_TARGET_PORT=$(echo "${REALITY_TARGET:-dl.google.com:443}" | cut -d: -f2)
else
    CLASH_API_SECRET=""
    HYSTERIA2_OBFS_PASSWORD=""
    REALITY_TARGET_HOST=""
    REALITY_TARGET_PORT=""
fi

# -----------------------------------------------------------------------------
# Export variables needed by generate-user.sh
# -----------------------------------------------------------------------------
export REALITY_PUBLIC_KEY
export REALITY_SHORT_ID
export REALITY_TARGET="${REALITY_TARGET:-dl.google.com:443}"
export HYSTERIA2_OBFS_PASSWORD
# In domainless mode, DOMAIN stays empty; otherwise use as-is
export DOMAIN="${DOMAIN:-}"
export DNSTT_SUBDOMAIN="${DNSTT_SUBDOMAIN:-t}"
export ENABLE_REALITY="${ENABLE_REALITY:-true}"
export ENABLE_TROJAN="${ENABLE_TROJAN:-true}"
export ENABLE_ANYTLS="${ENABLE_ANYTLS:-false}"
export PORT_ANYTLS="${PORT_ANYTLS:-8445}"
export ENABLE_HYSTERIA2="${ENABLE_HYSTERIA2:-true}"
export ENABLE_WIREGUARD="${ENABLE_WIREGUARD:-true}"
export ENABLE_AMNEZIAWG="${ENABLE_AMNEZIAWG:-true}"
export ENABLE_DNSTT="${ENABLE_DNSTT:-true}"
export ENABLE_SLIPSTREAM="${ENABLE_SLIPSTREAM:-false}"
export SLIPSTREAM_SUBDOMAIN="${SLIPSTREAM_SUBDOMAIN:-s}"
export ENABLE_MASTERDNS="${ENABLE_MASTERDNS:-true}"
export MASTERDNS_SUBDOMAIN="${MASTERDNS_SUBDOMAIN:-m}"
export MASTERDNS_PUBLIC_SUBDOMAIN="${MASTERDNS_PUBLIC_SUBDOMAIN:-}"
export ENABLE_GOOSERELAY="${ENABLE_GOOSERELAY:-false}"
export ENABLE_LANTERN="${ENABLE_LANTERN:-false}"
export LANTERN_PROTOCOLS="${LANTERN_PROTOCOLS:-}"
export LANTERN_MASQUERADE_HOST="${LANTERN_MASQUERADE_HOST:-}"
export LANTERN_ALGENEVA_STRATEGY="${LANTERN_ALGENEVA_STRATEGY:-}"
export PORT_LANTERN="${PORT_LANTERN:-8446}"
export PORT_LANTERN_SAMIZDAT="${PORT_LANTERN_SAMIZDAT:-8447}"
export PORT_LANTERN_REFLEX="${PORT_LANTERN_REFLEX:-8448}"
export PORT_LANTERN_HYSTERIA2="${PORT_LANTERN_HYSTERIA2:-8449}"
export PORT_LANTERN_ALGENEVA="${PORT_LANTERN_ALGENEVA:-8450}"
export ENABLE_TRUSTTUNNEL="${ENABLE_TRUSTTUNNEL:-true}"
export ENABLE_XHTTP="${ENABLE_XHTTP:-true}"
export PORT_XHTTP="${PORT_XHTTP:-2096}"
export XHTTP_REALITY_TARGET="${XHTTP_REALITY_TARGET:-${REALITY_TARGET:-dl.google.com:443}}"
export ENABLE_XDNS="${ENABLE_XDNS:-true}"
export XDNS_SUBDOMAIN="${XDNS_SUBDOMAIN:-x}"
export XDNS_MTU="${XDNS_MTU:-35}"
export PORT_XDNS="${PORT_XDNS:-5356}"
export ENABLE_TELEMT="${ENABLE_TELEMT:-true}"
export PORT_TELEMT="${PORT_TELEMT:-993}"
export ENABLE_SS="${ENABLE_SS:-true}"
export PORT_SS="${PORT_SS:-8388}"
export SS_METHOD="${SS_METHOD:-2022-blake3-aes-128-gcm}"
export ENABLE_SNELL="${ENABLE_SNELL:-true}"
export PORT_SNELL="${PORT_SNELL:-8389}"
export SNELL_OBFS="${SNELL_OBFS:-http}"
export TELEMT_TLS_DOMAIN="${TELEMT_TLS_DOMAIN:-dl.google.com}"
export TELEMT_MAX_TCP_CONNS="${TELEMT_MAX_TCP_CONNS:-100}"
export TELEMT_MAX_UNIQUE_IPS="${TELEMT_MAX_UNIQUE_IPS:-10}"
# Telemt tuning (anti-DPI, resilience, monitoring)
export TELEMT_KEEPALIVE_RANDOM="${TELEMT_KEEPALIVE_RANDOM:-true}"
export TELEMT_KEEPALIVE_JITTER="${TELEMT_KEEPALIVE_JITTER:-4}"
export TELEMT_KEEPALIVE_INTERVAL="${TELEMT_KEEPALIVE_INTERVAL:-20}"
export TELEMT_WARMUP_JITTER="${TELEMT_WARMUP_JITTER:-200}"
export TELEMT_POOL_SIZE="${TELEMT_POOL_SIZE:-12}"
export TELEMT_REINIT_SECS="${TELEMT_REINIT_SECS:-600}"
export TELEMT_HARDSWAP="${TELEMT_HARDSWAP:-true}"
export TELEMT_HARDSWAP_DELAY_MIN="${TELEMT_HARDSWAP_DELAY_MIN:-500}"
export TELEMT_HARDSWAP_DELAY_MAX="${TELEMT_HARDSWAP_DELAY_MAX:-1200}"
export TELEMT_FAST_RETRIES="${TELEMT_FAST_RETRIES:-10}"
export TELEMT_BACKOFF_BASE="${TELEMT_BACKOFF_BASE:-300}"
export TELEMT_BACKOFF_CAP="${TELEMT_BACKOFF_CAP:-10000}"
export TELEMT_STABLE_SNAPSHOTS="${TELEMT_STABLE_SNAPSHOTS:-3}"
export TELEMT_APPLY_COOLDOWN="${TELEMT_APPLY_COOLDOWN:-120}"
export TELEMT_STUN_TCP_FALLBACK="${TELEMT_STUN_TCP_FALLBACK:-true}"
export TELEMT_API_ENABLED="${TELEMT_API_ENABLED:-true}"
export TELEMT_API_PORT="${TELEMT_API_PORT:-9091}"
# Construct CDN_DOMAIN from CDN_SUBDOMAIN + DOMAIN if not explicitly set
if ! cdn_enabled; then
    CDN_DOMAIN=""
elif [[ -z "${CDN_DOMAIN:-}" && -n "${CDN_SUBDOMAIN:-}" && -n "${DOMAIN:-}" ]]; then
    export CDN_DOMAIN="${CDN_SUBDOMAIN}.${DOMAIN}"
else
    export CDN_DOMAIN="${CDN_DOMAIN:-}"
fi

# Generate or load CDN WS path (realistic-looking to evade DPI)
if [[ -f "$STATE_DIR/keys/cdn.env" ]]; then
    source "$STATE_DIR/keys/cdn.env"
fi
_cdn_path_before="${CDN_WS_PATH:-}"
if [[ -z "${CDN_WS_PATH:-}" || "${CDN_WS_PATH}" == "/ws" ]]; then
    # Generate a random realistic-looking path that blends with normal web traffic
    _cdn_prefixes=("api/v3/storage" "api/v2/assets" "api/v4/cdn" "api/v1/files" "cdn/v2/objects" "static/v3/resources" "dl/v2/packages")
    _cdn_mids=("download" "fetch" "get" "retrieve" "sync" "export" "backup")
    _cdn_files=("update-bundle" "resource-pack" "data-snapshot" "system-archive" "content-index" "cache-manifest" "config-bundle")
    _cdn_exts=("bin" "dat" "pkg" "gz" "zip" "enc")
    _rand_prefix=${_cdn_prefixes[$((RANDOM % ${#_cdn_prefixes[@]}))]}
    _rand_mid=${_cdn_mids[$((RANDOM % ${#_cdn_mids[@]}))]}
    _rand_file=${_cdn_files[$((RANDOM % ${#_cdn_files[@]}))]}
    _rand_ext=${_cdn_exts[$((RANDOM % ${#_cdn_exts[@]}))]}
    # Crypto-random unique segment (48 bits) via openssl, NOT bash $RANDOM — the
    # path is an active-probing barrier for a censorship tool, and $RANDOM is a
    # predictable 15-bit LCG. The wordlist prefixes stay for realistic
    # camouflage; the unguessable part is the hex token.
    _rand_num=$(openssl rand -hex 6 2>/dev/null || printf '%04x%04x%04x' $((RANDOM)) $((RANDOM)) $((RANDOM)))
    CDN_WS_PATH="/${_rand_prefix}/${_rand_mid}/${_rand_file}-${_rand_num}.${_rand_ext}"
    # Do not log the value — it ships in bundles but bootstrap output lands in
    # docker logs / install transcripts that get pasted around.
    if [[ -n "$_cdn_path_before" ]]; then
        # Rotating off the old /ws default breaks every CDN config already handed
        # out, and only CDN: it is the one protocol whose link carries a path, so
        # everything else keeps working and the report is "just this one broke".
        log_warn "CDN WS path rotated away from the old /ws default"
        log_warn "  Existing CDN configs will get 404 until their bundles are reissued:"
        log_warn "    moav regenerate-users   # then redistribute the bundles"
    else
        log_info "Generated CDN WS path"
    fi

    # Persist for subsequent bootstraps
    mkdir -p "$STATE_DIR/keys"
    echo "CDN_WS_PATH=$CDN_WS_PATH" > "$STATE_DIR/keys/cdn.env"
fi
export CDN_WS_PATH
export CDN_TRANSPORT="${CDN_TRANSPORT:-ws}"
export CDN_SNI="${CDN_SNI:-${DOMAIN:-}}"
export CDN_ADDRESS="${CDN_ADDRESS:-${CDN_DOMAIN:-}}"

# -----------------------------------------------------------------------------
# Generate WireGuard server config (before creating users)
# -----------------------------------------------------------------------------
if [[ "${ENABLE_WIREGUARD:-true}" == "true" ]]; then
    if [[ -f "$STATE_DIR/keys/wg-server.key" ]]; then
        log_info "WireGuard server key exists, regenerating config with existing keys..."
    else
        log_info "Generating new WireGuard server keys and configuration..."
    fi
    generate_wireguard_config

    # Verify keys are consistent
    if [[ -f "$STATE_DIR/keys/wg-server.key" ]] && [[ -f "/configs/wireguard/server.pub" ]]; then
        DERIVED_PUB=$(cat "$STATE_DIR/keys/wg-server.key" | wg pubkey)
        SAVED_PUB=$(cat "/configs/wireguard/server.pub")
        if [[ "$DERIVED_PUB" == "$SAVED_PUB" ]]; then
            log_info "WireGuard keys verified: public key matches private key"
        else
            log_error "WireGuard key mismatch! Fixing..."
            echo "$DERIVED_PUB" > "/configs/wireguard/server.pub"
            echo "$DERIVED_PUB" > "$STATE_DIR/keys/wg-server.pub"
            log_info "Fixed server.pub to match private key"
        fi
    fi

    # wstunnel HTTP-upgrade path secret — shared with client bundles so a scanner
    # can't complete the WebSocket upgrade without knowing the path prefix.
    if [[ ! -f "$STATE_DIR/keys/wstunnel-path.secret" ]]; then
        mkdir -p "$STATE_DIR/keys"
        openssl rand -hex 16 > "$STATE_DIR/keys/wstunnel-path.secret"
        log_info "Generated wstunnel path secret"
    fi
fi

# -----------------------------------------------------------------------------
# Generate AmneziaWG server config (before creating users)
# -----------------------------------------------------------------------------
if [[ "${ENABLE_AMNEZIAWG:-true}" == "true" ]]; then
    if [[ -f "$STATE_DIR/keys/awg-server.key" ]]; then
        log_info "AmneziaWG server key exists, regenerating config with existing keys..."
    else
        log_info "Generating new AmneziaWG server keys and configuration..."
    fi
    generate_amneziawg_config

    # Verify keys are consistent
    if [[ -f "$STATE_DIR/keys/awg-server.key" ]] && [[ -f "/configs/amneziawg/server.pub" ]]; then
        DERIVED_PUB=$(cat "$STATE_DIR/keys/awg-server.key" | wg pubkey)
        SAVED_PUB=$(cat "/configs/amneziawg/server.pub")
        if [[ "$DERIVED_PUB" == "$SAVED_PUB" ]]; then
            log_info "AmneziaWG keys verified: public key matches private key"
        else
            log_error "AmneziaWG key mismatch! Fixing..."
            echo "$DERIVED_PUB" > "/configs/amneziawg/server.pub"
            echo "$DERIVED_PUB" > "$STATE_DIR/keys/awg-server.pub"
            log_info "Fixed server.pub to match private key"
        fi
    fi
fi

# -----------------------------------------------------------------------------
# Generate dnstt server config (before creating users)
# -----------------------------------------------------------------------------
if [[ "${ENABLE_DNSTT:-true}" == "true" ]]; then
    log_info "Generating dnstt server configuration..."
    if generate_dnstt_config; then
        log_info "dnstt configuration complete"
        # Verify key file exists
        if [[ -f "$STATE_DIR/keys/dnstt-server.key.hex" ]]; then
            log_info "dnstt key file verified: $(wc -c < "$STATE_DIR/keys/dnstt-server.key.hex") bytes"
        else
            log_error "dnstt key file NOT found after generation!"
        fi
    else
        log_error "dnstt configuration FAILED"
    fi
else
    log_info "dnstt is disabled, skipping configuration"
fi

# -----------------------------------------------------------------------------
# Generate Slipstream config (before creating users)
# -----------------------------------------------------------------------------
if [[ "${ENABLE_SLIPSTREAM:-false}" == "true" ]]; then
    log_info "Generating Slipstream configuration..."
    if generate_slipstream_config; then
        log_info "Slipstream configuration complete"
        if [[ -f "$STATE_DIR/keys/slipstream-cert.pem" ]]; then
            log_info "Slipstream certificate verified"
        else
            log_error "Slipstream certificate NOT found after generation!"
        fi
    else
        log_error "Slipstream configuration FAILED"
    fi
else
    log_info "Slipstream is disabled, skipping configuration"
fi

# -----------------------------------------------------------------------------
# Generate MasterDNS config (before creating users) — MahsaNG v16 component
# -----------------------------------------------------------------------------
if [[ "${ENABLE_MASTERDNS:-false}" == "true" ]]; then
    log_info "Generating MasterDNS configuration..."
    if generate_masterdns_config; then
        log_info "MasterDNS configuration complete"
        if [[ -s "$STATE_DIR/keys/masterdns-encrypt.key" ]]; then
            log_info "MasterDNS encryption key verified"
        else
            log_error "MasterDNS encryption key NOT found after generation!"
        fi
    else
        log_error "MasterDNS configuration FAILED"
    fi
else
    log_info "MasterDNS is disabled, skipping configuration"
fi

# -----------------------------------------------------------------------------
# Generate GooseRelay config (before creating users) — MahsaNG v16 component
# -----------------------------------------------------------------------------
if [[ "${ENABLE_GOOSERELAY:-false}" == "true" ]]; then
    log_info "Generating GooseRelay configuration..."
    if generate_gooserelay_config; then
        log_info "GooseRelay configuration complete"
        if [[ -s "$STATE_DIR/keys/gooserelay-tunnel.key" ]]; then
            log_info "GooseRelay tunnel key verified"
        else
            log_error "GooseRelay tunnel key NOT found after generation!"
        fi
    else
        log_error "GooseRelay configuration FAILED"
    fi
else
    log_info "GooseRelay is disabled, skipping configuration"
fi

# -----------------------------------------------------------------------------
# Lantern server keys (before creating users). The lantern container mints the
# same keys on its first start, but bootstrap runs first and the user bundles
# need them: the master key every per-user credential is derived from, and the
# server keys and certificate a client config carries. Kept across
# re-bootstraps: configs/lantern/keys.env is never rewritten once it exists.
# -----------------------------------------------------------------------------
if [[ "${ENABLE_LANTERN:-false}" == "true" ]]; then
    if lantern_ensure_keys; then
        log_info "Lantern server keys ready (configs/lantern)"
    else
        log_error "Lantern server keys could not be prepared; user bundles will not include Lantern"
    fi
else
    log_info "Lantern is disabled, skipping configuration"
fi

# -----------------------------------------------------------------------------
# Generate / load Shadowsocks-2022 server PSK (stable across re-bootstraps)
# Key length depends on the cipher: aes-128 → 16 bytes, aes-256/chacha20 → 32 bytes.
# -----------------------------------------------------------------------------
ss_psk_bytes() {
    case "$1" in
        2022-blake3-aes-128-gcm) echo 16 ;;
        *)                       echo 32 ;;  # aes-256-gcm, chacha20-poly1305, future ciphers
    esac
}

if [[ "${ENABLE_SS:-true}" == "true" ]]; then
    case "$SS_METHOD" in
        2022-blake3-aes-128-gcm|2022-blake3-aes-256-gcm) : ;;
        *)
            log_error "SS_METHOD=$SS_METHOD is not supported in multi-user mode."
            log_error "Use 2022-blake3-aes-128-gcm or 2022-blake3-aes-256-gcm."
            log_error "(2022-blake3-chacha20-poly1305 is single-user only and will fail at sing-box startup.)"
            exit 1 ;;
    esac

    expected_psk_len=$(ss_psk_bytes "$SS_METHOD")
    # If the saved PSK no longer matches the cipher's key length (operator changed
    # SS_METHOD), wipe the SS state so we regenerate everything cleanly.
    if [[ -f "$STATE_DIR/keys/shadowsocks-server.psk" ]]; then
        actual_psk_len=$(base64 -d < "$STATE_DIR/keys/shadowsocks-server.psk" 2>/dev/null | wc -c | tr -d ' ')
        if [[ "$actual_psk_len" != "$expected_psk_len" ]]; then
            log_info "SS_METHOD changed (server PSK is ${actual_psk_len} bytes, cipher expects ${expected_psk_len}); regenerating SS keys"
            rm -f "$STATE_DIR/keys/shadowsocks-server.psk"
            rm -f "$STATE_DIR"/users/*/shadowsocks.env 2>/dev/null || true
        fi
    fi

    if [[ -f "$STATE_DIR/keys/shadowsocks-server.psk" ]]; then
        SS_SERVER_PSK=$(cat "$STATE_DIR/keys/shadowsocks-server.psk")
        log_info "Loaded existing Shadowsocks server PSK"
    else
        SS_SERVER_PSK=$(openssl rand -base64 "$expected_psk_len")
        mkdir -p "$STATE_DIR/keys"
        echo "$SS_SERVER_PSK" > "$STATE_DIR/keys/shadowsocks-server.psk"
        log_info "Generated Shadowsocks server PSK"
    fi
    export SS_SERVER_PSK
fi

# -----------------------------------------------------------------------------
# Generate / load the Snell PSK (stable across re-bootstraps). Snell is
# SHARED-KEY: every user connects with this one PSK (sing-box's multi-user snell
# needs a per-user key no standard client — Surge/Mihomo/Stash — can send). So
# there is no per-user snell credential; revoking a user does not remove snell
# access (rotate this key + re-issue bundles to fully revoke). Like dnstt.
# -----------------------------------------------------------------------------
if [[ "${ENABLE_SNELL:-true}" == "true" ]]; then
    if [[ -f "$STATE_DIR/keys/snell-server.psk" ]]; then
        SNELL_SERVER_PSK=$(cat "$STATE_DIR/keys/snell-server.psk")
        log_info "Loaded existing Snell server PSK"
    else
        SNELL_SERVER_PSK=$(openssl rand -hex 16)
        mkdir -p "$STATE_DIR/keys"
        echo "$SNELL_SERVER_PSK" > "$STATE_DIR/keys/snell-server.psk"
        log_info "Generated Snell server PSK"
    fi
    export SNELL_SERVER_PSK
fi

# -----------------------------------------------------------------------------
# Create initial users
# -----------------------------------------------------------------------------
log_info "Creating $INITIAL_USERS initial users..."

REALITY_USERS_JSON="["
TROJAN_USERS_JSON="["
ANYTLS_USERS_JSON="["
HYSTERIA2_USERS_JSON="["
VLESS_WS_USERS_JSON="["
SHADOWSOCKS_USERS_JSON="["
TRUSTTUNNEL_CREDENTIALS=""
XRAY_USERS_JSON=""
TELEMT_USERS_TOML=""
TELEMT_CONNS_TOML=""
TELEMT_IPS_TOML=""

for i in $(seq -w 1 "$INITIAL_USERS"); do
    # Use "demouser" for single user, otherwise "user01", "user02", etc.
    if [[ "$INITIAL_USERS" == "1" ]]; then
        USER_ID="demouser"
        export IS_DEMO_USER="true"
    else
        USER_ID="user$i"
        export IS_DEMO_USER="false"
    fi

    mkdir -p "$STATE_DIR/users/$USER_ID"

    # Load existing credentials if available, only generate if missing
    if [[ -f "$STATE_DIR/users/$USER_ID/credentials.env" ]]; then
        log_info "Loading existing credentials for user: $USER_ID"
        source "$STATE_DIR/users/$USER_ID/credentials.env"
    else
        USER_UUID=$(sing-box generate uuid)
        USER_PASSWORD=$(pwgen -s 24 1)
        log_info "Creating new user: $USER_ID"

        # Store user credentials
        cat > "$STATE_DIR/users/$USER_ID/credentials.env" <<EOF
USER_ID=$USER_ID
USER_UUID=$USER_UUID
USER_PASSWORD=$USER_PASSWORD
CREATED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
    fi

    # Build JSON arrays for sing-box config
    [[ $i -gt 1 ]] && REALITY_USERS_JSON+=","
    [[ $i -gt 1 ]] && TROJAN_USERS_JSON+=","
    [[ $i -gt 1 ]] && ANYTLS_USERS_JSON+=","
    [[ $i -gt 1 ]] && HYSTERIA2_USERS_JSON+=","
    [[ $i -gt 1 ]] && VLESS_WS_USERS_JSON+=","
    [[ $i -gt 1 ]] && SHADOWSOCKS_USERS_JSON+=","

    REALITY_USERS_JSON+="{\"name\":\"$USER_ID\",\"uuid\":\"$USER_UUID\",\"flow\":\"xtls-rprx-vision\"}"
    TROJAN_USERS_JSON+="{\"name\":\"$USER_ID\",\"password\":\"$USER_PASSWORD\"}"
    ANYTLS_USERS_JSON+="{\"name\":\"$USER_ID\",\"password\":\"$USER_PASSWORD\"}"
    HYSTERIA2_USERS_JSON+="{\"name\":\"$USER_ID\",\"password\":\"$USER_PASSWORD\"}"
    VLESS_WS_USERS_JSON+="{\"name\":\"$USER_ID\",\"uuid\":\"$USER_UUID\"}"

    # Shadowsocks-2022 per-user PSK — same length as the server PSK
    if [[ "${ENABLE_SS:-true}" == "true" ]]; then
        if [[ -f "$STATE_DIR/users/$USER_ID/shadowsocks.env" ]]; then
            source "$STATE_DIR/users/$USER_ID/shadowsocks.env"
        else
            SS_USER_PSK=$(openssl rand -base64 "$(ss_psk_bytes "$SS_METHOD")")
            cat > "$STATE_DIR/users/$USER_ID/shadowsocks.env" <<EOF
SS_USER_PSK=$SS_USER_PSK
EOF
        fi
        SHADOWSOCKS_USERS_JSON+="{\"name\":\"$USER_ID\",\"password\":\"$SS_USER_PSK\"}"
    fi

    # TrustTunnel credentials (TOML format - uses [[client]] not [[credentials]])
    TRUSTTUNNEL_CREDENTIALS+="[[client]]
username = \"$USER_ID\"
password = \"$USER_PASSWORD\"

"

    # Xray user entry (XHTTP - flow MUST be empty for XHTTP transport)
    if [[ "${ENABLE_XHTTP:-true}" == "true" ]]; then
        [[ -n "$XRAY_USERS_JSON" ]] && XRAY_USERS_JSON+=","
        XRAY_USERS_JSON+="{\"id\":\"$USER_UUID\",\"email\":\"${USER_ID}@moav\",\"flow\":\"\"}"
    fi

    # telemt (Telegram MTProxy) per-user secret
    if [[ "${ENABLE_TELEMT:-true}" == "true" ]]; then
        telemt_generate_secret "$USER_ID"
        TELEMT_USERS_TOML+="${USER_ID} = \"${TELEMT_SECRET}\"
"
        TELEMT_CONNS_TOML+="${USER_ID} = ${TELEMT_MAX_TCP_CONNS}
"
        TELEMT_IPS_TOML+="${USER_ID} = ${TELEMT_MAX_UNIQUE_IPS}
"
    fi

    # Generate user bundle (non-fatal: don't let one user's bundle failure block the whole bootstrap)
    /app/generate-user.sh "$USER_ID" || log_error "Failed to generate bundle for $USER_ID (continuing...)"
done

# -----------------------------------------------------------------------------
# Re-add existing users that were created via 'moav user add' (not in INITIAL_USERS)
# On re-bootstrap, wg0.conf/awg0.conf are regenerated fresh with only INITIAL_USERS.
# This loop picks up any additional users from state and re-adds their peers + configs.
# -----------------------------------------------------------------------------
PROCESSED_USERS=""
# Build list of users already processed above
for i in $(seq -w 1 "$INITIAL_USERS"); do
    if [[ "$INITIAL_USERS" == "1" ]]; then
        PROCESSED_USERS="demouser"
    else
        PROCESSED_USERS="$PROCESSED_USERS user$i"
    fi
done

# Import users from host state dir (/host-state) into Docker volume (/state)
# Users created via 'moav user add' write to host ./state/ which is mounted as /host-state.
# The Docker volume /state only has users created by bootstrap. This step syncs them.
IMPORT_COUNT=0
if [[ -d "/host-state/users" ]]; then
    for host_user_dir in /host-state/users/*/; do
        [[ ! -d "$host_user_dir" ]] && continue
        IMPORT_USER_ID=$(basename "$host_user_dir")

        # Skip users already in Docker volume state
        if [[ -d "$STATE_DIR/users/$IMPORT_USER_ID" ]]; then
            continue
        fi

        # Skip users already processed in INITIAL_USERS loop
        if echo " $PROCESSED_USERS " | grep -q " $IMPORT_USER_ID "; then
            continue
        fi

        # Must have credentials to be a valid user
        if [[ ! -f "/host-state/users/$IMPORT_USER_ID/credentials.env" ]]; then
            continue
        fi

        log_info "Importing user from host state: $IMPORT_USER_ID"
        mkdir -p "$STATE_DIR/users/$IMPORT_USER_ID"
        cp -a "/host-state/users/$IMPORT_USER_ID/"* "$STATE_DIR/users/$IMPORT_USER_ID/" 2>/dev/null || true

        # Also import AWG credentials from output bundle if not already in state
        if [[ ! -f "$STATE_DIR/users/$IMPORT_USER_ID/amneziawg.env" ]] && \
           [[ -f "/outputs/bundles/$IMPORT_USER_ID/amneziawg.env" ]]; then
            cp "/outputs/bundles/$IMPORT_USER_ID/amneziawg.env" \
               "$STATE_DIR/users/$IMPORT_USER_ID/amneziawg.env"
        fi

        ((IMPORT_COUNT++)) || true
    done
fi

if [[ $IMPORT_COUNT -gt 0 ]]; then
    log_info "Imported $IMPORT_COUNT users from host state into Docker volume"
fi

EXTRA_USER_COUNT=0
for user_dir in "$STATE_DIR"/users/*/; do
    [[ ! -d "$user_dir" ]] && continue
    EXTRA_USER_ID=$(basename "$user_dir")

    # Skip users already processed in INITIAL_USERS loop
    if echo " $PROCESSED_USERS " | grep -q " $EXTRA_USER_ID "; then
        continue
    fi

    # Must have credentials to be a valid user
    if [[ ! -f "$STATE_DIR/users/$EXTRA_USER_ID/credentials.env" ]]; then
        continue
    fi

    log_info "Re-adding existing user: $EXTRA_USER_ID"
    source "$STATE_DIR/users/$EXTRA_USER_ID/credentials.env"

    # Add to sing-box JSON arrays (need comma separator)
    REALITY_USERS_JSON+=",{\"name\":\"$EXTRA_USER_ID\",\"uuid\":\"$USER_UUID\",\"flow\":\"xtls-rprx-vision\"}"
    TROJAN_USERS_JSON+=",{\"name\":\"$EXTRA_USER_ID\",\"password\":\"$USER_PASSWORD\"}"
    ANYTLS_USERS_JSON+=",{\"name\":\"$EXTRA_USER_ID\",\"password\":\"$USER_PASSWORD\"}"
    HYSTERIA2_USERS_JSON+=",{\"name\":\"$EXTRA_USER_ID\",\"password\":\"$USER_PASSWORD\"}"
    VLESS_WS_USERS_JSON+=",{\"name\":\"$EXTRA_USER_ID\",\"uuid\":\"$USER_UUID\"}"

    TRUSTTUNNEL_CREDENTIALS+="[[client]]
username = \"$EXTRA_USER_ID\"
password = \"$USER_PASSWORD\"

"

    # Xray user entry for extra user
    if [[ "${ENABLE_XHTTP:-true}" == "true" ]]; then
        [[ -n "$XRAY_USERS_JSON" ]] && XRAY_USERS_JSON+=","
        XRAY_USERS_JSON+="{\"id\":\"$USER_UUID\",\"email\":\"${EXTRA_USER_ID}@moav\",\"flow\":\"\"}"
    fi

    # telemt secret for extra user
    if [[ "${ENABLE_TELEMT:-true}" == "true" ]]; then
        telemt_generate_secret "$EXTRA_USER_ID"
        TELEMT_USERS_TOML+="${EXTRA_USER_ID} = \"${TELEMT_SECRET}\"
"
        TELEMT_CONNS_TOML+="${EXTRA_USER_ID} = ${TELEMT_MAX_TCP_CONNS}
"
        TELEMT_IPS_TOML+="${EXTRA_USER_ID} = ${TELEMT_MAX_UNIQUE_IPS}
"
    fi

    # Regenerate user bundle (adds WG/AWG peers via guards + generates configs)
    # Non-fatal: user must still be in server configs even if bundle generation fails
    export USER_ID="$EXTRA_USER_ID"
    export IS_DEMO_USER="false"
    /app/generate-user.sh "$EXTRA_USER_ID" || log_error "Failed to generate bundle for $EXTRA_USER_ID (continuing...)"

    ((EXTRA_USER_COUNT++)) || true
done

if [[ $EXTRA_USER_COUNT -gt 0 ]]; then
    log_info "Re-added $EXTRA_USER_COUNT existing users from previous sessions"
fi

REALITY_USERS_JSON+="]"
TROJAN_USERS_JSON+="]"
ANYTLS_USERS_JSON+="]"
HYSTERIA2_USERS_JSON+="]"
VLESS_WS_USERS_JSON+="]"
SHADOWSOCKS_USERS_JSON+="]"

# -----------------------------------------------------------------------------
# Generate TrustTunnel config (if enabled)
# -----------------------------------------------------------------------------
if [[ "${ENABLE_TRUSTTUNNEL:-true}" == "true" ]]; then
    log_info "Generating TrustTunnel configuration (credentials from user list)..."

    export TRUSTTUNNEL_CREDENTIALS

    # Generate credentials.toml
    envsubst < /configs/trusttunnel/credentials.toml.template > /configs/trusttunnel/credentials.toml

    # Generate hosts.toml
    envsubst < /configs/trusttunnel/hosts.toml.template > /configs/trusttunnel/hosts.toml

    # Generate vpn.toml (no substitution needed but copy for consistency)
    envsubst < /configs/trusttunnel/vpn.toml.template > /configs/trusttunnel/vpn.toml

    log_info "TrustTunnel configuration written to /configs/trusttunnel/"
fi

# -----------------------------------------------------------------------------
# Generate Xray config (if enabled)
# -----------------------------------------------------------------------------
if [[ "${ENABLE_XHTTP:-true}" == "true" ]]; then
    # Count users in Xray config for verification
    XRAY_USER_COUNT=$(echo "$XRAY_USERS_JSON" | grep -o '"id"' | wc -l || echo "0")
    log_info "Generating Xray-core (XHTTP) configuration with $XRAY_USER_COUNT users (reusing Reality keys from sing-box)..."

    export XRAY_USERS_JSON
    export PORT_XHTTP
    export XHTTP_REALITY_TARGET

    # Extract host from target (e.g., "dl.google.com:443" -> "dl.google.com")
    XHTTP_REALITY_TARGET_HOST="${XHTTP_REALITY_TARGET%%:*}"
    export XHTTP_REALITY_TARGET_HOST

    # Re-load the whole secret class from state so an empty .env-injected value
    # can't blank the render (see load_state_secrets / PR #152).
    load_state_secrets
    export REALITY_PRIVATE_KEY
    export REALITY_SHORT_ID

    envsubst < /configs/xray/config.json.template > /configs/xray/config.json
    assert_reality_in_render /configs/xray/config.json

    # Add XDNS inbound if enabled
    if [[ "${ENABLE_XDNS:-false}" == "true" ]] && [[ -n "${DOMAIN:-}" ]]; then
        xdns_domain="${XDNS_SUBDOMAIN:-x}.${DOMAIN}"
        xdns_mtu="${XDNS_MTU:-35}"
        # Server-side mKCP MTU: Xray >= v26.9.30 drops any packet exceeding one DNS
        # reply, so cap it per method (rationale/history in PR #342).
        case "${XDNS_METHOD:-txt}" in
            aaaa|cname) xdns_server_mtu=110 ;;
            a)          xdns_server_mtu=35 ;;
            *)          xdns_server_mtu=200 ;;
        esac
        log_info "Adding XDNS inbound (domain: $xdns_domain, client mtu: $xdns_mtu, server mtu: $xdns_server_mtu)..."

        # Insert XDNS inbound into the inbounds array using python (jq alternative for complex JSON)
        python3 -c "
import json, sys
with open('/configs/xray/config.json') as f:
    config = json.load(f)
xdns_inbound = {
    'tag': 'vless-xdns',
    'listen': '0.0.0.0',
    'port': 5355,
    'protocol': 'vless',
    'settings': {
        'users': config['inbounds'][1]['settings']['users'],
        'decryption': '$XDNS_VLESS_DECRYPTION'
    },
    'streamSettings': {
        'network': 'kcp',
        'kcpSettings': {
            'mtu': $xdns_server_mtu,
            'tti': 100,
            'uplinkCapacity': 0,
            'downlinkCapacity': 0,
            'congestion': True
        },
        'finalmask': {
            # Xray >= v26.9.30 finalmask: server side uses 'domains' as an
            # array of {'names': [...]} objects (XTLS/Xray-core#6718, #7090).
            # The older bare-string form ['x.example.com'] makes xray refuse to
            # start on v26.9.30+ (and this object form fails on <= v26.9.9).
            'udp': [{'type': 'xdns', 'settings': {'domains': [{'names': ['$xdns_domain']}]}}]
        }
    }
}
config['inbounds'].append(xdns_inbound)
# No special routing rule needed for XDNS — traffic falls through to:
# 1. IPv6 blackhole (blocks IPv6)
# 2. Catch-all direct (handles IPv4)
with open('/configs/xray/config.json', 'w') as f:
    json.dump(config, f, indent=2)
" && log_info "XDNS inbound added to Xray config" || log_error "Failed to add XDNS inbound"
    fi

    log_info "Xray configuration written to /configs/xray/config.json"
fi

# -----------------------------------------------------------------------------
# Generate telemt config (if enabled)
# -----------------------------------------------------------------------------
if [[ "${ENABLE_TELEMT:-true}" == "true" ]]; then
    telemt_write_config
fi

# -----------------------------------------------------------------------------
# Generate sing-box config (only if TLS protocols are enabled)
# -----------------------------------------------------------------------------
singbox_needed=false
[[ "${ENABLE_REALITY:-true}" == "true" ]] && singbox_needed=true
[[ "${ENABLE_TROJAN:-true}" == "true" ]] && singbox_needed=true
[[ "${ENABLE_ANYTLS:-false}" == "true" ]] && singbox_needed=true
[[ "${ENABLE_HYSTERIA2:-true}" == "true" ]] && singbox_needed=true
[[ "${ENABLE_SS:-true}" == "true" ]] && singbox_needed=true
[[ "${ENABLE_SNELL:-true}" == "true" ]] && singbox_needed=true

if [[ "$singbox_needed" == "true" ]]; then
    log_info "Generating sing-box configuration (using existing keys)..."

    # Re-load the authoritative generated secrets from state right before the
    # render. docker-compose injects these (REALITY_SHORT_ID, CLASH_API_SECRET,
    # CDN_WS_PATH, ...) from .env into this container; since they live in state,
    # the injected values are usually empty and would shadow the real ones —
    # rendering e.g. an empty short_id that silently rejects EVERY Reality
    # client. State wins. (Uniform re-source; PR #152 covered only reality.)
    load_state_secrets

    export REALITY_USERS_JSON
    export TROJAN_USERS_JSON
    export ANYTLS_USERS_JSON="${ANYTLS_USERS_JSON:-[]}"
    export PORT_ANYTLS="${PORT_ANYTLS:-8445}"
    export HYSTERIA2_USERS_JSON
    export VLESS_WS_USERS_JSON
    export SHADOWSOCKS_USERS_JSON="${SHADOWSOCKS_USERS_JSON:-[]}"
    export SS_SERVER_PSK="${SS_SERVER_PSK:-}"
    export SS_METHOD
    export PORT_SS
    export SNELL_SERVER_PSK="${SNELL_SERVER_PSK:-}"
    export PORT_SNELL="${PORT_SNELL:-8389}"
    export SNELL_OBFS="${SNELL_OBFS:-http}"
    export REALITY_PRIVATE_KEY
    export REALITY_SHORT_ID
    export REALITY_TARGET_HOST
    export REALITY_TARGET_PORT
    export REALITY_SERVER_NAME="$REALITY_TARGET_HOST"
    export CLASH_API_SECRET
    export HYSTERIA2_OBFS_PASSWORD
    export CDN_WS_PATH
    export CDN_TRANSPORT
    export LOG_LEVEL="${LOG_LEVEL:-info}"

    # Hysteria2 obfuscation type. Default salamander (universal client support).
    # gecko (sing-box >=1.14 / hysteria >=2.9.2) fragments the QUIC handshake and
    # resists Iran/CN/RU DPI better, but the client's app core must support it,
    # so it is opt-in until client support is broad. See docs/devdocs.
    export HYSTERIA2_OBFS_TYPE="${HYSTERIA2_OBFS_TYPE:-salamander}"

    envsubst < /configs/sing-box/config.json.template > /configs/sing-box/config.json

    # Remove disabled protocol inbounds from the generated config
    config_file="/configs/sing-box/config.json"
    if [[ "${ENABLE_TROJAN:-true}" != "true" ]]; then
        jq 'del(.inbounds[] | select(.tag == "trojan-tls-in"))' "$config_file" > "${config_file}.tmp" && mv -f "${config_file}.tmp" "$config_file"
        log_info "  Removed Trojan inbound (disabled)"
    fi
    if [[ "${ENABLE_ANYTLS:-false}" != "true" ]]; then
        jq 'del(.inbounds[] | select(.tag == "anytls-in"))' "$config_file" > "${config_file}.tmp" && mv -f "${config_file}.tmp" "$config_file"
        log_info "  Removed AnyTLS inbound (disabled)"
    fi
    if [[ "${ENABLE_HYSTERIA2:-true}" != "true" ]]; then
        jq 'del(.inbounds[] | select(.tag == "hysteria2-in"))' "$config_file" > "${config_file}.tmp" && mv -f "${config_file}.tmp" "$config_file"
        log_info "  Removed Hysteria2 inbound (disabled)"
    fi
    if [[ -z "${CDN_DOMAIN:-}" ]]; then
        jq 'del(.inbounds[] | select(.tag == "vless-ws-in"))' "$config_file" > "${config_file}.tmp" && mv -f "${config_file}.tmp" "$config_file"
        log_info "  Removed CDN VLESS inbound (no CDN domain)"
    fi
    if [[ "${ENABLE_REALITY:-true}" != "true" ]]; then
        jq 'del(.inbounds[] | select(.tag == "vless-reality-in"))' "$config_file" > "${config_file}.tmp" && mv -f "${config_file}.tmp" "$config_file"
        log_info "  Removed Reality inbound (disabled)"
    fi
    if [[ "${ENABLE_SS:-true}" != "true" ]]; then
        jq 'del(.inbounds[] | select(.tag == "shadowsocks-in"))' "$config_file" > "${config_file}.tmp" && mv -f "${config_file}.tmp" "$config_file"
        log_info "  Removed Shadowsocks inbound (disabled)"
    fi
    if [[ "${ENABLE_SNELL:-true}" != "true" ]]; then
        jq 'del(.inbounds[] | select(.tag == "snell-in"))' "$config_file" > "${config_file}.tmp" && mv -f "${config_file}.tmp" "$config_file"
        log_info "  Removed Snell inbound (disabled)"
    fi

    # No server IPv6: re-resolve sniffed domains preferring IPv4 so proxied
    # traffic doesn't try to dial AAAA targets the host can't route (the
    # "network is unreachable" log spam + wasted dial per connection). Only when
    # SERVER_IPV6 is empty — dual-stack servers keep their native behaviour.
    # `prefer_ipv4` still falls back to IPv6, so it can't strand a destination.
    # Inserted right after the DNS-hijack rule (needs the sniffed domain first).
    if [[ -z "${SERVER_IPV6:-}" ]]; then
        jq '
          (.route.rules | map(.action == "hijack-dns") | index(true)) as $i
          | .route.rules |= (if $i == null
              then . + [{"action":"resolve","strategy":"prefer_ipv4"}]
              else .[0:$i+1] + [{"action":"resolve","strategy":"prefer_ipv4"}] + .[$i+1:] end)
        ' "$config_file" > "${config_file}.tmp" && mv -f "${config_file}.tmp" "$config_file"
        log_info "  No server IPv6 — added prefer_ipv4 resolve rule (silences IPv6 dial failures)"
    fi

    assert_reality_in_render /configs/sing-box/config.json
    log_info "sing-box configuration written to /configs/sing-box/config.json"
else
    log_info "sing-box not needed (no TLS protocols enabled)"
fi

# -----------------------------------------------------------------------------
# Reconcile ALL users into the freshly-regenerated proxy configs.
# The envsubst regens above rebuild sing-box/xray from templates, dropping the
# per-user entries that `moav user add` inserts incrementally — so re-add every
# user from state (with their STORED credentials) or an update orphans them.
# Idempotent: skips users already present. (lib/sync.sh)
#
# Force-mirror host state (/host-state, where `moav user add` writes) into the
# volume FIRST: the import loop above skips dirs that already exist, so a
# stale/partial volume dir (e.g. missing credentials.env from an aborted run)
# is never repaired — and the reconcile would then skip that user for lack of
# creds, re-orphaning them on every bootstrap. Host state is authoritative.
# (mirrors what `moav regenerate-users` does)
# -----------------------------------------------------------------------------
# Delegated to lib/provision.sh — the SAME implementation `moav regenerate-users`
# calls, so the two can no longer drift. It mirrors host state, materializes a
# bundle for every user that has credentials (healing any user in state that
# never got one), then reconciles. Every step is individually guarded, so it
# behaves identically under bootstrap's `set -euo pipefail` and in the regenerate
# path's non-`set -e` shell — the divergence behind the silent mid-reconcile
# abort. Not `force`: existing bundle artifacts are left alone here.
provision_all_users "" "/configs/sing-box/config.json" "/configs/xray/config.json" "$STATE_DIR/users"

# -----------------------------------------------------------------------------
# Fix permissions on generated configs. The admin app runs as uid 2000 (the old
# `0:1000` chown targeted a gid the admin user never had — world-read was doing
# all the work). Strip world bits from the sensitive trees; configs/monitoring
# keeps world-read because grafana (uid 472) and prometheus (65534) read it.
# -----------------------------------------------------------------------------
chown -R "$ADMIN_UID:$ADMIN_GID" /outputs/ 2>/dev/null || true
# configs owner stays root: cap_drop-ALL containers without DAC_OVERRIDE
# (wireguard, amneziawg, telemt, xray) read their config as owner root.
chown -R "0:$ADMIN_GID" /configs/ 2>/dev/null || true
chmod -R ug+rwX /configs/ /outputs/ 2>/dev/null || true
chmod -R o-rwx /outputs/ 2>/dev/null || true
# wireguard/amneziawg: container-root consumers, fully locked. The other four
# run non-root daemons that must keep world-read; only world-write is stripped.
# `|| true`: a missing dir fails the && list, fatal under set -e
for _d in wireguard amneziawg; do
    [[ -d "/configs/$_d" ]] && chmod -R o-rwx "/configs/$_d" 2>/dev/null || true
done
# Lantern: keys and certificates read-only for the admin group (the pass above
# made them group-writable), the roster and the rendered config writable, and
# no world bits on any of them. Only its generated files: the tracked template
# beside them stays readable.
lantern_secure_files /configs/lantern
for _d in sing-box xray trusttunnel telemt; do
    [[ -d "/configs/$_d" ]] && chmod -R o+rX,o-w "/configs/$_d" 2>/dev/null || true
done

# state/keys is deliberately NOT part of the g+r pass above: the admin container
# must read /configs and /outputs, but nothing needs group or world read on the
# server's private key material. Tighten it here — this covers files just
# generated AND repairs installs created before this landed.
secure_state_keys "$STATE_DIR/keys"

# -----------------------------------------------------------------------------
# Mark as bootstrapped
# -----------------------------------------------------------------------------
date -u +%Y-%m-%dT%H:%M:%SZ > "$STATE_DIR/.bootstrapped"

log_info "Bootstrap complete!"
log_info "User bundles are in /outputs/bundles/"
log_info ""
log_info "Next steps:"
log_info "  1. Configure DNS records (see https://moav.sh/docs/DNS)"
log_info "  2. Start the stack: docker compose up -d"
log_info "  3. Distribute user bundles to your contacts"
