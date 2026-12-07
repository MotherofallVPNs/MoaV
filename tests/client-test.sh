#!/bin/bash
# =============================================================================
# MoaV Client - Test Mode
# Tests connectivity to all services for a given user bundle
# =============================================================================

set -euo pipefail

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

# Test configuration
# curl -4: curl 8.23 (Alpine 3.24) hands the SOCKS proxy an IPv6 literal when
# --socks5 resolves locally; servers without IPv6 egress then fail every probe.
TEST_URL="${TEST_URL:-https://www.google.com/generate_204}"
TEST_TIMEOUT="${TEST_TIMEOUT:-10}"
TEMP_DIR="/tmp/moav-test-$$"

# Requires bash >= 4: this script uses associative arrays (declare -A) for the
# per-protocol results, exactly like moav.sh's own guard. On macOS's bash 3.2 it
# used to die at the first `declare -A` with "invalid option" and then EXIT 0 --
# a crashed run reporting success. Fail loudly and distinctly (2 = could not
# run, not "all protocols fine").
if [[ -z "${BASH_VERSINFO:-}" ]] || (( BASH_VERSINFO[0] < 4 )); then
    echo "moav test requires bash 4.0 or newer (found ${BASH_VERSION:-unknown})." >&2
    echo "macOS ships bash 3.2; run it on the server, or: brew install bash" >&2
    exit 2
fi

# Results storage
declare -A RESULTS
declare -A DETAILS

# =============================================================================
# Logging
# =============================================================================

log_info() { echo -e "${BLUE}[INFO]${NC} $1" >&2; }
log_success() { echo -e "${GREEN}[OK]${NC} $1" >&2; }
log_warn() { echo -e "${YELLOW}[WARN]${NC} $1" >&2; }
log_error() { echo -e "${RED}[ERROR]${NC} $1" >&2; }
log_debug() { [[ "${VERBOSE:-false}" == "true" ]] && echo -e "${CYAN}[DEBUG]${NC} $1" >&2 || true; }

# =============================================================================
# Utility Functions
# =============================================================================

cleanup() {
    log_debug "Cleaning up..."
    jobs -p | xargs -r kill 2>/dev/null || true
    rm -rf "$TEMP_DIR"
}
trap cleanup EXIT

setup() {
    mkdir -p "$TEMP_DIR"
}

# Portable URL parameter extraction (no grep -P)
extract_param() {
    local uri="$1"
    local param="$2"
    echo "$uri" | sed -n "s/.*[?&]${param}=\([^&#]*\).*/\1/p" | head -1
}

# Extract value before @ in URI
extract_auth() {
    local uri="$1"
    local protocol="$2"
    echo "$uri" | sed -n "s|${protocol}://\([^@]*\)@.*|\1|p" | head -1
}

# Extract host from URI (between @ and :port or ?)
# Handles both IPv4 (server:port) and IPv6 ([addr]:port)
extract_host() {
    local uri="$1"
    # Check for IPv6 (brackets after @)
    if echo "$uri" | grep -q '@\['; then
        # IPv6: extract [address] including brackets, then remove brackets for sing-box
        echo "$uri" | sed -n 's|.*@\(\[[^]]*\]\):.*|\1|p' | head -1 | tr -d '[]'
    else
        # IPv4: extract until colon
        echo "$uri" | sed -n 's|.*@\([^:]*\):.*|\1|p' | head -1
    fi
}

# Extract port from URI
# Handles both IPv4 (server:port) and IPv6 ([addr]:port)
extract_port() {
    local uri="$1"
    # Check for IPv6 (brackets) - port comes after ]:
    if echo "$uri" | grep -q '@\['; then
        echo "$uri" | sed -n 's|.*\]:\([0-9]*\)[?#].*|\1|p' | head -1
    else
        # IPv4 - port comes after host:
        echo "$uri" | sed -n 's|.*:\([0-9]*\)[?#].*|\1|p' | head -1
    fi
}

# =============================================================================
# Test Functions
# =============================================================================

# Test Reality (VLESS) protocol
test_reality() {
    log_info "Testing Reality (VLESS)..."

    local config_file=""
    local result="skip"
    local detail=""
    local is_ipv6=false

    # Find Reality config - prefer IPv4 over IPv6
    # First try non-ipv6 configs
    for f in "$CONFIG_DIR"/reality.txt "$CONFIG_DIR"/reality.json; do
        [[ -f "$f" ]] && config_file="$f" && break
    done
    # Fall back to any reality config (including ipv6)
    if [[ -z "$config_file" ]]; then
        for f in "$CONFIG_DIR"/reality*.txt "$CONFIG_DIR"/reality*.json; do
            [[ -f "$f" ]] && config_file="$f" && break
        done
    fi
    # Check if this is an IPv6 config
    [[ "$config_file" == *ipv6* ]] && is_ipv6=true

    if [[ -z "$config_file" ]]; then
        detail="No Reality config found in bundle"
        log_warn "$detail"
        log_debug "Searched in: $CONFIG_DIR for reality*.txt, reality*.json"
        log_debug "Available files: $(ls -1 "$CONFIG_DIR" 2>/dev/null | tr '\n' ' ')"
        RESULTS[reality]="skip"
        DETAILS[reality]="$detail"
        return
    fi

    log_debug "Using config: $config_file"
    log_debug "Config content: $(cat "$config_file" | head -1 | cut -c1-80)..."

    local client_config="$TEMP_DIR/reality-client.json"

    if [[ "$config_file" == *.txt ]]; then
        local uri=$(cat "$config_file" | tr -d '\n\r')

        # Parse VLESS URI using portable methods
        local uuid=$(extract_auth "$uri" "vless")
        local server=$(extract_host "$uri")
        local port=$(extract_port "$uri")
        local sni=$(extract_param "$uri" "sni")
        local pbk=$(extract_param "$uri" "pbk")
        local sid=$(extract_param "$uri" "sid")
        local fp=$(extract_param "$uri" "fp")

        [[ -z "$fp" ]] && fp="chrome"
        [[ -z "$port" ]] && port="443"

        # Ensure port is numeric
        port=$(echo "$port" | tr -cd '0-9')
        [[ -z "$port" ]] && port="443"

        log_debug "Parsed: server=$server port=$port uuid=$uuid sni=$sni"
        log_debug "Reality params: pbk=$pbk sid=$sid fp=$fp"

        # Validate required fields
        if [[ -z "$server" ]] || [[ -z "$uuid" ]] || [[ -z "$sni" ]] || [[ -z "$pbk" ]]; then
            detail="Failed to parse Reality URI (missing required fields). Run with -v for details."
            log_error "$detail"
            log_error "server='$server' uuid='${uuid:0:8}...' sni='$sni' pbk='${pbk:0:10}...'"
            RESULTS[reality]="fail"
            DETAILS[reality]="$detail"
            return
        fi

        # Generate sing-box 1.12+ compatible config
        cat > "$client_config" << EOF
{
  "log": {"level": "error"},
  "inbounds": [
    {"type": "socks", "listen": "127.0.0.1", "listen_port": 10800}
  ],
  "outbounds": [
    {
      "type": "vless",
      "tag": "proxy",
      "server": "$server",
      "server_port": $port,
      "uuid": "$uuid",
      "flow": "xtls-rprx-vision",
      "tls": {
        "enabled": true,
        "server_name": "$sni",
        "utls": {"enabled": true, "fingerprint": "$fp"},
        "reality": {
          "enabled": true,
          "public_key": "$pbk",
          "short_id": "$sid"
        }
      }
    }
  ],
  "route": {
    "final": "proxy"
  }
}
EOF
    else
        # JSON config - wrap with inbounds
        jq '. + {
          "log": {"level": "error"},
          "inbounds": [{"type": "socks", "listen": "127.0.0.1", "listen_port": 10800}],
          "route": {"final": "proxy"}
        }' "$config_file" > "$client_config" 2>/dev/null || {
            detail="Failed to parse JSON config"
            log_error "$detail"
            RESULTS[reality]="fail"
            DETAILS[reality]="$detail"
            return
        }
    fi

    log_debug "Generated config: $(cat "$client_config")"

    # Validate JSON before running
    if ! jq empty "$client_config" 2>/dev/null; then
        detail="Generated invalid JSON config"
        log_error "$detail"
        log_debug "Config content: $(cat "$client_config")"
        RESULTS[reality]="fail"
        DETAILS[reality]="$detail"
        return
    fi

    # Start sing-box and capture errors
    local error_log="$TEMP_DIR/reality-error.log"
    sing-box run -c "$client_config" 2>"$error_log" &
    local pid=$!
    sleep 3

    if ! kill -0 $pid 2>/dev/null; then
        detail="sing-box failed to start"
        if [[ -s "$error_log" ]]; then
            local error_msg=$(tail -5 "$error_log" 2>/dev/null | tr '\n' ' ' || true)
            detail="sing-box error: $error_msg"
        fi
        log_error "$detail"
        log_debug "Generated config was: $(cat "$client_config" 2>/dev/null | tr '\n' ' ')"
        RESULTS[reality]="fail"
        DETAILS[reality]="$detail"
        return
    fi

    log_debug "sing-box started successfully (PID: $pid)"

    # Test connection
    log_debug "Testing connectivity via SOCKS5 on port 10800..."
    if curl -sf -4 --socks5 127.0.0.1:10800 --max-time "$TEST_TIMEOUT" "$TEST_URL" >/dev/null 2>&1; then
        # Verify we can access the internet and get exit IP
        local exit_ip=""
        exit_ip=$(curl -sf -4 --socks5 127.0.0.1:10800 --max-time "$TEST_TIMEOUT" https://api.ipify.org 2>/dev/null || \
                  curl -sf -4 --socks5 127.0.0.1:10800 --max-time "$TEST_TIMEOUT" https://ifconfig.me 2>/dev/null || true)
        if [[ -n "$exit_ip" ]]; then
            log_success "Reality connection successful (exit IP: $exit_ip)"
            RESULTS[reality]="pass"
            DETAILS[reality]="Connected via VLESS/Reality, exit IP: $exit_ip"
        else
            log_success "Reality connection successful"
            RESULTS[reality]="pass"
            DETAILS[reality]="Connected via VLESS/Reality"
        fi
    else
        detail="Connection test failed"
        # Check for sing-box errors during operation
        if [[ -s "$error_log" ]]; then
            local error_msg=$(grep -i "error\|fail\|unreachable\|timeout\|refused" "$error_log" 2>/dev/null | tail -3 | tr '\n' ' ' || true)
            [[ -n "$error_msg" ]] && detail="$error_msg"
        fi
        log_debug "Full error log: $(cat "$error_log" 2>/dev/null | tail -10 | tr '\n' ' ')"
        log_debug "Server: $server:$port, SNI: $sni"
        # If IPv6 config and network unreachable, warn instead of fail
        if [[ "$is_ipv6" == "true" ]] && echo "$detail" | grep -qi "unreachable\|network"; then
            log_warn "IPv6 config - $detail"
            RESULTS[reality]="warn"
            DETAILS[reality]="IPv6 network may not be available: $detail"
        else
            log_error "$detail"
            RESULTS[reality]="fail"
            DETAILS[reality]="$detail"
        fi
    fi

    kill $pid 2>/dev/null || true
    wait $pid 2>/dev/null || true
}

# Test Trojan protocol
test_trojan() {
    log_info "Testing Trojan..."

    local config_file=""
    local detail=""
    local is_ipv6=false

    # Find Trojan config - prefer IPv4 over IPv6
    for f in "$CONFIG_DIR"/trojan.txt "$CONFIG_DIR"/trojan.json; do
        [[ -f "$f" ]] && config_file="$f" && break
    done
    if [[ -z "$config_file" ]]; then
        for f in "$CONFIG_DIR"/trojan*.txt "$CONFIG_DIR"/trojan*.json; do
            [[ -f "$f" ]] && config_file="$f" && break
        done
    fi
    [[ "$config_file" == *ipv6* ]] && is_ipv6=true

    if [[ -z "$config_file" ]]; then
        detail="No Trojan config found in bundle"
        log_warn "$detail"
        log_debug "Searched in: $CONFIG_DIR for trojan*.txt, trojan*.json"
        RESULTS[trojan]="skip"
        DETAILS[trojan]="$detail"
        return
    fi

    log_debug "Using config: $config_file"
    log_debug "Config content: $(cat "$config_file" | head -1 | cut -c1-80)..."

    local client_config="$TEMP_DIR/trojan-client.json"

    if [[ "$config_file" == *.txt ]]; then
        local uri=$(cat "$config_file" | tr -d '\n\r')

        local password=$(extract_auth "$uri" "trojan")
        local server=$(extract_host "$uri")
        local port=$(extract_port "$uri")
        local sni=$(extract_param "$uri" "sni")

        [[ -z "$sni" ]] && sni="$server"
        [[ -z "$port" ]] && port="8443"

        # Ensure port is numeric
        port=$(echo "$port" | tr -cd '0-9')
        [[ -z "$port" ]] && port="8443"

        log_debug "Parsed: server=$server port=$port sni=$sni"

        # Validate required fields
        if [[ -z "$server" ]] || [[ -z "$password" ]]; then
            detail="Failed to parse Trojan URI (missing required fields). Run with -v for details."
            log_error "$detail"
            log_error "server='$server' password='${password:0:8}...'"
            RESULTS[trojan]="fail"
            DETAILS[trojan]="$detail"
            return
        fi

        cat > "$client_config" << EOF
{
  "log": {"level": "error"},
  "inbounds": [
    {"type": "socks", "listen": "127.0.0.1", "listen_port": 10801}
  ],
  "outbounds": [
    {
      "type": "trojan",
      "tag": "proxy",
      "server": "$server",
      "server_port": $port,
      "password": "$password",
      "tls": {
        "enabled": true,
        "server_name": "$sni"
      }
    }
  ],
  "route": {
    "final": "proxy"
  }
}
EOF
    else
        jq '. + {
          "log": {"level": "error"},
          "inbounds": [{"type": "socks", "listen": "127.0.0.1", "listen_port": 10801}],
          "route": {"final": "proxy"}
        }' "$config_file" > "$client_config" 2>/dev/null || {
            detail="Failed to parse JSON config"
            log_error "$detail"
            RESULTS[trojan]="fail"
            DETAILS[trojan]="$detail"
            return
        }
    fi

    # Validate JSON before running
    if ! jq empty "$client_config" 2>/dev/null; then
        detail="Generated invalid JSON config"
        log_error "$detail"
        RESULTS[trojan]="fail"
        DETAILS[trojan]="$detail"
        return
    fi

    # Start sing-box and capture errors
    local error_log="$TEMP_DIR/trojan-error.log"
    sing-box run -c "$client_config" 2>"$error_log" &
    local pid=$!
    sleep 3

    if ! kill -0 $pid 2>/dev/null; then
        detail="sing-box failed to start"
        if [[ -s "$error_log" ]]; then
            local error_msg=$(tail -5 "$error_log" 2>/dev/null | tr '\n' ' ' || true)
            detail="sing-box error: $error_msg"
        fi
        log_error "$detail"
        log_debug "Generated config was: $(cat "$client_config" 2>/dev/null | tr '\n' ' ')"
        RESULTS[trojan]="fail"
        DETAILS[trojan]="$detail"
        return
    fi

    log_debug "sing-box started successfully (PID: $pid)"
    log_debug "Testing connectivity via SOCKS5 on port 10801..."

    if curl -sf -4 --socks5 127.0.0.1:10801 --max-time "$TEST_TIMEOUT" "$TEST_URL" >/dev/null 2>&1; then
        # Verify we can access the internet and get exit IP
        local exit_ip=""
        exit_ip=$(curl -sf -4 --socks5 127.0.0.1:10801 --max-time "$TEST_TIMEOUT" https://api.ipify.org 2>/dev/null || \
                  curl -sf -4 --socks5 127.0.0.1:10801 --max-time "$TEST_TIMEOUT" https://ifconfig.me 2>/dev/null || true)
        if [[ -n "$exit_ip" ]]; then
            log_success "Trojan connection successful (exit IP: $exit_ip)"
            RESULTS[trojan]="pass"
            DETAILS[trojan]="Connected via Trojan, exit IP: $exit_ip"
        else
            log_success "Trojan connection successful"
            RESULTS[trojan]="pass"
            DETAILS[trojan]="Connected via Trojan"
        fi
    else
        detail="Connection test failed"
        # Check for sing-box errors during operation
        if [[ -s "$error_log" ]]; then
            local error_msg=$(grep -i "error\|fail\|unreachable\|timeout\|refused" "$error_log" 2>/dev/null | tail -3 | tr '\n' ' ' || true)
            [[ -n "$error_msg" ]] && detail="$error_msg"
        fi
        log_debug "Full error log: $(cat "$error_log" 2>/dev/null | tail -10 | tr '\n' ' ')"
        log_debug "Server: $server:$port, SNI: $sni"
        # If IPv6 config and network unreachable, warn instead of fail
        if [[ "$is_ipv6" == "true" ]] && echo "$detail" | grep -qi "unreachable\|network"; then
            log_warn "IPv6 config - $detail"
            RESULTS[trojan]="warn"
            DETAILS[trojan]="IPv6 network may not be available: $detail"
        else
            log_error "$detail"
            RESULTS[trojan]="fail"
            DETAILS[trojan]="$detail"
        fi
    fi

    kill $pid 2>/dev/null || true
    wait $pid 2>/dev/null || true
}

# Test Shadowsocks-2022 (sing-box shadowsocks outbound via local SOCKS)
test_ss() {
    log_info "Testing Shadowsocks-2022..."

    local config_file="" detail="" is_ipv6=false

    for f in "$CONFIG_DIR"/shadowsocks.txt "$CONFIG_DIR"/shadowsocks*.txt; do
        [[ -f "$f" ]] && config_file="$f" && break
    done
    if [[ -z "$config_file" ]]; then
        detail="No Shadowsocks config found in bundle"
        log_warn "$detail"
        RESULTS[shadowsocks]="skip"; DETAILS[shadowsocks]="$detail"; return
    fi
    [[ "$config_file" == *ipv6* ]] && is_ipv6=true

    local uri; uri=$(cat "$config_file" | tr -d '\n\r')
    local server; server=$(extract_host "$uri")
    local port; port=$(extract_port "$uri")
    port=$(echo "$port" | tr -cd '0-9'); [[ -z "$port" ]] && port="8388"

    # userinfo = base64url-nopad(method:server_psk:user_psk) — decode and split
    local userinfo="${uri#ss://}"; userinfo="${userinfo%%@*}"
    local b64; b64=$(echo "$userinfo" | tr '_-' '/+')
    local pad=$(( (4 - ${#b64} % 4) % 4 ))
    [[ $pad -gt 0 ]] && b64="${b64}$(printf '=%.0s' $(seq 1 $pad))"
    local decoded; decoded=$(printf '%s' "$b64" | base64 -d 2>/dev/null)
    local method="${decoded%%:*}"
    local password="${decoded#*:}"   # server_psk:user_psk

    if [[ -z "$server" || -z "$decoded" || "$method" == "$decoded" || -z "$password" ]]; then
        detail="Failed to parse Shadowsocks URI (run with -v for details)"
        log_error "$detail"
        log_debug "server='$server' method='$method' decoded='${decoded:0:16}...'"
        RESULTS[shadowsocks]="fail"; DETAILS[shadowsocks]="$detail"; return
    fi

    log_debug "Parsed: server=$server port=$port method=$method"

    local client_config="$TEMP_DIR/ss-client.json"
    cat > "$client_config" << EOF
{
  "log": {"level": "error"},
  "inbounds": [
    {"type": "socks", "listen": "127.0.0.1", "listen_port": 10807}
  ],
  "outbounds": [
    {
      "type": "shadowsocks",
      "tag": "proxy",
      "server": "$server",
      "server_port": $port,
      "method": "$method",
      "password": "$password"
    }
  ],
  "route": {"final": "proxy"}
}
EOF

    if ! jq empty "$client_config" 2>/dev/null; then
        detail="Generated invalid JSON config"
        log_error "$detail"; RESULTS[shadowsocks]="fail"; DETAILS[shadowsocks]="$detail"; return
    fi

    local error_log="$TEMP_DIR/ss-error.log"
    sing-box run -c "$client_config" 2>"$error_log" &
    local pid=$!
    sleep 3

    if ! kill -0 $pid 2>/dev/null; then
        detail="sing-box failed to start"
        [[ -s "$error_log" ]] && detail="sing-box error: $(tail -5 "$error_log" 2>/dev/null | tr '\n' ' ' || true)"
        log_error "$detail"; RESULTS[shadowsocks]="fail"; DETAILS[shadowsocks]="$detail"; return
    fi

    if curl -sf -4 --socks5 127.0.0.1:10807 --max-time "$TEST_TIMEOUT" "$TEST_URL" >/dev/null 2>&1; then
        local exit_ip=""
        exit_ip=$(curl -sf -4 --socks5 127.0.0.1:10807 --max-time "$TEST_TIMEOUT" https://api.ipify.org 2>/dev/null || \
                  curl -sf -4 --socks5 127.0.0.1:10807 --max-time "$TEST_TIMEOUT" https://ifconfig.me 2>/dev/null || true)
        if [[ -n "$exit_ip" ]]; then
            log_success "Shadowsocks-2022 connection successful (exit IP: $exit_ip)"
            RESULTS[shadowsocks]="pass"; DETAILS[shadowsocks]="Connected via Shadowsocks-2022, exit IP: $exit_ip"
        else
            log_success "Shadowsocks-2022 connection successful"
            RESULTS[shadowsocks]="pass"; DETAILS[shadowsocks]="Connected via Shadowsocks-2022"
        fi
    else
        detail="Connection test failed"
        [[ -s "$error_log" ]] && { local em; em=$(grep -i "error\|fail\|unreachable\|timeout\|refused" "$error_log" 2>/dev/null | tail -3 | tr '\n' ' ' || true); [[ -n "$em" ]] && detail="$em"; }
        if [[ "$is_ipv6" == "true" ]] && echo "$detail" | grep -qi "unreachable\|network"; then
            log_warn "IPv6 config - $detail"
            RESULTS[shadowsocks]="warn"; DETAILS[shadowsocks]="IPv6 network may not be available: $detail"
        else
            log_error "$detail"; RESULTS[shadowsocks]="fail"; DETAILS[shadowsocks]="$detail"
        fi
    fi

    kill $pid 2>/dev/null || true
    wait $pid 2>/dev/null || true
}

# Test XDNS (Xray mKCP + FinalMask DNS tunnel) using the bundle's own xray
# client config. Prefers direct mode (more stable) over via-DNS mode. XDNS is
# slow/experimental, so a connection failure is a warn, not a hard fail.
test_xdns() {
    log_info "Testing XDNS (DNS tunnel via Xray mKCP)..."

    local config_file="" detail=""
    for f in "$CONFIG_DIR"/xdns-direct-config.json "$CONFIG_DIR"/xdns-config.json; do
        [[ -f "$f" ]] && config_file="$f" && break
    done
    if [[ -z "$config_file" ]]; then
        detail="No XDNS config found in bundle"
        log_warn "$detail"
        RESULTS[xdns]="skip"; DETAILS[xdns]="$detail"; return
    fi

    if ! command -v xray >/dev/null 2>&1; then
        detail="xray binary not available in this environment"
        log_warn "$detail"
        RESULTS[xdns]="skip"; DETAILS[xdns]="$detail"; return
    fi

    if ! jq empty "$config_file" 2>/dev/null; then
        detail="Bundle XDNS config is invalid JSON"
        log_error "$detail"; RESULTS[xdns]="fail"; DETAILS[xdns]="$detail"; return
    fi

    log_debug "Using XDNS config: $config_file (SOCKS 127.0.0.1:7891)"

    local error_log="$TEMP_DIR/xdns-error.log"
    xray run -c "$config_file" 2>"$error_log" &
    local pid=$!
    sleep 4   # mKCP handshake over DNS is slower than a direct TCP dial

    if ! kill -0 $pid 2>/dev/null; then
        detail="xray failed to start"
        [[ -s "$error_log" ]] && detail="xray error: $(tail -5 "$error_log" 2>/dev/null | tr '\n' ' ' || true)"
        log_error "$detail"; RESULTS[xdns]="fail"; DETAILS[xdns]="$detail"; return
    fi

    # XDNS is high-latency; give it a longer ceiling than the default timeout.
    local xdns_timeout=$(( TEST_TIMEOUT > 20 ? TEST_TIMEOUT : 20 ))
    if curl -sf -4 --socks5 127.0.0.1:7891 --max-time "$xdns_timeout" "$TEST_URL" >/dev/null 2>&1; then
        local exit_ip=""
        exit_ip=$(curl -sf -4 --socks5 127.0.0.1:7891 --max-time "$xdns_timeout" https://api.ipify.org 2>/dev/null || true)
        if [[ -n "$exit_ip" ]]; then
            log_success "XDNS connection successful (exit IP: $exit_ip)"
            RESULTS[xdns]="pass"; DETAILS[xdns]="Connected via XDNS, exit IP: $exit_ip"
        else
            log_success "XDNS connection successful"
            RESULTS[xdns]="pass"; DETAILS[xdns]="Connected via XDNS"
        fi
    else
        detail="XDNS connection test failed (DNS tunnels are slow/fragile — may need a reachable resolver)"
        [[ -s "$error_log" ]] && { local em; em=$(grep -i "error\|fail\|unreachable\|timeout\|refused" "$error_log" 2>/dev/null | tail -3 | tr '\n' ' ' || true); [[ -n "$em" ]] && detail="$em"; }
        log_warn "$detail"
        RESULTS[xdns]="warn"; DETAILS[xdns]="$detail"
    fi

    kill $pid 2>/dev/null || true
    wait $pid 2>/dev/null || true
}

# Test AnyTLS protocol (sing-box native, password-auth TLS, reuses Trojan cert)
test_anytls() {
    log_info "Testing AnyTLS..."

    local config_file=""
    local detail=""
    local is_ipv6=false

    # Find AnyTLS config - prefer IPv4 over IPv6
    for f in "$CONFIG_DIR"/anytls.txt "$CONFIG_DIR"/anytls.json; do
        [[ -f "$f" ]] && config_file="$f" && break
    done
    if [[ -z "$config_file" ]]; then
        for f in "$CONFIG_DIR"/anytls*.txt "$CONFIG_DIR"/anytls*.json; do
            [[ -f "$f" ]] && config_file="$f" && break
        done
    fi
    [[ "$config_file" == *ipv6* ]] && is_ipv6=true

    if [[ -z "$config_file" ]]; then
        detail="No AnyTLS config found in bundle"
        log_warn "$detail"
        log_debug "Searched in: $CONFIG_DIR for anytls*.txt, anytls*.json"
        RESULTS[anytls]="skip"
        DETAILS[anytls]="$detail"
        return
    fi

    log_debug "Using config: $config_file"
    log_debug "Config content: $(cat "$config_file" | head -1 | cut -c1-80)..."

    local client_config="$TEMP_DIR/anytls-client.json"

    if [[ "$config_file" == *.txt ]]; then
        local uri=$(cat "$config_file" | tr -d '\n\r')

        local password=$(extract_auth "$uri" "anytls")
        local server=$(extract_host "$uri")
        local port=$(extract_port "$uri")
        local sni=$(extract_param "$uri" "sni")

        [[ -z "$sni" ]] && sni="$server"
        [[ -z "$port" ]] && port="8445"

        # Ensure port is numeric
        port=$(echo "$port" | tr -cd '0-9')
        [[ -z "$port" ]] && port="8445"

        log_debug "Parsed: server=$server port=$port sni=$sni"

        # Validate required fields
        if [[ -z "$server" ]] || [[ -z "$password" ]]; then
            detail="Failed to parse AnyTLS URI (missing required fields). Run with -v for details."
            log_error "$detail"
            log_error "server='$server' password='${password:0:8}...'"
            RESULTS[anytls]="fail"
            DETAILS[anytls]="$detail"
            return
        fi

        cat > "$client_config" << EOF
{
  "log": {"level": "error"},
  "inbounds": [
    {"type": "socks", "listen": "127.0.0.1", "listen_port": 10805}
  ],
  "outbounds": [
    {
      "type": "anytls",
      "tag": "proxy",
      "server": "$server",
      "server_port": $port,
      "password": "$password",
      "tls": {
        "enabled": true,
        "server_name": "$sni",
        "utls": {"enabled": true, "fingerprint": "random"}
      }
    }
  ],
  "route": {
    "final": "proxy"
  }
}
EOF
    else
        jq '. + {
          "log": {"level": "error"},
          "inbounds": [{"type": "socks", "listen": "127.0.0.1", "listen_port": 10805}],
          "route": {"final": "proxy"}
        }' "$config_file" > "$client_config" 2>/dev/null || {
            detail="Failed to parse JSON config"
            log_error "$detail"
            RESULTS[anytls]="fail"
            DETAILS[anytls]="$detail"
            return
        }
    fi

    # Validate JSON before running
    if ! jq empty "$client_config" 2>/dev/null; then
        detail="Generated invalid JSON config"
        log_error "$detail"
        RESULTS[anytls]="fail"
        DETAILS[anytls]="$detail"
        return
    fi

    # Start sing-box and capture errors
    local error_log="$TEMP_DIR/anytls-error.log"
    sing-box run -c "$client_config" 2>"$error_log" &
    local pid=$!
    sleep 3

    if ! kill -0 $pid 2>/dev/null; then
        detail="sing-box failed to start"
        if [[ -s "$error_log" ]]; then
            local error_msg=$(tail -5 "$error_log" 2>/dev/null | tr '\n' ' ' || true)
            detail="sing-box error: $error_msg"
        fi
        log_error "$detail"
        log_debug "Generated config was: $(cat "$client_config" 2>/dev/null | tr '\n' ' ')"
        RESULTS[anytls]="fail"
        DETAILS[anytls]="$detail"
        return
    fi

    log_debug "sing-box started successfully (PID: $pid)"
    log_debug "Testing connectivity via SOCKS5 on port 10805..."

    if curl -sf -4 --socks5 127.0.0.1:10805 --max-time "$TEST_TIMEOUT" "$TEST_URL" >/dev/null 2>&1; then
        # Verify we can access the internet and get exit IP
        local exit_ip=""
        exit_ip=$(curl -sf -4 --socks5 127.0.0.1:10805 --max-time "$TEST_TIMEOUT" https://api.ipify.org 2>/dev/null || \
                  curl -sf -4 --socks5 127.0.0.1:10805 --max-time "$TEST_TIMEOUT" https://ifconfig.me 2>/dev/null || true)
        if [[ -n "$exit_ip" ]]; then
            log_success "AnyTLS connection successful (exit IP: $exit_ip)"
            RESULTS[anytls]="pass"
            DETAILS[anytls]="Connected via AnyTLS, exit IP: $exit_ip"
        else
            log_success "AnyTLS connection successful"
            RESULTS[anytls]="pass"
            DETAILS[anytls]="Connected via AnyTLS"
        fi
    else
        detail="Connection test failed"
        # Check for sing-box errors during operation
        if [[ -s "$error_log" ]]; then
            local error_msg=$(grep -i "error\|fail\|unreachable\|timeout\|refused" "$error_log" 2>/dev/null | tail -3 | tr '\n' ' ' || true)
            [[ -n "$error_msg" ]] && detail="$error_msg"
        fi
        log_debug "Full error log: $(cat "$error_log" 2>/dev/null | tail -10 | tr '\n' ' ')"
        log_debug "Server: $server:$port, SNI: $sni"
        # If IPv6 config and network unreachable, warn instead of fail
        if [[ "$is_ipv6" == "true" ]] && echo "$detail" | grep -qi "unreachable\|network"; then
            log_warn "IPv6 config - $detail"
            RESULTS[anytls]="warn"
            DETAILS[anytls]="IPv6 network may not be available: $detail"
        else
            log_error "$detail"
            RESULTS[anytls]="fail"
            DETAILS[anytls]="$detail"
        fi
    fi

    kill $pid 2>/dev/null || true
    wait $pid 2>/dev/null || true
}

# Test Hysteria2 protocol
test_hysteria2() {
    log_info "Testing Hysteria2..."

    local config_file=""
    local detail=""
    local is_ipv6=false

    # Find Hysteria2 config - prefer IPv4 over IPv6
    for f in "$CONFIG_DIR"/hysteria2.txt "$CONFIG_DIR"/hysteria2.yaml "$CONFIG_DIR"/hysteria2.yml; do
        [[ -f "$f" ]] && config_file="$f" && break
    done
    if [[ -z "$config_file" ]]; then
        for f in "$CONFIG_DIR"/hysteria2*.txt "$CONFIG_DIR"/hysteria2*.yaml "$CONFIG_DIR"/hysteria2*.yml; do
            [[ -f "$f" ]] && config_file="$f" && break
        done
    fi
    [[ "$config_file" == *ipv6* ]] && is_ipv6=true

    if [[ -z "$config_file" ]]; then
        detail="No Hysteria2 config found in bundle"
        log_warn "$detail"
        log_debug "Searched in: $CONFIG_DIR for hysteria2*.txt, hysteria2*.yaml"
        RESULTS[hysteria2]="skip"
        DETAILS[hysteria2]="$detail"
        return
    fi

    log_debug "Using config: $config_file"
    log_debug "Config content: $(cat "$config_file" | head -3 | tr '\n' ' ')"

    local client_config="$TEMP_DIR/hysteria2-client.json"
    local server="" auth="" sni="" host="" port="" obfs_type="" obfs_password=""

    if [[ "$config_file" == *.txt ]]; then
        local uri=$(cat "$config_file" | tr -d '\n\r')
        auth=$(extract_auth "$uri" "hysteria2")
        # For hysteria2, server might include port
        server=$(echo "$uri" | sed -n 's|.*@\([^?#]*\).*|\1|p' | head -1)
        sni=$(extract_param "$uri" "sni")
        obfs_type=$(extract_param "$uri" "obfs")
        obfs_password=$(extract_param "$uri" "obfs-password")
    elif [[ "$config_file" == *.yaml ]] || [[ "$config_file" == *.yml ]]; then
        server=$(grep -E "^server:" "$config_file" | sed 's/server:[[:space:]]*//' | tr -d '"' | head -1)
        auth=$(grep -E "^auth:" "$config_file" | sed 's/auth:[[:space:]]*//' | tr -d '"' | head -1)
        sni=$(grep -E "^[[:space:]]*sni:" "$config_file" | sed 's/.*sni:[[:space:]]*//' | tr -d '"' | head -1)
        obfs_type=$(grep -E "^[[:space:]]*type:" "$config_file" | head -1 | sed 's/.*type:[[:space:]]*//' | tr -d '"' || true)
        obfs_password=$(grep -E "^[[:space:]]*password:" "$config_file" | head -2 | tail -1 | sed 's/.*password:[[:space:]]*//' | tr -d '"' || true)
    fi

    # Parse host:port - handle both IPv4 and IPv6
    if echo "$server" | grep -q '^\['; then
        # IPv6: [addr]:port format
        host=$(echo "$server" | sed 's/^\[\([^]]*\)\].*/\1/')
        port=$(echo "$server" | sed -n 's/.*\]:\([0-9]*\).*/\1/p')
        [[ -z "$port" ]] && port="443"
    elif echo "$server" | grep -q ':'; then
        # IPv4: host:port format
        host="${server%:*}"
        port="${server##*:}"
    else
        host="$server"
        port="443"
    fi

    # Ensure port is numeric
    port=$(echo "$port" | tr -cd '0-9')
    [[ -z "$port" ]] && port="443"

    # For sni, use host without brackets
    [[ -z "$sni" ]] && sni="$host"

    log_debug "Parsed: host=$host port=$port auth=$auth sni=$sni"

    if [[ -z "$host" ]] || [[ -z "$auth" ]]; then
        detail="Could not parse Hysteria2 config. Run with -v for details."
        log_error "$detail"
        RESULTS[hysteria2]="fail"
        DETAILS[hysteria2]="$detail"
        return
    fi

    # Build obfs config if present
    local obfs_config=""
    if [[ -n "$obfs_type" ]] && [[ -n "$obfs_password" ]]; then
        obfs_config=",
      \"obfs\": {
        \"type\": \"$obfs_type\",
        \"password\": \"$obfs_password\"
      }"
        log_debug "Using obfuscation: type=$obfs_type"
    fi

    cat > "$client_config" << EOF
{
  "log": {"level": "error"},
  "inbounds": [
    {"type": "socks", "listen": "127.0.0.1", "listen_port": 10802}
  ],
  "outbounds": [
    {
      "type": "hysteria2",
      "tag": "proxy",
      "server": "$host",
      "server_port": $port,
      "password": "$auth"$obfs_config,
      "tls": {
        "enabled": true,
        "server_name": "$sni"
      }
    }
  ],
  "route": {
    "final": "proxy"
  }
}
EOF

    log_debug "Generated config: $(cat "$client_config")"

    # Validate JSON before running
    if ! jq empty "$client_config" 2>/dev/null; then
        detail="Generated invalid JSON config"
        log_error "$detail"
        RESULTS[hysteria2]="fail"
        DETAILS[hysteria2]="$detail"
        return
    fi

    # Start sing-box and capture errors
    local error_log="$TEMP_DIR/hysteria2-error.log"
    sing-box run -c "$client_config" 2>"$error_log" &
    local pid=$!
    sleep 3

    if ! kill -0 $pid 2>/dev/null; then
        detail="sing-box failed to start"
        if [[ -s "$error_log" ]]; then
            local error_msg=$(tail -5 "$error_log" 2>/dev/null | tr '\n' ' ' || true)
            detail="sing-box error: $error_msg"
        fi
        log_error "$detail"
        log_debug "Generated config was: $(cat "$client_config" 2>/dev/null | tr '\n' ' ')"
        RESULTS[hysteria2]="fail"
        DETAILS[hysteria2]="$detail"
        return
    fi

    log_debug "sing-box started successfully (PID: $pid)"
    log_debug "Testing connectivity via SOCKS5 on port 10802..."

    if curl -sf -4 --socks5 127.0.0.1:10802 --max-time "$TEST_TIMEOUT" "$TEST_URL" >/dev/null 2>&1; then
        # Verify we can access the internet and get exit IP
        local exit_ip=""
        exit_ip=$(curl -sf -4 --socks5 127.0.0.1:10802 --max-time "$TEST_TIMEOUT" https://api.ipify.org 2>/dev/null || \
                  curl -sf -4 --socks5 127.0.0.1:10802 --max-time "$TEST_TIMEOUT" https://ifconfig.me 2>/dev/null || true)
        if [[ -n "$exit_ip" ]]; then
            log_success "Hysteria2 connection successful (exit IP: $exit_ip)"
            RESULTS[hysteria2]="pass"
            DETAILS[hysteria2]="Connected via Hysteria2, exit IP: $exit_ip"
        else
            log_success "Hysteria2 connection successful"
            RESULTS[hysteria2]="pass"
            DETAILS[hysteria2]="Connected via Hysteria2"
        fi
    else
        detail="Connection test failed"
        # Check for sing-box errors during operation
        if [[ -s "$error_log" ]]; then
            local error_msg=$(grep -i "error\|fail\|unreachable\|timeout\|refused" "$error_log" 2>/dev/null | tail -3 | tr '\n' ' ' || true)
            [[ -n "$error_msg" ]] && detail="$error_msg"
        fi
        log_debug "Full error log: $(cat "$error_log" 2>/dev/null | tail -10 | tr '\n' ' ')"
        log_debug "Server: $host:$port, SNI: $sni"
        # If IPv6 config and network unreachable, warn instead of fail
        if [[ "$is_ipv6" == "true" ]] && echo "$detail" | grep -qi "unreachable\|network"; then
            log_warn "IPv6 config - $detail"
            RESULTS[hysteria2]="warn"
            DETAILS[hysteria2]="IPv6 network may not be available: $detail"
        else
            log_error "$detail"
            RESULTS[hysteria2]="fail"
            DETAILS[hysteria2]="$detail"
        fi
    fi

    kill $pid 2>/dev/null || true
    wait $pid 2>/dev/null || true
}

# Test WireGuard (config validation + endpoint reachability)
test_wireguard() {
    log_info "Testing WireGuard (config validation)..."

    local config_file=""
    local detail=""
    local is_ipv6=false

    # Find WireGuard config - prefer IPv4 over IPv6
    # new-style moav-<server>-wg.conf first, then the legacy names so bundles
    # generated before the rename still validate.
    for f in "$CONFIG_DIR"/moav-*-wg.conf "$CONFIG_DIR"/wireguard.conf "$CONFIG_DIR"/wg.conf; do
        [[ -f "$f" ]] && config_file="$f" && break
    done
    if [[ -z "$config_file" ]]; then
        for f in "$CONFIG_DIR"/wireguard*.conf "$CONFIG_DIR"/wg*.conf; do
            [[ -f "$f" ]] && config_file="$f" && break
        done
    fi
    [[ "$config_file" == *ipv6* ]] && is_ipv6=true

    if [[ -z "$config_file" ]]; then
        detail="No WireGuard config found in bundle"
        log_warn "$detail"
        RESULTS[wireguard]="skip"
        DETAILS[wireguard]="$detail"
        return
    fi

    log_debug "Using config: $config_file"

    # Validate config structure
    if ! grep -q "\[Interface\]" "$config_file" || ! grep -q "\[Peer\]" "$config_file"; then
        detail="Invalid WireGuard config format"
        log_error "$detail"
        RESULTS[wireguard]="fail"
        DETAILS[wireguard]="$detail"
        return
    fi

    # Extract values using portable grep/sed (case-insensitive, match first = only)
    local private_key=$(grep -i "PrivateKey" "$config_file" | head -1 | sed 's/^[^=]*=[[:space:]]*//' | tr -d ' \t\r')
    local endpoint=$(grep -i "Endpoint" "$config_file" | head -1 | sed 's/^[^=]*=[[:space:]]*//' | tr -d ' \t\r')
    local peer_public_key=$(grep -i "PublicKey" "$config_file" | head -1 | sed 's/^[^=]*=[[:space:]]*//' | tr -d ' \t\r')
    local address=$(grep -i "Address" "$config_file" | head -1 | sed 's/^[^=]*=[[:space:]]*//' | tr -d ' \t\r' | cut -d',' -f1)

    log_debug "Extracted: private_key=${private_key:0:10}... endpoint=$endpoint pubkey=${peer_public_key:0:10}... address=$address"

    if [[ -z "$private_key" ]] || [[ -z "$endpoint" ]] || [[ -z "$peer_public_key" ]]; then
        detail="Missing required fields in WireGuard config"
        log_error "$detail"
        RESULTS[wireguard]="fail"
        DETAILS[wireguard]="$detail"
        return
    fi

    # Validate key formats (base64, 44 chars with padding)
    if [[ ${#private_key} -lt 40 ]] || [[ ${#peer_public_key} -lt 40 ]]; then
        detail="Invalid key format in WireGuard config"
        log_error "$detail"
        RESULTS[wireguard]="fail"
        DETAILS[wireguard]="$detail"
        return
    fi

    # Parse endpoint - handle both IPv4 and IPv6
    local server="" port=""
    if echo "$endpoint" | grep -q '^\['; then
        # IPv6: [addr]:port format
        server=$(echo "$endpoint" | sed 's/^\[\([^]]*\)\].*/\1/')
        port=$(echo "$endpoint" | sed -n 's/.*\]:\([0-9]*\).*/\1/p')
    else
        # IPv4: host:port format
        server="${endpoint%:*}"
        port="${endpoint##*:}"
    fi

    log_debug "Parsed: server=$server port=$port"

    # Full VPN test when wg-quick + TUN are available (`moav test` grants the
    # container NET_ADMIN + /dev/net/tun; the image ships wireguard-tools).
    # Mirrors the AmneziaWG full test: tunnel up -> exit-IP through it -> down.
    if command -v wg-quick >/dev/null 2>&1 && [[ -c /dev/net/tun ]]; then
        log_debug "Starting WireGuard tunnel with wg-quick..."
        local error_log="$TEMP_DIR/wireguard-error.log"
        local test_config="$TEMP_DIR/wgtest.conf"
        # Strip DNS= : wg-quick would need resolvconf for it, and the
        # container's own resolver is fine for the exit-IP fetch.
        grep -vi '^[[:space:]]*DNS[[:space:]]*=' "$config_file" > "$test_config"

        if ! wg-quick up "$test_config" 2>"$error_log"; then
            # Bring-up failure is almost always an ENVIRONMENT limitation, not a
            # protocol fault: a container with neither the wireguard kernel
            # module nor a userspace impl (wireguard-go/boringtun) cannot create
            # the interface at all. That is a harness fact, so WARN, not fail --
            # a genuinely broken server would still bring the interface UP and
            # fail later at the handshake (which we DO mark fail, below). On a
            # host with kernel WireGuard (a real server) this path is skipped and
            # the test is fully live.
            detail="config valid; WireGuard tunnel not brought up (no kernel module / userspace impl in this environment)"
            if [[ -s "$error_log" ]]; then
                detail="$detail [wg-quick: $(tail -3 "$error_log" 2>/dev/null | tr '\n' ' ')]"
            fi
            log_warn "$detail"
            RESULTS[wireguard]="warn"
            DETAILS[wireguard]="$detail"
            rm -f "$test_config"
            return
        fi

        local exit_ip=""
        exit_ip=$(curl -sf --max-time "$TEST_TIMEOUT" https://api.ipify.org 2>/dev/null || \
                  curl -sf --max-time "$TEST_TIMEOUT" https://ifconfig.me 2>/dev/null || true)
        # Handshake epoch is the ground truth if the IP services are unreachable.
        local handshake
        handshake=$(wg show wgtest latest-handshakes 2>/dev/null | awk '{print $2}' | head -1)
        wg-quick down "$test_config" 2>/dev/null || true
        rm -f "$test_config"

        if [[ -n "$exit_ip" ]]; then
            log_success "WireGuard VPN connection successful (exit IP: $exit_ip)"
            RESULTS[wireguard]="pass"
            DETAILS[wireguard]="Connected via WireGuard VPN, exit IP: $exit_ip"
        elif [[ -n "${handshake:-}" && "$handshake" != "0" ]]; then
            log_success "WireGuard handshake completed (exit-IP fetch failed)"
            RESULTS[wireguard]="pass"
            DETAILS[wireguard]="Handshake with $endpoint completed; exit-IP services unreachable through tunnel"
        else
            detail="Tunnel came up but no handshake with $endpoint"
            log_error "$detail"
            RESULTS[wireguard]="fail"
            DETAILS[wireguard]="$detail"
        fi
        return
    fi

    # Degraded path (no wg-quick / no TUN): reachability only. Caps at WARN --
    # a DNS resolve used to count as a full "pass" here while no packet had
    # ever crossed the tunnel.
    local ping_result=false
    if echo "$server" | grep -q ':'; then
        # IPv6 address
        ping -6 -c 1 -W 2 "$server" >/dev/null 2>&1 && ping_result=true
    else
        # IPv4 or hostname
        host "$server" >/dev/null 2>&1 && ping_result=true
        ping -c 1 -W 2 "$server" >/dev/null 2>&1 && ping_result=true
    fi

    if [[ "$ping_result" == "true" ]]; then
        log_warn "WireGuard config valid, endpoint reachable (no wg-quick/TUN for a live test)"
        RESULTS[wireguard]="warn"
        DETAILS[wireguard]="Config valid, endpoint $server reachable (no live-tunnel capability on this host)"
    else
        # Can't reach server, but config is valid
        log_warn "WireGuard config valid, but endpoint not reachable: $endpoint"
        RESULTS[wireguard]="warn"
        # For IPv6, note that it might be a network issue
        if [[ "$is_ipv6" == "true" ]] || echo "$server" | grep -q ':'; then
            DETAILS[wireguard]="Config valid, IPv6 endpoint not reachable (IPv6 may not be available)"
        else
            DETAILS[wireguard]="Config valid, endpoint $server not reachable (may be blocked)"
        fi
    fi
}

# Test AmneziaWG (AmneziaWireGuard - obfuscated WireGuard)
# Note: AmneziaWG uses TUN interface (full VPN), not SOCKS proxy
test_amneziawg() {
    log_info "Testing AmneziaWG (config validation)..."

    local config_file=""
    local detail=""

    # Find AmneziaWG config
    for f in "$CONFIG_DIR"/moav-*-awg.conf "$CONFIG_DIR"/amneziawg.conf; do
        [[ -f "$f" ]] && config_file="$f" && break
    done
    if [[ -z "$config_file" ]]; then
        for f in "$CONFIG_DIR"/amneziawg*.conf; do
            [[ -f "$f" ]] && config_file="$f" && break
        done
    fi

    if [[ -z "$config_file" ]]; then
        detail="No AmneziaWG config found in bundle"
        log_warn "$detail"
        RESULTS[amneziawg]="skip"
        DETAILS[amneziawg]="$detail"
        return
    fi

    log_debug "Using config: $config_file"

    # Validate config structure (similar to WireGuard format)
    if ! grep -q "\[Interface\]" "$config_file" || ! grep -q "\[Peer\]" "$config_file"; then
        detail="Invalid AmneziaWG config format"
        log_error "$detail"
        RESULTS[amneziawg]="fail"
        DETAILS[amneziawg]="$detail"
        return
    fi

    # Extract endpoint info for reachability test
    local endpoint=$(grep -i "Endpoint" "$config_file" | head -1 | sed 's/^[^=]*=[[:space:]]*//' | tr -d ' \t\r')

    if [[ -z "$endpoint" ]]; then
        detail="No Endpoint found in AmneziaWG config"
        log_error "$detail"
        RESULTS[amneziawg]="fail"
        DETAILS[amneziawg]="$detail"
        return
    fi

    # Parse endpoint - handle both IPv4 and IPv6
    local server_ip="" port=""
    if echo "$endpoint" | grep -q '^\['; then
        # IPv6: [addr]:port format
        server_ip=$(echo "$endpoint" | sed 's/^\[\([^]]*\)\].*/\1/')
        port=$(echo "$endpoint" | sed -n 's/.*\]:\([0-9]*\).*/\1/p')
    else
        # IPv4: host:port format
        server_ip="${endpoint%:*}"
        port="${endpoint##*:}"
    fi

    [[ -z "$port" ]] && port="51820"
    log_debug "Parsed: server_ip=$server_ip port=$port"

    # Check if awg-quick or awg binary exists
    local can_full_test=true
    if ! command -v awg-quick >/dev/null 2>&1 && ! command -v awg >/dev/null 2>&1; then
        log_debug "awg-quick / awg not available"
        can_full_test=false
    elif [[ ! -c /dev/net/tun ]]; then
        log_debug "TUN device not available (/dev/net/tun not found or not a character device)"
        can_full_test=false
    fi

    if [[ "$can_full_test" != "true" ]]; then
        log_debug "Full VPN test not possible, testing endpoint reachability..."

        # AmneziaWG uses UDP, test reachability via nc or ping
        local reachable=false
        if nc -z -w 3 -u "$server_ip" "$port" 2>/dev/null; then
            reachable=true
        else
            # Fall back to ping to check basic host reachability
            if echo "$server_ip" | grep -q ':'; then
                ping -6 -c 1 -W 2 "$server_ip" >/dev/null 2>&1 && reachable=true
            else
                host "$server_ip" >/dev/null 2>&1 && reachable=true
                ping -c 1 -W 2 "$server_ip" >/dev/null 2>&1 && reachable=true
            fi
        fi

        if [[ "$reachable" == "true" ]]; then
            # WARN, not pass: reachability proves a port answers, not that the
            # tunnel works. The full test below is the only pass-worthy proof.
            log_warn "AmneziaWG config valid, endpoint reachable (no awg-quick/TUN for a live test)"
            RESULTS[amneziawg]="warn"
            DETAILS[amneziawg]="Config valid, endpoint ${server_ip}:${port} reachable (no live-tunnel capability on this host)"
        else
            log_warn "AmneziaWG config valid, but endpoint not reachable: $endpoint"
            RESULTS[amneziawg]="warn"
            DETAILS[amneziawg]="Config valid, endpoint ${server_ip}:${port} not reachable (may be blocked)"
        fi
        return
    fi

    # Full test with awg-quick
    log_debug "Starting AmneziaWG tunnel with awg-quick..."
    local error_log="$TEMP_DIR/amneziawg-error.log"
    local test_config="$TEMP_DIR/amneziawg-test.conf"
    # Strip DNS= : awg-quick would need resolvconf for it, and the container's
    # own resolver is fine for the exit-IP fetch.
    grep -vi '^[[:space:]]*DNS[[:space:]]*=' "$config_file" > "$test_config"

    # `if !` keeps this set-e-safe: a bare `awg-quick up; awg_exit=$?` exits the
    # whole script under `set -e` before the exit code is ever inspected, which
    # is what crashed the run when TUN was first granted.
    if ! awg-quick up "$test_config" 2>"$error_log"; then
        # As with WireGuard: bring-up failure = environment can't do AmneziaWG
        # (no awg kernel module / userspace impl) = WARN, not a protocol fault.
        # A live server with the module gets a real pass/fail from the exit-IP
        # check below.
        detail="config valid; AmneziaWG tunnel not brought up (no kernel module / userspace impl in this environment)"
        if [[ -s "$error_log" ]]; then
            local error_msg=$(tail -5 "$error_log" 2>/dev/null | tr '\n' ' ' || true)
            detail="$detail [awg-quick: $error_msg]"
        fi
        log_warn "$detail"
        RESULTS[amneziawg]="warn"
        DETAILS[amneziawg]="$detail"
        rm -f "$test_config"
        return
    fi

    log_debug "AmneziaWG interface up, testing connectivity..."

    # Test connectivity directly (traffic goes through TUN interface)
    if curl -sf --max-time "$TEST_TIMEOUT" "$TEST_URL" >/dev/null 2>&1; then
        local exit_ip=""
        exit_ip=$(curl -sf --max-time "$TEST_TIMEOUT" https://api.ipify.org 2>/dev/null || \
                  curl -sf --max-time "$TEST_TIMEOUT" https://ifconfig.me 2>/dev/null || true)
        if [[ -n "$exit_ip" ]]; then
            log_success "AmneziaWG VPN connection successful (exit IP: $exit_ip)"
            RESULTS[amneziawg]="pass"
            DETAILS[amneziawg]="Connected via AmneziaWG VPN, exit IP: $exit_ip"
        else
            log_success "AmneziaWG VPN connection successful"
            RESULTS[amneziawg]="pass"
            DETAILS[amneziawg]="Connected via AmneziaWG VPN"
        fi
    else
        detail="VPN connection test failed"
        if [[ -s "$error_log" ]]; then
            local error_msg=$(grep -i "error\|fail\|unreachable\|timeout\|refused" "$error_log" 2>/dev/null | tail -3 | tr '\n' ' ' || true)
            [[ -n "$error_msg" ]] && detail="$error_msg"
        fi
        log_error "$detail"
        RESULTS[amneziawg]="fail"
        DETAILS[amneziawg]="$detail"
    fi

    awg-quick down "$test_config" 2>/dev/null || true
    rm -f "$test_config"
}

# Test dnstt (DNS tunnel)
test_dnstt() {
    log_info "Testing dnstt (DNS tunnel)..."

    local config_file=""
    local detail=""

    # Find dnstt config. README.html is listed FIRST because it is now the only
    # per-user carrier: the dnstt-instructions.txt this used to glob for was
    # removed when the instruction .txt files were retired, so the loop found
    # nothing and returned "skip" -- and skip is not a failure, so dnstt silently
    # stopped being tested at all while the suite stayed green.
    # The legacy names are kept for older bundles.
    # shellcheck disable=SC2044
    for f in "$CONFIG_DIR"/README.html "$CONFIG_DIR"/dnstt*.txt "$CONFIG_DIR"/*dnstt* "$CONFIG_DIR"/dnstt-instructions.txt; do
        if [[ -f "$f" ]]; then
            config_file="$f"
            break
        fi
    done

    if [[ -z "$config_file" ]]; then
        detail="No dnstt config found in bundle"
        log_warn "$detail"
        RESULTS[dnstt]="skip"
        DETAILS[dnstt]="$detail"
        return
    fi

    log_debug "Using config: $config_file"

    # Extract domain - look for t.domain.com pattern
    # Note: grep returns non-zero if no match, so we use || true to avoid pipefail exit
    # The guide renders `dnstt-client -doh <url> -pubkey <hex> <domain> 127.0.0.1:1080`,
    # so pull the domain from that exact shape first -- a bare `t\.<something>`
    # regex over a whole HTML page also matches things like "client.example.com".
    local domain
    domain=$(grep -oE 'dnstt-client [^<]*-pubkey [0-9a-fA-F]{64} [a-zA-Z0-9.-]+' "$config_file" 2>/dev/null \
             | head -1 | awk '{print $NF}' || true)
    [[ -z "$domain" ]] && domain=$(grep -oE 't\.[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}' "$config_file" 2>/dev/null | head -1 || true)

    # Extract pubkey - look for hex string (64 chars) in the config
    local pubkey=""

    # First try to find hex pubkey in the instructions file
    pubkey=$(grep -oE '[0-9a-fA-F]{64}' "$config_file" 2>/dev/null | head -1 || true)

    # Check for server.pub file in bundle (hex format)
    if [[ -z "$pubkey" ]] && [[ -f "$CONFIG_DIR/server.pub" ]]; then
        pubkey=$(cat "$CONFIG_DIR/server.pub" | tr -d '\n\r ')
        log_debug "Found pubkey in bundle: server.pub"
    fi

    # `moav test` mounts outputs/dnstt at /dnstt (lib/menu.sh), so check the real
    # mount point. The two paths below never existed inside this container.
    if [[ -z "$pubkey" ]] && [[ -f "/dnstt/server.pub" ]]; then
        pubkey=$(tr -d '\n\r ' < "/dnstt/server.pub")
        log_debug "Found pubkey in /dnstt/server.pub (the actual mount)"
    fi

    # Check for server.pub in default dnstt outputs location
    if [[ -z "$pubkey" ]] && [[ -f "/outputs/dnstt/server.pub" ]]; then
        pubkey=$(cat "/outputs/dnstt/server.pub" | tr -d '\n\r ')
        log_debug "Found pubkey in /outputs/dnstt/server.pub"
    fi

    # Check configs directory
    if [[ -z "$pubkey" ]] && [[ -f "/configs/dnstt/server.pub" ]]; then
        pubkey=$(cat "/configs/dnstt/server.pub" | tr -d '\n\r ')
        log_debug "Found pubkey in /configs/dnstt/server.pub"
    fi

    if [[ -z "$domain" ]]; then
        detail="Could not extract tunnel domain from config"
        log_error "$detail"
        RESULTS[dnstt]="fail"
        DETAILS[dnstt]="$detail"
        return
    fi

    log_debug "Parsed: domain=$domain pubkey=${pubkey:0:20}..."

    if [[ -z "$pubkey" ]]; then
        detail="Could not extract public key (check outputs/dnstt/server.pub)"
        log_warn "$detail"
        RESULTS[dnstt]="warn"
        DETAILS[dnstt]="Domain: $domain, but missing pubkey for full test"
        return
    fi

    # Check if dnstt-client is available
    if ! command -v dnstt-client >/dev/null 2>&1; then
        RESULTS[dnstt]="warn"
        DETAILS[dnstt]="dnstt-client not available, config looks valid for $domain"
        return
    fi

    log_debug "Starting dnstt-client tunnel..."
    local error_log="$TEMP_DIR/dnstt-error.log"

    # Start dnstt-client with DoH resolver
    # dnstt-client creates a raw TCP tunnel, not SOCKS
    # We connect to it and the server forwards to sing-box SOCKS proxy
    dnstt-client -doh https://1.1.1.1/dns-query -pubkey "$pubkey" "$domain" 127.0.0.1:10803 2>"$error_log" &
    local pid=$!

    # Give it time to establish the tunnel
    sleep 5

    if ! kill -0 $pid 2>/dev/null; then
        detail="dnstt-client failed to start"
        if [[ -s "$error_log" ]]; then
            local error_msg
            error_msg=$(tail -3 "$error_log" 2>/dev/null | tr '\n' ' ' || true)
            [[ -n "$error_msg" ]] && detail="dnstt error: $error_msg"
        fi
        log_error "$detail"
        RESULTS[dnstt]="fail"
        DETAILS[dnstt]="$detail"
        return
    fi

    log_debug "dnstt-client running (PID $pid), testing connectivity..."

    # dnstt tunnels raw TCP to the server's upstream (sing-box SOCKS proxy)
    # So we can use the local dnstt port as a SOCKS5 proxy
    local test_success=false

    # Test 1: Basic connectivity through the tunnel
    if curl -sf -4 --socks5 127.0.0.1:10803 --max-time "$TEST_TIMEOUT" "$TEST_URL" >/dev/null 2>&1; then
        log_debug "Basic connectivity test passed"
        test_success=true
    else
        log_debug "Basic connectivity test failed, trying extended timeout..."
        # DNS tunneling is slow, try with longer timeout
        if curl -sf -4 --socks5 127.0.0.1:10803 --max-time 30 "$TEST_URL" >/dev/null 2>&1; then
            log_debug "Extended timeout test passed"
            test_success=true
        fi
    fi

    if [[ "$test_success" == "true" ]]; then
        # Test 2: Verify public IP (optional but recommended)
        local tunnel_ip=""
        tunnel_ip=$(curl -sf -4 --socks5 127.0.0.1:10803 --max-time 30 https://api.ipify.org 2>/dev/null || true)
        [[ -z "$tunnel_ip" ]] && tunnel_ip=$(curl -sf -4 --socks5 127.0.0.1:10803 --max-time 30 https://ifconfig.me 2>/dev/null || true)

        if [[ -n "$tunnel_ip" ]]; then
            log_success "dnstt tunnel working, exit IP: $tunnel_ip"
            RESULTS[dnstt]="pass"
            DETAILS[dnstt]="DNS tunnel to $domain working (exit IP: $tunnel_ip)"
        else
            log_success "dnstt tunnel established to $domain"
            RESULTS[dnstt]="pass"
            DETAILS[dnstt]="DNS tunnel to $domain working"
        fi
    else
        detail="Tunnel established but connectivity test failed (DNS tunneling is slow)"
        if [[ -s "$error_log" ]]; then
            local error_msg
            error_msg=$(tail -3 "$error_log" 2>/dev/null | tr '\n' ' ' || true)
            [[ -n "$error_msg" ]] && detail="$detail - $error_msg"
        fi
        log_warn "$detail"
        RESULTS[dnstt]="warn"
        DETAILS[dnstt]="$detail"
    fi

    kill $pid 2>/dev/null || true
    wait $pid 2>/dev/null || true
}

# Test Slipstream (QUIC-over-DNS tunnel)
test_slipstream() {
    log_info "Testing Slipstream (DNS tunnel)..."

    local config_file=""
    local detail=""

    # Find slipstream config file (the .conf carries the tunnel domain; keep it
    # first so it wins over slipstream-cert.pem, which has no domain).
    for f in "$CONFIG_DIR"/slipstream-client.conf "$CONFIG_DIR"/slipstream*.txt "$CONFIG_DIR"/*slipstream*; do
        if [[ -f "$f" ]]; then
            config_file="$f"
            break
        fi
    done

    if [[ -z "$config_file" ]]; then
        detail="No Slipstream config found in bundle"
        log_warn "$detail"
        RESULTS[slipstream]="skip"
        DETAILS[slipstream]="$detail"
        return
    fi

    log_debug "Using config: $config_file"

    # Extract domain (e.g., s.example.com)
    local domain=$(grep -oE 's\.[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}' "$config_file" 2>/dev/null | head -1 || true)

    if [[ -z "$domain" ]]; then
        detail="Could not extract Slipstream tunnel domain from config"
        log_error "$detail"
        RESULTS[slipstream]="fail"
        DETAILS[slipstream]="$detail"
        return
    fi

    # Find cert file
    local cert_file=""
    for f in "$CONFIG_DIR"/slipstream-cert.pem "/slipstream/cert.pem"; do
        [[ -f "$f" ]] && cert_file="$f" && break
    done

    if [[ -z "$cert_file" ]]; then
        detail="Slipstream certificate not found"
        log_warn "$detail"
        RESULTS[slipstream]="warn"
        DETAILS[slipstream]="Domain: $domain, but missing cert for full test"
        return
    fi

    # Check if slipstream-client is available
    if ! command -v slipstream-client >/dev/null 2>&1; then
        RESULTS[slipstream]="warn"
        DETAILS[slipstream]="slipstream-client not available, config looks valid for $domain"
        return
    fi

    log_debug "Starting slipstream-client tunnel..."
    local error_log="$TEMP_DIR/slipstream-error.log"

    # Start slipstream-client in resolver mode
    # slipstream-client is a TCP tunnel: local TCP port → DNS tunnel → server's sing-box:1080 (SOCKS5)
    slipstream-client --domain "$domain" --cert "$cert_file" --resolver 1.1.1.1:53 --tcp-listen-host 127.0.0.1 --tcp-listen-port 10804 2>"$error_log" &
    local pid=$!

    # Give it time to establish the tunnel
    sleep 5

    if ! kill -0 $pid 2>/dev/null; then
        detail="slipstream-client failed to start"
        if [[ -s "$error_log" ]]; then
            local error_msg
            error_msg=$(tail -3 "$error_log" 2>/dev/null | tr '\n' ' ' || true)
            [[ -n "$error_msg" ]] && detail="slipstream error: $error_msg"
        fi
        log_error "$detail"
        RESULTS[slipstream]="fail"
        DETAILS[slipstream]="$detail"
        return
    fi

    log_debug "slipstream-client running (PID $pid), testing connectivity..."

    local test_success=false

    # Test connectivity through the tunnel
    if curl -sf -4 --socks5 127.0.0.1:10804 --max-time "$TEST_TIMEOUT" "$TEST_URL" >/dev/null 2>&1; then
        log_debug "Basic connectivity test passed"
        test_success=true
    else
        log_debug "Basic connectivity test failed, trying extended timeout..."
        if curl -sf -4 --socks5 127.0.0.1:10804 --max-time 30 "$TEST_URL" >/dev/null 2>&1; then
            log_debug "Extended timeout test passed"
            test_success=true
        fi
    fi

    if [[ "$test_success" == "true" ]]; then
        local tunnel_ip=""
        tunnel_ip=$(curl -sf -4 --socks5 127.0.0.1:10804 --max-time 30 https://api.ipify.org 2>/dev/null || true)
        [[ -z "$tunnel_ip" ]] && tunnel_ip=$(curl -sf -4 --socks5 127.0.0.1:10804 --max-time 30 https://ifconfig.me 2>/dev/null || true)

        if [[ -n "$tunnel_ip" ]]; then
            log_success "Slipstream tunnel working, exit IP: $tunnel_ip"
            RESULTS[slipstream]="pass"
            DETAILS[slipstream]="DNS tunnel to $domain working (exit IP: $tunnel_ip)"
        else
            log_success "Slipstream tunnel established to $domain"
            RESULTS[slipstream]="pass"
            DETAILS[slipstream]="DNS tunnel to $domain working"
        fi
    else
        detail="Tunnel established but connectivity test failed (DNS tunneling is slow)"
        if [[ -s "$error_log" ]]; then
            local error_msg
            error_msg=$(tail -3 "$error_log" 2>/dev/null | tr '\n' ' ' || true)
            [[ -n "$error_msg" ]] && detail="$detail - $error_msg"
        fi
        log_warn "$detail"
        RESULTS[slipstream]="warn"
        DETAILS[slipstream]="$detail"
    fi

    kill $pid 2>/dev/null || true
    wait $pid 2>/dev/null || true
}

# Run trusttunnel_client on ONE transport and fetch through the tunnel. Sets
# TT_PASS_RESULT (ok|notun|fail), TT_PASS_DETAIL, TT_PASS_EXIT_IP, TT_PASS_ISOLATED.
trusttunnel_transport_pass() {
    local proto="$1" base_config="$2" server_ip="$3" port="$4"
    local config="$TEMP_DIR/trusttunnel-$proto.toml" log="$TEMP_DIR/trusttunnel-$proto.log"
    TT_PASS_RESULT="fail"; TT_PASS_DETAIL=""; TT_PASS_EXIT_IP=""; TT_PASS_ISOLATED=false

    sed -e "s|^upstream_protocol[[:space:]]*=.*|upstream_protocol = \"$proto\"|" \
        -e 's|^upstream_fallback_protocol[[:space:]]*=.*|upstream_fallback_protocol = ""|' \
        "$base_config" > "$config"

    # The client falls back to the other transport on its own even with no
    # fallback configured, so an "http3" pass could succeed over TCP. Block it.
    local rule=()
    case "$proto" in
        http2) rule=(OUTPUT -d "$server_ip" -p udp --dport "$port" -j DROP) ;;
        http3) rule=(OUTPUT -d "$server_ip" -p tcp --dport "$port" -j REJECT) ;;
    esac
    if iptables -I "${rule[@]}" 2>/dev/null; then TT_PASS_ISOLATED=true; fi

    # TrustTunnel client creates TUN interface (full VPN)
    trusttunnel_client --config "$config" >"$log" 2>&1 &
    local pid=$!
    sleep 8

    if ! kill -0 "$pid" 2>/dev/null; then
        # Match the client's TUN error exactly. A bare "tun" matched its own name
        # on every log line, so ANY early exit (bad auth too) read as "no TUN".
        if grep -q "Failed to initialize tunnel\|TUNSETIFF failed" "$log" 2>/dev/null; then
            TT_PASS_RESULT="notun"
        else
            local reason
            reason=$(grep -E 'ERROR|fatal|Failed to ping' "$log" 2>/dev/null | tail -2 | sed -E 's/^[0-9.: ]+//' | tr '\n"' '  ' || true)
            TT_PASS_DETAIL="client exited before connecting${reason:+: $reason}"
        fi
    elif curl -sf --max-time "$TEST_TIMEOUT" "$TEST_URL" >/dev/null 2>&1 && kill -0 "$pid" 2>/dev/null; then
        # Must still be running: a dead client drops its routes and the fetch goes direct.
        TT_PASS_RESULT="ok"
        TT_PASS_EXIT_IP=$(curl -sf --max-time "$TEST_TIMEOUT" https://api.ipify.org 2>/dev/null || \
                          curl -sf --max-time "$TEST_TIMEOUT" https://ifconfig.me 2>/dev/null || true)
    else
        TT_PASS_DETAIL="no traffic through the tunnel"
        local error_msg
        error_msg=$(grep -i "error\|fail\|unreachable\|timeout\|refused" "$log" 2>/dev/null | tail -3 | tr '\n"' '  ' || true)
        [[ -n "$error_msg" ]] && TT_PASS_DETAIL="$error_msg"
    fi

    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    if [[ "$TT_PASS_ISOLATED" == "true" ]]; then iptables -D "${rule[@]}" 2>/dev/null || true; fi
    rm -f "$config"
    return 0
}

# Test TrustTunnel
# Note: TrustTunnel CLI uses TUN interface (full VPN), not SOCKS proxy
test_trusttunnel() {
    log_info "Testing TrustTunnel..."

    local config_file=""
    local detail=""

    # Find TrustTunnel config - prefer TOML for full test
    for f in "$CONFIG_DIR"/trusttunnel.toml "$CONFIG_DIR"/trusttunnel.json "$CONFIG_DIR"/trusttunnel.txt; do
        [[ -f "$f" ]] && config_file="$f" && break
    done

    if [[ -z "$config_file" ]]; then
        detail="No TrustTunnel config found in bundle"
        log_warn "$detail"
        RESULTS[trusttunnel]="skip"
        DETAILS[trusttunnel]="$detail"
        return
    fi

    log_debug "Using config: $config_file"

    # Parse config to get endpoint info for reachability test
    local endpoint="" username="" password="" server_ip="" host="" port=""

    if [[ "$config_file" == *.toml ]]; then
        # Validate it really is TOML before field-scraping. The per-field greps
        # below "succeed" even on a syntactically broken file — which is how a
        # malformed `has_ipv6` shipped unnoticed (a shell expression concatenated
        # "true" with the IPv6 address, e.g. `has_ipv6 = true2001:db8::1`): every
        # field still grepped fine, yet the client could not parse the config —
        # and only on IPv6-capable servers, which this runner is not.
        if python3 -c 'import tomllib' 2>/dev/null; then
            if ! python3 -c 'import tomllib,sys; tomllib.load(open(sys.argv[1],"rb"))' "$config_file" 2>/dev/null; then
                detail="TrustTunnel config is not valid TOML: $config_file"
                log_error "$detail"
                RESULTS[trusttunnel]="fail"; DETAILS[trusttunnel]="$detail"
                return
            fi
        fi
        # Bare-boolean check — catches the same class even without tomllib.
        local _ttkey
        for _ttkey in has_ipv6 killswitch_enabled post_quantum_group_enabled skip_verification anti_dpi; do
            if grep -qE "^${_ttkey}[[:space:]]*=" "$config_file" \
               && ! grep -qE "^${_ttkey}[[:space:]]*=[[:space:]]*(true|false)[[:space:]]*$" "$config_file"; then
                detail="TrustTunnel config has a malformed boolean: $(grep -E "^${_ttkey}[[:space:]]*=" "$config_file" | head -1)"
                log_error "$detail"
                RESULTS[trusttunnel]="fail"; DETAILS[trusttunnel]="$detail"
                return
            fi
        done

        # Parse TOML config
        host=$(grep -E '^hostname\s*=' "$config_file" | head -1 | sed 's/.*=\s*"\([^"]*\)".*/\1/' || true)
        server_ip=$(grep -E '^addresses\s*=' "$config_file" | head -1 | sed 's/.*\["\([^"]*\)".*/\1/' | cut -d: -f1 || true)
        port=$(grep -E '^addresses\s*=' "$config_file" | head -1 | sed 's/.*:\([0-9]*\)".*/\1/' || true)
        username=$(grep -E '^username\s*=' "$config_file" | head -1 | sed 's/.*=\s*"\([^"]*\)".*/\1/' || true)
        password=$(grep -E '^password\s*=' "$config_file" | head -1 | sed 's/.*=\s*"\([^"]*\)".*/\1/' || true)
        endpoint="${host}:${port:-4443}"
    elif [[ "$config_file" == *.json ]]; then
        # Support both old and new field names
        endpoint=$(jq -r '.ip_address // .endpoint // empty' "$config_file" 2>/dev/null || true)
        server_ip=$(jq -r '.domain // .server_ip // empty' "$config_file" 2>/dev/null || true)
        username=$(jq -r '.username // empty' "$config_file" 2>/dev/null || true)
        password=$(jq -r '.password // empty' "$config_file" 2>/dev/null || true)
        host="${endpoint%:*}"
        port="${endpoint##*:}"
    else
        # Support both old and new field names in txt files
        endpoint=$(grep -iE "^(IP Address|Endpoint):" "$config_file" | sed 's/^[^:]*:[[:space:]]*//' | tr -d ' \r' | head -1 || true)
        server_ip=$(grep -iE "^(Domain|Server IP):" "$config_file" | sed 's/^[^:]*:[[:space:]]*//' | tr -d ' \r' | head -1 || true)
        username=$(grep -i "^Username:" "$config_file" | sed 's/^[^:]*:[[:space:]]*//' | tr -d ' \r' | head -1 || true)
        password=$(grep -i "^Password:" "$config_file" | sed 's/^[^:]*:[[:space:]]*//' | tr -d ' \r' | head -1 || true)
        host="${endpoint%:*}"
        port="${endpoint##*:}"
    fi

    [[ -z "$port" ]] && port="4443"
    [[ -z "$host" ]] && host="$server_ip"
    [[ -z "$server_ip" ]] && server_ip="$host"

    log_debug "Parsed: host=$host port=$port username=$username"

    if [[ -z "$host" ]] || [[ -z "$username" ]] || [[ -z "$password" ]]; then
        detail="Could not parse TrustTunnel config (missing endpoint/username/password)"
        log_error "$detail"
        RESULTS[trusttunnel]="fail"
        DETAILS[trusttunnel]="$detail"
        return
    fi

    # Check if trusttunnel_client is available and TUN device is accessible
    local can_full_test=true
    if ! command -v trusttunnel_client >/dev/null 2>&1; then
        log_debug "trusttunnel_client not available"
        can_full_test=false
    elif [[ ! -c /dev/net/tun ]]; then
        log_debug "TUN device not available (/dev/net/tun not found or not a character device)"
        can_full_test=false
    fi

    if [[ "$can_full_test" != "true" ]]; then
        log_debug "Full VPN test not possible, testing endpoint reachability..."

        # Test endpoint reachability via TCP
        if nc -z -w 3 "$server_ip" "$port" 2>/dev/null || curl -sf --max-time 3 "https://${host}:${port}" -o /dev/null 2>/dev/null; then
            log_success "TrustTunnel config valid, endpoint reachable: ${host}:${port}"
            RESULTS[trusttunnel]="pass"
            DETAILS[trusttunnel]="Config valid, endpoint ${server_ip}:${port} reachable (TUN not available for full VPN test)"
        else
            log_warn "TrustTunnel config valid, endpoint may not be reachable: ${host}:${port}"
            RESULTS[trusttunnel]="warn"
            DETAILS[trusttunnel]="Config valid, endpoint ${server_ip}:${port} not reachable (may be blocked)"
        fi
        return
    fi

    # Full test with trusttunnel_client
    local test_config="$TEMP_DIR/trusttunnel-test.toml"

    # Use TOML config if available, otherwise generate one
    if [[ "$config_file" == *.toml ]]; then
        cp "$config_file" "$test_config"
    else
        # Generate temporary TOML config for testing
        cat > "$test_config" <<EOF
loglevel = "info"
vpn_mode = "general"
killswitch_enabled = false
post_quantum_group_enabled = true

[endpoint]
hostname = "$host"
dns_upstreams = ["tls://1.1.1.1"]
addresses = ["$server_ip:$port"]
has_ipv6 = false
username = "$username"
password = "$password"
upstream_protocol = "http2"
upstream_fallback_protocol = "http3"

[listener.tun]
included_routes = ["0.0.0.0/0"]
excluded_routes = ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"]
mtu_size = 1280
EOF
    fi

    # One pass per transport. The bundle prefers HTTP/2 and falls back to HTTP/3,
    # so a single run only ever proved whichever transport came up first.
    local proto label passed="" failed="" exit_ip="" isolated=true
    for proto in http2 http3; do
        label="HTTP/2"; [[ "$proto" == "http3" ]] && label="HTTP/3"
        log_debug "Starting trusttunnel_client over $label..."
        trusttunnel_transport_pass "$proto" "$test_config" "$server_ip" "$port"
        [[ "$TT_PASS_ISOLATED" == "true" ]] || isolated=false
        case "$TT_PASS_RESULT" in
            ok)
                passed="${passed:+$passed and }$label"
                [[ -n "$TT_PASS_EXIT_IP" ]] && exit_ip="$TT_PASS_EXIT_IP"
                ;;
            notun)
                # TUN worked for the previous transport, so this is a real failure.
                if [[ -n "$passed" ]]; then
                    failed="${failed:+$failed; }$label: client could not create its TUN listener"
                    continue
                fi
                log_debug "TUN interface creation failed, falling back to endpoint reachability test..."
                rm -f "$test_config"
                if nc -z -w 3 "$server_ip" "$port" 2>/dev/null || curl -sf --max-time 3 "https://${host}:${port}" -o /dev/null 2>/dev/null; then
                    log_success "TrustTunnel config valid, endpoint reachable: ${host}:${port}"
                    RESULTS[trusttunnel]="pass"
                    DETAILS[trusttunnel]="Config valid, endpoint ${server_ip}:${port} reachable (TUN unavailable for full VPN test)"
                else
                    log_warn "TrustTunnel config valid, endpoint may not be reachable: ${host}:${port}"
                    RESULTS[trusttunnel]="warn"
                    DETAILS[trusttunnel]="Config valid, endpoint ${server_ip}:${port} not reachable (may be blocked)"
                fi
                return
                ;;
            *)
                failed="${failed:+$failed; }$label: $TT_PASS_DETAIL"
                ;;
        esac
    done
    rm -f "$test_config"

    # Without the firewall the client may have switched transport: say so.
    local note=""
    [[ "$isolated" == "true" ]] || note=" (transports not isolated: iptables unavailable)"

    if [[ -z "$failed" ]]; then
        detail="Connected via TrustTunnel VPN over $passed${exit_ip:+, exit IP: $exit_ip}$note"
        log_success "$detail"
        RESULTS[trusttunnel]="pass"
        DETAILS[trusttunnel]="$detail"
    else
        detail="${passed:+$passed ok; }$failed$note"
        log_error "TrustTunnel: $detail"
        RESULTS[trusttunnel]="fail"
        DETAILS[trusttunnel]="$detail"
    fi
}

# Test XHTTP (VLESS+XHTTP+Reality via Xray-core)
test_xhttp() {
    log_info "Testing XHTTP (VLESS+XHTTP+Reality)..."

    local config_file=""
    local detail=""

    # Find XHTTP config
    for f in "$CONFIG_DIR"/xhttp-vless.txt "$CONFIG_DIR"/xhttp.txt; do
        if [[ -f "$f" ]] && grep -q "^vless://" "$f" 2>/dev/null; then
            config_file="$f"
            break
        fi
    done

    if [[ -z "$config_file" ]]; then
        detail="No XHTTP config found in bundle"
        log_warn "$detail"
        RESULTS[xhttp]="skip"
        DETAILS[xhttp]="$detail"
        return
    fi

    # Check if xray binary is available
    if ! command -v xray &>/dev/null; then
        detail="Xray-core not installed (rebuild client image to add XHTTP support)"
        log_warn "$detail"
        RESULTS[xhttp]="skip"
        DETAILS[xhttp]="$detail"
        return
    fi

    log_debug "Using config: $config_file"

    # Parse VLESS URI
    local uri=$(cat "$config_file" | head -1 | tr -d '\n\r')
    local uuid=$(extract_auth "$uri" "vless")
    local server=$(extract_host "$uri")
    local port=$(extract_port "$uri")
    local sni=$(extract_param "$uri" "sni")
    local pbk=$(extract_param "$uri" "pbk")
    local sid=$(extract_param "$uri" "sid")
    local fp=$(extract_param "$uri" "fp")

    [[ -z "$fp" ]] && fp="chrome"
    [[ -z "$port" ]] && port="2096"
    port=$(echo "$port" | tr -cd '0-9')
    [[ -z "$port" ]] && port="2096"

    log_debug "Parsed: server=$server port=$port uuid=$uuid sni=$sni"

    if [[ -z "$server" ]] || [[ -z "$uuid" ]] || [[ -z "$sni" ]] || [[ -z "$pbk" ]]; then
        detail="Failed to parse XHTTP URI (missing required fields)"
        log_error "$detail"
        RESULTS[xhttp]="fail"
        DETAILS[xhttp]="$detail"
        return
    fi

    # Generate Xray-core config (different format from sing-box)
    local client_config="$TEMP_DIR/xhttp-client.json"
    cat > "$client_config" << EOF
{
  "log": {"loglevel": "error"},
  "inbounds": [{
    "listen": "127.0.0.1",
    "port": 10806,
    "protocol": "socks",
    "settings": {"udp": true}
  }],
  "outbounds": [{
    "protocol": "vless",
    "settings": {
      "vnext": [{
        "address": "$server",
        "port": $port,
        "users": [{"id": "$uuid", "encryption": "none", "flow": ""}]
      }]
    },
    "streamSettings": {
      "network": "xhttp",
      "security": "reality",
      "realitySettings": {
        "serverName": "$sni",
        "fingerprint": "$fp",
        "publicKey": "$pbk",
        "shortId": "$sid"
      }
    }
  }]
}
EOF

    log_debug "Generated Xray config: $(cat "$client_config")"

    if ! jq empty "$client_config" 2>/dev/null; then
        detail="Generated invalid JSON config"
        log_error "$detail"
        RESULTS[xhttp]="fail"
        DETAILS[xhttp]="$detail"
        return
    fi

    # Start Xray and test
    local error_log="$TEMP_DIR/xhttp-error.log"
    xray run -c "$client_config" 2>"$error_log" &
    local pid=$!
    sleep 3

    if ! kill -0 $pid 2>/dev/null; then
        detail="Xray failed to start"
        if [[ -s "$error_log" ]]; then
            local error_msg=$(tail -5 "$error_log" 2>/dev/null | tr '\n' ' ' || true)
            detail="Xray error: $error_msg"
        fi
        log_error "$detail"
        RESULTS[xhttp]="fail"
        DETAILS[xhttp]="$detail"
        return
    fi

    log_debug "Xray started successfully (PID: $pid)"

    # Test connection via SOCKS5
    log_debug "Testing connectivity via SOCKS5 on port 10806..."
    if curl -sf -4 --socks5 127.0.0.1:10806 --max-time "$TEST_TIMEOUT" "$TEST_URL" >/dev/null 2>&1; then
        local exit_ip=""
        exit_ip=$(curl -sf -4 --socks5 127.0.0.1:10806 --max-time "$TEST_TIMEOUT" https://api.ipify.org 2>/dev/null || \
                  curl -sf -4 --socks5 127.0.0.1:10806 --max-time "$TEST_TIMEOUT" https://ifconfig.me 2>/dev/null || true)
        if [[ -n "$exit_ip" ]]; then
            log_success "XHTTP connection successful (exit IP: $exit_ip)"
            RESULTS[xhttp]="pass"
            DETAILS[xhttp]="Connected via VLESS/XHTTP/Reality (Xray-core), exit IP: $exit_ip"
        else
            log_success "XHTTP connection successful"
            RESULTS[xhttp]="pass"
            DETAILS[xhttp]="Connected via VLESS/XHTTP/Reality (Xray-core)"
        fi
    else
        detail="Connection test failed"
        if [[ -s "$error_log" ]]; then
            local error_msg=$(grep -i "error\|fail\|unreachable\|timeout\|refused" "$error_log" 2>/dev/null | tail -3 | tr '\n' ' ' || true)
            [[ -n "$error_msg" ]] && detail="$error_msg"
        fi
        log_error "$detail"
        RESULTS[xhttp]="fail"
        DETAILS[xhttp]="$detail"
    fi

    kill $pid 2>/dev/null || true
    wait $pid 2>/dev/null || true
}

test_telemt() {
    log_info "Testing Telegram MTProxy (telemt)..."

    local config_file=""
    local detail=""

    # Find telemt proxy link
    for f in "$CONFIG_DIR"/telegram-proxy-link.txt; do
        [[ -f "$f" ]] && config_file="$f" && break
    done

    if [[ -z "$config_file" ]]; then
        detail="No telemt config found in bundle"
        log_warn "$detail"
        RESULTS[telemt]="skip"
        DETAILS[telemt]="$detail"
        return
    fi

    log_debug "Using config: $config_file"

    # Parse tg://proxy link to extract server and port
    local tg_link
    tg_link=$(cat "$config_file" | tr -d '\n\r')
    log_debug "tg:// link: ${tg_link:0:60}..."

    local server port
    server=$(echo "$tg_link" | sed -n 's/.*server=\([^&]*\).*/\1/p' || true)
    port=$(echo "$tg_link" | sed -n 's/.*port=\([^&]*\).*/\1/p' || true)

    if [[ -z "$server" ]] || [[ -z "$port" ]]; then
        detail="Failed to parse telemt proxy link"
        log_error "$detail"
        RESULTS[telemt]="fail"
        DETAILS[telemt]="$detail"
        return
    fi

    log_debug "Parsed: server=$server port=$port"

    # Step 1: TCP reachability. A hard MTProto test needs a Telegram client, but
    # we can go beyond nc -z by probing telemt's Fake-TLS front.
    if ! nc -z -w 5 "$server" "$port" 2>/dev/null; then
        detail="TCP connection to $server:$port failed (port blocked or service down)"
        log_error "  $detail"
        RESULTS[telemt]="fail"; DETAILS[telemt]="$detail"
        return
    fi

    # Step 2: Fake-TLS handshake probe. The tg:// secret is ee<16-byte hex><hex(domain)>;
    # decode the fronted domain and offer it as SNI. telemt in tls mode answers a
    # TLS hello (fronting the decoy), so a completed handshake means the Fake-TLS
    # layer is actually responding — not just an open socket.
    local sni=""
    local secret_field; secret_field=$(echo "$tg_link" | sed -n 's/.*secret=\([^&]*\).*/\1/p')
    local rest="${secret_field#ee}"          # strip the ee (Fake-TLS) marker
    local domain_hex="${rest:32}"            # after the 16-byte (32 hex) secret
    if [[ -n "$domain_hex" && "$domain_hex" =~ ^([0-9a-fA-F]{2})+$ ]]; then
        sni=$(printf '%b' "$(echo "$domain_hex" | sed 's/\(..\)/\\x\1/g')" 2>/dev/null)
    fi
    log_debug "Fake-TLS SNI (decoded): ${sni:-<none>}"

    if command -v openssl >/dev/null 2>&1; then
        local sni_arg=()
        [[ -n "$sni" ]] && sni_arg=(-servername "$sni")
        if echo | timeout 8 openssl s_client -connect "$server:$port" "${sni_arg[@]}" 2>/dev/null | grep -q 'BEGIN CERTIFICATE'; then
            detail="Port $port reachable + Fake-TLS handshake OK${sni:+ (fronting $sni)} — verify end-to-end in the Telegram app"
            log_success "  $detail"
            RESULTS[telemt]="pass"; DETAILS[telemt]="$detail"
            return
        fi
        detail="Port $port reachable but Fake-TLS handshake didn't complete — verify in the Telegram app"
        log_warn "  $detail"
        RESULTS[telemt]="warn"; DETAILS[telemt]="$detail"
        return
    fi

    detail="Port $port reachable — use the Telegram app to verify the proxy (openssl absent, skipped Fake-TLS probe)"
    log_info "  $detail"
    RESULTS[telemt]="pass"; DETAILS[telemt]="$detail"
}

# Test CDN (VLESS + WebSocket, fronted through Cloudflare). Real SOCKS exit-IP
# test via a sing-box VLESS/ws outbound. warn-on-fail: CDN depends on the
# operator's Cloudflare setup (proxied record + Origin Rule -> 2082 + SSL mode),
# so a failure here usually means that's incomplete, not that MoaV is broken.
test_cdn() {
    log_info "Testing CDN (VLESS+WS via Cloudflare)..."

    local config_file="" detail=""
    for f in "$CONFIG_DIR"/cdn-vless.txt "$CONFIG_DIR"/cdn*.txt; do
        [[ -f "$f" ]] && config_file="$f" && break
    done
    if [[ -z "$config_file" ]]; then
        detail="No CDN config found in bundle"
        log_warn "$detail"
        RESULTS[cdn]="skip"; DETAILS[cdn]="$detail"; return
    fi

    local uri; uri=$(cat "$config_file" | tr -d '\n\r')
    local uuid; uuid=$(extract_auth "$uri" "vless")
    local server; server=$(extract_host "$uri")
    local port; port=$(extract_port "$uri"); port=$(echo "$port" | tr -cd '0-9'); [[ -z "$port" ]] && port="443"
    local path; path=$(extract_param "$uri" "path")
    local sni; sni=$(extract_param "$uri" "sni")
    local ws_host; ws_host=$(extract_param "$uri" "host")
    # URL-decode the path (bundle percent-encodes it)
    path=$(printf '%b' "${path//%/\\x}" 2>/dev/null || echo "$path")
    [[ -z "$path" ]] && path="/"
    [[ -z "$sni" ]] && sni="$server"
    [[ -z "$ws_host" ]] && ws_host="$server"

    if [[ -z "$uuid" || -z "$server" ]]; then
        detail="Failed to parse CDN VLESS URI"
        log_error "$detail"; RESULTS[cdn]="fail"; DETAILS[cdn]="$detail"; return
    fi
    log_debug "Parsed: server=$server port=$port sni=$sni host=$ws_host path=$path"

    local client_config="$TEMP_DIR/cdn-client.json"
    cat > "$client_config" << EOF
{
  "log": {"level": "error"},
  "inbounds": [
    {"type": "socks", "listen": "127.0.0.1", "listen_port": 10808}
  ],
  "outbounds": [
    {
      "type": "vless",
      "tag": "proxy",
      "server": "$server",
      "server_port": $port,
      "uuid": "$uuid",
      "tls": {"enabled": true, "server_name": "$sni", "utls": {"enabled": true, "fingerprint": "chrome"}},
      "transport": {"type": "ws", "path": "$path", "headers": {"Host": "$ws_host"}}
    }
  ],
  "route": {"final": "proxy"}
}
EOF

    if ! jq empty "$client_config" 2>/dev/null; then
        detail="Generated invalid JSON config"
        log_error "$detail"; RESULTS[cdn]="fail"; DETAILS[cdn]="$detail"; return
    fi

    local error_log="$TEMP_DIR/cdn-error.log"
    sing-box run -c "$client_config" 2>"$error_log" &
    local pid=$!
    sleep 3

    if ! kill -0 $pid 2>/dev/null; then
        detail="sing-box failed to start"
        [[ -s "$error_log" ]] && detail="sing-box error: $(tail -5 "$error_log" 2>/dev/null | tr '\n' ' ' || true)"
        log_error "$detail"; RESULTS[cdn]="fail"; DETAILS[cdn]="$detail"; return
    fi

    if curl -sf -4 --socks5 127.0.0.1:10808 --max-time "$TEST_TIMEOUT" "$TEST_URL" >/dev/null 2>&1; then
        local exit_ip=""
        exit_ip=$(curl -sf -4 --socks5 127.0.0.1:10808 --max-time "$TEST_TIMEOUT" https://api.ipify.org 2>/dev/null || true)
        log_success "CDN connection successful${exit_ip:+ (exit IP: $exit_ip)}"
        RESULTS[cdn]="pass"; DETAILS[cdn]="Connected via CDN${exit_ip:+, exit IP: $exit_ip}"
    else
        detail="CDN connection failed — check the Cloudflare proxied record, Origin Rule (-> port 2082), and SSL/TLS = Flexible"
        [[ -s "$error_log" ]] && { local em; em=$(grep -i 'error\|fail\|timeout\|refused\|tls' "$error_log" 2>/dev/null | tail -3 | tr '\n' ' ' || true); [[ -n "$em" ]] && detail="$detail — $em"; }
        log_warn "$detail"
        RESULTS[cdn]="warn"; DETAILS[cdn]="$detail"
    fi

    kill $pid 2>/dev/null || true
    wait $pid 2>/dev/null || true
}

# Test WireGuard-over-wstunnel. Mirrors test_wireguard's level (config validation
# + endpoint reachability), plus verifies the tunnel port speaks wss:// TLS (the
# 1.9.0 hardening) rather than plain ws://.
test_wstunnel() {
    log_info "Testing WireGuard-over-wstunnel..."

    local conf="" detail=""
    for f in "$CONFIG_DIR"/moav-*-wgws.conf "$CONFIG_DIR"/wireguard-wstunnel.conf; do
        [[ -f "$f" ]] && conf="$f" && break
    done
    if [[ -z "$conf" ]]; then
        detail="No wireguard-wstunnel config found in bundle"
        log_warn "$detail"
        RESULTS[wstunnel]="skip"; DETAILS[wstunnel]="$detail"; return
    fi

    # The .conf points WireGuard at the local wstunnel endpoint (127.0.0.1); the
    # real server + port live in the "wstunnel client ... wss://host:port" line.
    # That command is rendered into README.html (there is no separate
    # wireguard-instructions.txt in the bundle), so read it from there — with a
    # fallback to a .txt if a future bundle ships one. Extraction stops at the
    # first space, quote or `<` so the surrounding HTML tag is trimmed.
    # Match the command line specifically ('wstunnel client -L …'), not the
    # surrounding prose ("run the wstunnel client to create a tunnel:"), then
    # take the ws(s):// endpoint. Extraction stops at space/quote/`<` to trim
    # the HTML tag around it in README.html.
    local url=""
    for instr in "$CONFIG_DIR/wireguard-instructions.txt" "$CONFIG_DIR/README.html"; do
        [[ -f "$instr" ]] || continue
        url=$(grep -oE 'wstunnel client -L[^<"]*' "$instr" 2>/dev/null \
              | grep -oE '(wss?)://[^ <"]+' | head -1 || true)
        [[ -n "$url" ]] && break
    done
    local scheme="${url%%://*}"
    local hostport="${url#*://}"; hostport="${hostport%%/*}"
    local server="${hostport%:*}" port="${hostport##*:}"
    [[ -z "$port" || "$port" == "$server" ]] && port="8080"

    if ! grep -q '\[Interface\]' "$conf" || ! grep -q '\[Peer\]' "$conf"; then
        detail="Invalid wireguard-wstunnel config format"
        log_error "$detail"; RESULTS[wstunnel]="fail"; DETAILS[wstunnel]="$detail"; return
    fi
    if [[ -z "$server" ]]; then
        detail="Config valid but couldn't parse the wstunnel server from instructions"
        log_warn "$detail"; RESULTS[wstunnel]="warn"; DETAILS[wstunnel]="$detail"; return
    fi
    log_debug "wstunnel endpoint: $scheme://$server:$port"

    # Reachability + wss:// verification
    if [[ "$scheme" == "wss" ]] && command -v openssl >/dev/null 2>&1; then
        if echo | timeout 8 openssl s_client -connect "$server:$port" -servername "$server" 2>/dev/null | grep -q 'BEGIN CERTIFICATE'; then
            log_success "wstunnel reachable and serving wss:// (TLS) on $server:$port"
            RESULTS[wstunnel]="pass"; DETAILS[wstunnel]="Config valid; wss:// TLS endpoint up on $server:$port"
            return
        fi
    fi
    if nc -z -w 5 "$server" "$port" 2>/dev/null; then
        local note="port reachable"
        [[ "$scheme" == "wss" ]] && note="$note (wss:// TLS handshake not confirmed)"
        log_warn "wstunnel $server:$port $note"
        RESULTS[wstunnel]="warn"; DETAILS[wstunnel]="Config valid; $note — bring up the tunnel to verify end-to-end"
    else
        detail="wstunnel endpoint $server:$port not reachable (may be blocked or wstunnel not started)"
        log_warn "$detail"
        RESULTS[wstunnel]="warn"; DETAILS[wstunnel]="Config valid; $detail"
    fi
}

# Test MasterDNS. No standalone MasterDNS client ships in this harness (it's a
# MahsaNG v16 component), so this validates the bundled client config and that
# the tunnel domain is delegated through public DNS. It carries no traffic.
test_masterdns() {
    log_info "Testing MasterDNS..."
    local f="$CONFIG_DIR/masterdns-client_config.toml"
    if [[ ! -f "$f" ]]; then
        log_warn "No MasterDNS config in bundle"
        RESULTS[masterdns]="skip"; DETAILS[masterdns]="No MasterDNS config in bundle"; return
    fi
    local domain key method
    domain=$(sed -nE 's/^DOMAINS[[:space:]]*=[[:space:]]*\["([^"]+)".*/\1/p' "$f" | head -1)
    key=$(sed -nE 's/^ENCRYPTION_KEY[[:space:]]*=[[:space:]]*"([^"]*)".*/\1/p' "$f" | head -1)
    method=$(sed -nE 's/^DATA_ENCRYPTION_METHOD[[:space:]]*=[[:space:]]*([0-9]+).*/\1/p' "$f" | head -1)
    local problems=""
    [[ -n "$domain" && "$domain" == *.* ]] || problems+="DOMAINS missing; "
    [[ -n "$key" && "$key" != "KEY_NOT_GENERATED" ]] || problems+="ENCRYPTION_KEY not generated; "
    [[ -n "$method" ]] || problems+="DATA_ENCRYPTION_METHOD missing; "
    if [[ -n "$problems" ]]; then
        log_error "  MasterDNS config invalid: $problems"
        RESULTS[masterdns]="fail"; DETAILS[masterdns]="Bundle config invalid: ${problems%; }"; return
    fi

    # The tunnel needs the domain delegated to this server. Arbitrary names under
    # it SERVFAIL through public resolvers (masterdns only answers its own
    # protocol), so check the NS delegation instead.
    local ns=""
    if command -v dig >/dev/null 2>&1; then
        ns=$(dig +short +tries=2 +time=5 @1.1.1.1 "$domain" NS 2>/dev/null | head -1)
    fi
    if [[ -n "$ns" ]]; then
        local detail="Config valid; $domain is delegated (NS ${ns%.}) via public DNS. Tunnel itself needs a MahsaNG v16 client"
        log_success "  $detail"
        RESULTS[masterdns]="pass"; DETAILS[masterdns]="$detail"
    else
        local detail="Config valid for $domain, but public DNS has no NS delegation for it (or dig/resolver unavailable). Check: moav doctor dns"
        log_warn "  $detail"
        RESULTS[masterdns]="warn"; DETAILS[masterdns]="$detail"
    fi
}

# Test GooseRelay. The exit server is only reachable via a Google Apps Script the
# user deploys, so it can't be exercised from the harness. Honest skip.
test_gooserelay() {
    log_info "Testing GooseRelay..."
    local f="$CONFIG_DIR/gooserelay-client_config.json"
    if [[ ! -f "$f" ]]; then
        log_warn "No GooseRelay config in bundle (off by default)"
        RESULTS[gooserelay]="skip"; DETAILS[gooserelay]="No GooseRelay config in bundle"; return
    fi
    local detail="Bundle present; requires a deployed Google Apps Script forwarder to reach the exit — not testable from the harness"
    log_warn "  $detail"
    RESULTS[gooserelay]="skip"; DETAILS[gooserelay]="$detail"
}

# Test Snell. sing-box's client can't speak Snell v5, so this is a TCP-reachability
# check (the port is a plain TCP listener) plus a bundle-config sanity check;
# end-to-end verification needs a real Snell v5 client (Surge 5+/Stash/Mihomo).
test_snell() {
    log_info "Testing Snell..."
    local f="$CONFIG_DIR/snell.txt"
    if [[ ! -f "$f" ]]; then
        log_warn "No Snell config in bundle (off by default)"
        RESULTS[snell]="skip"; DETAILS[snell]="No Snell config in bundle"; return
    fi
    local line server port
    line=$(grep -E '= snell,' "$f" | head -1)
    server=$(echo "$line" | sed -E 's/.*= snell, *([^,]+),.*/\1/' | tr -d ' ')
    port=$(echo "$line" | sed -E 's/.*= snell, *[^,]+, *([0-9]+).*/\1/' | tr -cd '0-9')
    [[ -z "$port" ]] && port="8389"
    if [[ -z "$server" ]]; then
        RESULTS[snell]="fail"; DETAILS[snell]="Could not parse Snell server from bundle config"; return
    fi
    if nc -z -w 5 "$server" "$port" 2>/dev/null; then
        local detail="Port $port reachable on $server; verify end-to-end with a Snell v5 client (Surge 5+/Stash/Mihomo)"
        log_info "  $detail"
        RESULTS[snell]="pass"; DETAILS[snell]="$detail"
    else
        local detail="Snell port $port not reachable on $server (firewall open? ENABLE_SNELL + bootstrap done?)"
        log_warn "  $detail"
        RESULTS[snell]="warn"; DETAILS[snell]="$detail"
    fi
}

# Test Lantern (the lantern-box bearer). The bundle's lantern.json races its
# protocols (Shadowsocks-2022, Samizdat, Reflex, Hysteria2X, ALGeneva) behind a
# urltest group, which on its own would exercise only the fastest of them. So
# one lantern-box client runs the bundle's own outbounds, each behind a local
# proxy that can reach nothing else (results lantern-<protocol>), and the group
# as shipped behind one more. The group's result (lantern) also needs it to
# keep passing traffic with every protocol but one taken away.
# Only lantern-box loads this file: sing-box has no samizdat, reflex, algeneva
# or hysteria2x outbound. Nothing from the bundle is printed, not even with -v:
# it holds the user's credentials and a private key.
LANTERN_BOX_BIN="${LANTERN_BOX_BIN:-lantern-box}"
LANTERN_TEST_PROTOCOLS="shadowsocks samizdat reflex hysteria2 algeneva"
LANTERN_SOCKS_BASE=10810   # the group; each protocol takes the next port up
LANTERN_PID=""

lantern_label() {
    case "$1" in
        shadowsocks) echo "Shadowsocks-2022" ;;
        samizdat)    echo "Samizdat" ;;
        reflex)      echo "Reflex" ;;
        hysteria2)   echo "Hysteria2X" ;;
        algeneva)    echo "ALGeneva" ;;
        *)           echo "$1" ;;
    esac
}

# The local port of a protocol's own proxy.
lantern_local_port() {
    case "$1" in
        shadowsocks) echo $((LANTERN_SOCKS_BASE + 1)) ;;
        samizdat)    echo $((LANTERN_SOCKS_BASE + 2)) ;;
        reflex)      echo $((LANTERN_SOCKS_BASE + 3)) ;;
        hysteria2)   echo $((LANTERN_SOCKS_BASE + 4)) ;;
        algeneva)    echo $((LANTERN_SOCKS_BASE + 5)) ;;
        *)           return 1 ;;
    esac
}

# Record one status and detail for the group and for every protocol in $3.
lantern_set_all() { # <status> <detail> <protocols>
    local p
    RESULTS[lantern]="$1"; DETAILS[lantern]="$2"
    for p in $3; do
        RESULTS[lantern-$p]="$1"; DETAILS[lantern-$p]="$2"
    done
}

# Write the test client config for the bundle config $1: its outbounds and its
# group as they are, a local proxy on the group and one per protocol in $2,
# routed to that protocol alone. The bundle sends private destinations direct;
# that rule is dropped, so no test request has a way around the tunnel.
# With $4, every protocol but that one is pointed at a closed local port, which
# is what a blocked protocol looks like to the group.
lantern_test_config() { # <bundle config> <protocols> <out> [only]
    LANTERN_T_PROTOCOLS="$2" LANTERN_T_ONLY="${4:-}" jq --argjson base "$LANTERN_SOCKS_BASE" '
        (env.LANTERN_T_PROTOCOLS | split(" ") | map(select(length > 0))) as $tags
        | {shadowsocks: 1, samizdat: 2, reflex: 3, hysteria2: 4, algeneva: 5} as $slot
        | env.LANTERN_T_ONLY as $only
        | .outbounds |= map(if .server and $only != "" and .tag != $only
                            then .server = "127.0.0.1" | .server_port = 9 else . end)
        | .inbounds = ([{type: "mixed", tag: "lantern-in", listen: "127.0.0.1", listen_port: $base}]
                       + [$tags[] | {type: "mixed", tag: (. + "-in"), listen: "127.0.0.1", listen_port: ($base + $slot[.])}])
        | .route.rules = ([.route.rules[] | select(has("ip_is_private") | not)]
                          + [$tags[] | {inbound: [. + "-in"], outbound: .}])
    ' "$1" > "$3" 2>/dev/null
}

# Start lantern-box on the config $1, logging to $2; its PID goes to
# LANTERN_PID. Returns once the group's local proxy listens. lantern-box keeps
# a crash.log beside its config, so it runs from that directory, and the GeoIP
# databases it would fetch from a Lantern-run host on start are switched off,
# as on the server.
lantern_start() { # <config> <log>
    ( cd "$(dirname "$1")" && exec "$LANTERN_BOX_BIN" run --config "$1" --geo-city-url "" --geo-isp-url "" ) >"$2" 2>&1 &
    LANTERN_PID=$!
    for _ in $(seq 1 75); do
        (exec 3<>"/dev/tcp/127.0.0.1/$LANTERN_SOCKS_BASE") 2>/dev/null && return 0
        kill -0 "$LANTERN_PID" 2>/dev/null || return 1
        sleep 0.2
    done
    return 1
}

lantern_stop() {
    [[ -n "$LANTERN_PID" ]] || return 0
    kill "$LANTERN_PID" 2>/dev/null || true
    wait "$LANTERN_PID" 2>/dev/null || true
    LANTERN_PID=""
}

# One request through the local proxy on port $1, tried $2 times (3): the first
# dial can race lantern-box's own start, and right after `moav user add` or
# `revoke` the server is restarting (lantern-box has no reload). Prints the
# exit IP when it learns one.
lantern_probe() { # <port> [tries]
    for _ in $(seq 1 "${2:-3}"); do
        if curl -sf -4 --socks5 "127.0.0.1:$1" --max-time "$TEST_TIMEOUT" "$TEST_URL" >/dev/null 2>&1; then
            curl -sf -4 --socks5 "127.0.0.1:$1" --max-time "$TEST_TIMEOUT" https://api.ipify.org 2>/dev/null || \
                curl -sf -4 --socks5 "127.0.0.1:$1" --max-time "$TEST_TIMEOUT" https://ifconfig.me 2>/dev/null || true
            return 0
        fi
        sleep 2
    done
    return 1
}

# The last thing lantern-box logged about the protocol $3, for a failure
# detail: one line, without its colour codes (control characters would break
# the JSON output) and its timestamp. Every credential of the bundle $2 is
# taken out first: this ends up in CI logs, and a secret must never reach it.
lantern_log_excerpt() { # <log> <bundle config> <protocol>
    local text secret
    text=$(grep -i "$3" "$1" 2>/dev/null | grep -i "error\|fail\|unreachable\|timeout\|refused\|denied\|reject" | tail -1 \
           | sed -e $'s/\033\\[[0-9;]*m//g' -e 's/^[+-][0-9]\{4\} [0-9-]* [0-9:]* //' | tr -d '\000-\037' | cut -c1-240 || true)
    [[ -n "$text" ]] || return 0
    while IFS= read -r secret; do
        text="${text//"$secret"/[redacted]}"
    done < <(jq -r '.outbounds[] | [.password, .short_id, .key_pem, .cert_pem]
                    | map(select(type == "string")) | .[]
                    | split("\n")[] | split(":")[] | select(length >= 8)' "$2" 2>/dev/null || true)
    printf '%s' "$text"
}

test_lantern() {
    log_info "Testing Lantern (lantern-box)..."

    local config_file="$CONFIG_DIR/lantern.json" detail="" p

    if [[ ! -f "$config_file" ]]; then
        detail="No Lantern config in bundle (off by default)"
        log_warn "$detail"
        RESULTS[lantern]="skip"; DETAILS[lantern]="$detail"; return
    fi
    # `moav test` hands over the server's ENABLE_LANTERN: a bundle keeps its
    # lantern.json after the bearer is switched off, and an idle bearer is not
    # a failing one. Not set (run by hand): the file alone decides.
    if [[ "${ENABLE_LANTERN:-true}" != "true" ]]; then
        detail="Lantern config in bundle, but ENABLE_LANTERN is not true on this server"
        log_warn "$detail"
        RESULTS[lantern]="skip"; DETAILS[lantern]="$detail"; return
    fi
    if ! command -v "$LANTERN_BOX_BIN" >/dev/null 2>&1; then
        detail="lantern-box binary not available in this environment"
        log_warn "$detail"
        RESULTS[lantern]="skip"; DETAILS[lantern]="$detail"; return
    fi

    # The protocols the bundle's urltest group races, in its order.
    local protocols="" tags=""
    tags=$(jq -r '[.outbounds[] | select(.type == "urltest") | .outbounds[]] | join(" ")' "$config_file" 2>/dev/null || true)
    for p in $tags; do
        case " $LANTERN_TEST_PROTOCOLS " in
            *" $p "*) protocols="${protocols:+$protocols }$p" ;;
        esac
    done
    if [[ -z "$protocols" ]]; then
        detail="Bundle Lantern config is invalid (no urltest group over a known protocol)"
        log_error "$detail"
        RESULTS[lantern]="fail"; DETAILS[lantern]="$detail"; return
    fi
    log_debug "Lantern protocols in the bundle: $protocols"

    local work="$TEMP_DIR/lantern" error_log="$TEMP_DIR/lantern-error.log"
    mkdir -p "$work/all" "$work/one"
    if ! lantern_test_config "$config_file" "$protocols" "$work/all/config.json" \
        || ! jq empty "$work/all/config.json" 2>/dev/null; then
        detail="Could not build a lantern-box test config from the bundle"
        log_error "$detail"
        lantern_set_all fail "$detail" "$protocols"; return
    fi

    if ! lantern_start "$work/all/config.json" "$error_log"; then
        detail="lantern-box failed to start on the bundle config"
        local start_error=""
        start_error=$(lantern_log_excerpt "$error_log" "$config_file" "")
        [[ -n "$start_error" ]] && detail="lantern-box error: $start_error"
        log_error "$detail"
        lantern_stop
        lantern_set_all fail "$detail" "$protocols"; return
    fi
    log_debug "lantern-box started (PID: $LANTERN_PID), one local proxy per protocol from port $((LANTERN_SOCKS_BASE + 1))"

    # Every protocol at once, and the group beside them: a protocol the server
    # refuses answers nothing until curl gives up.
    local pids="" pid
    for p in $protocols; do
        ( lantern_probe "$(lantern_local_port "$p")" > "$work/$p.exit" && : > "$work/$p.ok" ) &
        pids="$pids $!"
    done
    ( lantern_probe "$LANTERN_SOCKS_BASE" >/dev/null && : > "$work/group.ok" ) &
    pids="$pids $!"
    for pid in $pids; do
        wait "$pid" 2>/dev/null || true
    done

    local label="" exit_ip="" alive="" count=0
    for p in $protocols; do
        label=$(lantern_label "$p")
        count=$((count+1))
        if [[ -f "$work/$p.ok" ]]; then
            alive="$p"
            exit_ip=$(head -1 "$work/$p.exit" 2>/dev/null | tr -cd '0-9a-fA-F.:' || true)
            if [[ -n "$exit_ip" ]]; then
                log_success "Lantern $label connection successful (exit IP: $exit_ip)"
                RESULTS[lantern-$p]="pass"; DETAILS[lantern-$p]="Connected via Lantern $label, exit IP: $exit_ip"
            else
                log_success "Lantern $label connection successful"
                RESULTS[lantern-$p]="pass"; DETAILS[lantern-$p]="Connected via Lantern $label"
            fi
        else
            detail="Connection test failed"
            local em=""
            em=$(lantern_log_excerpt "$error_log" "$config_file" "$p")
            [[ -n "$em" ]] && detail="$em"
            log_error "Lantern $label: $detail"
            RESULTS[lantern-$p]="fail"; DETAILS[lantern-$p]="$detail"
        fi
    done
    lantern_stop

    if [[ ! -f "$work/group.ok" ]]; then
        detail="No traffic through the urltest group (the bundle as shipped)"
        log_error "Lantern: $detail"
        RESULTS[lantern]="fail"; DETAILS[lantern]="$detail"; return
    fi
    if [[ -z "$alive" ]]; then
        detail="The urltest group passes traffic, but no protocol does on its own"
        log_error "Lantern: $detail"
        RESULTS[lantern]="fail"; DETAILS[lantern]="$detail"; return
    fi
    if [[ "$count" -lt 2 ]]; then
        log_success "Lantern urltest group connection successful (one protocol, nothing to fail over to)"
        RESULTS[lantern]="pass"; DETAILS[lantern]="Connected via the urltest group (one protocol served)"; return
    fi

    # Failover: every protocol but the last one that passed is unreachable now.
    # The group has to leave them behind and settle on that one by itself. It
    # tests its members on start, so the first requests may still be refused.
    label=$(lantern_label "$alive")
    if ! lantern_test_config "$config_file" "$protocols" "$work/one/config.json" "$alive" \
        || ! lantern_start "$work/one/config.json" "$TEMP_DIR/lantern-failover-error.log"; then
        detail="lantern-box failed to start for the failover check"
        log_error "Lantern: $detail"
        lantern_stop
        RESULTS[lantern]="fail"; DETAILS[lantern]="$detail"; return
    fi
    if lantern_probe "$LANTERN_SOCKS_BASE" 6 >/dev/null; then
        log_success "Lantern urltest group connection successful, fails over to $label with the other $((count-1)) down"
        RESULTS[lantern]="pass"; DETAILS[lantern]="Connected via the urltest group; fails over to $label with the other $((count-1)) protocol(s) down"
    else
        detail="The urltest group passes traffic, but did not fail over to $label with the other $((count-1)) protocol(s) down"
        log_error "Lantern: $detail"
        RESULTS[lantern]="fail"; DETAILS[lantern]="$detail"
    fi
    lantern_stop
}

# =============================================================================
# Output Functions
# =============================================================================

# =============================================================================
# Bundle README.html validation
# The generated README.html must have every enabled protocol section filled in:
#   (a) no template placeholder ({{TOKEN}}) may survive substitution, and
#   (b) a protocol whose config file is present (enabled) must not still show the
#       "…not enabled/available" sentinel — that means its section was skipped.
# Catches template/generator drift, e.g. a new {{CONFIG_X}} that was never wired
# into a generation path (this is exactly how the SS/XHTTP gap slipped through).
# =============================================================================
test_readme_bundle() {
    log_info "Validating bundle README.html..."
    local readme="$CONFIG_DIR/README.html"

    if [[ ! -f "$readme" ]]; then
        RESULTS[readme]="fail"
        DETAILS[readme]="README.html missing from bundle"
        log_error "README.html missing from bundle"
        return
    fi

    local problems=""

    # (a) leftover placeholders — an uppercase {{TOKEN}} is only ever a template slot
    local leftover
    leftover=$(grep -oE '\{\{[A-Z0-9_]+\}\}' "$readme" | sort -u | tr '\n' ' ' || true)
    [[ -n "$leftover" ]] && problems+="unsubstituted placeholders: ${leftover}| "

    # (b) config file present + non-empty (enabled) but section shows disabled sentinel.
    # (b) each enabled share-link protocol must have its actual link rendered in
    # the README. This is a POSITIVE check — grep for the real link from the
    # bundle — rather than grepping for a "…not configured" sentinel, because
    # those strings can also appear as static template text (e.g. the CDN QR
    # fallback "QR not available or CDN not configured") and cause false fails.
    local base f link
    for base in reality.txt trojan.txt anytls.txt shadowsocks.txt hysteria2.txt \
                cdn-vless.txt xhttp-vless.txt telegram-proxy-link.txt; do
        f="$CONFIG_DIR/$base"
        [[ -s "$f" ]] || continue
        # the share link is the first scheme:// line in the file
        link=$(grep -aoiE '^[a-z][a-z0-9+.-]*://[^[:space:]]+' "$f" | head -1 || true)
        [[ -n "$link" ]] || continue
        grep -qF "$link" "$readme" || problems+="${base%.txt} link missing from README| "
    done

    if [[ -n "$problems" ]]; then
        RESULTS[readme]="fail"
        # keep DETAILS JSON-safe: no double quotes (output_json does not escape)
        DETAILS[readme]="${problems%| }"
        log_error "README.html issues: ${problems//| /; }"
    else
        RESULTS[readme]="pass"
        DETAILS[readme]="all enabled protocol sections filled"
        log_success "README.html: all enabled protocol sections filled"
    fi
}

output_json() {
    local overall_status="pass"
    local pass_count=0
    local fail_count=0
    local skip_count=0
    local warn_count=0

    for protocol in "${!RESULTS[@]}"; do
        # NB: use x=$((x+1)), not ((x++)) — under `set -e` a post-increment
        # returns exit 1 when the counter goes 0->1 (the expression evaluates to
        # the old value 0), which would kill the script mid-JSON.
        case "${RESULTS[$protocol]}" in
            pass) pass_count=$((pass_count+1)) ;;
            fail) fail_count=$((fail_count+1)); overall_status="fail" ;;
            skip) skip_count=$((skip_count+1)) ;;
            warn) warn_count=$((warn_count+1)); [[ "$overall_status" == "pass" ]] && overall_status="warn" ;;
        esac
    done

    cat << EOF
{
  "timestamp": "$(date -Iseconds 2>/dev/null || date)",
  "config_dir": "$CONFIG_DIR",
  "overall_status": "$overall_status",
  "summary": {
    "pass": $pass_count,
    "fail": $fail_count,
    "warn": $warn_count,
    "skip": $skip_count
  },
  "tests": {
EOF

    local first=true
    for protocol in reality trojan anytls hysteria2 shadowsocks snell cdn xhttp wireguard wstunnel amneziawg dnstt slipstream masterdns xdns gooserelay trusttunnel telemt lantern lantern-shadowsocks lantern-samizdat lantern-reflex lantern-hysteria2 lantern-algeneva readme; do
        if [[ -n "${RESULTS[$protocol]:-}" ]]; then
            [[ "$first" != "true" ]] && echo ","
            first=false
            # JSON-escape the detail: it often carries a captured error message,
            # and those contain double-quotes (awg-quick's `Cannot find device
            # "x"`), backslashes and control chars. Emitting them raw produced
            # invalid JSON that jq could not parse, so the harness reported "no
            # protocol results" and failed a run that had actually passed.
            # Order matters: backslash first, then quotes, then whitespace.
            local d="${DETAILS[$protocol]:-}"
            d="${d//\\/\\\\}"
            d="${d//\"/\\\"}"
            d="${d//$'\t'/ }"
            d="${d//$'\r'/ }"
            d="${d//$'\n'/ }"
            cat << EOF
    "$protocol": {
      "status": "${RESULTS[$protocol]}",
      "detail": "$d"
    }
EOF
        fi
    done

    cat << EOF

  }
}
EOF
}

output_human() {
    echo ""
    echo "═══════════════════════════════════════════════════════════════"
    echo "  MoaV Connection Test Results"
    echo "═══════════════════════════════════════════════════════════════"
    echo ""
    echo "  Config: $CONFIG_DIR"
    echo "  Time:   $(date)"
    echo ""
    echo "───────────────────────────────────────────────────────────────"

    for protocol in reality trojan anytls hysteria2 shadowsocks snell cdn xhttp wireguard wstunnel amneziawg dnstt slipstream masterdns xdns gooserelay trusttunnel telemt lantern lantern-shadowsocks lantern-samizdat lantern-reflex lantern-hysteria2 lantern-algeneva readme; do
        if [[ -n "${RESULTS[$protocol]:-}" ]]; then
            local status="${RESULTS[$protocol]}"
            local detail="${DETAILS[$protocol]:-}"
            local icon=""
            local color=""

            case "$status" in
                pass) icon="✓"; color="$GREEN" ;;
                fail) icon="✗"; color="$RED" ;;
                warn) icon="⚠"; color="$YELLOW" ;;
                skip) icon="○"; color="$CYAN" ;;
            esac

            printf "  ${color}${icon}${NC} %-12s %s\n" "$protocol" "$detail"
        fi
    done

    echo ""
    echo "═══════════════════════════════════════════════════════════════"
}

# =============================================================================
# Main
# =============================================================================

main() {
    setup

    log_info "Starting connectivity tests..."
    log_info "Config directory: $CONFIG_DIR"
    echo ""

    # Run all tests
    test_reality
    test_trojan
    test_anytls
    test_hysteria2
    test_ss
    test_snell
    test_cdn
    test_xhttp
    test_wireguard
    test_wstunnel
    test_amneziawg
    test_dnstt
    test_slipstream
    test_masterdns
    test_xdns
    test_gooserelay
    test_trusttunnel
    test_telemt
    test_lantern

    # Bundle integrity: every enabled protocol's section is filled in README.html
    test_readme_bundle

    # Output results
    if [[ "${JSON_OUTPUT:-false}" == "true" ]]; then
        output_json
    else
        output_human
    fi
}

main
