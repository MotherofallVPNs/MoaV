#!/bin/bash
set -euo pipefail

# =============================================================================
# Add user(s) to ALL enabled services
# Usage: ./scripts/user-add.sh <username> [username2...] [options]
#        ./scripts/user-add.sh --batch N [--prefix NAME] [options]
#
# Options:
#   --package, -p     Create distributable zip with HTML guide for each user
#   --batch N         Create N users with auto-generated names
#   --prefix NAME     Prefix for batch usernames (default: "user")
#
# Examples:
#   ./scripts/user-add.sh alice bob charlie
#   ./scripts/user-add.sh --batch 5
#   ./scripts/user-add.sh --batch 10 --prefix team --package
#
# This is the master script that calls individual service scripts:
#   - singbox-user-add.sh (Reality, Trojan, Hysteria2)
#   - wg-user-add.sh (WireGuard)
# AmneziaWG and Lantern are added here through their shared libs
# (scripts/lib/amneziawg.sh, scripts/lib/lantern.sh).
# =============================================================================

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR/.."

source scripts/lib/common.sh
source scripts/lib/keys.sh
source scripts/lib/amneziawg.sh   # AWG_CONFIG_DIR is re-set to the host path below
source scripts/lib/bundle-readme.sh
source scripts/lib/dnstt.sh
source scripts/lib/slipstream.sh
source scripts/lib/masterdns.sh
source scripts/lib/gooserelay.sh
source scripts/lib/telemt.sh
source scripts/lib/lantern.sh     # LANTERN_CONFIG_DIR is re-set to the host path below

# compose_timeout moved to scripts/lib/common.sh (shared with wg-user-add.sh,
# which had the same wedge-prone bare `docker compose exec` calls).

# Parse arguments
USERNAMES=()
CREATE_PACKAGE=false
BATCH_COUNT=0
BATCH_PREFIX="user"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --package|-p)
            CREATE_PACKAGE=true
            shift
            ;;
        --batch|-b)
            BATCH_COUNT="${2:-0}"
            shift 2
            ;;
        --prefix)
            BATCH_PREFIX="${2:-user}"
            shift 2
            ;;
        -*)
            echo "Unknown option: $1"
            exit 1
            ;;
        *)
            USERNAMES+=("$1")
            shift
            ;;
    esac
done

# Generate batch usernames if --batch was specified
if [[ "$BATCH_COUNT" -gt 0 ]]; then
    # Find the next available number for this prefix
    START_NUM=1
    while [[ -d "outputs/bundles/${BATCH_PREFIX}$(printf '%02d' $START_NUM)" ]]; do
        ((START_NUM++))
    done

    for ((i=0; i<BATCH_COUNT; i++)); do
        NUM=$((START_NUM + i))
        USERNAMES+=("${BATCH_PREFIX}$(printf '%02d' $NUM)")
    done
fi

if [[ ${#USERNAMES[@]} -eq 0 ]]; then
    echo "Usage: $0 <username> [username2...] [--package]"
    echo "       $0 --batch N [--prefix NAME] [--package]"
    echo ""
    echo "Options:"
    echo "  --package, -p     Create distributable zip with HTML guide"
    echo "  --batch N         Create N users with auto-generated names"
    echo "  --prefix NAME     Prefix for batch usernames (default: \"user\")"
    echo ""
    echo "Examples:"
    echo "  $0 alice bob charlie        # Add three users"
    echo "  $0 --batch 5                # Create user01, user02, ..., user05"
    echo "  $0 --batch 10 --prefix team # Create team01, team02, ..., team10"
    echo ""
    echo "For individual services:"
    echo "  ./scripts/singbox-user-add.sh <username>  # Reality, Trojan, Hysteria2"
    echo "  ./scripts/wg-user-add.sh <username>       # WireGuard"
    exit 1
fi

# Determine if we're in batch mode (multiple users)
BATCH_MODE=false
if [[ ${#USERNAMES[@]} -gt 1 ]]; then
    BATCH_MODE=true
fi

# Validate all usernames first
for USERNAME in "${USERNAMES[@]}"; do
    if [[ ! "$USERNAME" =~ ^[a-zA-Z0-9_-]+$ ]]; then
        log_error "Invalid username '$USERNAME'. Use only letters, numbers, underscores, and hyphens."
        exit 1
    fi
    if [[ -d "outputs/bundles/$USERNAME" ]]; then
        log_error "User '$USERNAME' already exists. Use a different name or revoke first."
        log_error "To revoke: ./scripts/user-revoke.sh $USERNAME"
        exit 1
    fi
done

# Repair config-file perms — previous runs (especially sudo'd CLI) may have
# left files root-owned with restrictive perms, which then blocks the admin
# container from writing on subsequent ops. cat-overwrite-style writes (used
# everywhere since the wg/awg fix) preserve perms once they're right, but
# this sweep heals any historical breakage on every invocation.
for _f in configs/sing-box/config.json configs/xray/config.json \
          configs/wireguard/wg0.conf configs/amneziawg/awg0.conf \
          configs/trusttunnel/credentials.toml configs/telemt/config.toml; do
    # owner root + group admin write, never world-write. wg0.conf/awg0.conf
    # (server private keys, container-root consumers) drop world-read too; the
    # other four are read by non-root daemons and keep it.
    # Only when WE cannot write it: chowning to root while running non-root
    # (e2e runner, sudo-less operator) would revoke our own access mid-run —
    # container-facing ownership is re-asserted by every `moav up` anyway.
    if [[ -f "$_f" ]] && [[ ! -w "$_f" ]]; then
        case "$_f" in
            configs/wireguard/*|configs/amneziawg/*) _m=660 ;;
            *)                                       _m=664 ;;
        esac
        chown "0:$ADMIN_GID" "$_f" 2>/dev/null || sudo chown "0:$ADMIN_GID" "$_f" 2>/dev/null || true
        chmod "$_m" "$_f" 2>/dev/null || sudo chmod "$_m" "$_f" 2>/dev/null || true
    fi
done

# Load environment.
# -r, not just -f: .env is root-owned 0600 (it holds ADMIN_PASSWORD), so inside
# the admin container (uid 2000, /project mounted ro) it exists but is NOT
# readable — the unguarded sed printed "sed: .env: Permission denied" and, under
# set -e, could kill the add. In the container the full .env is injected as
# process environment via the compose env_file instead, so skipping the file
# read there loses nothing.
if [[ -f .env && -r .env ]]; then
    # Auto-heal: GOPROXY's value is pipe-separated (proxy|proxy|direct). If the
    # line is unquoted (older .env files), `source` below parses the `|` as a
    # shell pipe and tries to run the URLs as commands. Heal in a tempfile —
    # we only persist the heal back to .env when it's writable (CLI on the host).
    _ENV_TMP=$(mktemp)
    sed -E '/^GOPROXY=[^"]*\|/ s/^GOPROXY=(.*)$/GOPROXY="\1"/' .env > "$_ENV_TMP"
    if [[ -w .env ]] && ! cmp -s "$_ENV_TMP" .env; then
        cat "$_ENV_TMP" > .env
    fi
    set -a
    source "$_ENV_TMP"
    set +a
    rm -f "$_ENV_TMP"
fi

# Donate mode (docs/devdocs/DONATE-MODE.md). Applied after .env is sourced, and
# again inside each sub-script, since they re-source .env themselves.
DONATE_ONLY="${DONATE_ONLY_PROTOCOLS:-}"
[[ -n "$DONATE_ONLY" ]] && log_info "Donate mode: only provisioning protocols: $DONATE_ONLY"
apply_donate_mode

# Display batch info
if [[ "$BATCH_MODE" == "true" ]]; then
    log_info "========================================"
    log_info "Batch creating ${#USERNAMES[@]} users"
    log_info "========================================"
    echo ""
    echo "Users to create:"
    for u in "${USERNAMES[@]}"; do
        echo "  • $u"
    done
    echo ""
fi

# Track created users for summary
CREATED_USERS=()
FAILED_USERS=()

# Ensure directories exist and are writable (Docker creates them as root)
# Try: direct mkdir → sudo mkdir → su-exec root mkdir (admin container has su-exec)
# Unwritable dirs go to owner=caller, group=admin, setgid 2770 (was chmod 777 —
# world-writable bundles hold client private keys): the invoking user and the
# uid-2000 admin app can both write, nobody else can even read.
_fix_perms() {
    local dir="$1" _owner
    # configs are read by cap_drop-ALL containers whose root lacks DAC_OVERRIDE:
    # owner must stay root (they read as owner); the admin app writes via group.
    # Everything else goes to the caller so direct host runs keep working.
    case "$dir" in configs/*) _owner=0 ;; *) _owner=$(id -u) ;; esac
    mkdir -p "$dir" 2>/dev/null || \
        sudo mkdir -p "$dir" 2>/dev/null || \
        su-exec root mkdir -p "$dir" 2>/dev/null || true
    # sing-box/xray/trusttunnel/telemt daemons run as uids outside the admin
    # group and must traverse their config dir (TrustTunnel crash-looped on 2770).
    local _mode=2770
    case "$dir" in configs/sing-box|configs/xray|configs/trusttunnel|configs/telemt) _mode=2775 ;; esac
    if [[ -d "$dir" ]] && [[ ! -w "$dir" ]]; then
        sudo chown "$_owner:$ADMIN_GID" "$dir" 2>/dev/null || \
            su-exec root chown "$_owner:$ADMIN_GID" "$dir" 2>/dev/null || true
        sudo chmod "$_mode" "$dir" 2>/dev/null || \
            su-exec root chmod "$_mode" "$dir" 2>/dev/null || true
    fi
}

for _dir in "outputs/bundles" "state/users" "configs/sing-box" "configs/xray" "configs/amneziawg" "configs/wireguard" "configs/trusttunnel" "configs/telemt"; do
    _fix_perms "$_dir"
done
[[ "${ENABLE_LANTERN:-false}" == "true" ]] && _fix_perms "configs/lantern"
# Also fix state/ parent and config files that may be root-owned
for _dir in "state" "configs/amneziawg" "configs/wireguard"; do
    _fix_perms "$_dir"
    # Fix root-owned config files so we can append peers (owner change, not a
    # world-writable 666 — wg0.conf/awg0.conf hold the server private key)
    for _f in "$_dir"/*.conf; do
        if [[ -f "$_f" ]] && [[ ! -w "$_f" ]]; then
            sudo chown "0:$ADMIN_GID" "$_f" 2>/dev/null || \
                su-exec root chown "0:$ADMIN_GID" "$_f" 2>/dev/null || true
            sudo chmod 660 "$_f" 2>/dev/null || \
                su-exec root chmod 660 "$_f" 2>/dev/null || true
        fi
    done
done
if [[ ! -w "outputs/bundles" ]]; then
    log_error "Cannot write to outputs/bundles/ — try: sudo chown -R $(id -u):$ADMIN_GID outputs/bundles && sudo chmod -R ug+rwX,o-rwx outputs/bundles"
    exit 1
fi

# Check every server config this add will write before touching any of them:
# a mid-run "Permission denied" left the user in sing-box but not TrustTunnel.
_preflight_config_writes() {
    local blocked="" on f
    while read -r on f; do
        [[ "$on" == "true" ]] || continue
        # An untraversable dir hides the file, and the sub-script then skips it.
        if [[ -d "${f%/*}" && ! -x "${f%/*}" ]]; then blocked="$blocked ${f%/*}"
        elif [[ -f "$f" && ! -w "$f" ]]; then blocked="$blocked $f"; fi
    done <<EOF
true configs/sing-box/config.json
${ENABLE_XHTTP:-true} configs/xray/config.json
${ENABLE_WIREGUARD:-true} configs/wireguard/wg0.conf
${ENABLE_AMNEZIAWG:-true} configs/amneziawg/awg0.conf
${ENABLE_TRUSTTUNNEL:-true} configs/trusttunnel/credentials.toml
${ENABLE_TELEMT:-true} configs/telemt/config.toml
${ENABLE_LANTERN:-false} configs/lantern/users.json
${ENABLE_LANTERN:-false} configs/lantern/config.json
EOF
    if [[ -d state/users && ! -w state/users ]]; then blocked="$blocked state/users"; fi
    [[ -z "$blocked" ]] && return 0
    log_error "Cannot write:$blocked"
    if [[ "$(id -u)" -ne 0 && " $(id -G) " != *" $ADMIN_GID "* ]]; then
        log_error "These belong to group $ADMIN_GID, the MoaV admin group, and only root or that group may write them. $(id -un) is not in it."
        log_error "Run as root (sudo moav user add ...), or join the group once and log in again:"
        log_error "  sudo groupadd -g $ADMIN_GID moav 2>/dev/null; sudo usermod -aG \"\$(getent group $ADMIN_GID | cut -d: -f1)\" $(id -un)"
    else
        log_error "Run 'sudo moav start' once to restore their ownership (root:$ADMIN_GID, group-writable), or run as root."
    fi
    log_error "No user was added."
    return 1
}
_preflight_config_writes || exit 1

# -----------------------------------------------------------------------------
# Create each user
# -----------------------------------------------------------------------------
# Host paths for the shared libs (they default to the container's /configs,
# /state). Set before the per-user loop so both the AmneziaWG client-config
# generator and the DNS-family instruction generators below see them.
STATE_DIR="${STATE_DIR:-state}"
AWG_CONFIG_DIR="configs/amneziawg"
GOOSERELAY_CONFIG_DIR="configs/gooserelay"
LANTERN_CONFIG_DIR="configs/lantern"

# $STATE_DIR/keys exists in the containers but not on the host, so hydrate it
# from the client-facing copies bootstrap publishes; keeps the shared generators
# in scripts/lib/*.sh reading one location on both paths.
publish_to_state_keys() {   # <published-host-file> <state-key-filename>
    local src="$1" dst="$STATE_DIR/keys/$2"
    [[ -s "$dst" ]] && return 0        # already there (container-style layout)
    [[ -s "$src" ]] || return 1
    mkdir -p "$STATE_DIR/keys" 2>/dev/null || return 1
    cp "$src" "$dst" 2>/dev/null || return 1
}
_hydrated=0
publish_to_state_keys "outputs/slipstream/cert.pem"       "slipstream-cert.pem"   && _hydrated=1
publish_to_state_keys "outputs/masterdns/encrypt_key.txt" "masterdns-encrypt.key" && _hydrated=1
# a root cp leaves 640 root:root; uid 2000 must be able to read these
[[ "$_hydrated" == "1" ]] && secure_state_keys "$STATE_DIR/keys"
unset _hydrated

for USERNAME in "${USERNAMES[@]}"; do
    OUTPUT_DIR="outputs/bundles/$USERNAME"
    mkdir -p "$OUTPUT_DIR"

    log_info "========================================"
    log_info "Adding user '$USERNAME' to all services"
    log_info "========================================"
    echo ""

    ERRORS=()

    # Determine reload flag for sub-scripts
    RELOAD_FLAG=""
    if [[ "$BATCH_MODE" == "true" ]]; then
        RELOAD_FLAG="--no-reload"
    fi

    # -------------------------------------------------------------------------
    # Add to sing-box (Reality, Trojan, AnyTLS, Hysteria2)
    # -------------------------------------------------------------------------
    if [[ -f "configs/sing-box/config.json" ]]; then
        log_info "[1/4] Adding to sing-box (Reality, Trojan, AnyTLS, Hysteria2)..."
        if "$SCRIPT_DIR/singbox-user-add.sh" "$USERNAME" $RELOAD_FLAG; then
            log_info "✓ sing-box user added"
        else
            ERRORS+=("sing-box")
            log_error "✗ Failed to add sing-box user"
        fi
    else
        log_info "[1/4] Skipping sing-box (not configured)"
    fi

    echo ""

    # -------------------------------------------------------------------------
    # Add to WireGuard
    # -------------------------------------------------------------------------
    if [[ "${ENABLE_WIREGUARD:-true}" == "true" ]] && [[ -f "configs/wireguard/wg0.conf" ]]; then
        # No "is the container running?" gate. It used `docker compose ps`, which
        # needs to interpolate .env — unreadable to the non-root admin container
        # (root 0600) — so the dashboard silently SKIPPED WireGuard and handed
        # the user a bundle with no wireguard.conf at all. AmneziaWG never had
        # this gate, which is why it kept working in the same runs.
        # It is also no longer needed: keys are generated locally (no container)
        # and wg-user-add.sh already degrades to "config will apply on next
        # start" when the container is down, exactly like AmneziaWG.
        log_info "[2/4] Adding to WireGuard..."
        if "$SCRIPT_DIR/wg-user-add.sh" "$USERNAME" $RELOAD_FLAG; then
            log_info "✓ WireGuard peer added"
        else
            ERRORS+=("wireguard")
            log_error "✗ Failed to add WireGuard peer"
        fi
    else
        log_info "[2/4] Skipping WireGuard (not enabled or not configured)"
    fi

    echo ""

    # -------------------------------------------------------------------------
    # Add to AmneziaWG
    # -------------------------------------------------------------------------
    if [[ "${ENABLE_AMNEZIAWG:-true}" == "true" ]] && [[ -f "configs/amneziawg/awg0.conf" ]]; then
        log_info "[3/4] Adding to AmneziaWG..."
        (
            # Generate the keypair, allocate the next free IP and append the
            # [Peer] block via the shared lib — the same code the container path
            # runs. Pass the running interface's in-use octets as extra "used"
            # values (the lib's trailing args), so a config/runtime drift can't
            # hand out a colliding address; that parameter exists for this caller.
            RUNNING_AWG_IPS=""
            if svc_running amneziawg; then
                RUNNING_AWG_IPS=$(svc_exec amneziawg awg show awg0 allowed-ips 2>/dev/null | grep '10\.67\.67\.' | sed 's/.*10\.67\.67\.\([0-9]*\).*/\1/' || echo "")
            fi

            mkdir -p "$STATE_DIR/users/$USERNAME" 2>/dev/null || true
            # shellcheck disable=SC2086  # word-splitting is intended: one arg per octet
            if ! amneziawg_add_peer "$USERNAME" $RUNNING_AWG_IPS; then
                log_error "Failed to add AmneziaWG peer for $USERNAME"
                exit 1
            fi

            # Read back what the lib allocated: needed for the bundle copy and for
            # the hot-add below (the lib only writes config + state).
            # shellcheck source=/dev/null
            source "$STATE_DIR/users/$USERNAME/amneziawg.env"
            cp "$STATE_DIR/users/$USERNAME/amneziawg.env" "$OUTPUT_DIR/amneziawg.env" 2>/dev/null || true

            AWG_CLIENT_PUBLIC="$AWG_PUBLIC_KEY"
            AWG_ALLOWED="$AWG_CLIENT_IP/32"
            if [[ -n "${AWG_CLIENT_IP_V6:-}" ]]; then
                AWG_ALLOWED="$AWG_CLIENT_IP/32, $AWG_CLIENT_IP_V6/128"
            fi

            # Hot-add peer to running AmneziaWG (unless batch mode — batch reloads later)
            if [[ "$BATCH_MODE" != "true" ]]; then
                if svc_running amneziawg; then
                    log_info "Adding peer to running AmneziaWG..."
                    if svc_exec amneziawg awg set awg0 peer "$AWG_CLIENT_PUBLIC" allowed-ips "$AWG_ALLOWED" 2>/dev/null; then
                        log_info "Peer added to running AmneziaWG (hot reload)"
                    else
                        log_info "Hot reload failed, you may need to restart AmneziaWG"
                        log_info "Run: docker compose --profile amneziawg restart amneziawg"
                    fi
                else
                    log_info "AmneziaWG not running, config will apply on next start"
                fi
            fi

            # Render the client configs (direct + optional IPv6) via the shared
            # lib, so host and container AmneziaWG bundles are byte-identical. It
            # reads the keys/IPs from the amneziawg.env written above, and the
            # server key + obfuscation params from $AWG_CONFIG_DIR (host path set
            # before the loop); honors SERVER_IPV6 + PORT_AMNEZIAWG.
            amneziawg_generate_client_config "$USERNAME" "$OUTPUT_DIR"

            qrencode -o "$OUTPUT_DIR/amneziawg-qr.png" -s 6 -r "$OUTPUT_DIR/$(moav_wg_basename awg).conf" 2>/dev/null || true
            if [[ -f "$OUTPUT_DIR/$(moav_wg_basename awg6).conf" ]]; then
                qrencode -o "$OUTPUT_DIR/amneziawg-ipv6-qr.png" -s 6 -r "$OUTPUT_DIR/$(moav_wg_basename awg6).conf" 2>/dev/null || true
            fi
        ) && log_info "✓ AmneziaWG peer added" || {
            ERRORS+=("amneziawg")
            log_error "✗ Failed to add AmneziaWG peer"
        }
    else
        log_info "[3/4] Skipping AmneziaWG (not enabled or not configured)"
    fi

    echo ""

    # -------------------------------------------------------------------------
    # Add to Lantern (lantern-box: Shadowsocks-2022, Samizdat, Reflex,
    # Hysteria2X, ALGeneva). Shared lib, the same code the container path runs:
    # it derives the user's credentials from the server's master key, records
    # them in the roster and writes the all-in-one client config.
    # -------------------------------------------------------------------------
    if [[ "${ENABLE_LANTERN:-false}" == "true" ]]; then
        log_info "[4/4] Adding to Lantern..."
        # The client config carries the server address; resolve it once here
        # (the sing-box step does the same in its own process).
        SERVER_IP="${SERVER_IP:-$(curl -s --max-time 5 https://api.ipify.org 2>/dev/null || echo "")}"
        [[ "${SERVER_IPV6:-}" == "disabled" ]] && SERVER_IPV6=""
        if lantern_add_user "$USERNAME" && lantern_write_client_bundle "$OUTPUT_DIR" "$USERNAME"; then
            log_info "✓ Lantern user added (auto-failover across: $(lantern_protocols))"
            # lantern-box has no reload: the user is served once the container
            # restarts and re-renders its config from the roster. Batch mode
            # restarts once at the end.
            if [[ "$BATCH_MODE" != "true" ]]; then
                if svc_running lantern; then
                    log_info "Restarting Lantern to apply the new user..."
                    svc_restart lantern || log_warn "Timed out restarting Lantern (fix with: moav restart lantern)"
                else
                    log_info "Lantern not running, the user will be served on next start"
                fi
            fi
        else
            ERRORS+=("lantern")
            log_error "✗ Failed to add Lantern user"
        fi
    else
        log_info "[4/4] Skipping Lantern (not enabled)"
    fi

echo ""

# -----------------------------------------------------------------------------
# DNS-family + Telegram MTProxy client instructions
# -----------------------------------------------------------------------------
# Rendered by the shared lib/<proto>.sh generators (the same code the container
# generate-user.sh uses) so host and container bundles never drift. Keys come
# from the canonical $STATE_DIR/keys/*; a file is only emitted when the protocol
# is enabled and its key/config is present. ($STATE_DIR + the host lib config
# dirs are set above, before the per-user loop.)

if [[ "${ENABLE_SLIPSTREAM:-false}" == "true" ]]; then
    if [[ -f "$STATE_DIR/keys/slipstream-cert.pem" ]]; then
        if slipstream_generate_client_instructions "$USERNAME" "$OUTPUT_DIR"; then
            log_info "✓ Slipstream instructions generated"
        fi
    else
        log_warn "Slipstream is enabled but its certificate was not found — bundle will not include it"
        log_warn "  looked in $STATE_DIR/keys/slipstream-cert.pem and outputs/slipstream/cert.pem; run 'moav bootstrap' to publish it"
    fi
fi

if [[ "${ENABLE_MASTERDNS:-true}" == "true" ]]; then
    if [[ -s "$STATE_DIR/keys/masterdns-encrypt.key" ]]; then
        if masterdns_generate_client_instructions "$USERNAME" "$OUTPUT_DIR"; then
            log_info "✓ MasterDNS instructions generated"
        fi
    else
        log_warn "MasterDNS is enabled but its encryption key was not found — bundle will not include it"
        log_warn "  looked in $STATE_DIR/keys/masterdns-encrypt.key and outputs/masterdns/encrypt_key.txt; run 'moav bootstrap' to publish it"
    fi
fi

if [[ "${ENABLE_TELEMT:-true}" == "true" ]] && [[ -f "$STATE_DIR/users/$USERNAME/telemt.env" ]]; then
    if telemt_generate_client_instructions "$USERNAME" "$OUTPUT_DIR"; then
        log_info "✓ telemt (Telegram MTProxy) config generated"
    fi
fi

if [[ "${ENABLE_GOOSERELAY:-false}" == "true" ]] && [[ -s "$STATE_DIR/keys/gooserelay-tunnel.key" ]]; then
    if gooserelay_generate_client_instructions "$USERNAME" "$OUTPUT_DIR"; then
        log_info "✓ GooseRelay bundle generated"
    fi
fi

# -----------------------------------------------------------------------------
# Generate README.html from template (shared renderer — lib/bundle-readme.sh)
# -----------------------------------------------------------------------------
TEMPLATE_FILE="templates/client-guide-template.html"
OUTPUT_HTML="$OUTPUT_DIR/README.html"

if [[ -f "$TEMPLATE_FILE" ]]; then
    log_info "Generating HTML guide..."
    SERVER_IP="${SERVER_IP:-$(curl -s --max-time 5 https://api.ipify.org 2>/dev/null || echo "YOUR_SERVER_IP")}"
    # Context-specific inputs the shared renderer reads from the environment.
    DNSTT_PUBKEY=$(cat "outputs/dnstt/server.pub" 2>/dev/null || echo "")
    if [[ "${ENABLE_DNSTT:-true}" == "true" && -n "$DNSTT_PUBKEY" ]]; then
        dnstt_write_client_pubkey "$OUTPUT_DIR" "$DNSTT_PUBKEY" || true
    else
        DNSTT_PUBKEY=""
    fi
    if ! cdn_enabled; then
        CDN_DOMAIN=""
    elif [[ -z "${CDN_DOMAIN:-}" && -n "${CDN_SUBDOMAIN:-}" && -n "${DOMAIN:-}" ]]; then
        CDN_DOMAIN="${CDN_SUBDOMAIN}.${DOMAIN}"
    fi
    if [[ -f "$OUTPUT_DIR/trusttunnel.json" ]]; then
        USER_PASSWORD=$(jq -r '.password // empty' "$OUTPUT_DIR/trusttunnel.json" 2>/dev/null || echo "")
    elif [[ -f "state/users/$USERNAME/credentials.env" ]]; then
        USER_PASSWORD=$(get_env_val "USER_PASSWORD" "state/users/$USERNAME/credentials.env")
    fi
    IS_DEMO_USER=false
    render_bundle_readme "$USERNAME" "$OUTPUT_DIR" "$TEMPLATE_FILE" "host"
else
    log_warn "Template not found: $TEMPLATE_FILE - skipping HTML guide"
fi

    # -------------------------------------------------------------------------
    # Summary for this user
    # -------------------------------------------------------------------------
    # Root-run paths (bootstrap container, host) leave root-owned files the
    # admin app could not touch; hand the bundle + state to the admin uid with
    # no world bits.
    grant_admin_rw "$OUTPUT_DIR" "$STATE_DIR/users/$USERNAME"
    echo ""
    if [[ ${#ERRORS[@]} -gt 0 ]]; then
        log_error "User '$USERNAME' failed: ${ERRORS[*]}"
        FAILED_USERS+=("$USERNAME")
    else
        log_info "✓ User '$USERNAME' created successfully"
        CREATED_USERS+=("$USERNAME")
    fi

    # -------------------------------------------------------------------------
    # Sync credentials to Docker volume (for bootstrap persistence)
    # user-add.sh writes to host ./state/, but bootstrap reads from Docker volume.
    # -------------------------------------------------------------------------
    if [[ ${#ERRORS[@]} -eq 0 ]] && [[ -d "./state/users/$USERNAME" ]]; then
        if [[ -d "/state" ]]; then
            # Admin container mounts the state volume :ro and runs unprivileged —
            # the write fails there by design and bootstrap imports on its next run
            if mkdir -p "/state/users/$USERNAME" 2>/dev/null && cp -a "./state/users/$USERNAME/." "/state/users/$USERNAME/" 2>/dev/null; then
                log_info "✓ Synced credentials to Docker volume"
            else
                log_warn "Could not sync to Docker volume (read-only here; bootstrap will import on next run)"
            fi
        else
            _tmo=""
            command -v timeout >/dev/null 2>&1 && _tmo="timeout 15"
            # Pull outside the 15s deadline so a first-time pull can't eat it.
            docker image inspect alpine:3.25 >/dev/null 2>&1 \
                || ${_tmo:+timeout 120} docker pull -q alpine:3.25 >/dev/null 2>&1 || true
            $_tmo docker run --rm \
                -v moav_moav_state:/state \
                -v "$(pwd)/state/users/$USERNAME:/host-user:ro" \
                alpine:3.25 sh -c "mkdir -p /state/users/$USERNAME && cp -a /host-user/. /state/users/$USERNAME/" \
                2>/dev/null && log_info "✓ Synced credentials to Docker volume" \
                || log_warn "Could not sync to Docker volume (bootstrap will import on next run)"
        fi
    fi

    # -------------------------------------------------------------------------
    # Create package if requested
    # -------------------------------------------------------------------------
    if [[ "$CREATE_PACKAGE" == "true" ]]; then
        log_info "Creating package for $USERNAME..."
        # NOTE: packaging runs after this user's pass/fail accounting (above) and
        # inside an `if`, so a failure here is reported but does NOT fail the
        # command — the user itself was created fine, only the extra archive is
        # missing. user-package.sh now fails loudly (e.g. "zip command not
        # found") instead of silently producing nothing.
        if "$SCRIPT_DIR/user-package.sh" "$USERNAME"; then
            log_info "✓ Package created: outputs/bundles/${USERNAME}-configs.zip"
        else
            log_error "✗ Failed to create package for $USERNAME (user was still created)"
        fi
    fi

    echo ""
done
# End of user creation loop

# -----------------------------------------------------------------------------
# Reload services once (for batch mode)
# -----------------------------------------------------------------------------
if [[ "$BATCH_MODE" == "true" ]] && [[ ${#CREATED_USERS[@]} -gt 0 ]]; then
    echo ""
    log_info "========================================"
    log_info "Reloading services..."
    log_info "========================================"

    # Reload sing-box
    if [[ -f "configs/sing-box/config.json" ]]; then
        if svc_running sing-box; then
            log_info "Reloading sing-box..."
            if svc_exec sing-box sing-box reload 2>/dev/null; then
                log_info "✓ sing-box reloaded"
            else
                log_info "Hot reload failed, restarting sing-box..."
                svc_restart sing-box || log_warn "Timed out restarting sing-box"
            fi
        fi
    fi

    # Reload WireGuard (needs to sync peers)
    if [[ "${ENABLE_WIREGUARD:-true}" == "true" ]] && [[ -f "configs/wireguard/wg0.conf" ]]; then
        if svc_running wireguard; then
            log_info "Syncing WireGuard peers..."
            svc_exec wireguard wg syncconf wg0 <(svc_exec wireguard wg-quick strip wg0) 2>/dev/null || \
                svc_restart wireguard || log_warn "Timed out restarting WireGuard"
            log_info "✓ WireGuard synced"
        fi
    fi

    # Reload AmneziaWG
    if [[ "${ENABLE_AMNEZIAWG:-true}" == "true" ]] && [[ -f "configs/amneziawg/awg0.conf" ]]; then
        if svc_running amneziawg; then
            log_info "Restarting AmneziaWG..."
            svc_restart amneziawg || log_warn "Timed out restarting AmneziaWG"
            log_info "✓ AmneziaWG restarted"
        fi
    fi

    # Reload TrustTunnel
    if [[ -f "configs/trusttunnel/credentials.toml" ]]; then
        if svc_running trusttunnel; then
            log_info "Restarting TrustTunnel..."
            svc_restart trusttunnel || log_warn "Timed out restarting TrustTunnel"
            log_info "✓ TrustTunnel restarted"
        fi
    fi

    # Reload Xray (XHTTP)
    if [[ -f "configs/xray/config.json" ]]; then
        if svc_running xray; then
            log_info "Restarting Xray..."
            svc_restart xray || log_warn "Timed out restarting Xray"
            log_info "✓ Xray restarted"
        fi
    fi

    # Reload telemt
    if [[ -f "configs/telemt/config.toml" ]]; then
        if svc_running telemt; then
            log_info "Restarting telemt..."
            svc_restart telemt || log_warn "Timed out restarting telemt"
            log_info "✓ telemt restarted"
        fi
    fi

    # Restart Lantern (it renders the roster into its config on start)
    if [[ "${ENABLE_LANTERN:-false}" == "true" ]]; then
        if svc_running lantern; then
            log_info "Restarting Lantern..."
            svc_restart lantern || log_warn "Timed out restarting Lantern"
            log_info "✓ Lantern restarted"
        fi
    fi
fi

# -----------------------------------------------------------------------------
# Final Summary
# -----------------------------------------------------------------------------
echo ""
log_info "========================================"
log_info "Batch Creation Summary"
log_info "========================================"
echo ""

if [[ ${#CREATED_USERS[@]} -gt 0 ]]; then
    log_info "✓ Created ${#CREATED_USERS[@]} users:"
    for u in "${CREATED_USERS[@]}"; do
        echo "    • $u"
    done
fi

if [[ ${#FAILED_USERS[@]} -gt 0 ]]; then
    log_error "✗ Failed ${#FAILED_USERS[@]} users:"
    for u in "${FAILED_USERS[@]}"; do
        echo "    • $u"
    done
fi

echo ""
log_info "Bundles location: outputs/bundles/"

if [[ "$CREATE_PACKAGE" != "true" ]] && [[ ${#CREATED_USERS[@]} -gt 0 ]]; then
    log_info "Tip: Use --package to create zip files with HTML guides"
fi

# Exit with error if any users failed
if [[ ${#FAILED_USERS[@]} -gt 0 ]]; then
    exit 1
fi
