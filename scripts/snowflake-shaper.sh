#!/bin/sh
# Snowflake-only egress limiter. nft marks the proxy UID's packets, a clsact
# filter on the WAN interface diverts only those to an ifb carrying the shaper.
# The WAN root qdisc is never touched. Needs NET_ADMIN.
# Usage: snowflake-shaper.sh apply|remove|heal|status
set -eu

SF_UID="${SNOWFLAKE_UID:-60999}"
MARK="${SNOWFLAKE_FWMARK:-0x20000000}"
RATE="${SNOWFLAKE_BANDWIDTH:-}"
IFB="moav-sf0"
TABLE="moav_snowflake"
PREF=4971

log() { echo "[snowflake-shaper] $*"; }

# Devices that carry a default route (IPv4 and IPv6).
wan_ifaces() {
    { ip -4 -o route show default; ip -6 -o route show default; } 2>/dev/null |
        awk '{for (i = 1; i < NF; i++) if ($i == "dev") print $(i + 1)}' | sort -u
}

all_ifaces() {
    ip -o link show 2>/dev/null | awk -F': ' '{sub(/@.*/, "", $2); print $2}'
}

# CAKE first; htb+fq_codel, then tbf, for kernels without sch_cake. All on the ifb.
shape_ifb() {
    if tc qdisc replace dev "$IFB" root cake bandwidth "${RATE}mbit" besteffort 2>/dev/null; then
        QDISC=cake; return 0
    fi
    if tc qdisc replace dev "$IFB" root handle 1: htb default 1 2>/dev/null &&
       tc class replace dev "$IFB" parent 1: classid 1:1 htb rate "${RATE}mbit" ceil "${RATE}mbit" 2>/dev/null &&
       tc qdisc replace dev "$IFB" parent 1:1 fq_codel 2>/dev/null; then
        QDISC=htb+fq_codel; return 0
    fi
    if tc qdisc replace dev "$IFB" root tbf rate "${RATE}mbit" burst 64k latency 50ms 2>/dev/null; then
        QDISC=tbf; return 0
    fi
    return 1
}

install_limiter() {
    ifaces=$(wan_ifaces)
    [ -n "$ifaces" ] || { log "ERROR: no default-route interface found"; return 1; }

    ip link add "$IFB" type ifb || { log "ERROR: cannot create $IFB (ifb module or NET_ADMIN missing)"; return 1; }
    ip link set "$IFB" up || return 1
    shape_ifb || { log "ERROR: no usable shaper qdisc (tried cake, htb+fq_codel, tbf)"; return 1; }

    for i in $ifaces; do
        # clsact is a filter hook, not a root qdisc; it may already exist.
        tc qdisc add dev "$i" clsact 2>/dev/null || true
        tc filter add dev "$i" egress pref "$PREF" protocol all \
            handle "$MARK/$MARK" fw action mirred egress redirect dev "$IFB" ||
            { log "ERROR: cannot attach the egress filter on $i"; return 1; }
    done

    # The mark rule goes in last: nothing is marked until the limiter path exists.
    nft -f - <<NFT || { log "ERROR: cannot install the nftables mark rule"; return 1; }
table inet $TABLE {
    chain mark_egress {
        type filter hook postrouting priority mangle; policy accept;
        meta skuid $SF_UID counter meta mark set meta mark | $MARK
    }
}
NFT
    log "limit ${RATE} Mbit/s on uid ${SF_UID} via ${IFB} (${QDISC}); filter on:" $ifaces
}

apply() {
    [ -n "$RATE" ] || { log "ERROR: SNOWFLAKE_BANDWIDTH is not set"; return 1; }
    remove
    if ! install_limiter; then
        remove
        return 1
    fi
}

# Deletes only our three objects; safe to run when nothing is installed.
remove() {
    nft delete table inet "$TABLE" 2>/dev/null || true
    for i in $(all_ifaces); do
        [ "$i" = "$IFB" ] && continue
        tc filter show dev "$i" egress pref "$PREF" 2>/dev/null | grep -q "$IFB" || continue
        tc filter del dev "$i" egress pref "$PREF" 2>/dev/null || true
        # Drop the clsact hook only if nothing else is using it.
        if [ -z "$(tc filter show dev "$i" egress 2>/dev/null)$(tc filter show dev "$i" ingress 2>/dev/null)" ]; then
            tc qdisc del dev "$i" clsact 2>/dev/null || true
        fi
    done
    ip link del "$IFB" 2>/dev/null || true
}

# Entrypoints before the scoped limiter put `tbf ... burst 32kbit latency 400ms`
# on the WAN root and never removed it. Delete exactly that, nothing else.
heal() {
    for i in $(wan_ifaces); do
        if tc qdisc show dev "$i" root 2>/dev/null |
            grep -Eq '^qdisc tbf [0-9a-f]+: root .*rate [0-9.]+[MG]bit burst 4Kb lat 400ms'; then
            if tc qdisc del dev "$i" root 2>/dev/null; then
                log "removed the legacy whole-host tbf from $i; root is now: $(tc qdisc show dev "$i" root | awk 'NR == 1 {print $2}')"
            else
                log "WARNING: legacy whole-host tbf found on $i but could not be removed"
            fi
        fi
    done
}

status() {
    echo "--- nft table inet $TABLE"; nft list table inet "$TABLE" 2>&1 || true
    echo "--- $IFB"; tc -s qdisc show dev "$IFB" 2>&1 || true
    for i in $(wan_ifaces); do
        echo "--- $i qdiscs"; tc qdisc show dev "$i"
        echo "--- $i egress filters"; tc filter show dev "$i" egress 2>/dev/null || true
    done
}

case "${1:-}" in
    apply|remove|heal|status) "$1" ;;
    *) echo "usage: $0 apply|remove|heal|status" >&2; exit 2 ;;
esac
