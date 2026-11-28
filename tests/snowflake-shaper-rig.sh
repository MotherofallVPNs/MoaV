#!/bin/sh
# Live rig for tests/snowflake-shaper-test.sh --live. Runs inside a throwaway
# container whose private netns stands in for the host's: real tc, nft, ifb and
# iperf3, the real entrypoint, an iperf3 client standing in for the proxy.
# Sinks listen on $SINK ports 5201 (proxy uid), 5202 (other uid), 5203 (spare).
set -u

# Checks read: r=bad; <condition> && r=ok; $r "label"
ok()  { echo "ok   $*"; }
bad() { echo "FAIL $*"; }
TABLE=moav_snowflake; IFB=moav-sf0

root_qdisc() { tc qdisc show dev eth0 root; }
has_table()  { nft list table inet "$TABLE" >/dev/null 2>&1; }
has_ifb()    { ip link show "$IFB" >/dev/null 2>&1; }
has_filter() { tc filter show dev eth0 egress 2>/dev/null | grep -q "$IFB"; }
has_clsact() { tc qdisc show dev eth0 | grep -q clsact; }
clean() { ! has_table && ! has_ifb && ! has_filter && ! has_clsact; }

# Receiver-side Mbit/s of a 5 s TCP run. $1 = uid, $2 = port, $3.. = iperf args
rate() {
    u="$1"; p="$2"; shift 2
    su-exec "$u:$u" iperf3 -c "$SINK" -p "$p" -t 5 -f m "$@" 2>&1 |
        awk '/receiver/ {print int($(NF-2)); f = 1} END {if (!f) print 0}' | tail -1
}
between() { [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]; }

start_bg() {  # start_bg <outfile> VAR=value... ; sets SUP
    out="$1"; shift
    env "$@" /entrypoint.sh > "$out" 2>&1 &
    SUP=$!
}
wait_for() { n=0; while ! "$@"; do n=$((n + 1)); [ "$n" -gt 100 ] && return 1; sleep 0.1; done; }

echo "kernel $(uname -r), $(tc -V), $(nft --version)"
wait_for nc -z "$SINK" 5203

# --- baseline -------------------------------------------------------------------
tc qdisc replace dev eth0 root fq 2>/dev/null || tc qdisc replace dev eth0 root pfifo
ROOT0=$(root_qdisc)
base=$(rate 60999 5201)
r=bad; [ "$base" -gt 50 ] && r=ok; $r "baseline: uid 60999 unshaped at ${base} Mbit/s"

# --- A. upgrade over the legacy whole-host cap, then shape only the proxy --------
tc qdisc del dev eth0 root 2>/dev/null
tc qdisc add dev eth0 root tbf rate 5000kbit burst 32kbit latency 400ms
r=bad; root_qdisc | grep -q 'burst 4Kb lat 400ms' && r=ok; $r "A: the old command shows as 'burst 4Kb lat 400ms' ($(root_qdisc | cut -c1-70))"
echo "info A: under the old cap the OTHER uid gets $(rate 1234 5202) Mbit/s"

start_bg /tmp/a.out SNOWFLAKE_BANDWIDTH=5 SNOWFLAKE_PROXY_BIN=/rig/proxy-iperf
r=bad; wait_for has_table && r=ok; $r "A: limiter installed"
r=bad; ! root_qdisc | grep -q tbf && r=ok; $r "A: legacy tbf removed from the root ($(root_qdisc | cut -c1-40))"
r=bad; tc qdisc show dev "$IFB" | grep -Eq 'cake|htb|tbf' && r=ok; $r "A: shaper on the ifb ($(tc qdisc show dev "$IFB" | head -1 | cut -c1-60))"
other=$(rate 1234 5202)
wait "$SUP"; rc=$?
shaped=$(awk '/receiver/ {print int($(NF-2))}' /tmp/a.out | tail -1)
r=bad; between "${shaped:-0}" 2 6 && r=ok; $r "A: the proxy's own traffic is held to ~5 Mbit/s (${shaped:-none})"
r=bad; [ "$other" -gt 50 ] && r=ok; $r "A: another uid runs unshaped at the same time (${other} Mbit/s)"
r=bad; grep -q 'PROXY-ID uid=60999 gid=60999 caps=0000000000000000' /tmp/a.out && r=ok; $r "A: proxy is uid 60999 with no capabilities"
r=bad; [ "$rc" = 0 ] && clean && r=ok; $r "A: everything removed after the proxy exited"

# --- B. root qdisc untouched; SIGTERM tears down -------------------------------
tc qdisc replace dev eth0 root fq 2>/dev/null || tc qdisc replace dev eth0 root pfifo
ROOT0=$(root_qdisc)
start_bg /tmp/b.out SNOWFLAKE_BANDWIDTH=5 SNOWFLAKE_PROXY_BIN=/rig/proxy-sleep
wait_for has_table && wait_for grep -q 'Starting proxy' /tmp/b.out
r=bad; [ "$(root_qdisc)" = "$ROOT0" ] && r=ok; $r "B: root qdisc identical while the limiter is up"
shaped=$(rate 60999 5201); other=$(rate 1234 5202)
r=bad; between "$shaped" 2 6 && r=ok; $r "B: uid 60999 shaped (${shaped} Mbit/s)"
r=bad; [ "$other" -gt 50 ] && r=ok; $r "B: other uid unshaped (${other} Mbit/s)"
udp=$(su-exec 60999:60999 iperf3 -c "$SINK" -p 5201 -u -b 50M -t 5 -f m 2>&1 | awk '/receiver/ {print int($(NF-6))}' | tail -1)
r=bad; between "${udp:-0}" 2 6 && r=ok; $r "B: UDP offered at 50 Mbit/s is held to ~5 (${udp:-none})"
kill -TERM "$SUP"; wait "$SUP"; rc=$?
r=bad; [ "$rc" = 0 ] && clean && r=ok; $r "B: SIGTERM removes table, filter, ifb and clsact (rc=$rc)"
r=bad; [ "$(root_qdisc)" = "$ROOT0" ] && r=ok; $r "B: root qdisc identical after stop"
after=$(rate 60999 5201)
r=bad; [ "$after" -gt 50 ] && r=ok; $r "B: uid 60999 unshaped again after stop (${after} Mbit/s)"

# --- C. an operator's own root qdisc survives start and stop ------------------
tc qdisc replace dev eth0 root tbf rate 900mbit burst 256k latency 50ms
ROOT1=$(root_qdisc)
start_bg /tmp/c.out SNOWFLAKE_BANDWIDTH=5 SNOWFLAKE_PROXY_BIN=/rig/proxy-sleep
wait_for has_table && wait_for grep -q 'Starting proxy' /tmp/c.out
kill -TERM "$SUP"; wait "$SUP"
r=bad; [ "$(root_qdisc)" = "$ROOT1" ] && r=ok; $r "C: a custom root tbf is not clobbered ($(root_qdisc | cut -c1-60))"
tc qdisc replace dev eth0 root fq 2>/dev/null || tc qdisc replace dev eth0 root pfifo
ROOT0=$(root_qdisc)

# --- D. 0 = unlimited: nothing installed ----------------------------------------
start_bg /tmp/d.out SNOWFLAKE_BANDWIDTH=0 SNOWFLAKE_PROXY_BIN=/rig/proxy-sleep
wait_for grep -q 'Starting proxy' /tmp/d.out
r=bad; clean && r=ok; $r "D: SNOWFLAKE_BANDWIDTH=0 installs nothing"
r=bad; [ "$(root_qdisc)" = "$ROOT0" ] && r=ok; $r "D: root qdisc untouched"
kill -TERM "$SUP"; wait "$SUP"

# --- E. not a number: refuse, nothing installed ---------------------------------
SNOWFLAKE_BANDWIDTH=fast SNOWFLAKE_PROXY_BIN=/rig/proxy-sleep /entrypoint.sh > /tmp/e.out 2>&1; rc=$?
r=bad; [ "$rc" != 0 ] && clean && ! grep -q 'Starting proxy' /tmp/e.out && r=ok; $r "E: a non-numeric value refuses to start (rc=$rc)"

# --- F. someone else's clsact filter survives -------------------------------------
tc qdisc add dev eth0 clsact
tc filter add dev eth0 egress pref 10 protocol all handle 0x1 fw action ok
start_bg /tmp/f.out SNOWFLAKE_BANDWIDTH=5 SNOWFLAKE_PROXY_BIN=/rig/proxy-sleep
wait_for has_table && wait_for grep -q 'Starting proxy' /tmp/f.out
kill -TERM "$SUP"; wait "$SUP"
r=bad; tc filter show dev eth0 egress | grep -q 'pref 10 ' && has_clsact && ! has_filter && r=ok; $r "F: a foreign clsact filter and its hook survive our start and stop"
tc qdisc del dev eth0 clsact

# --- G. unclean stop: leftovers are harmless, the next start replaces them -------
start_bg /tmp/g.out SNOWFLAKE_BANDWIDTH=5 SNOWFLAKE_PROXY_BIN=/rig/proxy-sleep
wait_for has_table && wait_for grep -q 'Starting proxy' /tmp/g.out
kill -KILL "$SUP" 2>/dev/null; wait "$SUP" 2>/dev/null; su-exec 60999:60999 pkill -KILL -f proxy-sleep
r=bad; has_table && has_ifb && r=ok; $r "G: after SIGKILL the rules are still there (expected)"
other=$(rate 1234 5202)
r=bad; [ "$other" -gt 50 ] && r=ok; $r "G: stale rules do not shape other traffic (${other} Mbit/s)"
r=bad; [ "$(root_qdisc)" = "$ROOT0" ] && r=ok; $r "G: root qdisc untouched by the stale state"
start_bg /tmp/g2.out SNOWFLAKE_BANDWIDTH=8 SNOWFLAKE_PROXY_BIN=/rig/proxy-sleep
wait_for grep -q 'Starting proxy' /tmp/g2.out
nf=$(tc filter show dev eth0 egress | grep -c "$IFB"); nr=$(nft list table inet "$TABLE" | grep -c skuid); ni=$(ip -o link | grep -c "$IFB")
r=bad; [ "$nf" = 1 ] && [ "$nr" = 1 ] && [ "$ni" = 1 ] && r=ok; $r "G: restart leaves exactly one filter, one rule, one ifb ($nf/$nr/$ni)"
shaped=$(rate 60999 5201)
r=bad; between "$shaped" 4 9 && r=ok; $r "G: the new 8 Mbit/s limit applies (${shaped})"
kill -TERM "$SUP"; wait "$SUP"
r=bad; clean && r=ok; $r "G: clean after the restart is stopped"

# --- H. the proxy crashing removes the limiter -------------------------------------
SNOWFLAKE_BANDWIDTH=5 SNOWFLAKE_PROXY_BIN=/bin/false /entrypoint.sh > /tmp/h.out 2>&1; rc=$?
r=bad; [ "$rc" != 0 ] && clean && r=ok; $r "H: a crashed proxy leaves nothing behind (rc=$rc)"

echo "RIG-DONE"
