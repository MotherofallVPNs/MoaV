#!/bin/bash
# lib/update.sh — `moav update`: pull the new revision, then work out what the
# operator actually has to do about it. Component-version comparison, detecting
# config templates that changed under a live deployment, detecting sources that
# need a rebuild, the post-update apply steps, new-variable detection against
# .env.example, and the dnstt→DNS-tunnel state migration that older installs
# still need on the way through.
#
# Sourced by moav.sh after lib/common.sh; `moav update` and the dispatcher's
# migrate-dns-state entry both land here.
#
# Definitions only — nothing here runs at source time.

cmd_update() {
    # git writes the working tree with the caller's umask; under 077 the
    # non-root containers (admin, prometheus, dns-router) cannot read it.
    umask 022

    local target_branch=""

    # Parse arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -b|--branch)
                if [[ $# -lt 2 ]]; then
                    error "-b/--branch requires a branch name"
                    return 1
                fi
                target_branch="$2"
                shift 2
                ;;
            -y|--yes)
                # Same switch `confirm` and the --json commands honour. Exported
                # (not a local) because a successful pull re-execs into
                # `moav.sh _post-update`, whose prompts must stay silent too.
                export MOAV_NONINTERACTIVE=1
                shift
                ;;
            --apply)
                # Exported for the same reason as --yes: read after the re-exec.
                export MOAV_UPDATE_APPLY=1
                shift
                ;;
            -h|--help)
                echo "Usage: moav update [-b BRANCH] [-y] [--apply]"
                echo ""
                echo "Update MoaV to the latest version"
                echo ""
                echo "Options:"
                echo "  -b, --branch BRANCH   Switch to and pull specified branch"
                echo "                        Examples: main, dev, paqet"
                echo "  -y, --yes             Non-interactive: never prompt (same as"
                echo "                        MOAV_NONINTERACTIVE=1). Local changes are"
                echo "                        stashed; .env version pins and new variables"
                echo "                        are applied. Services are not restarted."
                echo "  --apply               Then run 'moav apply' if the update left"
                echo "                        anything to apply: rebuild, refresh bundles,"
                echo "                        recreate containers. Exits with its code."
                echo ""
                echo "An update only pulls the code. It NEVER rebuilds or restarts anything"
                echo "on its own: that happens only when you pass --apply, or when you run"
                echo "'moav apply' yourself afterwards. Running services keep their current"
                echo "images until then. See 'moav apply --help'."
                echo ""
                echo "Environment:"
                echo "  MOAV_UPDATE_SHOW_STEPS=1  List the individual commands 'moav apply'"
                echo "                        would run, to drive them by hand instead."
                echo ""
                echo "Examples:"
                echo "  moav update              # Update current branch, then run: moav apply"
                echo "  moav update --apply      # Update and apply in one go"
                echo "  moav update -b main      # Switch to main and update"
                echo "  moav update -b dev       # Switch to dev branch"
                echo "  moav update --yes        # Unattended (cron, SSH without a TTY)"
                echo "  moav update --yes --apply  # Unattended, and end on the new images"
                return 0
                ;;
            *)
                error "Unknown option: $1"
                echo "Use 'moav update --help' for usage"
                return 1
                ;;
        esac
    done

    echo ""
    info "Updating MoaV..."
    echo ""

    # Get the installation directory
    local install_dir="$SCRIPT_DIR"

    # Check if it's a git repository
    if [[ ! -d "$install_dir/.git" ]]; then
        error "Not a git repository: $install_dir"
        echo "  Cannot update - MoaV was not installed via git clone"
        return 1
    fi

    echo -e "  Install directory: ${CYAN}$install_dir${NC}"
    echo ""

    # Show current version/commit
    local current_commit
    current_commit=$(git -C "$install_dir" rev-parse --short HEAD 2>/dev/null || echo "unknown")
    echo -e "  Current commit: ${YELLOW}$current_commit${NC}"

    # Check current branch
    local current_branch
    current_branch=$(git -C "$install_dir" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "unknown")
    echo -e "  Current branch: ${CYAN}$current_branch${NC}"

    # Show target branch/tag if switching
    if [[ -n "$target_branch" ]]; then
        echo -e "  Target (branch or tag): ${GREEN}$target_branch${NC}"
    fi

    # Warn if not on main branch (and not switching)
    if [[ -z "$target_branch" && "$current_branch" != "main" && "$current_branch" != "master" ]]; then
        echo ""
        echo -e "  ${YELLOW}⚠ Warning:${NC} You are on branch '${YELLOW}$current_branch${NC}' (not main)"
        echo -e "    This may be a development or feature branch."
        echo -e "    To switch to stable: ${WHITE}moav update -b main${NC}"
    fi
    echo ""

    # Check for local changes that would block git pull
    local changes
    changes=$(git -C "$install_dir" status --porcelain 2>/dev/null)

    if [[ -n "$changes" ]]; then
        echo -e "${YELLOW}⚠ Local changes detected:${NC}"
        echo ""
        # Show modified files (limit to 10 for readability)
        echo "$changes" | head -10 | while read -r line; do
            echo -e "    ${CYAN}$line${NC}"
        done
        local change_count
        change_count=$(echo "$changes" | wc -l | tr -d ' ')
        if [[ "$change_count" -gt 10 ]]; then
            echo -e "    ${DIM}... and $((change_count - 10)) more files${NC}"
        fi
        echo ""
        echo "These changes will conflict with the update."
        echo ""
        echo "Options:"
        echo -e "  ${WHITE}1)${NC} Stash changes (save temporarily, can restore later)"
        echo -e "  ${WHITE}2)${NC} Discard changes (reset to clean state - ${RED}LOSES YOUR CHANGES${NC})"
        echo -e "  ${WHITE}3)${NC} Abort (handle manually)"
        echo ""
        local choice
        if [[ "${MOAV_NONINTERACTIVE:-0}" == "1" ]]; then
            # Unattended (--yes / MOAV_NONINTERACTIVE=1): take the interactive
            # default, Stash, without touching stdin — a caller with no TTY
            # (the MoaV Deploy app over SSH) must never hang here, and Discard
            # is not a choice to make on someone's behalf.
            choice=1
            info "Non-interactive: choosing 1 (stash) for the local changes"
        else
            read -rp "Choice [1/2/3]: " choice
        fi

        case "$choice" in
            1|"")
                info "Stashing local changes..."
                local stash_msg="moav-update-$(date +%Y%m%d-%H%M%S)"
                if git -C "$install_dir" stash push -m "$stash_msg" --include-untracked; then
                    success "Changes stashed"
                    echo ""
                    echo -e "${CYAN}To restore your changes later:${NC}"
                    echo -e "  ${WHITE}cd $install_dir && git stash pop${NC}"
                    echo ""
                    echo -e "${DIM}Or view stashed changes: git stash list${NC}"
                    echo ""
                else
                    error "Failed to stash changes"
                    echo "  Try manually: cd $install_dir && git stash"
                    return 1
                fi
                ;;
            2)
                echo ""
                echo -e "${RED}WARNING: This will permanently discard all local changes!${NC}"
                read -rp "Are you sure? [y/N]: " confirm
                if [[ "$confirm" =~ ^[Yy]$ ]]; then
                    info "Discarding local changes..."
                    # reset --hard, not checkout -- . : the latter leaves STAGED
                    # changes (git status MM / A) in the index, so the pull still
                    # aborts with "local changes would be overwritten by merge".
                    git -C "$install_dir" reset --hard HEAD 2>/dev/null
                    git -C "$install_dir" clean -fd 2>/dev/null
                    success "Local changes discarded"
                    echo ""
                else
                    info "Aborted"
                    return 0
                fi
                ;;
            3|*)
                info "Aborted. Handle changes manually:"
                echo ""
                echo -e "  ${WHITE}cd $install_dir${NC}"
                echo -e "  ${WHITE}git status${NC}           # View changes"
                echo -e "  ${WHITE}git stash${NC}            # Save changes temporarily"
                echo -e "  ${WHITE}git reset --hard${NC}     # Discard changes (staged + unstaged)"
                echo -e "  ${WHITE}moav update${NC}          # Try again"
                echo ""
                return 0
                ;;
        esac
    fi

    # Fetch latest from remote
    info "Fetching from remote..."
    if ! git -C "$install_dir" fetch --all --prune 2>/dev/null; then
        warn "Failed to fetch, continuing with local data..."
    fi

    # Switch branch or TAG if requested. `-b` accepts a tag too (e.g. a release
    # candidate like v2.3.0-rc.1) — a tag lands in detached HEAD and is not pulled.
    local switched_to_tag=""
    if [[ -n "$target_branch" && "$target_branch" != "$current_branch" ]]; then
        info "Switching to: $target_branch"

        # A newly-pushed rc tag may not be known locally yet.
        git -C "$install_dir" fetch --tags origin 2>/dev/null || true

        if git -C "$install_dir" show-ref --verify --quiet "refs/tags/$target_branch" 2>/dev/null; then
            switched_to_tag=1
        elif ! git -C "$install_dir" show-ref --verify --quiet "refs/heads/$target_branch" 2>/dev/null && \
             ! git -C "$install_dir" show-ref --verify --quiet "refs/remotes/origin/$target_branch" 2>/dev/null; then
            error "Branch or tag '$target_branch' does not exist"
            echo ""
            echo "Available branches:"
            git -C "$install_dir" branch -a | sed 's/^/  /' | head -15
            echo ""
            echo "Recent tags (release candidates and releases):"
            git -C "$install_dir" tag --sort=-creatordate 2>/dev/null | head -8 | sed 's/^/  /'
            return 1
        fi

        # Checkout the branch or tag (a tag lands in detached HEAD).
        if ! git -C "$install_dir" checkout "$target_branch" 2>/dev/null; then
            error "Failed to checkout '$target_branch'"
            return 1
        fi
        success "Switched to: $target_branch"
        current_branch="$target_branch"
    fi

    # A tag is a fixed point (detached HEAD) — nothing to pull; the checkout
    # already moved us to the exact code. Run the post-update checks and stop.
    if [[ -n "$switched_to_tag" ]]; then
        echo ""
        local new_commit
        new_commit=$(git -C "$install_dir" rev-parse --short HEAD 2>/dev/null || echo "unknown")
        success "Now at tag $target_branch ($new_commit)"
        if [[ "$current_commit" != "$new_commit" ]]; then
            exec "$SCRIPT_DIR/moav.sh" _post-update "$current_commit"
        fi
        repair_checkout_perms
        check_component_versions
        migrate_dns_tunnel_state
        cleanup_removed_slipstream
        check_env_additions
        print_post_update_apply_steps
        apply_after_update
        return 0
    fi

    # Pull latest changes
    info "Pulling latest changes..."
    if git -C "$install_dir" pull origin "$current_branch" 2>/dev/null || git -C "$install_dir" pull; then
        echo ""
        local new_commit
        new_commit=$(git -C "$install_dir" rev-parse --short HEAD 2>/dev/null || echo "unknown")
        local new_branch
        new_branch=$(git -C "$install_dir" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "unknown")

        if [[ "$current_commit" == "$new_commit" ]]; then
            success "Already up to date (branch: $new_branch)"
        else
            success "Updated: $current_commit → $new_commit (branch: $new_branch)"

            # Re-exec with new code for post-update checks. The running script is
            # the old version; the new code is on disk. Pass the pre-pull commit so
            # the new code can diff it for config-template changes (re-bootstrap).
            exec "$SCRIPT_DIR/moav.sh" _post-update "$current_commit"
        fi

        # Post-update checks (reached on "already up to date"; the updated path
        # re-execs into _post-update above and never returns here). No pull
        # happened, so there are no config-template changes to diff.
        repair_checkout_perms
        check_component_versions
        migrate_dns_tunnel_state
        cleanup_removed_slipstream
        check_env_additions
        print_post_update_apply_steps
        apply_after_update
    else
        error "Failed to update. Check your network connection or git status."
        echo ""
        echo "Troubleshooting:"
        echo "  - Check network: ping github.com"
        echo "  - View git status: cd $install_dir && git status"
        echo "  - See docs: https://moav.sh/docs/TROUBLESHOOTING#git-update-issues"
        return 1
    fi
}

# Check if component versions in .env are outdated compared to .env.example.
check_component_versions() {
    local env_file="$SCRIPT_DIR/.env"
    local example_file="$SCRIPT_DIR/.env.example"

    # Skip if .env doesn't exist
    [[ ! -f "$env_file" ]] && return 0
    [[ ! -f "$example_file" ]] && return 0

    # List of version variables to check
    local version_vars=(
        "SINGBOX_VERSION"
        "WSTUNNEL_VERSION"
        "CONDUIT_VERSION"
        "SNOWFLAKE_VERSION"
        "TRUSTTUNNEL_VERSION"
        "TRUSTTUNNEL_CLIENT_VERSION"
        "TELEMT_VERSION"
        "XRAY_VERSION"
        "DNSTT_VERSION"
        "MASTERDNS_VERSION"
        "GOOSERELAY_VERSION"
        "LANTERN_VERSION"
        "AMNEZIAWG_GO_VERSION"
        "AWGTOOLS_VERSION"
        "PROMETHEUS_VERSION"
        "GRAFANA_VERSION"
        "NODE_EXPORTER_VERSION"
        "CADVISOR_VERSION"
    )

    local updates_available=()
    local services_to_rebuild=()

    for var in "${version_vars[@]}"; do
        local current_val example_val
        current_val=$(get_env_val "$var" "$env_file")
        example_val=$(get_env_val "$var" "$example_file")

        # Skip if either is empty
        [[ -z "$current_val" || -z "$example_val" ]] && continue

        # Check if versions differ
        if [[ "$current_val" != "$example_val" ]]; then
            updates_available+=("$var:$current_val:$example_val")

            # Map version var to service name for rebuild command
            case "$var" in
                SINGBOX_VERSION) services_to_rebuild+=("sing-box") ;;
                WSTUNNEL_VERSION) services_to_rebuild+=("wstunnel") ;;
                CONDUIT_VERSION) services_to_rebuild+=("psiphon-conduit") ;;
                SNOWFLAKE_VERSION) services_to_rebuild+=("snowflake") ;;
                TRUSTTUNNEL_VERSION|TRUSTTUNNEL_CLIENT_VERSION)
                    # Only add trusttunnel once
                    if [[ ! " ${services_to_rebuild[*]} " =~ " trusttunnel " ]]; then
                        services_to_rebuild+=("trusttunnel")
                    fi
                    ;;
                TELEMT_VERSION) services_to_rebuild+=("telemt") ;;
                XRAY_VERSION) services_to_rebuild+=("xray") ;;
                DNSTT_VERSION) services_to_rebuild+=("dnstt") ;;
                MASTERDNS_VERSION) services_to_rebuild+=("masterdns") ;;
                GOOSERELAY_VERSION) services_to_rebuild+=("gooserelay") ;;
                LANTERN_VERSION) services_to_rebuild+=("lantern") ;;
                AMNEZIAWG_GO_VERSION|AWGTOOLS_VERSION)
                    if [[ ! " ${services_to_rebuild[*]} " =~ " amneziawg " ]]; then
                        services_to_rebuild+=("amneziawg")
                    fi
                    ;;
                PROMETHEUS_VERSION|GRAFANA_VERSION|NODE_EXPORTER_VERSION|CADVISOR_VERSION)
                    # Only `moav build --local` uses these; the pulled images are
                    # digest-pinned in docker-compose.yml. Rebuild only a local one.
                    local mon="${var%_VERSION}" image_var
                    mon=$(tr 'A-Z_' 'a-z-' <<< "$mon")
                    image_var="IMAGE_${var%_VERSION}"
                    if [[ "$(get_env_val "$image_var" "$env_file")" == "moav-${mon}:local" ]]; then
                        services_to_rebuild+=("$mon")
                    fi
                    ;;
            esac
        fi
    done

    # No updates available
    [[ ${#updates_available[@]} -eq 0 ]] && return 0

    echo ""
    info "Component updates available:"
    echo ""

    for update in "${updates_available[@]}"; do
        local var current new
        var=$(echo "$update" | cut -d: -f1)
        current=$(echo "$update" | cut -d: -f2)
        new=$(echo "$update" | cut -d: -f3)
        printf "  %-28s %s → ${GREEN}%s${NC}\n" "$var:" "$current" "$new"
    done

    echo ""
    # Defaults to yes: these are the versions this release was tested against,
    # so staying on the old pin is the unusual choice. Matches the [Y/n] on the
    # equivalent question in check_env_additions. `confirm` takes that default
    # without prompting under --yes / MOAV_NONINTERACTIVE=1.
    if confirm "Update component versions in .env?" "y"; then
        for update in "${updates_available[@]}"; do
            local var new
            var=$(echo "$update" | cut -d: -f1)
            new=$(echo "$update" | cut -d: -f3)

            # Update the version in .env
            if grep -q "^${var}=" "$env_file"; then
                sed -i "s/^${var}=.*/${var}=${new}/" "$env_file"
            else
                # Add if not present
                echo "${var}=${new}" >> "$env_file"
            fi
        done

        success "Component versions updated in .env"

        # Record which services need rebuilding. The ordered apply sequence is
        # composed and printed once by print_post_update_apply_steps (so a
        # rebuild + a config-template re-bootstrap are shown as one flow).
        if [[ ${#services_to_rebuild[@]} -gt 0 ]]; then
            POST_UPDATE_REBUILD_SERVICES="${services_to_rebuild[*]}"
        fi
    else
        echo ""
        echo "Versions not updated. To update later, compare:"
        echo "  .env.example (new versions) vs .env (your versions)"
    fi
}

# After a self-update pull, detect changes to server config *templates*
# (configs/**/*.template). The configs already generated on disk won't reflect
# a template change until they're regenerated via bootstrap, so flag it. Most
# such changes are picked up cleanly on the next bootstrap (which is idempotent
# and preserves keys/users); some are backward-compatible and need no action at
# all (e.g. the v1.7.8 Xray clients→users rename, where Xray still accepts the
# old key). Records the changed templates for print_post_update_apply_steps.
check_config_template_changes() {
    local old_commit="${1:-}"
    [[ -z "$old_commit" ]] && return 0
    [[ -d "$SCRIPT_DIR/.git" ]] || return 0

    local diff
    diff=$(git -C "$SCRIPT_DIR" diff --name-only "$old_commit" HEAD 2>/dev/null || true)

    local changed
    changed=$(echo "$diff" | grep -E '\.template$' || true)
    [[ -n "$changed" ]] && POST_UPDATE_BOOTSTRAP_TEMPLATES="$changed"

    # The user-bundle guide is regenerated by `moav regenerate-users` (no
    # re-bootstrap needed). Flag changes to its template or renderer so an
    # update that, e.g., started hiding disabled-protocol sections (#73) tells
    # the operator to refresh existing bundles.
    if echo "$diff" | grep -qE 'templates/client-guide-template\.html|scripts/lib/bundle_readme\.py|scripts/lib/bundle-readme\.sh'; then
        POST_UPDATE_REGEN_BUNDLES=1
    fi
    return 0
}

# After a self-update pulls new code, queue source-built services whose *baked*
# build inputs changed in the pull. check_component_versions only catches
# version-pin bumps in .env; services built from source (the Go binaries, the
# COPY'd entrypoints, dns-router/) have no version pin, so a code change there
# would ship in git but never reach a running container until a manual rebuild
# — exactly how a dns-router source change left old routers running pre-1.8.0.
#
# Only inputs COPY'd into the image count. Scripts bind-mounted at runtime
# (bootstrap.sh, generate-user.sh, lib/, grafana-entrypoint.sh) take effect on
# the next run, so they must NOT trigger a (pointless, on a 1GB VPS slow) build.
check_source_rebuilds() {
    local old_commit="${1:-}"
    [[ -z "$old_commit" ]] && return 0
    [[ -d "$SCRIPT_DIR/.git" ]] || return 0

    local changed
    changed=$(git -C "$SCRIPT_DIR" diff --name-only "$old_commit" HEAD 2>/dev/null) || return 0
    [[ -z "$changed" ]] && return 0

    # Services built from source. Exporters are included: their code is COPYed
    # into the image (exporters/*/Dockerfile), so a fix to one never reaches a
    # running container without a rebuild -- the comment here used to claim they
    # were bind-mounted, which is true of the grafana entrypoint and of nothing
    # in exporters/. Grafana, prometheus and the bootstrap image stay out: those
    # are upstream images or bind-mounted config.
    local valid=" dns-router dnstt gooserelay lantern masterdns sing-box xray telemt trusttunnel wireguard amneziawg wstunnel snowflake psiphon-conduit client admin snowflake-exporter singbox-exporter telemt-exporter xray-exporter wireguard-exporter amneziawg-exporter mahsanet-exporter lantern-exporter "

    local queued="" f svc
    while IFS= read -r f; do
        [[ -z "$f" ]] && continue
        svc=""
        case "$f" in
            dns-router/*)                   svc="dns-router" ;;
            admin/*)                        svc="admin" ;;
            # Shared modules, COPYed into each of these images. xray, not its
            # exporter: the access log is counted inside the xray container.
            # Only the two exporters that keep lifetime counters carry this one.
            exporters/lib/lifetime.py)      svc="singbox-exporter xray-exporter" ;;
            exporters/lib/*)                svc="singbox-exporter xray wireguard-exporter amneziawg-exporter lantern-exporter" ;;
            exporters/xray/logstats.py)     svc="xray" ;;
            exporters/*/*)                  svc="${f#exporters/}"; svc="${svc%%/*}-exporter" ;;
            scripts/conduit-entrypoint.sh)  svc="psiphon-conduit" ;;   # name mismatch
            dockerfiles/Dockerfile.psiphon) svc="psiphon-conduit" ;;   # name mismatch
            scripts/client-*.sh)            svc="client" ;;
            scripts/snowflake-shaper.sh)    svc="snowflake" ;;         # COPY'd, not an entrypoint
            # COPY'd into every image that enforces egress isolation.
            scripts/lib/egress-isolation.sh) svc="sing-box xray wireguard amneziawg trusttunnel lantern" ;;
            scripts/lib/egress-trusttunnel.sh) svc="trusttunnel" ;;
            # COPY'd into the image, where the entrypoint renders it at start.
            configs/lantern/server.template.json) svc="lantern" ;;
            scripts/lib/lantern.sh)         svc="lantern" ;;
            scripts/*-entrypoint.sh)        svc="${f#scripts/}"; svc="${svc%-entrypoint.sh}" ;;
            dockerfiles/Dockerfile.*)       svc="${f#dockerfiles/Dockerfile.}" ;;
        esac
        # One file can feed several images, so svc may be a list.
        for svc in $svc; do
            # Drop anything not in the allowlist: bind-mounted entrypoints (grafana),
            # infra images, unknown name mappings.
            [[ "$valid" == *" $svc "* ]] || continue
            # Drop services no longer in compose: a deleted one still shows in the diff.
            grep -qE "^  ${svc}:" "$SCRIPT_DIR/docker-compose.yml" 2>/dev/null || continue
            [[ " $queued " == *" $svc "* ]] || queued="${queued:+$queued }$svc"
        done
    done <<< "$changed"

    # Setup-profile one-shots never run on upgrade, so a new volume stays empty.
    if grep -q '^  tor-geoip-updater:' "$SCRIPT_DIR/docker-compose.yml" 2>/dev/null \
       && docker volume ls --format '{{.Name}}' 2>/dev/null | grep 'moav_tor_geoip' >/dev/null; then
        if ! docker run --rm -v moav_moav_tor_geoip:/geoip alpine:3.25 \
                 test -s /geoip/geoip 2>/dev/null; then
            POST_UPDATE_SETUP_JOBS="tor-geoip-updater"
        fi
    fi

    # A single-file bind mount follows the inode; git replaces the file, so the
    # container reads the old copy until recreated.
    local compose_changed=""
    while IFS= read -r f; do
        case "$f" in
            docker-compose.yml|docker-compose.*.yml|compose.yml|compose.*.yml)
                compose_changed=1 ;;
        esac
    done <<< "$changed"
    [[ -n "$compose_changed" ]] && POST_UPDATE_COMPOSE_CHANGED=1

    local recreate=""
    while IFS= read -r f; do
        case "$f" in
            configs/monitoring/prometheus.yml)
                [[ " $recreate " == *" prometheus "* ]] || recreate="${recreate:+$recreate }prometheus" ;;
            configs/monitoring/grafana/*)
                [[ " $recreate " == *" grafana "* ]] || recreate="${recreate:+$recreate }grafana" ;;
        esac
    done <<< "$changed"
    [[ -n "$recreate" ]] && POST_UPDATE_CONFIG_RECREATE="$recreate"

    [[ -z "$queued" ]] && return 0

    # Merge with version-pin rebuilds (check_component_versions), de-duped.
    local merged="${POST_UPDATE_REBUILD_SERVICES:-}"
    for svc in $queued; do
        [[ " $merged " == *" $svc "* ]] || merged="${merged:+$merged }$svc"
    done
    POST_UPDATE_REBUILD_SERVICES="$merged"
}

# Compose a single ordered "how to apply this update" summary from what the
# post-update checks found: component rebuilds (POST_UPDATE_REBUILD_SERVICES)
# and/or stale server configs (POST_UPDATE_BOOTSTRAP_TEMPLATES). Print-only by
# design — an update never rebuilds or restarts a running server unless the
# operator asked for it with `--apply` (a build-all would OOM low-RAM VPSes, and
# restarting a live circumvention node is the operator's call).
#
# Says it once: the whole answer is `moav apply`. The numbered by-hand steps are
# opt-in behind MOAV_UPDATE_SHOW_STEPS=1, because printing them by default made
# the list read as the required procedure and reduced `moav apply` to a footnote
# repeated four times. They still cover two non-obvious gotchas: (1) `moav build`
# doesn't recreate containers — `moav start` (or `moav restart`, for what is
# already running) does; (2) a config-template change needs a re-bootstrap, not
# just a build.
print_post_update_apply_steps() {
    local rebuild="${POST_UPDATE_REBUILD_SERVICES:-}"
    local templates="${POST_UPDATE_BOOTSTRAP_TEMPLATES:-}"
    local regen_bundles="${POST_UPDATE_REGEN_BUNDLES:-}"
    local recreate="${POST_UPDATE_CONFIG_RECREATE:-}"
    local setup_jobs="${POST_UPDATE_SETUP_JOBS:-}"
    local compose_changed="${POST_UPDATE_COMPOSE_CHANGED:-}"

    # Nothing left to apply: the running containers are already the current
    # ones, so this is the one point where image cleanup is safe.
    if [[ -z "$rebuild" && -z "$templates" && -z "$regen_bundles" && -z "$recreate" \
          && -z "$setup_jobs" && -z "$compose_changed" ]]; then
        prune_dangling_images
        # An earlier update is still waiting (--apply chains into it by itself).
        if [[ -f "$APPLY_PENDING_FILE" && "${MOAV_UPDATE_APPLY:-0}" != "1" ]]; then
            echo ""
            warn "An earlier update has not been applied yet: the running services have not picked it up."
            echo -e "Apply it with: ${WHITE}moav apply${NC}"
        fi
        return 0
    fi

    # Remembered for `moav apply`, which runs the steps printed below.
    record_pending_apply

    # The answer is one command. The by-hand list is for an operator who wants
    # to drive the steps himself (or to see what apply will touch), so it is
    # opt-in: printing it by default buried `moav apply` under commands nobody
    # needs to run, and readers took the list for the required procedure.
    local show_steps=0
    [[ "${MOAV_UPDATE_SHOW_STEPS:-0}" == "1" ]] && show_steps=1

    echo ""
    if [[ "${MOAV_UPDATE_APPLY:-0}" == "1" ]]; then
        # `moav apply` is about to run and prints its own numbered progress.
        echo -e "${WHITE}Applying it now with 'moav apply'.${NC}"
        [[ -n "$templates" ]] && \
            echo -e "${DIM}Includes regenerating the server configs this update changed (keys and users are kept).${NC}"
        [[ "$show_steps" == "1" ]] && { echo ""; echo -e "What it needs, in order:"; }
    elif [[ "${MOAV_NONINTERACTIVE:-0}" == "1" ]]; then
        # Driven by a script or an app: one line it can show or parse, no menu.
        warn "Not live yet: this pulled code only. Apply it with: moav apply"
    else
        warn "Not live yet: this pulled code only — nothing was rebuilt or restarted."
        echo ""
        echo -e "    ${WHITE}moav apply${NC}   ${DIM}# build, refresh bundles, recreate containers; never prompts, safe to re-run${NC}"
        echo ""
        [[ -n "$templates" ]] && \
            echo -e "${DIM}It also regenerates the server configs this update changed (keys and users are kept).${NC}"
        echo -e "${DIM}Next time: moav update --apply does both in one step.${NC}"
        [[ "$show_steps" == "1" ]] || \
            echo -e "${DIM}To run the steps yourself: MOAV_UPDATE_SHOW_STEPS=1 moav update${NC}"
    fi

    if [[ "$show_steps" != "1" ]]; then
        return 0
    fi

    local n=1
    echo ""
    if [[ -n "$templates" ]]; then
        echo -e "Server config templates this update changed:"
        while IFS= read -r f; do
            [[ -n "$f" ]] && echo -e "    ${CYAN}$f${NC}"
        done <<< "$templates"
        echo -e "${DIM}The configs on disk do not reflect these until a re-bootstrap regenerates them (idempotent; keeps your keys and user UUIDs).${NC}"
        echo ""
    fi
    if [[ -n "$rebuild" ]]; then
        echo -e "  ${WHITE}${n}.${NC} moav build ${rebuild}   ${DIM}# build new images (add --no-cache only to force a clean rebuild)${NC}"
        n=$((n+1))
    fi
    if [[ -n "$templates" ]]; then
        echo -e "  ${WHITE}${n}.${NC} moav bootstrap                  ${DIM}# regenerate server configs (keeps keys + users)${NC}"
        n=$((n+1))
        echo -e "  ${WHITE}${n}.${NC} moav regenerate-users           ${DIM}# refresh user bundles${NC}"
        n=$((n+1))
    elif [[ -n "$regen_bundles" ]]; then
        # Bundle guide/renderer changed but server configs did not — only the
        # user bundles need refreshing (no re-bootstrap).
        echo -e "  ${WHITE}${n}.${NC} moav regenerate-users           ${DIM}# refresh user bundles (guide layout changed)${NC}"
        n=$((n+1))
    fi
    # Every step is numbered: an unnumbered command reads as a footnote.
    if [[ -n "$setup_jobs" ]]; then
        echo -e "  ${WHITE}${n}.${NC} cd ${SCRIPT_DIR} && docker compose --profile setup run --rm ${setup_jobs}"
        echo -e "     ${DIM}# fills a volume this release added; it has never run here${NC}"
        n=$((n+1))
    fi
    if [[ -z "$rebuild" && -n "$compose_changed" ]]; then
        echo -e "  ${WHITE}${n}.${NC} moav start                      ${DIM}# docker-compose.yml changed; recreates the services it touched${NC}"
    else
        echo -e "  ${WHITE}${n}.${NC} moav start                      ${DIM}# recreate containers on the new images${NC}"
    fi
    n=$((n+1))
    if [[ -n "$recreate" ]]; then
        echo -e "  ${WHITE}${n}.${NC} cd ${SCRIPT_DIR} && docker compose up -d --force-recreate ${recreate}"
        echo -e "     ${DIM}# a mounted config file changed; only a recreate picks it up${NC}"
    fi
    echo ""

    if [[ "${MOAV_UPDATE_APPLY:-0}" != "1" ]]; then
        echo -e "${DIM}'moav build' alone changes nothing that is running: 'moav start' (or 'moav restart', for what is already running) recreates containers on the new images.${NC}"
        echo ""
        echo -e "All of it in one command: ${WHITE}moav apply${NC}"
    fi
}

# Written when an update leaves steps to apply; removed by a full `moav apply`
# or a full `moav start`, the last step of applying by hand.
APPLY_PENDING_FILE="$SCRIPT_DIR/.moav_apply.pending"

# `moav update` left steps to apply: remember the revision the containers are
# still on. An older unapplied update keeps its (earlier) base.
record_pending_apply() {
    local base=""
    if [[ -f "$APPLY_PENDING_FILE" ]]; then
        base=$(sed -n '/^base=/{s///p;q;}' "$APPLY_PENDING_FILE" 2>/dev/null || true)
        [[ -z "$base" ]] || return 0
    fi
    printf 'base=%s\n' "${POST_UPDATE_BASE_COMMIT:-}" > "$APPLY_PENDING_FILE" 2>/dev/null || true
}

# `moav update --apply`: chain into the apply once the update left something to do.
apply_after_update() {
    [[ "${MOAV_UPDATE_APPLY:-0}" == "1" ]] || return 0
    if [[ ! -f "$APPLY_PENDING_FILE" ]]; then
        info "Nothing to apply: the running services are already on this revision."
        return 0
    fi
    cmd_apply
}

# Best-effort cleanup of dangling (untagged, unreferenced) images left behind by
# earlier rebuilds. Never -a: tagged images, build bases and test images stay.
prune_dangling_images() {
    command -v docker >/dev/null 2>&1 || return 0
    # Only with a healthy stack: a container that is failing after a recreate
    # may still need its previous image for a rollback.
    local sick=""
    sick=$( { docker ps -q --filter health=unhealthy
              docker ps -q --filter health=starting
              docker ps -q --filter status=restarting; } 2>/dev/null ) || true
    if [[ -n "$sick" ]]; then
        info "Skipped image cleanup: a container is unhealthy, starting or restarting"
        return 0
    fi
    local out="" reclaimed=""
    if ! out=$(docker image prune -f 2>/dev/null); then
        info "Skipped image cleanup: docker image prune failed (nothing removed)"
        return 0
    fi
    reclaimed=$(awk -F': ' '/^Total reclaimed space/ {print $2}' <<< "$out") || true
    info "Dangling images cleaned up, reclaimed ${reclaimed:-0B} (tagged and in-use images untouched)"
    return 0
}

# Check for new variables in .env.example that are missing from .env
# Preserve DNS tunnel state before check_env_additions.
#
# v1.7.5 flipped DNS tunnel defaults (ENABLE_DNSTT: false→true, ENABLE_XDNS: true→false).
# v1.7.9+ re-enabled XDNS by default (ENABLE_XDNS: false→true) — all tunnels now default on.
# If a pre-1.7.5 user's .env is missing any of these vars (sparse config), check_env_additions
# would append the new defaults, putting their .env in a state that conflicts with their currently
# running tunnel. This migration writes explicit values first — derived from what's actually
# running — so check_env_additions sees both vars present and skips them.
# (Slipstream was removed in 2.6.0, so it is no longer pinned here — see cleanup_removed_slipstream.)
migrate_dns_tunnel_state() {
    local env_file="$SCRIPT_DIR/.env"
    [[ ! -f "$env_file" ]] && return 0

    local has_xdns has_dnstt
    grep -q '^ENABLE_XDNS='       "$env_file" && has_xdns=true  || has_xdns=false
    grep -q '^ENABLE_DNSTT='      "$env_file" && has_dnstt=true || has_dnstt=false

    # Both present = user already has explicit config. Leave alone.
    if $has_xdns && $has_dnstt; then
        return 0
    fi

    info "Preserving DNS tunnel state (.env missing some DNS tunnel vars; v1.7.5 default flip detected)..."

    # Detect current tunnel state from running containers (authoritative over .env)
    local running
    running=$(docker compose ps --services --filter "status=running" 2>/dev/null || echo "")
    local xdns_active=false dnstt_active=false

    # xray serves both XHTTP and XDNS. XDNS is only "active" if enable flag is true
    # (or flag is missing, which in pre-1.7.5 defaulted to true).
    if echo "$running" | grep -qw xray; then
        if $has_xdns; then
            local cur
            cur=$(get_env_val "ENABLE_XDNS" "$env_file" "true")
            [[ "$cur" == "true" ]] && xdns_active=true
        else
            # Missing from .env — pre-1.7.5 default was true
            xdns_active=true
        fi
    fi
    echo "$running" | grep -qw dnstt      && dnstt_active=true

    # Nothing detected running → fall back to pre-1.7.5 defaults (XDNS on, others off)
    if ! $xdns_active && ! $dnstt_active; then
        xdns_active=true
    fi

    local v
    if ! $has_xdns; then
        $xdns_active && v=true || v=false
        update_env_var "$env_file" "ENABLE_XDNS" "$v"
    fi
    if ! $has_dnstt; then
        $dnstt_active && v=true || v=false
        update_env_var "$env_file" "ENABLE_DNSTT" "$v"
    fi

    # Pin port assignments if missing. All tunnels now go through dns-router on PORT_DNS=53.
    # PORT_XDNS is xray's secondary host port (not port 53 — dns-router owns that).
    if ! grep -q '^PORT_XDNS=' "$env_file"; then
        update_env_var "$env_file" "PORT_XDNS" "5356"
    fi
    if ! grep -q '^PORT_DNS=' "$env_file"; then
        { $dnstt_active || $xdns_active; } && v=53 || v=5353
        update_env_var "$env_file" "PORT_DNS" "$v"
    fi

    echo "  Preserved: ENABLE_XDNS=$xdns_active, ENABLE_DNSTT=$dnstt_active"
}

# Slipstream was removed in 2.6.0 (upstream slipstream-rust archived). On an
# install that still carries it, retire the leftovers safely and tell the
# operator once. Never fails the update, and never touches anything that isn't
# Slipstream's — in particular not the shared moav_state volume.
cleanup_removed_slipstream() {
    local env_file="$SCRIPT_DIR/.env"
    local marker="$SCRIPT_DIR/.moav_slipstream_removed"
    local had_env=false had_container=false had_image=false

    if [[ -f "$env_file" ]] && grep -qE '^[[:space:]]*(ENABLE_SLIPSTREAM|SLIPSTREAM_)' "$env_file"; then
        had_env=true
    fi

    if command -v docker >/dev/null 2>&1; then
        # The service used container_name: moav-slipstream and no dedicated
        # volume (it shared moav_state), so there is nothing else to remove.
        if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -qx 'moav-slipstream'; then
            had_container=true
            docker rm -f moav-slipstream >/dev/null 2>&1 || true
        fi
        local img
        for img in moav-slipstream moav_slipstream; do
            if docker image ls --format '{{.Repository}}' 2>/dev/null | grep -qx "$img"; then
                had_image=true
                docker image rm -f "$img" >/dev/null 2>&1 || true
            fi
        done
    fi

    # Only announce when this install actually carried Slipstream, and only once.
    if { $had_env || $had_container || $had_image; } && [[ ! -f "$marker" ]]; then
        echo ""
        warn "Slipstream has been removed from MoaV in this release (upstream project archived)."
        $had_container && info "  Removed the retired slipstream container (moav-slipstream)."
        $had_image && info "  Removed the retired slipstream image."
        if $had_env; then
            echo "  Your .env still has ENABLE_SLIPSTREAM / SLIPSTREAM_* — these are now ignored and left"
            echo "  untouched; you can delete those lines."
        fi
        echo "  Use MasterDNS (ENABLE_MASTERDNS=true) or dnstt (ENABLE_DNSTT=true) for DNS tunnelling,"
        echo "  then: moav regenerate-users"
        touch "$marker" 2>/dev/null || true
    fi
    return 0
}

check_env_additions() {
    local env_file="$SCRIPT_DIR/.env"
    local example_file="$SCRIPT_DIR/.env.example"

    [[ ! -f "$env_file" ]] && return 0
    [[ ! -f "$example_file" ]] && return 0

    # Build list of missing variables (in .env.example but not in .env)
    # Use temp files to avoid set -e issues with pipelines and process substitution
    local tmp_env tmp_example tmp_missing
    tmp_env=$(mktemp)
    tmp_example=$(mktemp)
    tmp_missing=$(mktemp)
    trap "rm -f '$tmp_env' '$tmp_example' '$tmp_missing'" RETURN

    # Extract variable names from both files
    grep '^[A-Z_]' "$env_file" | sed 's/=.*//' | sort -u > "$tmp_env" 2>/dev/null || true
    grep '^[A-Z_]' "$example_file" | sed 's/=.*//' | sort -u > "$tmp_example" 2>/dev/null || true

    # Bail if either file had no variables
    [[ ! -s "$tmp_env" || ! -s "$tmp_example" ]] && return 0

    # Find missing variables
    comm -23 "$tmp_example" "$tmp_env" > "$tmp_missing" 2>/dev/null || true

    local missing_count
    missing_count=$(wc -l < "$tmp_missing" | tr -d ' ')
    [[ "$missing_count" -eq 0 ]] && return 0

    # Build display list and append block
    local display_lines=""
    local append_block=""

    while IFS= read -r var; do
        [[ -z "$var" ]] && continue

        # Get the value line from .env.example
        local value_line
        value_line=$(grep "^${var}=" "$example_file" | head -1) || true
        [[ -z "$value_line" ]] && continue

        # Never carry a trailing inline "# note" into the user's .env — raw
        # grep|cut readers fold it into the value (a port once became
        # "51821 # AmneziaWG ..."). .env.example keeps notes on their own line;
        # this is the belt-and-suspenders for one that slips through.
        value_line="$(printf '%s' "$value_line" | sed 's/[[:space:]]\{1,\}#.*$//')"

        # Get preceding comment lines (walk backwards)
        local line_num comments=""
        line_num=$(grep -n "^${var}=" "$example_file" | head -1 | cut -d: -f1) || true

        if [[ -n "$line_num" ]]; then
            local prev=$((line_num - 1))
            while [[ $prev -gt 0 ]]; do
                local prev_line
                prev_line=$(sed -n "${prev}p" "$example_file") || true
                if [[ "$prev_line" =~ ^#[^!] ]]; then
                    comments="${prev_line}"$'\n'"${comments}"
                    prev=$((prev - 1))
                else
                    break
                fi
            done
        fi

        # Display: variable name with its default value
        local default_val
        default_val=$(echo "$value_line" | cut -d'=' -f2-)
        if [[ -z "$default_val" ]]; then
            display_lines+="  ${var}  ${DIM}(empty default)${NC}"$'\n'
        else
            display_lines+="  ${var}=${default_val}"$'\n'
        fi

        # Build the block to append (comments + variable line)
        if [[ -n "$comments" ]]; then
            append_block+="${comments}"
        fi
        append_block+="${value_line}"$'\n'

    done < "$tmp_missing"

    [[ -z "$append_block" ]] && return 0

    echo ""
    info "New configuration options available ($missing_count):"
    echo ""
    echo -e "$display_lines"

    # Default yes; silent (and yes) under --yes / MOAV_NONINTERACTIVE=1.
    if confirm "Add these to your .env with default values?" "y"; then
        {
            echo ""
            echo "# ── Added by moav update ($(date +%Y-%m-%d)) ──"
            echo -n "$append_block"
        } >> "$env_file"

        success "Added $missing_count new variable(s) to .env"
        echo ""
        echo -e "Review with: ${WHITE}cat .env${NC}"
    else
        echo ""
        echo "Skipped. To add later, compare .env.example vs .env"
    fi
}
