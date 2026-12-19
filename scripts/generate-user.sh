#!/bin/bash
set -euo pipefail

# =============================================================================
# Generate user bundle with all client configurations
# Usage: generate-user.sh <user_id>
# =============================================================================

source /app/lib/common.sh
source /app/lib/keys.sh
source /app/lib/wireguard.sh
source /app/lib/amneziawg.sh
source /app/lib/dnstt.sh
source /app/lib/slipstream.sh
source /app/lib/masterdns.sh
source /app/lib/gooserelay.sh
source /app/lib/telemt.sh
source /app/lib/sing-box.sh
source /app/lib/moav-bundle.sh
source /app/lib/trusttunnel.sh
source /app/lib/xray.sh
source /app/lib/lantern.sh
source /app/lib/bundle-readme.sh

# Default state directory if not set
STATE_DIR="${STATE_DIR:-/state}"

USER_ID="${1:-}"
FORCE_REGENERATE="${2:-false}"  # Pass "force" to overwrite existing configs

if [[ -z "$USER_ID" ]]; then
    log_error "Usage: generate-user.sh <user_id> [force]"
    exit 1
fi

# Track whether any new config was generated (for README.html regeneration)
BUNDLE_CHANGED=false

# Load user credentials
USER_CREDS_FILE="$STATE_DIR/users/$USER_ID/credentials.env"
if [[ ! -f "$USER_CREDS_FILE" ]]; then
    log_error "User credentials not found: $USER_CREDS_FILE"
    exit 1
fi

# A corrupt credentials.env (bash-unparseable) must not abort with an opaque
# error, and a partial/malformed one must not silently emit broken bundles.
if ! source "$USER_CREDS_FILE" 2>/dev/null; then
    log_error "credentials.env for '$USER_ID' failed to parse (corrupt): $USER_CREDS_FILE"
    log_error "Remove it and re-run 'moav user add $USER_ID' to regenerate."
    exit 1
fi
if ! creds_valid "${USER_UUID:-}" "${USER_PASSWORD:-}"; then
    log_error "credentials.env for '$USER_ID' is malformed — USER_UUID/USER_PASSWORD missing or invalid: $USER_CREDS_FILE"
    log_error "Remove it and re-run 'moav user add $USER_ID' to regenerate."
    exit 1
fi

# Load Reality keys whenever they exist. Deliberately NOT gated on
# ENABLE_REALITY: XHTTP is VLESS+Reality-over-xhttp and needs the same keys, and
# ENABLE_XHTTP defaults to true. Gating the source on ENABLE_REALITY meant
# ENABLE_REALITY=false left REALITY_PUBLIC_KEY unset while the XHTTP bundle still
# read it, so every user failed to regenerate.
if [[ -f "$STATE_DIR/keys/reality.env" ]]; then
    source "$STATE_DIR/keys/reality.env"
fi

# Same for the Hysteria2 obfuscation password.
if [[ -f "$STATE_DIR/keys/clash-api.env" ]]; then
    source "$STATE_DIR/keys/clash-api.env"
fi

# XDNS VLESS Encryption key — the bundle's xdns configs read XDNS_VLESS_ENCRYPTION
# (Xray >= 26.9 requires the VLESS layer to carry encryption; see lib/xray.sh).
if [[ -f "$STATE_DIR/keys/xdns.env" ]]; then
    source "$STATE_DIR/keys/xdns.env"
fi

# Fail with a remediation hint rather than an opaque "unbound variable" when a
# protocol is switched on but bootstrap never generated its key material.
require_keys() {
    local why="$1"; shift
    local missing=() v
    for v in "$@"; do [[ -n "${!v:-}" ]] || missing+=("$v"); done
    if (( ${#missing[@]} )); then
        log_error "$why needs ${missing[*]}, which is not in $STATE_DIR/keys/."
        log_error "Run 'moav bootstrap' to generate the missing key material, then retry."
        exit 1
    fi
}
if [[ "${ENABLE_REALITY:-true}" == "true" || "${ENABLE_XHTTP:-true}" == "true" ]]; then
    require_keys "Reality/XHTTP" REALITY_PUBLIC_KEY REALITY_SHORT_ID
fi
if [[ "${ENABLE_HYSTERIA2:-true}" == "true" ]]; then
    require_keys "Hysteria2" HYSTERIA2_OBFS_PASSWORD
fi

# Create output directory
OUTPUT_DIR="/outputs/bundles/$USER_ID"
ensure_dir "$OUTPUT_DIR"

# `force` (what `moav regenerate-users` passes) rebuilds the bundle from the
# current .env, so a protocol that is switched off has to leave it. Every block
# below writes a protocol's files while its flag is on and hands the same files
# here when it is off. The guide and subscription.txt are rendered from the
# files in the bundle, so they drop the protocol with them. Without `force`
# nothing is removed.
remove_disabled() {  # <protocol> <file>...
    local proto="$1" f; shift
    [[ "$FORCE_REGENERATE" == "force" ]] || return 0
    for f in "$@"; do
        [[ -e "$f" ]] || continue   # also an unmatched glob, which stays literal
        rm -f "$f"
        BUNDLE_CHANGED=true
        log_info "  - removing $f (protocol $proto disabled)"
    done
}

# Parse Reality target (only if Reality is enabled)
if [[ "${ENABLE_REALITY:-true}" == "true" ]]; then
    REALITY_TARGET_HOST=$(echo "${REALITY_TARGET:-dl.google.com:443}" | cut -d: -f1)
    REALITY_TARGET_PORT=$(echo "${REALITY_TARGET:-dl.google.com:443}" | cut -d: -f2)
fi

log_info "Generating bundle for $USER_ID..."

# -----------------------------------------------------------------------------
# Generate Reality (VLESS) client config (sing-box 1.12+ format)
# -----------------------------------------------------------------------------
if [[ "${ENABLE_REALITY:-true}" == "true" ]]; then
  if [[ -f "$OUTPUT_DIR/reality.txt" ]] && [[ "$FORCE_REGENERATE" != "force" ]]; then
    log_info "  - Reality config exists, skipping (use 'force' to regenerate)"
  else
    BUNDLE_CHANGED=true
    cat > "$OUTPUT_DIR/reality-singbox.json" <<EOF
{
  "log": {"level": "info"},
  "inbounds": [
    {"type": "tun", "tag": "tun-in", "address": ["172.19.0.1/30"], "auto_route": true, "strict_route": true}
  ],
  "outbounds": [
    {
      "type": "vless",
      "tag": "proxy",
      "server": "${SERVER_IP}",
      "server_port": 443,
      "uuid": "${USER_UUID}",
      "flow": "xtls-rprx-vision",
      "tls": {
        "enabled": true,
        "server_name": "${REALITY_TARGET_HOST}",
        "utls": {"enabled": true, "fingerprint": "random"},
        "reality": {
          "enabled": true,
          "public_key": "${REALITY_PUBLIC_KEY}",
          "short_id": "${REALITY_SHORT_ID}"
        },
        "record_fragment": true
      }
    }
  ],
  "route": {
    "auto_detect_interface": true,
    "final": "proxy"
  }
}
EOF

    # Generate v2rayN/NekoBox compatible link (IPv4)
    REALITY_LINK=$(singbox_reality_link "$USER_ID" "$SERVER_IP")
    echo "$REALITY_LINK" > "$OUTPUT_DIR/reality.txt"

    # Generate QR code
    qrencode -o "$OUTPUT_DIR/reality-qr.png" -s 6 "$REALITY_LINK" 2>/dev/null || true

    # Generate IPv6 link if available
    if [[ -n "${SERVER_IPV6:-}" ]]; then
        REALITY_LINK_V6=$(singbox_reality_link "IPv6-${USER_ID}" "[${SERVER_IPV6}]")
        echo "$REALITY_LINK_V6" > "$OUTPUT_DIR/reality-ipv6.txt"
        qrencode -o "$OUTPUT_DIR/reality-ipv6-qr.png" -s 6 "$REALITY_LINK_V6" 2>/dev/null || true
    fi

    log_info "  - Reality config generated"
  fi
else
  remove_disabled Reality "$OUTPUT_DIR"/reality*
fi

# -----------------------------------------------------------------------------
# Generate Trojan client config (sing-box 1.12+ format)
# -----------------------------------------------------------------------------
if [[ "${ENABLE_TROJAN:-true}" == "true" ]]; then
  if [[ -f "$OUTPUT_DIR/trojan.txt" ]] && [[ "$FORCE_REGENERATE" != "force" ]]; then
    log_info "  - Trojan config exists, skipping"
  else
    BUNDLE_CHANGED=true
    cat > "$OUTPUT_DIR/trojan-singbox.json" <<EOF
{
  "log": {"level": "info"},
  "inbounds": [
    {"type": "tun", "tag": "tun-in", "address": ["172.19.0.1/30"], "auto_route": true, "strict_route": true}
  ],
  "outbounds": [
    {
      "type": "trojan",
      "tag": "proxy",
      "server": "${SERVER_IP}",
      "server_port": 8443,
      "password": "${USER_PASSWORD}",
      "tls": {
        "enabled": true,
        "server_name": "${DOMAIN}",
        "utls": {"enabled": true, "fingerprint": "random"},
        "record_fragment": true
      },
      "multiplex": {
        "enabled": true,
        "protocol": "h2mux",
        "max_connections": 2,
        "padding": true
      }
    }
  ],
  "route": {
    "auto_detect_interface": true,
    "final": "proxy"
  }
}
EOF

    # Generate Trojan URI (IPv4)
    TROJAN_LINK=$(singbox_trojan_link "$USER_ID" "$SERVER_IP")
    echo "$TROJAN_LINK" > "$OUTPUT_DIR/trojan.txt"
    qrencode -o "$OUTPUT_DIR/trojan-qr.png" -s 6 "$TROJAN_LINK" 2>/dev/null || true

    # Generate IPv6 link if available
    if [[ -n "${SERVER_IPV6:-}" ]]; then
        TROJAN_LINK_V6=$(singbox_trojan_link "IPv6-${USER_ID}" "[${SERVER_IPV6}]")
        echo "$TROJAN_LINK_V6" > "$OUTPUT_DIR/trojan-ipv6.txt"
        qrencode -o "$OUTPUT_DIR/trojan-ipv6-qr.png" -s 6 "$TROJAN_LINK_V6" 2>/dev/null || true
    fi

    log_info "  - Trojan config generated"
  fi
else
  remove_disabled Trojan "$OUTPUT_DIR"/trojan*
fi

# -----------------------------------------------------------------------------
# Generate AnyTLS client config (sing-box native, reuses Trojan TLS cert/domain)
# -----------------------------------------------------------------------------
if [[ "${ENABLE_ANYTLS:-false}" == "true" ]]; then
  if [[ -f "$OUTPUT_DIR/anytls.txt" ]] && [[ "$FORCE_REGENERATE" != "force" ]]; then
    log_info "  - AnyTLS config exists, skipping"
  else
    BUNDLE_CHANGED=true
    cat > "$OUTPUT_DIR/anytls-singbox.json" <<EOF
{
  "log": {"level": "info"},
  "inbounds": [
    {"type": "tun", "tag": "tun-in", "address": ["172.19.0.1/30"], "auto_route": true, "strict_route": true}
  ],
  "outbounds": [
    {
      "type": "anytls",
      "tag": "proxy",
      "server": "${SERVER_IP}",
      "server_port": ${PORT_ANYTLS:-8445},
      "password": "${USER_PASSWORD}",
      "tls": {
        "enabled": true,
        "server_name": "${DOMAIN}",
        "utls": {"enabled": true, "fingerprint": "random"}
      }
    }
  ],
  "route": {
    "auto_detect_interface": true,
    "final": "proxy"
  }
}
EOF

    # Generate AnyTLS URI (IPv4)
    ANYTLS_LINK=$(singbox_anytls_link "$USER_ID" "$SERVER_IP")
    echo "$ANYTLS_LINK" > "$OUTPUT_DIR/anytls.txt"
    qrencode -o "$OUTPUT_DIR/anytls-qr.png" -s 6 "$ANYTLS_LINK" 2>/dev/null || true

    # Generate IPv6 link if available
    if [[ -n "${SERVER_IPV6:-}" ]]; then
        ANYTLS_LINK_V6=$(singbox_anytls_link "IPv6-${USER_ID}" "[${SERVER_IPV6}]")
        echo "$ANYTLS_LINK_V6" > "$OUTPUT_DIR/anytls-ipv6.txt"
        qrencode -o "$OUTPUT_DIR/anytls-ipv6-qr.png" -s 6 "$ANYTLS_LINK_V6" 2>/dev/null || true
    fi

    log_info "  - AnyTLS config generated"
  fi
else
  remove_disabled AnyTLS "$OUTPUT_DIR"/anytls*
fi

# -----------------------------------------------------------------------------
# Generate Hysteria2 client config
# -----------------------------------------------------------------------------
if [[ "${ENABLE_HYSTERIA2:-true}" == "true" ]]; then
  if [[ -f "$OUTPUT_DIR/hysteria2.txt" ]] && [[ "$FORCE_REGENERATE" != "force" ]]; then
    log_info "  - Hysteria2 config exists, skipping"
  else
    BUNDLE_CHANGED=true
    cat > "$OUTPUT_DIR/hysteria2.yaml" <<EOF
server: ${SERVER_IP}:443
auth: ${USER_PASSWORD}

obfs:
  type: salamander
  salamander:
    password: ${HYSTERIA2_OBFS_PASSWORD}

tls:
  sni: ${DOMAIN}

socks5:
  listen: 127.0.0.1:1080

http:
  listen: 127.0.0.1:8080
EOF

    cat > "$OUTPUT_DIR/hysteria2-singbox.json" <<EOF
{
  "log": {"level": "info"},
  "inbounds": [
    {"type": "tun", "tag": "tun-in", "address": ["172.19.0.1/30"], "auto_route": true, "strict_route": true}
  ],
  "outbounds": [
    {
      "type": "hysteria2",
      "tag": "proxy",
      "server": "${SERVER_IP}",
      "server_port": 443,
      "password": "${USER_PASSWORD}",
      "obfs": {
        "type": "salamander",
        "password": "${HYSTERIA2_OBFS_PASSWORD}"
      },
      "tls": {
        "enabled": true,
        "server_name": "${DOMAIN}"
      }
    }
  ],
  "route": {
    "auto_detect_interface": true,
    "final": "proxy"
  }
}
EOF

    # Hysteria2 URI (IPv4) - includes obfs parameter
    HY2_LINK=$(singbox_hysteria2_link "$USER_ID" "$SERVER_IP")
    echo "$HY2_LINK" > "$OUTPUT_DIR/hysteria2.txt"
    qrencode -o "$OUTPUT_DIR/hysteria2-qr.png" -s 6 "$HY2_LINK" 2>/dev/null || true

    # Generate IPv6 link if available
    if [[ -n "${SERVER_IPV6:-}" ]]; then
        HY2_LINK_V6=$(singbox_hysteria2_link "IPv6-${USER_ID}" "[${SERVER_IPV6}]")
        echo "$HY2_LINK_V6" > "$OUTPUT_DIR/hysteria2-ipv6.txt"
        qrencode -o "$OUTPUT_DIR/hysteria2-ipv6-qr.png" -s 6 "$HY2_LINK_V6" 2>/dev/null || true
    fi

    log_info "  - Hysteria2 config generated (with obfuscation)"
  fi
else
  remove_disabled Hysteria2 "$OUTPUT_DIR"/hysteria2*
fi

# -----------------------------------------------------------------------------
# Generate Shadowsocks-2022 client config (sing-box compatible URI format)
# -----------------------------------------------------------------------------
if [[ "${ENABLE_SS:-true}" == "true" ]]; then
  if [[ -f "$OUTPUT_DIR/shadowsocks.txt" ]] && [[ "$FORCE_REGENERATE" != "force" ]]; then
    log_info "  - Shadowsocks config exists, skipping"
  else
    # Load per-user PSK + server PSK
    SS_USER_PSK=""
    if [[ -f "$STATE_DIR/users/$USER_ID/shadowsocks.env" ]]; then
        # shellcheck source=/dev/null
        source "$STATE_DIR/users/$USER_ID/shadowsocks.env"
    fi
    SS_SERVER_PSK_LOCAL="${SS_SERVER_PSK:-}"
    if [[ -z "$SS_SERVER_PSK_LOCAL" && -f "$STATE_DIR/keys/shadowsocks-server.psk" ]]; then
        SS_SERVER_PSK_LOCAL=$(cat "$STATE_DIR/keys/shadowsocks-server.psk")
    fi

    if [[ -z "$SS_USER_PSK" || -z "$SS_SERVER_PSK_LOCAL" ]]; then
        log_error "  - Shadowsocks PSK missing for $USER_ID, skipping"
    else
        BUNDLE_CHANGED=true
        SS_PORT="${PORT_SS:-8388}"
        SS_METHOD_LOCAL="${SS_METHOD:-2022-blake3-aes-128-gcm}"

        cat > "$OUTPUT_DIR/shadowsocks-singbox.json" <<EOF
{
  "log": {"level": "info"},
  "inbounds": [
    {"type": "tun", "tag": "tun-in", "address": ["172.19.0.1/30"], "auto_route": true, "strict_route": true}
  ],
  "outbounds": [
    {
      "type": "shadowsocks",
      "tag": "proxy",
      "server": "${SERVER_IP}",
      "server_port": ${SS_PORT},
      "method": "${SS_METHOD_LOCAL}",
      "password": "${SS_SERVER_PSK_LOCAL}:${SS_USER_PSK}",
      "multiplex": {
        "enabled": true,
        "protocol": "h2mux",
        "padding": true
      }
    }
  ],
  "route": {
    "auto_detect_interface": true,
    "final": "proxy"
  }
}
EOF

        # Build ss:// URI per SIP002 with SS-2022 multi-user encoding
        # Format: ss://BASE64URL_NOPAD(method:server_psk:user_psk)@host:port#tag
        SS_USERINFO=$(singbox_ss_userinfo "$SS_METHOD_LOCAL" "$SS_SERVER_PSK_LOCAL" "$SS_USER_PSK")
        SS_LINK=$(singbox_ss_link "$USER_ID" "$SERVER_IP" "$SS_USERINFO" "$SS_PORT")
        echo "$SS_LINK" > "$OUTPUT_DIR/shadowsocks.txt"
        qrencode -o "$OUTPUT_DIR/shadowsocks-qr.png" -s 6 "$SS_LINK" 2>/dev/null || true

        if [[ -n "${SERVER_IPV6:-}" ]]; then
            SS_LINK_V6=$(singbox_ss_link "IPv6-${USER_ID}" "[${SERVER_IPV6}]" "$SS_USERINFO" "$SS_PORT")
            echo "$SS_LINK_V6" > "$OUTPUT_DIR/shadowsocks-ipv6.txt"
            qrencode -o "$OUTPUT_DIR/shadowsocks-ipv6-qr.png" -s 6 "$SS_LINK_V6" 2>/dev/null || true
        fi

        log_info "  - Shadowsocks-2022 config generated"
    fi
  fi
else
  remove_disabled Shadowsocks "$OUTPUT_DIR"/shadowsocks*
fi

# -----------------------------------------------------------------------------
# Generate Snell client config (SHARED-KEY: same config for every user; Snell is
# not per-user). No standard share-URI. Needs a Snell v5 client (Surge 5+, Stash,
# Mihomo/Clash.Meta; CMFA/FlClash on Android).
# -----------------------------------------------------------------------------
if [[ "${ENABLE_SNELL:-true}" == "true" ]]; then
  if [[ -f "$OUTPUT_DIR/snell.txt" ]] && [[ "$FORCE_REGENERATE" != "force" ]]; then
    log_info "  - Snell config exists, skipping"
  else
    SNELL_PSK="${SNELL_SERVER_PSK:-}"
    if [[ -z "$SNELL_PSK" && -f "$STATE_DIR/keys/snell-server.psk" ]]; then
        SNELL_PSK=$(cat "$STATE_DIR/keys/snell-server.psk")
    fi
    if [[ -z "$SNELL_PSK" ]]; then
        log_error "  - Snell PSK missing, skipping"
    else
        BUNDLE_CHANGED=true
        SNELL_PORT="${PORT_SNELL:-8389}"
        SNELL_OBFS_LOCAL="${SNELL_OBFS:-http}"
        if [[ "$SNELL_OBFS_LOCAL" == "http" ]]; then
            SNELL_SURGE_LINE="MoaV-Snell = snell, $SERVER_IP, $SNELL_PORT, psk=$SNELL_PSK, version=5, obfs=http, obfs-host=www.bing.com"
            SNELL_CLASH_OBFS=$'\n  obfs-opts:\n    mode: http\n    host: www.bing.com'
        else
            SNELL_SURGE_LINE="MoaV-Snell = snell, $SERVER_IP, $SNELL_PORT, psk=$SNELL_PSK, version=5"
            SNELL_CLASH_OBFS=""
        fi
        cat > "$OUTPUT_DIR/snell.txt" <<EOF
# MoaV Snell (shared key) — needs a Snell v5 client: Surge 5+ / Stash (iOS),
# Mihomo/Clash.Meta, or CMFA / FlClash (Android). v2rayNG/Hiddify do NOT support Snell.
# --- Surge (add under [Proxy]) ---
$SNELL_SURGE_LINE

# --- Clash.Meta / Mihomo (add under proxies:) ---
- name: MoaV-Snell
  type: snell
  server: $SERVER_IP
  port: $SNELL_PORT
  psk: $SNELL_PSK
  version: 5$SNELL_CLASH_OBFS
EOF
        qrencode -o "$OUTPUT_DIR/snell-qr.png" -s 6 "$SNELL_SURGE_LINE" 2>/dev/null || true
        log_info "  - Snell config generated"
    fi
  fi
else
  remove_disabled Snell "$OUTPUT_DIR"/snell*
fi

# -----------------------------------------------------------------------------
# Generate CDN VLESS+WS client config (if CDN_DOMAIN is set)
# -----------------------------------------------------------------------------
# Construct CDN_DOMAIN from CDN_SUBDOMAIN + DOMAIN if not explicitly set
if ! cdn_enabled; then
    CDN_DOMAIN=""
elif [[ -z "${CDN_DOMAIN:-}" ]]; then
    if [[ -n "${CDN_SUBDOMAIN:-}" && -n "${DOMAIN:-}" ]]; then
        CDN_DOMAIN="${CDN_SUBDOMAIN}.${DOMAIN}"
    fi
fi

if [[ -n "${CDN_DOMAIN:-}" ]]; then
  if [[ -f "$OUTPUT_DIR/cdn-vless.txt" ]] && [[ "$FORCE_REGENERATE" != "force" ]]; then
    log_info "  - CDN VLESS config exists, skipping"
  else
    BUNDLE_CHANGED=true
    CDN_WS_PATH="${CDN_WS_PATH:-/ws}"
    CDN_TRANSPORT="${CDN_TRANSPORT:-ws}"
    CDN_SNI="${CDN_SNI:-${DOMAIN:-${CDN_DOMAIN}}}"
    CDN_ADDRESS="${CDN_ADDRESS:-${CDN_DOMAIN}}"

    cat > "$OUTPUT_DIR/cdn-vless-singbox.json" <<EOF
{
  "log": {"level": "info"},
  "inbounds": [
    {"type": "tun", "tag": "tun-in", "address": ["172.19.0.1/30"], "auto_route": true, "strict_route": true}
  ],
  "outbounds": [
    {
      "type": "vless",
      "tag": "proxy",
      "server": "${CDN_ADDRESS}",
      "server_port": 443,
      "uuid": "${USER_UUID}",
      "tls": {
        "enabled": true,
        "server_name": "${CDN_SNI}",
        "utls": {"enabled": true, "fingerprint": "random"},
        "alpn": ["http/1.1"]
      },
      "transport": {
        "type": "${CDN_TRANSPORT}",
        "path": "${CDN_WS_PATH}",
        "headers": {"Host": "${CDN_DOMAIN}"}
      },
      "multiplex": {
        "enabled": true,
        "protocol": "h2mux",
        "max_connections": 2,
        "padding": true
      }
    }
  ],
  "route": {
    "auto_detect_interface": true,
    "final": "proxy"
  }
}
EOF

    CDN_LINK=$(singbox_cdn_link "$USER_ID")
    echo "$CDN_LINK" > "$OUTPUT_DIR/cdn-vless.txt"
    qrencode -o "$OUTPUT_DIR/cdn-vless-qr.png" -s 6 "$CDN_LINK" 2>/dev/null || true

    log_info "  - CDN VLESS config generated (transport: $CDN_TRANSPORT, domain: $CDN_DOMAIN)"
  fi
else
  remove_disabled CDN "$OUTPUT_DIR"/cdn-vless*
fi

# -----------------------------------------------------------------------------
# Generate TrustTunnel client config (if enabled)
# -----------------------------------------------------------------------------
if [[ "${ENABLE_TRUSTTUNNEL:-true}" == "true" ]]; then
  if [[ -f "$OUTPUT_DIR/trusttunnel.toml" ]] && [[ "$FORCE_REGENERATE" != "force" ]]; then
    log_info "  - TrustTunnel config exists, skipping"
  else
    BUNDLE_CHANGED=true
    # Canonical client bundle (lib/trusttunnel.sh): trusttunnel.toml + .json
    trusttunnel_write_client_bundle "$OUTPUT_DIR" "$USER_ID" "$USER_PASSWORD"

    log_info "  - TrustTunnel config generated"
  fi
else
  remove_disabled TrustTunnel "$OUTPUT_DIR"/trusttunnel*
fi

# -----------------------------------------------------------------------------
# Generate XHTTP (Xray-core) client config (if enabled)
# -----------------------------------------------------------------------------
if [[ "${ENABLE_XHTTP:-true}" == "true" ]]; then
  if [[ -f "$OUTPUT_DIR/xhttp-vless.txt" ]] && [[ "$FORCE_REGENERATE" != "force" ]]; then
    log_info "  - XHTTP config exists, skipping"
  else
    BUNDLE_CHANGED=true
    xray_write_xhttp_bundle "$OUTPUT_DIR" "$USER_ID"
    log_info "  - XHTTP config generated"
  fi
else
  remove_disabled XHTTP "$OUTPUT_DIR"/xhttp*
fi

# -----------------------------------------------------------------------------
# Generate WireGuard config (if enabled)
# -----------------------------------------------------------------------------
if [[ "${ENABLE_WIREGUARD:-true}" == "true" ]]; then
    # Always add peer to server config (wireguard_add_peer has its own guard).
    # It now allocates the next free octet by scanning wg0.conf, so no peer-count
    # is passed (the old count+1 collided with revoked-user gaps).
    # rc=2 => the server has a peer for this user but state has no key
    # material; the private key is unrecoverable, so DON'T re-render the
    # client config from bogus state — that would hand them credentials the
    # server does not know. Leave their working bundle exactly as it is.
    _peer_rc=0; wireguard_add_peer "$USER_ID" || _peer_rc=$?
    if [[ "$_peer_rc" -eq 2 ]]; then
        log_warn "  - WireGuard left untouched for $USER_ID (no key material in state)"
    elif [[ -f "$OUTPUT_DIR/$(moav_wg_basename wg).conf" ]] && [[ "$FORCE_REGENERATE" != "force" ]]; then
        log_info "  - WireGuard config exists, skipping"
    else
        BUNDLE_CHANGED=true
        wireguard_generate_client_config "$USER_ID" "$OUTPUT_DIR"
        qrencode -o "$OUTPUT_DIR/wireguard-qr.png" -s 6 -r "$OUTPUT_DIR/$(moav_wg_basename wg).conf" 2>/dev/null || true
        if [[ -n "${SERVER_IPV6:-}" ]] && [[ -f "$OUTPUT_DIR/$(moav_wg_basename wg6).conf" ]]; then
            qrencode -o "$OUTPUT_DIR/wireguard-ipv6-qr.png" -s 6 -r "$OUTPUT_DIR/$(moav_wg_basename wg6).conf" 2>/dev/null || true
        fi
        log_info "  - WireGuard config generated (direct + wstunnel${SERVER_IPV6:+ + ipv6})"
    fi
else
    # The same names wireguard_generate_client_config writes, plus the QR codes.
    remove_disabled WireGuard "$OUTPUT_DIR/$(moav_wg_basename wg).conf" "$OUTPUT_DIR/$(moav_wg_basename wg6).conf" \
        "$OUTPUT_DIR/$(moav_wg_basename wgws).conf" "$OUTPUT_DIR"/wireguard*
fi

# -----------------------------------------------------------------------------
# Generate AmneziaWG config (if enabled)
# -----------------------------------------------------------------------------
if [[ "${ENABLE_AMNEZIAWG:-true}" == "true" ]]; then
    # Always add peer to server config (amneziawg_add_peer has its own guard).
    # It now allocates the next free octet by scanning awg0.conf, so no peer-count
    # is passed (the old count+1 collided with revoked-user gaps).
    # rc=2 => the server has a peer for this user but state has no key
    # material; the private key is unrecoverable, so DON'T re-render the
    # client config from bogus state — that would hand them credentials the
    # server does not know. Leave their working bundle exactly as it is.
    _peer_rc=0; amneziawg_add_peer "$USER_ID" || _peer_rc=$?
    if [[ "$_peer_rc" -eq 2 ]]; then
        log_warn "  - AmneziaWG left untouched for $USER_ID (no key material in state)"
    elif [[ -f "$OUTPUT_DIR/$(moav_wg_basename awg).conf" ]] && [[ "$FORCE_REGENERATE" != "force" ]]; then
        log_info "  - AmneziaWG config exists, skipping"
    else
        BUNDLE_CHANGED=true
        amneziawg_generate_client_config "$USER_ID" "$OUTPUT_DIR"
        qrencode -o "$OUTPUT_DIR/amneziawg-qr.png" -s 6 -r "$OUTPUT_DIR/$(moav_wg_basename awg).conf" 2>/dev/null || true
        if [[ -n "${SERVER_IPV6:-}" ]] && [[ -f "$OUTPUT_DIR/$(moav_wg_basename awg6).conf" ]]; then
            qrencode -o "$OUTPUT_DIR/amneziawg-ipv6-qr.png" -s 6 -r "$OUTPUT_DIR/$(moav_wg_basename awg6).conf" 2>/dev/null || true
        fi
        log_info "  - AmneziaWG config generated (obfuscated WireGuard${SERVER_IPV6:+ + ipv6})"
    fi
else
    remove_disabled AmneziaWG "$OUTPUT_DIR/$(moav_wg_basename awg).conf" "$OUTPUT_DIR/$(moav_wg_basename awg6).conf" \
        "$OUTPUT_DIR"/amneziawg*
fi

# -----------------------------------------------------------------------------
# Generate Slipstream instructions (if enabled)
# -----------------------------------------------------------------------------
if [[ "${ENABLE_SLIPSTREAM:-false}" == "true" ]]; then
    if [[ -f "$OUTPUT_DIR/slipstream-cert.pem" ]] && [[ "$FORCE_REGENERATE" != "force" ]]; then
        log_info "  - Slipstream instructions exist, skipping"
    else
        BUNDLE_CHANGED=true
        slipstream_generate_client_instructions "$USER_ID" "$OUTPUT_DIR"
        log_info "  - Slipstream instructions generated"
    fi
else
    remove_disabled Slipstream "$OUTPUT_DIR"/slipstream*
fi

# -----------------------------------------------------------------------------
# Generate MasterDNS instructions (if enabled) — MahsaNG v16 component
# -----------------------------------------------------------------------------
if [[ "${ENABLE_MASTERDNS:-true}" == "true" ]]; then
    if [[ -f "$OUTPUT_DIR/masterdns-client_config.toml" ]] && [[ "$FORCE_REGENERATE" != "force" ]]; then
        log_info "  - MasterDNS instructions exist, skipping"
    else
        BUNDLE_CHANGED=true
        masterdns_generate_client_instructions "$USER_ID" "$OUTPUT_DIR"
        log_info "  - MasterDNS instructions generated"
    fi
else
    remove_disabled MasterDNS "$OUTPUT_DIR"/masterdns*
fi

# -----------------------------------------------------------------------------
# Generate GooseRelay instructions (if enabled) — MahsaNG v16 component
# -----------------------------------------------------------------------------
if [[ "${ENABLE_GOOSERELAY:-false}" == "true" ]]; then
    if [[ -f "$OUTPUT_DIR/gooserelay-client_config.json" ]] && [[ "$FORCE_REGENERATE" != "force" ]]; then
        log_info "  - GooseRelay instructions exist, skipping"
    else
        BUNDLE_CHANGED=true
        gooserelay_generate_client_instructions "$USER_ID" "$OUTPUT_DIR"
        log_info "  - GooseRelay instructions generated"
    fi
else
    remove_disabled GooseRelay "$OUTPUT_DIR"/gooserelay*
fi

# -----------------------------------------------------------------------------
# Generate telemt (Telegram MTProxy) instructions (if enabled)
# -----------------------------------------------------------------------------
if [[ "${ENABLE_TELEMT:-true}" == "true" ]]; then
    if [[ ! -f "$STATE_DIR/users/$USER_ID/telemt.env" ]]; then
        # Donate-mode users are provisioned for a subset of protocols, so no
        # secret means "not this user" -- not a failure. Without this the
        # generator returns 1 and set -e loses the whole bundle over a protocol
        # the user was never meant to have.
        log_info "  - telemt: not provisioned for this user, skipping"
    elif [[ -f "$OUTPUT_DIR/telegram-proxy-link.txt" ]] && [[ "$FORCE_REGENERATE" != "force" ]]; then
        log_info "  - telemt config exists, skipping"
    else
        BUNDLE_CHANGED=true
        telemt_generate_client_instructions "$USER_ID" "$OUTPUT_DIR"
        log_info "  - telemt (Telegram MTProxy) config generated"
    fi
else
    remove_disabled telemt "$OUTPUT_DIR"/telegram-proxy*
fi

# -----------------------------------------------------------------------------
# Generate XDNS client configs (if enabled)
# -----------------------------------------------------------------------------
if [[ "${ENABLE_XDNS:-false}" == "true" ]] && [[ -n "${DOMAIN:-}" ]]; then
    if [[ -f "$OUTPUT_DIR/xdns-config.json" ]] && [[ -f "$OUTPUT_DIR/xdns-direct-config.json" ]] && [[ "$FORCE_REGENERATE" != "force" ]]; then
        log_info "  - XDNS config exists, skipping"
    else
        BUNDLE_CHANGED=true
        # Resolve the user UUID: credentials.env (sourced above) provides
        # USER_UUID on current installs; older installs kept it in uuid.env —
        # let that override when present, but don't blank it out when absent.
        _xdns_uuid="${USER_UUID:-}"
        if [[ -f "$STATE_DIR/users/$USER_ID/uuid.env" ]]; then
            source "$STATE_DIR/users/$USER_ID/uuid.env"
            _xdns_uuid="${USER_UUID:-$_xdns_uuid}"
        fi

        if [[ -n "$_xdns_uuid" ]]; then
            xray_write_xdns_bundle "$OUTPUT_DIR" "$USER_ID" "$_xdns_uuid"
            log_info "  - XDNS configs generated"
        fi
    fi
else
    remove_disabled XDNS "$OUTPUT_DIR"/xdns*
fi

# -----------------------------------------------------------------------------
# Generate the Lantern client config (if enabled): one lantern-box config that
# races all of this user's Lantern protocols. lib/lantern.sh derives the user's
# credentials from the server's master key, so nothing per-user is stored and a
# regenerate renders the same file.
# -----------------------------------------------------------------------------
if [[ "${ENABLE_LANTERN:-false}" == "true" ]]; then
    # Always (re)assert the user on the server side, like the WireGuard peers:
    # this is what heals a roster lost to a wipe or a failed add.
    if ! lantern_add_user "$USER_ID"; then
        log_warn "  - Lantern left out for $USER_ID (could not provision the user)"
    elif [[ -f "$OUTPUT_DIR/lantern.json" ]] && [[ "$FORCE_REGENERATE" != "force" ]]; then
        log_info "  - Lantern config exists, skipping"
    elif lantern_write_client_bundle "$OUTPUT_DIR" "$USER_ID"; then
        BUNDLE_CHANGED=true
        log_info "  - Lantern config generated (auto-failover across: $(lantern_protocols))"
    else
        log_warn "  - Lantern config could not be generated for $USER_ID"
    fi
else
    remove_disabled Lantern "$OUTPUT_DIR"/lantern*
fi

# -----------------------------------------------------------------------------
# Emit the compact moav:// bundle — one URL covering every enabled proxy
# protocol, alongside the legacy per-protocol URIs. moav-client expands + dedups
# it; other clients ignore the unknown scheme. See docs/MOAV_BUNDLE.md.
# -----------------------------------------------------------------------------
MOAV_BUNDLE=$(moav_bundle_link "$USER_ID" "$SERVER_IP")
if [[ -n "$MOAV_BUNDLE" ]]; then
    echo "$MOAV_BUNDLE" > "$OUTPUT_DIR/moav-bundle.txt"
    log_info "  - moav:// compact bundle generated"
elif [[ "$FORCE_REGENERATE" == "force" && -e "$OUTPUT_DIR/moav-bundle.txt" ]]; then
    # Nothing it can carry is enabled any more, and subscription.txt reads it.
    rm -f "$OUTPUT_DIR/moav-bundle.txt"
    log_info "  - removing $OUTPUT_DIR/moav-bundle.txt (every protocol of the moav:// bundle is disabled)"
fi

# -----------------------------------------------------------------------------
# Generate README.html from template (shared renderer — lib/bundle-readme.sh)
# -----------------------------------------------------------------------------
TEMPLATE_FILE="/templates/client-guide-template.html"
OUTPUT_HTML="$OUTPUT_DIR/README.html"

# Regenerate README.html if: bundle changed, doesn't exist, or template is newer
if [[ -f "$OUTPUT_HTML" ]] && [[ "$BUNDLE_CHANGED" == "false" ]] && [[ "$FORCE_REGENERATE" != "force" ]] && [[ ! "$TEMPLATE_FILE" -nt "$OUTPUT_HTML" ]]; then
    log_info "  - README.html exists and no new configs, skipping"
else
    # DNSTT public key source is context-specific (state volume in the container).
    DNSTT_PUBKEY=$(cat "$STATE_DIR/keys/dnstt-server.pub.hex" 2>/dev/null || echo "")
    if [[ "${ENABLE_DNSTT:-true}" == "true" && -n "$DNSTT_PUBKEY" ]]; then
        dnstt_write_client_pubkey "$OUTPUT_DIR" "$DNSTT_PUBKEY" || true
    else
        DNSTT_PUBKEY=""
    fi
    [[ "${ENABLE_DNSTT:-true}" == "true" ]] || remove_disabled dnstt "$OUTPUT_DIR"/dnstt*
    render_bundle_readme "$USER_ID" "$OUTPUT_DIR" "$TEMPLATE_FILE" "container"
fi

log_info "Bundle generated at $OUTPUT_DIR"
