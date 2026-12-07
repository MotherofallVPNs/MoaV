#!/bin/bash
# lib/users.sh — user lifecycle from the CLI: the interactive user menu, listing,
# add / revoke / package, the `moav user` and `moav users` commands, and
# `moav regenerate-users` (rebuild every bundle from current state and reconcile
# the server configs, via lib/provision.sh inside the container).
#
# The provisioning itself lives in scripts/ (user-add.sh on the host,
# generate-user.sh in the container); this is the CLI surface over it.
#
# Sourced by moav.sh after lib/common.sh.
#
# Definitions only — nothing here runs at source time.

user_management() {
    while true; do
        print_section "User Management"

        echo "User management options:"
        echo ""
        echo -e "  ${WHITE}1)${NC} List all users"
        echo -e "  ${WHITE}2)${NC} Add new user"
        echo -e "  ${WHITE}3)${NC} Revoke user"
        echo -e "  ${WHITE}4)${NC} Package user (create zip)"
        echo -e "  ${WHITE}0)${NC} Back to main menu"
        echo ""

        prompt "Choice: "
        read -r choice < /dev/tty 2>/dev/null || choice=""

        case $choice in
            1)
                list_users
                ;;
            2)
                add_user
                press_enter
                ;;
            3)
                revoke_user
                press_enter
                ;;
            4)
                package_user
                press_enter
                ;;
            0|q|Q)
                return 0
                ;;
            *)
                ;;
        esac
    done
}

migration_menu() {
    print_section "Export/Import (Migration)"

    echo "Migration options:"
    echo ""
    echo -e "  ${WHITE}1)${NC} Export configuration backup"
    echo -e "  ${WHITE}2)${NC} Import configuration backup"
    echo -e "  ${WHITE}3)${NC} Migrate to new IP address"
    echo -e "  ${WHITE}4)${NC} Regenerate all user bundles"
    echo -e "  ${WHITE}0)${NC} Back to main menu"
    echo ""

    prompt "Choice: "
    read -r choice < /dev/tty 2>/dev/null || choice=""

    case $choice in
        1)
            echo ""
            local default_file="moav-backup-$(date +%Y%m%d_%H%M%S).tar.gz"
            prompt "Output file [$default_file]: "
            read -r output_file < /dev/tty 2>/dev/null || output_file=""
            [[ -z "$output_file" ]] && output_file="$default_file"
            cmd_export "$output_file"
            ;;
        2)
            echo ""
            prompt "Backup file to import: "
            read -r input_file < /dev/tty 2>/dev/null || input_file=""
            if [[ -n "$input_file" ]]; then
                cmd_import "$input_file"
            else
                warn "No file specified"
            fi
            ;;
        3)
            echo ""
            local current_ip=$(get_env_val "SERVER_IP" ".env")
            local current_ipv6=$(get_env_val "SERVER_IPV6" ".env")
            local detected_ip=$(curl -s --max-time 5 https://api.ipify.org 2>/dev/null || echo "")
            local detected_ipv6=$(curl -6 -s --max-time 3 https://api6.ipify.org 2>/dev/null || echo "")
            [[ -n "$current_ip" ]] && echo "Current IP in .env: $current_ip"
            [[ -n "$current_ipv6" ]] && echo "Current IPv6 in .env: $current_ipv6"
            [[ -n "$detected_ip" ]] && echo "Detected server IP: $detected_ip"
            [[ -n "$detected_ipv6" ]] && echo "Detected server IPv6: $detected_ipv6"
            echo ""
            prompt "New IP address: "
            read -r new_ip < /dev/tty 2>/dev/null || new_ip=""
            if [[ -n "$new_ip" ]]; then
                cmd_migrate_ip "$new_ip"
            else
                warn "No IP specified"
            fi
            ;;
        4)
            cmd_regenerate_users
            ;;
        0|*)
            return 0
            ;;
    esac
}

list_users() {
    if [[ "${1:-}" == "--json" ]]; then
        if [[ -x "./scripts/user-list.sh" ]]; then
            ./scripts/user-list.sh --json
        else
            # Fallback: bundle dirs only (the script is what knows the services).
            local -a _names=()
            local _d
            for _d in outputs/bundles/*/; do
                [[ -d "$_d" ]] || continue
                _d="$(basename "$_d")"
                [[ "$_d" == *-configs || "$_d" == *-moav-configs ]] && continue
                _names+=("$_d")
            done
            printf '[\n'
            local _first=true
            for _d in ${_names[@]+"${_names[@]}"}; do
                [[ "$_first" == "true" ]] || printf ',\n'
                _first=false
                printf '  {"user": %s, "services": [], "bundle": true}' "$(json_str "$_d")"
            done
            printf '\n]\n'
        fi
        return
    fi

    print_section "User List"

    if [[ -x "./scripts/user-list.sh" ]]; then
        ./scripts/user-list.sh
    else
        # Fallback: list from outputs/bundles
        if [[ -d "outputs/bundles" ]]; then
            echo "Users with bundles:"
            ls -1 outputs/bundles/ 2>/dev/null || echo "  No users found"
        else
            warn "No users found. Run bootstrap first."
        fi
    fi
}

add_user() {
    print_section "Add New User"

    prompt "Enter username for new user: "
    read -r username < /dev/tty 2>/dev/null || username=""

    if [[ -z "$username" ]]; then
        warn "Username cannot be empty"
        return 1
    fi

    # Validate username (alphanumeric and underscore only)
    if [[ ! "$username" =~ ^[a-zA-Z0-9_]+$ ]]; then
        error "Username can only contain letters, numbers, and underscores"
        return 1
    fi

    echo ""
    echo "This will add '$username' to all enabled services:"
    echo "  • Proxies — Reality, Trojan, Hysteria2, Shadowsocks-2022, XHTTP, CDN VLESS+WS"
    echo "  • VPN — WireGuard (direct + wstunnel), AmneziaWG, TrustTunnel"
    echo "  • DNS tunnels — dnstt, Slipstream, MasterDNS, XDNS"
    echo "  • Telegram MTProxy"
    echo "  • GooseRelay (if ENABLE_GOOSERELAY=true)"
    echo "  • Lantern (if ENABLE_LANTERN=true): one lantern-box config, auto-failover across its protocols"
    echo ""
    echo "  Bundle: outputs/bundles/$username/  (~40 files: configs, QR codes,"
    echo "  V2Ray subscription, README.html)"
    echo ""

    if [[ -x "./scripts/user-add.sh" ]]; then
        run_command "./scripts/user-add.sh $username" "Adding user $username"

        if [[ $? -eq 0 ]]; then
            echo ""
            success "User '$username' created!"
            echo ""
            info "Bundle location: outputs/bundles/$username/"
            echo "  Share this bundle securely with the user."
        fi
    else
        error "User add script not found: ./scripts/user-add.sh"
        return 1
    fi
}

revoke_user() {
    print_section "Revoke User"

    echo "Current users:"
    list_users
    echo ""

    prompt "Enter username to revoke: "
    read -r username < /dev/tty 2>/dev/null || username=""

    if [[ -z "$username" ]]; then
        warn "Username cannot be empty"
        return 1
    fi

    echo ""
    warn "This will revoke '$username' from ALL services!"
    echo ""

    if [[ -x "./scripts/user-revoke.sh" ]]; then
        if confirm "Are you sure you want to revoke '$username'?"; then
            run_command "./scripts/user-revoke.sh $username" "Revoking user $username"

            if [[ $? -eq 0 ]]; then
                echo ""
                success "User '$username' revoked!"
            fi
        fi
    else
        error "User revoke script not found: ./scripts/user-revoke.sh"
        return 1
    fi
}

package_user() {
    print_section "Package User"

    echo "Current users:"
    list_users
    echo ""

    prompt "Enter username to package: "
    read -r username < /dev/tty 2>/dev/null || username=""

    if [[ -z "$username" ]]; then
        warn "Username cannot be empty"
        return 1
    fi

    local bundle_dir="outputs/bundles/$username"
    if [[ ! -d "$bundle_dir" ]]; then
        error "User bundle not found: $bundle_dir"
        return 1
    fi

    local zip_file="outputs/bundles/${username}-configs.zip"

    # Check for zip command
    if ! command -v zip &>/dev/null; then
        error "zip command not found. Install with: apt install zip"
        return 1
    fi

    info "Creating package for $username..."

    # Create zip from bundle directory
    (cd outputs/bundles && zip -r "${username}-configs.zip" "$username" -x "*.DS_Store")

    if [[ -f "$zip_file" ]]; then
        local size=$(du -h "$zip_file" | cut -f1)
        success "Package created: $zip_file ($size)"
    else
        error "Failed to create package"
        return 1
    fi
}

cmd_users() {
    list_users "$@"
}

# JSON result for `moav user add|remove NAME... --json`. The provisioning
# scripts keep printing their normal log on stderr; stdout carries exactly one
# document: {ok, action, users: [{user, ok, error?, bundle_dir?}]}.
# Secret-free: usernames and paths only — never a link, key or bundle content.
# Entries are US-separated (\x1f): a tab is IFS whitespace, so an empty middle
# field would collapse and shift the columns.
US=$'\x1f'
user_result_json() {
    local action="$1"; shift
    local all_ok=true first=true entry user ok err extra
    local body=""
    for entry in "$@"; do
        IFS="$US" read -r user ok err extra <<< "$entry"
        [[ "$ok" == "true" ]] || all_ok=false
        [[ "$first" == "true" ]] || body+=","
        first=false
        body+=$'\n'"    {\"user\": $(json_str "$user"), \"ok\": $(json_bool "$ok")"
        [[ -n "$err" ]]   && body+=", \"error\": $(json_str "$err")"
        [[ -n "$extra" ]] && body+=", \"bundle_dir\": $(json_str "$extra")"
        body+="}"
    done
    printf '{\n  "ok": %s,\n  "action": %s,\n  "users": [%s\n  ]\n}\n' \
        "$(json_bool "$all_ok")" "$(json_str "$action")" "$body"
    [[ "$all_ok" == "true" ]]
}

# One-line JSON error for a request that never reached the scripts.
user_error_json() {
    printf '{"ok": false, "action": %s, "error": %s}\n' "$(json_str "$1")" "$(json_str "$2")"
}

# `moav user add NAME [NAME...] [--package] --json`
# One script run per user so the per-user exit code is exact (the batch path
# reports a single rc for all names). `--batch N --json` keeps the single run
# and reports the names that appeared.
user_add_json() {
    local -a usernames=() flags=()
    local batch=false arg
    for arg in "$@"; do
        case "$arg" in
            --json) ;;
            --batch|-b) batch=true; flags+=("$arg") ;;
            --*|-*) flags+=("$arg") ;;
            *)
                if [[ "$batch" == "true" && "${flags[${#flags[@]}-1]}" =~ ^(--batch|-b|--prefix)$ ]]; then
                    flags+=("$arg")     # the N / prefix value
                elif [[ ! "$arg" =~ ^[a-zA-Z0-9_-]+$ ]]; then
                    user_error_json add "Invalid username '$arg'. Use only letters, numbers, underscores, and hyphens"
                    exit 1
                else
                    usernames+=("$arg")
                fi
                ;;
        esac
    done
    if [[ ! -x "./scripts/user-add.sh" ]]; then
        user_error_json add "User add script not found"
        exit 1
    fi
    local -a results=()
    local u rc
    if [[ "$batch" == "true" ]]; then
        local before after
        before=$(ls -1 outputs/bundles/ 2>/dev/null | sort)
        rc=0
        ./scripts/user-add.sh ${flags[@]+"${flags[@]}"} >&2 || rc=$?
        after=$(ls -1 outputs/bundles/ 2>/dev/null | sort)
        while IFS= read -r u; do
            [[ -n "$u" ]] || continue
            [[ "$u" == *-configs.zip || "$u" == *-configs ]] && continue
            if [[ "$rc" -eq 0 ]]; then
                results+=("$u"$US"true"$US""$US"outputs/bundles/$u")
            else
                results+=("$u"$US"false"$US"user-add.sh exited $rc"$US"")
            fi
        done < <(comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after"))
        if [[ ${#results[@]} -eq 0 ]]; then
            user_error_json add "batch created no users (user-add.sh exited $rc)"
            exit 1
        fi
    else
        if [[ ${#usernames[@]} -eq 0 ]]; then
            user_error_json add "Usage: moav user add USERNAME [USERNAME2...] [--package] --json"
            exit 1
        fi
        for u in "${usernames[@]}"; do
            if [[ -d "outputs/bundles/$u" ]]; then
                results+=("$u"$US"false"$US"already exists"$US"")
                continue
            fi
            rc=0
            ./scripts/user-add.sh "$u" ${flags[@]+"${flags[@]}"} >&2 || rc=$?
            if [[ "$rc" -eq 0 ]]; then
                results+=("$u"$US"true"$US""$US"outputs/bundles/$u")
            else
                results+=("$u"$US"false"$US"user-add.sh exited $rc"$US"")
            fi
        done
    fi
    user_result_json add "${results[@]}"
}

# lantern-box has no reload: its entrypoint renders the user roster into the
# config on start. `user-revoke.sh` restarts it per user; a batch defers that
# (--no-reload) and `moav regenerate-users` rewrites the roster, so both restart
# it once here. Quiet when Lantern is off or not running.
lantern_restart_if_serving() {
    [[ "$(get_env_val "ENABLE_LANTERN" .env "false")" == "true" ]] || return 0
    [[ "$(docker inspect -f '{{.State.Running}}' moav-lantern 2>/dev/null)" == "true" ]] || return 0
    docker restart moav-lantern >/dev/null 2>&1 || true
}

# `moav user revoke|remove NAME [NAME...] --json` — per-user exit codes, one
# proxy reload at the end (same as the text path), single JSON document.
user_revoke_json() {
    local -a targets=() results=()
    local arg u rc
    for arg in "$@"; do
        case "$arg" in
            --json) ;;
            --all|--yes|-y)
                user_error_json remove "'$arg' is not supported with --json; pass explicit usernames"
                exit 1 ;;
            --*|-*) ;;   # ignored; user-revoke.sh has no other flags here
            *) targets+=("$arg") ;;
        esac
    done
    if [[ ${#targets[@]} -eq 0 ]]; then
        user_error_json remove "Usage: moav user remove USERNAME [USERNAME2...] --json"
        exit 1
    fi
    if [[ ! -x "./scripts/user-revoke.sh" ]]; then
        user_error_json remove "User revoke script not found"
        exit 1
    fi
    for u in "${targets[@]}"; do
        if [[ ! "$u" =~ ^[a-zA-Z0-9_-]+$ ]]; then
            results+=("$u"$US"false"$US"invalid username"$US"")
            continue
        fi
        rc=0
        ./scripts/user-revoke.sh "$u" --no-reload >&2 || rc=$?
        if [[ "$rc" -eq 0 ]]; then
            results+=("$u"$US"true"$US""$US"")
        else
            results+=("$u"$US"false"$US"not found or revoke failed (exit $rc)"$US"")
        fi
    done
    [[ -x ./scripts/reload-proxy.sh ]] && { ./scripts/reload-proxy.sh >&2 || true; }
    lantern_restart_if_serving >&2
    user_result_json remove "${results[@]}"
}

cmd_user() {
    local action="${1:-}"
    shift 1 2>/dev/null || shift $# # Shift past action to get remaining args
    local username="${1:-}"

    # `--json` anywhere after the action switches to the machine-readable path.
    local _json=false _a
    for _a in "$@"; do [[ "$_a" == "--json" ]] && _json=true; done

    case "$action" in
        list|ls)
            if [[ "$_json" == "true" ]]; then list_users --json; else list_users; fi
            ;;
        add)
            if [[ "$_json" == "true" ]]; then
                user_add_json "$@"
                exit $?
            fi
            # Check for batch mode or multiple usernames
            if [[ "${1:-}" == "--batch" ]] || [[ "${1:-}" == "-b" ]]; then
                # Batch mode - pass all args to script
                if [[ -x "./scripts/user-add.sh" ]]; then
                    ./scripts/user-add.sh "$@"
                else
                    error "User add script not found"
                    exit 1
                fi
            elif [[ -z "${1:-}" ]]; then
                error "Usage: moav user add USERNAME [USERNAME2...] [--package]"
                error "       moav user add --batch N [--prefix NAME] [--package]"
                exit 1
            else
                # Single or multiple usernames - validate each, then pass all to script
                local usernames=()
                local flags=()
                for arg in "$@"; do
                    if [[ "$arg" == --* ]] || [[ "$arg" == -* ]]; then
                        flags+=("$arg")
                    else
                        if [[ ! "$arg" =~ ^[a-zA-Z0-9_-]+$ ]]; then
                            error "Invalid username '$arg'. Use only letters, numbers, underscores, and hyphens"
                            exit 1
                        fi
                        usernames+=("$arg")
                    fi
                done
                if [[ ${#usernames[@]} -eq 0 ]]; then
                    error "No usernames provided"
                    exit 1
                fi
                if [[ -x "./scripts/user-add.sh" ]]; then
                    ./scripts/user-add.sh "${usernames[@]}" "${flags[@]}"
                else
                    error "User add script not found"
                    exit 1
                fi
            fi
            ;;
        revoke|rm|remove|delete)
            if [[ "$_json" == "true" ]]; then
                user_revoke_json "$@"
                exit $?
            fi
            if [[ -z "${1:-}" ]]; then
                error "Usage: moav user revoke USERNAME [USERNAME2...] | --all [--yes]"
                exit 1
            fi
            if [[ ! -x "./scripts/user-revoke.sh" ]]; then
                error "User revoke script not found"
                exit 1
            fi
            # Build the target list. `--all` enumerates every user from the
            # authoritative bundle dirs (skipping the *-configs zip dirs).
            revoke_targets=()
            if [[ "$1" == "--all" ]]; then
                if [[ -d outputs/bundles ]]; then
                    for _d in outputs/bundles/*/; do
                        [[ -d "$_d" ]] || continue
                        _u="$(basename "$_d")"
                        [[ "$_u" == *-configs || "$_u" == *-moav-configs || "$_u" == "." ]] && continue
                        revoke_targets+=("$_u")
                    done
                fi
                if [[ ${#revoke_targets[@]} -eq 0 ]]; then
                    info "No users to revoke."
                    exit 0
                fi
                warn "This will revoke ALL ${#revoke_targets[@]} user(s): ${revoke_targets[*]}"
                if [[ "${2:-}" != "--yes" && "${2:-}" != "-y" ]]; then
                    read -r -p "This is irreversible. Continue? [y/N] " _ans
                    [[ "$_ans" == y* || "$_ans" == Y* ]] || { info "Aborted."; exit 0; }
                fi
            else
                revoke_targets=("$@")
            fi
            # Revoke each with the per-user reload deferred, then reset the proxy
            # services ONCE at the end -- revoking N users used to trigger N
            # sing-box reload + xray/trusttunnel restart cycles.
            for _u in "${revoke_targets[@]}"; do
                ./scripts/user-revoke.sh "$_u" --no-reload || true
            done
            [[ -x ./scripts/reload-proxy.sh ]] && ./scripts/reload-proxy.sh || true
            lantern_restart_if_serving
            ;;
        package|pkg)
            if [[ -z "$username" ]]; then
                error "Usage: moav user package USERNAME"
                exit 1
            fi
            if [[ -x "./scripts/user-package.sh" ]]; then
                ./scripts/user-package.sh "$username"
            else
                error "User package script not found"
                exit 1
            fi
            ;;
        sub|subscription)
            cmd_user_subscription "$username"
            ;;
        # emits a zipped bundle for moav-client's e2e, not a client subscription
        base64|b64|bundle-b64)
            cmd_user_base64 "$username"
            ;;
        *)
            error "Usage: moav user [list|add|revoke|package|sub|base64] [USERNAME] [--json]"
            exit 1
            ;;
    esac
}

cmd_regenerate_users() {
    print_section "Regenerate User Bundles"

    info "This will regenerate all user config bundles using current .env settings."
    echo "  - Credentials (UUIDs, passwords, keys) remain unchanged"
    echo "  - IP and domain will be updated from .env"
    echo ""

    # Check if bootstrap has been run
    if ! check_bootstrap; then
        error "Bootstrap has not been run. Run 'moav bootstrap' first."
        exit 1
    fi

    # Load current settings
    local server_ip=$(get_env_val "SERVER_IP" ".env")
    local server_ipv6=$(get_env_val "SERVER_IPV6" ".env")
    local domain=$(get_env_val "DOMAIN" ".env")

    # Auto-detect IP if not set
    if [[ -z "$server_ip" ]]; then
        server_ip=$(curl -s --max-time 5 https://api.ipify.org 2>/dev/null || echo "")
        if [[ -n "$server_ip" ]]; then
            info "SERVER_IP not set, using detected IP: $server_ip"
        else
            error "Could not determine server IP. Set SERVER_IP in .env"
            exit 1
        fi
    fi

    # Auto-detect IPv6 if not set or disabled
    if [[ -z "$server_ipv6" ]] && [[ "$server_ipv6" != "disabled" ]]; then
        server_ipv6=$(curl -6 -s --max-time 3 https://api6.ipify.org 2>/dev/null || echo "")
    fi
    [[ "$server_ipv6" == "disabled" ]] && server_ipv6=""

    echo -e "  Server IP:   ${CYAN}$server_ip${NC}"
    if [[ -n "$server_ipv6" ]]; then
        echo -e "  Server IPv6: ${CYAN}$server_ipv6${NC}"
    fi
    echo -e "  Domain:      ${CYAN}${domain:-not set}${NC}"

    # Show CDN domain if configured
    local cdn_subdomain_preview=$(get_env_val "CDN_SUBDOMAIN" ".env")
    if [[ -n "$cdn_subdomain_preview" && -n "$domain" ]]; then
        echo -e "  CDN Domain:  ${CYAN}${cdn_subdomain_preview}.${domain}${NC}"
    fi
    echo ""

    if ! confirm "Regenerate all user bundles?" "y"; then
        info "Cancelled."
        exit 0
    fi

    echo ""

    # Find existing users from bundles directory
    info "Finding existing users..."

    local user_count=0
    local users_found=""

    # List users from the outputs/bundles directory (the authoritative source)
    if [[ -d "outputs/bundles" ]]; then
        for user_dir in outputs/bundles/*/; do
            if [[ -d "$user_dir" ]]; then
                local username=$(basename "$user_dir")
                # Skip zip file extractions and temp directories
                [[ "$username" == *-configs ]] && continue
                [[ "$username" == *-moav-configs ]] && continue
                [[ "$username" == "." ]] && continue
                users_found="$users_found $username"
            fi
        done
        users_found=$(echo "$users_found" | xargs)  # Trim whitespace
    fi

    if [[ -z "$users_found" ]]; then
        warn "No users found in outputs/bundles/."
        echo "  Users are created during bootstrap or with 'moav user add'"
        exit 0
    fi

    echo "  Found users: $users_found"
    echo ""

    info "Regenerating bundles..."

    # Construct CDN_DOMAIN from CDN_SUBDOMAIN + DOMAIN if not explicitly set
    local cdn_domain=$(get_env_val "CDN_DOMAIN" ".env")
    local cdn_subdomain=$(get_env_val "CDN_SUBDOMAIN" ".env")
    if [[ -z "$cdn_domain" && -n "$cdn_subdomain" && -n "$domain" ]]; then
        cdn_domain="${cdn_subdomain}.${domain}"
    fi
    local cdn_ws_path=$(get_env_val "CDN_WS_PATH" ".env")
    # Fall back to bootstrap-generated path from state
    if [[ -z "$cdn_ws_path" ]]; then
        cdn_ws_path=$(docker run --rm -v moav_moav_state:/state alpine:3.24 cat /state/keys/cdn.env 2>/dev/null | grep '^CDN_WS_PATH=' | cut -d= -f2 || true)
    fi
    cdn_ws_path="${cdn_ws_path:-/ws}"
    local cdn_transport=$(get_env_val "CDN_TRANSPORT" ".env")
    cdn_transport="${cdn_transport:-httpupgrade}"
    local cdn_sni=$(get_env_val "CDN_SNI" ".env")
    cdn_sni="${cdn_sni:-${domain}}"
    local cdn_address=$(get_env_val "CDN_ADDRESS" ".env")
    cdn_address="${cdn_address:-${cdn_domain}}"

    # Load ENABLE_* settings from .env
    local enable_reality=$(get_env_val "ENABLE_REALITY" .env "true")
    local enable_trojan=$(get_env_val "ENABLE_TROJAN" .env "true")
    local enable_anytls=$(get_env_val "ENABLE_ANYTLS" .env "false")
    local port_anytls=$(get_env_val "PORT_ANYTLS" .env "8445")
    local enable_hysteria2=$(get_env_val "ENABLE_HYSTERIA2" .env "true")
    local enable_wireguard=$(get_env_val "ENABLE_WIREGUARD" .env "true")
    local enable_amneziawg=$(get_env_val "ENABLE_AMNEZIAWG" .env "true")
    local awg_disable_cookies=$(get_env_val "AWG_DISABLE_COOKIES" .env "false")
    local enable_dnstt=$(get_env_val "ENABLE_DNSTT" .env "true")
    local enable_slipstream=$(get_env_val "ENABLE_SLIPSTREAM" .env "false")
    local slipstream_subdomain=$(get_env_val "SLIPSTREAM_SUBDOMAIN" .env "s")
    local enable_masterdns=$(get_env_val "ENABLE_MASTERDNS" .env "true")
    local masterdns_subdomain=$(get_env_val "MASTERDNS_SUBDOMAIN" .env "m")
    local masterdns_public_subdomain=$(get_env_val "MASTERDNS_PUBLIC_SUBDOMAIN" .env "")
    local enable_gooserelay=$(get_env_val "ENABLE_GOOSERELAY" .env "false")
    local port_goose=$(get_env_val "PORT_GOOSE" .env "8444")
    local enable_lantern lantern_protocols lantern_masquerade_host lantern_algeneva_strategy port_lantern
    local port_lantern_samizdat port_lantern_reflex port_lantern_hysteria2 port_lantern_algeneva reality_target
    enable_lantern=$(get_env_val "ENABLE_LANTERN" .env "false")
    lantern_protocols=$(get_env_val "LANTERN_PROTOCOLS" .env "")
    lantern_masquerade_host=$(get_env_val "LANTERN_MASQUERADE_HOST" .env "")
    lantern_algeneva_strategy=$(get_env_val "LANTERN_ALGENEVA_STRATEGY" .env "")
    port_lantern=$(get_env_val "PORT_LANTERN" .env "8446")
    port_lantern_samizdat=$(get_env_val "PORT_LANTERN_SAMIZDAT" .env "8447")
    port_lantern_reflex=$(get_env_val "PORT_LANTERN_REFLEX" .env "8448")
    port_lantern_hysteria2=$(get_env_val "PORT_LANTERN_HYSTERIA2" .env "8449")
    port_lantern_algeneva=$(get_env_val "PORT_LANTERN_ALGENEVA" .env "8450")
    reality_target=$(get_env_val "REALITY_TARGET" .env "dl.google.com:443")
    local enable_trusttunnel=$(get_env_val "ENABLE_TRUSTTUNNEL" .env "true")
    local enable_xhttp=$(get_env_val "ENABLE_XHTTP" .env "true")
    local port_xhttp=$(get_env_val "PORT_XHTTP" .env "2096")
    local xhttp_reality_target=$(get_env_val "XHTTP_REALITY_TARGET" .env "dl.google.com:443")
    local enable_telemt=$(get_env_val "ENABLE_TELEMT" .env "true")
    local telemt_tls_domain=$(get_env_val "TELEMT_TLS_DOMAIN" .env "dl.google.com")
    local telemt_max_tcp_conns=$(get_env_val "TELEMT_MAX_TCP_CONNS" .env "100")
    local telemt_max_unique_ips=$(get_env_val "TELEMT_MAX_UNIQUE_IPS" .env "10")
    local port_telemt=$(get_env_val "PORT_TELEMT" .env "993")
    local enable_ss=$(get_env_val "ENABLE_SS" .env "false")
    local port_ss=$(get_env_val "PORT_SS" .env "8388")
    local ss_method=$(get_env_val "SS_METHOD" .env "2022-blake3-aes-128-gcm")
    # DNS-tunnel subdomain/port fields — without these, regenerated bundles fall
    # back to defaults (t/x/53) and drift from the active .env (issue #98)
    local dnstt_subdomain=$(get_env_val "DNSTT_SUBDOMAIN" .env "t")
    local enable_xdns=$(get_env_val "ENABLE_XDNS" .env "false")
    local xdns_subdomain=$(get_env_val "XDNS_SUBDOMAIN" .env "x")
    local xdns_mtu=$(get_env_val "XDNS_MTU" .env "35")
    local xdns_resolvers=$(get_env_val "XDNS_RESOLVERS" .env "1.1.1.1,8.8.8.8")
    local port_dns=$(get_env_val "PORT_DNS" .env "53")
    local port_xdns=$(get_env_val "PORT_XDNS" .env "53")

    # ONE container run for the whole job, via the shared provisioning path
    # (lib/provision.sh `provision_all_users force`) — the SAME implementation
    # bootstrap.sh uses, so the two can no longer drift. This replaces a
    # per-user `docker compose run` (which re-passed ~50 -e vars for every
    # user) plus a second, separate run for the reconcile whose shell lacked
    # `set -e` while bootstrap's had it — exactly the divergence that made
    # "regenerate-users works but bootstrap aborts" possible.
    echo "  Regenerating bundles + reconciling server configs..."
    if docker compose run --rm -T \
            -e "SERVER_IP=$server_ip" \
            -e "SERVER_IPV6=$server_ipv6" \
            -e "DOMAIN=$domain" \
            -e "CDN_SUBDOMAIN=$cdn_subdomain" \
            -e "CDN_DOMAIN=$cdn_domain" \
            -e "CDN_WS_PATH=$cdn_ws_path" \
            -e "CDN_TRANSPORT=$cdn_transport" \
            -e "CDN_SNI=$cdn_sni" \
            -e "CDN_ADDRESS=$cdn_address" \
            -e "ENABLE_REALITY=${enable_reality:-true}" \
            -e "ENABLE_TROJAN=${enable_trojan:-true}" \
            -e "ENABLE_ANYTLS=${enable_anytls:-false}" \
            -e "PORT_ANYTLS=${port_anytls:-8445}" \
            -e "ENABLE_HYSTERIA2=${enable_hysteria2:-true}" \
            -e "ENABLE_WIREGUARD=${enable_wireguard:-true}" \
            -e "ENABLE_AMNEZIAWG=${enable_amneziawg:-true}" \
            -e "AWG_DISABLE_COOKIES=${awg_disable_cookies:-false}" \
            -e "ENABLE_DNSTT=${enable_dnstt:-false}" \
            -e "ENABLE_SLIPSTREAM=${enable_slipstream:-false}" \
            -e "SLIPSTREAM_SUBDOMAIN=${slipstream_subdomain:-s}" \
            -e "ENABLE_MASTERDNS=${enable_masterdns:-true}" \
            -e "MASTERDNS_SUBDOMAIN=${masterdns_subdomain:-m}" \
            -e "MASTERDNS_PUBLIC_SUBDOMAIN=${masterdns_public_subdomain:-}" \
            -e "ENABLE_GOOSERELAY=${enable_gooserelay:-false}" \
            -e "PORT_GOOSE=${port_goose:-8444}" \
            -e "ENABLE_LANTERN=${enable_lantern:-false}" \
            -e "LANTERN_PROTOCOLS=${lantern_protocols:-}" \
            -e "LANTERN_MASQUERADE_HOST=${lantern_masquerade_host:-}" \
            -e "LANTERN_ALGENEVA_STRATEGY=${lantern_algeneva_strategy:-}" \
            -e "REALITY_TARGET=${reality_target:-dl.google.com:443}" \
            -e "PORT_LANTERN=${port_lantern:-8446}" \
            -e "PORT_LANTERN_SAMIZDAT=${port_lantern_samizdat:-8447}" \
            -e "PORT_LANTERN_REFLEX=${port_lantern_reflex:-8448}" \
            -e "PORT_LANTERN_HYSTERIA2=${port_lantern_hysteria2:-8449}" \
            -e "PORT_LANTERN_ALGENEVA=${port_lantern_algeneva:-8450}" \
            -e "ENABLE_TRUSTTUNNEL=${enable_trusttunnel:-true}" \
            -e "ENABLE_XHTTP=${enable_xhttp:-true}" \
            -e "PORT_XHTTP=${port_xhttp:-2096}" \
            -e "XHTTP_REALITY_TARGET=${xhttp_reality_target:-dl.google.com:443}" \
            -e "ENABLE_TELEMT=${enable_telemt:-true}" \
            -e "TELEMT_TLS_DOMAIN=${telemt_tls_domain:-dl.google.com}" \
            -e "TELEMT_MAX_TCP_CONNS=${telemt_max_tcp_conns:-100}" \
            -e "TELEMT_MAX_UNIQUE_IPS=${telemt_max_unique_ips:-10}" \
            -e "PORT_TELEMT=${port_telemt:-993}" \
            -e "ENABLE_SS=${enable_ss:-false}" \
            -e "PORT_SS=${port_ss:-8388}" \
            -e "SS_METHOD=${ss_method:-2022-blake3-aes-128-gcm}" \
            -e "DNSTT_SUBDOMAIN=${dnstt_subdomain:-t}" \
            -e "ENABLE_XDNS=${enable_xdns:-false}" \
            -e "XDNS_SUBDOMAIN=${xdns_subdomain:-x}" \
            -e "XDNS_MTU=${xdns_mtu:-35}" \
            -e "XDNS_RESOLVERS=${xdns_resolvers:-1.1.1.1,8.8.8.8}" \
            -e "PORT_DNS=${port_dns:-53}" \
            -e "PORT_XDNS=${port_xdns:-53}" \
        --entrypoint /bin/bash \
        bootstrap -c 'export STATE_DIR=/state; source /app/lib/common.sh; source /app/lib/sing-box.sh; source /app/lib/xray.sh; source /app/lib/sync.sh; source /app/lib/lantern.sh; source /app/lib/provision.sh; source /app/lib/amneziawg.sh; if [ "${ENABLE_AMNEZIAWG:-true}" = true ]; then generate_amneziawg_config; fi; provision_all_users force'; then
        user_count=$(echo "$users_found" | wc -w | tr -d ' ')
        echo -e "  ${GREEN}✓${NC} provisioning run finished"
    else
        echo -e "  ${RED}✗${NC} provisioning run failed"
        warn "    See the output above for the failing user(s)"
    fi

    echo ""

    # The reconcile happened inside the run above (provision_all_users does
    # bundles THEN sync_server_users, always reaching the reconcile even if a
    # bundle failed). Reload the proxies so the re-inserted users take effect.
    docker compose restart sing-box xray >/dev/null 2>&1 || true

    # WG/AWG were missing here: regenerate rebuilds wg0/awg0.conf on disk but the
    # running servers keep stale peers until reloaded (moav user add already does).
    if [[ "${enable_wireguard:-true}" == "true" ]] && [[ "$(docker inspect -f '{{.State.Running}}' moav-wireguard 2>/dev/null)" == "true" ]]; then
        local wg_stripped
        wg_stripped=$(docker exec -i moav-wireguard wg-quick strip wg0 2>/dev/null || true)  # never abort the caller under set -e
        if [[ -n "$wg_stripped" ]]; then
            printf '%s\n' "$wg_stripped" | docker exec -i moav-wireguard wg syncconf wg0 /dev/stdin >/dev/null 2>&1 \
                || docker restart moav-wireguard >/dev/null 2>&1 || true
        else
            docker restart moav-wireguard >/dev/null 2>&1 || true
        fi
    fi
    # AmneziaWG has no awg-quick; its entrypoint re-applies awg0.conf on start.
    if [[ "${enable_amneziawg:-true}" == "true" ]] && [[ "$(docker inspect -f '{{.State.Running}}' moav-amneziawg 2>/dev/null)" == "true" ]]; then
        docker restart moav-amneziawg >/dev/null 2>&1 || true
    fi
    # Lantern renders its user roster on start; the run above rewrote it.
    lantern_restart_if_serving
    echo ""

    if [[ $user_count -gt 0 ]]; then
        success "Regenerated $user_count user bundle(s)"
        echo ""
        echo -e "${CYAN}Bundles location:${NC} outputs/bundles/"
        echo ""
        echo -e "${CYAN}Next steps:${NC}"
        echo "  1. Distribute new configs to users"
        echo "  2. Or create zip packages: moav user package <username>"
        echo ""
        echo -e "${YELLOW}Note:${NC} Users can also manually update the IP in their client app"
        echo "      since credentials haven't changed."
    else
        warn "No bundles were regenerated."
        return 1   # the provisioning run failed; callers (moav apply) need to know
    fi
}
