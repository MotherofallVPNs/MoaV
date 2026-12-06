#!/bin/bash
set -euo pipefail

# =============================================================================
# Revoke a user from ALL services
# Usage: ./scripts/user-revoke.sh <username>
#
# This is the master script that calls individual service scripts:
#   - singbox-user-revoke.sh
#   - wg-user-revoke.sh
#   - awg-user-revoke.sh
# and removes the user from Lantern through scripts/lib/lantern.sh.
#
# For individual services, use the specific scripts directly.
# =============================================================================

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR/.."

source scripts/lib/common.sh
source scripts/lib/lantern.sh
LANTERN_CONFIG_DIR="configs/lantern"

USERNAME=""
KEEP_BUNDLE=""
NO_RELOAD=""
for _a in "$@"; do
    case "$_a" in
        --keep-bundle) KEEP_BUNDLE="--keep-bundle" ;;
        --no-reload)   NO_RELOAD="--no-reload" ;;
        *) [[ -z "$USERNAME" ]] && USERNAME="$_a" ;;
    esac
done

if [[ -z "$USERNAME" ]]; then
    echo "Usage: $0 <username> [--keep-bundle]"
    echo ""
    echo "This revokes a user from ALL services."
    echo ""
    echo "Options:"
    echo "  --keep-bundle    Don't delete the user's bundle folder"
    echo ""
    echo "For individual services:"
    echo "  ./scripts/singbox-user-revoke.sh <username>  # sing-box"
    echo "  ./scripts/wg-user-revoke.sh <username>       # WireGuard"
    echo "  ./scripts/awg-user-revoke.sh <username>      # AmneziaWG"
    exit 1
fi

# Repair config-file perms — see user-add.sh for rationale. Run on every
# revoke too so admin-container access stays repaired regardless of which
# script last touched things.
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

# Load environment
# -r too: .env is root 0600; in the admin container (uid 2000) it exists but
# is unreadable -- source would die with "Permission denied" under set -e. The
# container gets the full .env via the compose env_file instead.
if [[ -f .env && -r .env ]]; then
    set -a
    source .env
    set +a
fi

STATE_DIR="${STATE_DIR:-./state}"
OUTPUT_DIR="outputs/bundles/$USERNAME"

proxy_user_exists() {
    if [[ -f "configs/sing-box/config.json" ]] && jq -e \
        --arg name "$USERNAME" --arg email "${USERNAME}@moav" \
        '
        def match_user:
            (.name == $name) or (.email == $email);
        any(.inbounds[]?; any(((.users // []) + (.settings.users // []) + (.settings.clients // []))[]?; match_user))
        ' \
        "configs/sing-box/config.json" >/dev/null 2>&1; then
        return 0
    fi

    if [[ -f "configs/xray/config.json" ]] && jq -e \
        --arg name "$USERNAME" --arg email "${USERNAME}@moav" \
        '
        def match_user:
            (.name == $name) or (.email == $email);
        any(.inbounds[]?; any(((.settings.clients // []) + (.settings.users // []))[]?; match_user))
        ' \
        "configs/xray/config.json" >/dev/null 2>&1; then
        return 0
    fi

    if [[ -f "configs/trusttunnel/credentials.toml" ]] && grep -q "username = \"$USERNAME\"" "configs/trusttunnel/credentials.toml" 2>/dev/null; then
        return 0
    fi

    if [[ -f "configs/telemt/config.toml" ]] && grep -q "^${USERNAME} = " "configs/telemt/config.toml" 2>/dev/null; then
        return 0
    fi

    return 1
}

log_info "========================================"
log_info "Revoking user '$USERNAME' from all services"
log_info "========================================"
echo ""

REVOKED=false

# -----------------------------------------------------------------------------
# Revoke from proxy transports
# -----------------------------------------------------------------------------
if proxy_user_exists; then
    log_info "[1/4] Revoking from proxy transports..."
    if "$SCRIPT_DIR/singbox-user-revoke.sh" "$USERNAME" ${NO_RELOAD:+"$NO_RELOAD"}; then
        log_info "✓ Revoked from proxy transports"
        REVOKED=true
    else
        log_error "✗ Failed to revoke from proxy transports"
    fi
else
    log_info "[1/4] User not found in proxy transports (skipping)"
fi

echo ""

# -----------------------------------------------------------------------------
# Revoke from WireGuard
# -----------------------------------------------------------------------------
if [[ -f "configs/wireguard/wg0.conf" ]] && grep -q "# $USERNAME\$" "configs/wireguard/wg0.conf" 2>/dev/null; then
    log_info "[2/4] Revoking from WireGuard..."
    if "$SCRIPT_DIR/wg-user-revoke.sh" "$USERNAME"; then
        log_info "✓ Revoked from WireGuard"
        REVOKED=true
    else
        log_error "✗ Failed to revoke from WireGuard"
    fi
else
    log_info "[2/4] User not found in WireGuard (skipping)"
fi

echo ""

# -----------------------------------------------------------------------------
# Revoke from AmneziaWG
# -----------------------------------------------------------------------------
if [[ -f "configs/amneziawg/awg0.conf" ]] && grep -q "# $USERNAME\$" "configs/amneziawg/awg0.conf" 2>/dev/null; then
    log_info "[3/4] Revoking from AmneziaWG..."
    if "$SCRIPT_DIR/awg-user-revoke.sh" "$USERNAME"; then
        log_info "✓ Revoked from AmneziaWG"
        REVOKED=true
    else
        log_error "✗ Failed to revoke from AmneziaWG"
    fi
else
    log_info "[3/4] User not found in AmneziaWG (skipping)"
fi

echo ""

# -----------------------------------------------------------------------------
# Revoke from Lantern. Not gated on ENABLE_LANTERN: a user who is in the roster
# is served the next time the bearer starts, so they are removed even while it
# is switched off. --no-reload defers the restart to the caller (batch revoke).
# -----------------------------------------------------------------------------
if lantern_user_exists "$USERNAME"; then
    log_info "[4/4] Revoking from Lantern..."
    if lantern_remove_user "$USERNAME"; then
        log_info "✓ Revoked from Lantern"
        REVOKED=true
        if [[ -z "$NO_RELOAD" ]] && svc_running lantern; then
            log_info "Restarting Lantern to drop the user..."
            svc_restart lantern || log_warn "Timed out restarting Lantern (fix with: moav restart lantern)"
        fi
    else
        log_error "✗ Failed to revoke from Lantern"
    fi
else
    log_info "[4/4] User not found in Lantern (skipping)"
fi

echo ""

# -----------------------------------------------------------------------------
# Clean up user files. Removing bundle/state counts as "something was revoked"
# — otherwise a user whose service entries were already gone (e.g. cleaned up
# in a prior partial revoke) would be reported as a failure even though we
# successfully scrubbed their files.
# -----------------------------------------------------------------------------
CLEANED_FILES=false
if [[ "$KEEP_BUNDLE" != "--keep-bundle" ]] && [[ -d "$OUTPUT_DIR" ]]; then
    log_info "Removing user bundle: $OUTPUT_DIR"
    rm -rf "$OUTPUT_DIR"
    CLEANED_FILES=true
fi

if [[ -d "$STATE_DIR/users/$USERNAME" ]]; then
    log_info "Removing user state: $STATE_DIR/users/$USERNAME"
    rm -rf "$STATE_DIR/users/$USERNAME"
    CLEANED_FILES=true
fi

# Also try docker volume path
if docker run --rm -v moav_moav_state:/state alpine:3.24 sh -c "[ -d /state/users/$USERNAME ] && rm -rf /state/users/$USERNAME" 2>/dev/null; then
    CLEANED_FILES=true
fi

# -----------------------------------------------------------------------------
# Summary
# -----------------------------------------------------------------------------
echo ""
if [[ "$REVOKED" == "true" ]] || [[ "$CLEANED_FILES" == "true" ]]; then
    log_info "========================================"
    if [[ "$REVOKED" == "true" ]]; then
        log_info "User '$USERNAME' has been revoked"
    else
        log_info "User '$USERNAME' files cleaned up (no active service entries)"
    fi
    log_info "========================================"
else
    log_error "User '$USERNAME' not found — nothing to revoke (no service entries, no files)"
    exit 1
fi
