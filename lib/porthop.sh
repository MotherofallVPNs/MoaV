#!/bin/bash
# lib/porthop.sh — Hysteria2 UDP port hopping (host-side DNAT) and the
# `moav hysteria-hop` command.
#
# WHY A HOST DNAT (not native hopping): MoaV serves Hysteria2 via sing-box, which
# listens on a SINGLE UDP port (PORT_HYSTERIA, default 443) and has no native
# server-side port hopping in our pinned version (1.14.x). Port hopping is done
# the way the Hysteria2 project recommends: the client rotates the destination
# port across a range (via the link's `mport`), and the host redirects that whole
# UDP range to the one port sing-box listens on. The redirect is a dedicated
# nftables table (clean, isolated revert) or, as a fallback, a tagged iptables
# PREROUTING REDIRECT rule.
#
# OPT-IN + SAFE: nothing here runs during install/bootstrap/apply. The operator
# enables HYSTERIA2_PORT_HOPPING in .env, runs `moav hysteria-hop apply` once, and
# re-issues bundles. Existing links (no mport) keep reaching :443 untouched.
#
# Sourced by moav.sh (after lib/common.sh). Definitions only — nothing runs at
# source time.

PH_NFT_TABLE="moav_porthop"      # dedicated table so revert is one delete
PH_IPT_COMMENT="moav-porthop"    # tag for the iptables-fallback rule

# Resolve a privilege prefix or fail with a clear message. Echoes "" / "sudo".
_ph_sudo() {
    if [[ "$(id -u)" -eq 0 ]]; then echo ""; return 0; fi
    if command -v sudo >/dev/null 2>&1; then echo "sudo"; return 0; fi
    return 1
}

# Read + validate the port-hop config from .env. On success exports
# PH_LO PH_HI PH_PORT and returns 0; on a config problem prints why and returns 1.
_ph_load() {
    local env_file="$SCRIPT_DIR/.env"
    local enabled range port
    enabled=$(get_env_val "HYSTERIA2_PORT_HOPPING" "$env_file" "false")
    range=$(get_env_val   "HYSTERIA2_PORT_HOP_RANGE" "$env_file" "")
    port=$(get_env_val    "PORT_HYSTERIA" "$env_file" "443")

    PH_ENABLED="$enabled"
    if [[ ! "$range" =~ ^[0-9]+-[0-9]+$ ]]; then
        error "HYSTERIA2_PORT_HOP_RANGE must be LOW-HIGH (e.g. 20000-20050); got '${range}'"
        return 1
    fi
    PH_LO="${range%-*}"; PH_HI="${range#*-}"
    PH_PORT="$port"
    if (( PH_LO < 1 || PH_HI > 65535 || PH_LO >= PH_HI )); then
        error "Invalid HYSTERIA2_PORT_HOP_RANGE '${range}' (need 1 ≤ LOW < HIGH ≤ 65535)"
        return 1
    fi
    if (( PH_PORT >= PH_LO && PH_PORT <= PH_HI )); then
        error "PORT_HYSTERIA ($PH_PORT) must not be inside the hop range ${range}"
        return 1
    fi
    local span=$(( PH_HI - PH_LO + 1 ))
    if (( span > 1000 )); then
        warn "Hop range is ${span} ports — large ranges raise conntrack/NAT load; ≤1000 recommended."
    fi
    return 0
}

# Apply the DNAT: UDP ${PH_LO}-${PH_HI} -> ${PH_PORT}. Idempotent.
ph_apply() {
    _ph_load || return 1
    if [[ "$PH_ENABLED" != "true" ]]; then
        warn "HYSTERIA2_PORT_HOPPING is not 'true' in .env — enable it before applying."
        return 1
    fi
    local SUDO
    if ! SUDO=$(_ph_sudo); then error "Need root (or sudo) to edit host firewall rules."; return 1; fi

    if command -v nft >/dev/null 2>&1; then
        # Rebuild the dedicated table from scratch (idempotent). priority -101 so
        # the redirect runs BEFORE Docker's dstnat (-100), which then forwards the
        # rewritten :${PH_PORT} packet on to the sing-box container.
        $SUDO nft delete table ip "$PH_NFT_TABLE" 2>/dev/null || true
        if $SUDO nft -f - <<EOF 2>/dev/null
table ip $PH_NFT_TABLE {
    chain prerouting {
        type nat hook prerouting priority -101; policy accept;
        udp dport ${PH_LO}-${PH_HI} redirect to :${PH_PORT}
    }
}
EOF
        then
            success "Port hopping applied (nftables): udp ${PH_LO}-${PH_HI} → ${PH_PORT}"
        else
            error "nft failed to install the port-hop table."
            return 1
        fi
    elif command -v iptables >/dev/null 2>&1; then
        _ph_ipt_flush "$SUDO"
        if $SUDO iptables -t nat -I PREROUTING 1 -p udp --dport "${PH_LO}:${PH_HI}" \
                -j REDIRECT --to-ports "${PH_PORT}" -m comment --comment "$PH_IPT_COMMENT"; then
            success "Port hopping applied (iptables): udp ${PH_LO}:${PH_HI} → ${PH_PORT}"
        else
            error "iptables failed to install the port-hop rule."
            return 1
        fi
    else
        error "Neither nft nor iptables found — cannot install the port-hop DNAT."
        return 1
    fi
    echo "  Re-issue hy2 bundles so links carry the mport range: moav regenerate-users"
    echo "  NOTE: open UDP ${PH_LO}-${PH_HI} in any host firewall / default-drop ruleset."
    return 0
}

# Delete every moav-porthop iptables rule from nat/PREROUTING (by comment).
_ph_ipt_flush() {
    local SUDO="$1" n
    # Walk from the top deleting matching rule numbers until none remain.
    while :; do
        n=$($SUDO iptables -t nat -L PREROUTING --line-numbers -n 2>/dev/null \
            | awk -v c="$PH_IPT_COMMENT" '$0 ~ c {print $1; exit}')
        [[ -n "$n" ]] || break
        $SUDO iptables -t nat -D PREROUTING "$n" 2>/dev/null || break
    done
}

# Remove all port-hop rules. Idempotent — returns 0 even if none present.
ph_revert() {
    local SUDO
    if ! SUDO=$(_ph_sudo); then error "Need root (or sudo) to edit host firewall rules."; return 1; fi
    local did=false
    if command -v nft >/dev/null 2>&1 && $SUDO nft list table ip "$PH_NFT_TABLE" >/dev/null 2>&1; then
        $SUDO nft delete table ip "$PH_NFT_TABLE" 2>/dev/null && did=true
    fi
    if command -v iptables >/dev/null 2>&1 \
       && $SUDO iptables -t nat -L PREROUTING -n 2>/dev/null | grep -q "$PH_IPT_COMMENT"; then
        _ph_ipt_flush "$SUDO"; did=true
    fi
    if $did; then success "Port hopping reverted (host DNAT removed)."
    else info "No port-hop rules present — nothing to revert."; fi
    return 0
}

# Report current posture. 0 = active, 1 = enabled-but-not-applied / mismatch,
# 2 = disabled.
ph_status() {
    local loaded=true
    _ph_load >/dev/null 2>&1 || loaded=false
    local SUDO; SUDO=$(_ph_sudo 2>/dev/null || echo "")

    local nft_rule="" ipt_rule=""
    if command -v nft >/dev/null 2>&1; then
        nft_rule=$($SUDO nft list table ip "$PH_NFT_TABLE" 2>/dev/null | grep -E 'udp dport' | tr -s ' ' | sed 's/^ *//')
    fi
    if command -v iptables >/dev/null 2>&1; then
        ipt_rule=$($SUDO iptables -t nat -L PREROUTING -n 2>/dev/null | grep "$PH_IPT_COMMENT" | tr -s ' ' | sed 's/^ *//')
    fi

    if [[ "$loaded" == "true" ]]; then
        echo -e "    ${DIM}○${NC} Config: HYSTERIA2_PORT_HOPPING=${PH_ENABLED}, range ${PH_LO}-${PH_HI} → ${PH_PORT}"
    else
        echo -e "    ${YELLOW}!${NC} Port-hop config missing/invalid in .env (see HYSTERIA2_PORT_HOP_RANGE)"
    fi

    if [[ -n "$nft_rule" ]]; then
        echo -e "    ${GREEN}✓${NC} Active (nftables): $nft_rule"; return 0
    elif [[ -n "$ipt_rule" ]]; then
        echo -e "    ${GREEN}✓${NC} Active (iptables): $ipt_rule"; return 0
    fi

    if [[ "$loaded" == "true" && "$PH_ENABLED" == "true" ]]; then
        echo -e "    ${YELLOW}!${NC} Enabled in .env but NOT applied — run: moav hysteria-hop apply"
        return 1
    fi
    echo -e "    ${DIM}○${NC} Not applied (port hopping off)"
    return 2
}

cmd_hysteria_hop() {
    local sub="${1:-status}"
    case "$sub" in
        status|"")  print_section "Hysteria2 port hopping"; ph_status ;;
        apply)      print_section "Applying Hysteria2 port hopping"; ph_apply ;;
        revert)     print_section "Reverting Hysteria2 port hopping"; ph_revert ;;
        help|--help|-h)
            echo "Usage: moav hysteria-hop <command>"
            echo ""
            echo "Opt-in Hysteria2 UDP port hopping to counter 5-tuple throttling."
            echo "Installs a host nftables/iptables DNAT that redirects a UDP port"
            echo "range to the single port sing-box serves Hysteria2 on."
            echo ""
            echo "Commands:"
            echo "  status   Show config + whether the DNAT is installed (default)"
            echo "  apply    Install the DNAT for HYSTERIA2_PORT_HOP_RANGE (needs root)"
            echo "  revert   Remove the DNAT (needs root)"
            echo ""
            echo "First set in .env:  HYSTERIA2_PORT_HOPPING=true"
            echo "                    HYSTERIA2_PORT_HOP_RANGE=20000-20050"
            echo "then: moav hysteria-hop apply && moav regenerate-users"
            ;;
        *)  error "Unknown hysteria-hop command: $sub"; echo ""; cmd_hysteria_hop --help; return 1 ;;
    esac
}
