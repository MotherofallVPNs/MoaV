#!/bin/bash
# Regression test: SNOWFLAKE_BANDWIDTH limits Snowflake only.
#
# The old entrypoint put a tbf on the default-route interface's ROOT qdisc. The
# container is network_mode: host, so that capped every packet leaving the
# server (sing-box, Xray, Conduit, SSH) at SNOWFLAKE_BANDWIDTH and never removed
# the cap. The limiter is now scoped: nft marks the proxy UID's packets, a
# clsact filter diverts only those to an ifb running the shaper.
#
#   bash tests/snowflake-shaper-test.sh          static wiring + stubbed tc/nft/ip
#   bash tests/snowflake-shaper-test.sh --live   real kernel rig in Docker (iperf3);
#                                                SKIPs where Docker or ifb is missing
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENTRY="$ROOT/scripts/snowflake-entrypoint.sh"
SHAPER="$ROOT/scripts/snowflake-shaper.sh"
COMPOSE="$ROOT/docker-compose.yml"
DOCKERFILE="$ROOT/dockerfiles/Dockerfile.snowflake"
pass=0; fail=0
ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }
finish() { echo; echo "  $pass passed, $fail failed"; [ "$fail" -eq 0 ]; exit $?; }

# =============================================================================
# --live: the real thing, in a private netns standing in for the host's
# =============================================================================
if [ "${1:-}" = "--live" ]; then
    echo "snowflake limiter: live rig (real tc/nft/ifb, iperf3)"
    skip() { echo "  SKIP  $1"; exit 0; }
    command -v docker >/dev/null 2>&1 || skip "docker is not installed"
    docker info >/dev/null 2>&1 || skip "docker daemon is not reachable"

    id="sfrig$$"
    cleanup_live() {
        docker rm -f "$id-dut" "$id-sink" >/dev/null 2>&1
        docker network rm "$id" >/dev/null 2>&1
        docker rmi -f "$id-img" "$id-base" >/dev/null 2>&1
    }
    trap cleanup_live EXIT

    docker build -q -t "$id-base" -f "$DOCKERFILE" "$ROOT" >/dev/null \
        || { bad "the snowflake image does not build"; finish; }
    ok "the snowflake image builds (tc drives cake, nft present, uid 60999 exists)"
    # Rig files are baked in with explicit modes: a bind mount would keep an
    # owner-only checkout's modes, which root without DAC_OVERRIDE cannot read.
    ctx="$(mktemp -d)"
    cp "$ROOT/tests/snowflake-shaper-rig.sh" "$ctx/rig.sh"
    cat > "$ctx/proxy-iperf" <<'EOF'
#!/bin/sh
# Stand-in proxy: reports who it runs as, then pushes traffic for 5 s.
echo "PROXY-ID uid=$(id -u) gid=$(id -g) caps=$(awk '/^CapEff/ {print $2}' /proc/self/status)"
exec iperf3 -c "$SINK" -p 5201 -t 5 -f m
EOF
    cat > "$ctx/proxy-sleep" <<'EOF'
#!/bin/sh
trap 'exit 0' TERM
while :; do sleep 1; done
EOF
    docker build -q -t "$id-img" -f - "$ctx" >/dev/null <<EOF || { bad "the rig image does not build"; rm -rf "$ctx"; finish; }
FROM $id-base
RUN apk add --no-cache iperf3 >/dev/null && adduser -D -H -u 1234 other
COPY --chmod=755 rig.sh proxy-iperf proxy-sleep /rig/
EOF
    rm -rf "$ctx"

    caps="--cap-drop ALL --cap-add NET_ADMIN --cap-add SETUID --cap-add SETGID"
    # shellcheck disable=SC2086  # caps is a flag list
    docker run --rm $caps --entrypoint sh "$id-img" -c \
        'ip link add sfprobe0 type ifb 2>/dev/null && nft list tables >/dev/null 2>&1' \
        || skip "this kernel has no ifb or nf_tables for containers (Docker Desktop); run on a Linux host"

    docker network create "$id" >/dev/null
    docker run -d --name "$id-sink" --network "$id" --entrypoint sh "$id-img" -c \
        'iperf3 -s -p 5201 -D; iperf3 -s -p 5202 -D; iperf3 -s -p 5203' >/dev/null

    # Same confinement as the compose service, minus host networking.
    # shellcheck disable=SC2086
    out=$(timeout 600 docker run --rm --name "$id-dut" --network "$id" $caps \
        --security-opt no-new-privileges:true --read-only \
        --tmpfs /tmp:rw,noexec,size=10m --tmpfs /var/log/snowflake:rw,size=10m \
        -e SINK="$id-sink" --entrypoint sh "$id-img" /rig/rig.sh 2>&1)
    echo "$out" | sed 's/^/    /'
    n_ok=$(echo "$out" | grep -c '^ok ' || true)
    n_bad=$(echo "$out" | grep -c '^FAIL ' || true)
    echo "$out" | grep -q '^RIG-DONE$' || { bad "the rig did not run to the end"; finish; }
    [ "$n_bad" -eq 0 ] && ok "live rig: $n_ok checks passed" || bad "live rig: $n_bad of $((n_ok + n_bad)) checks failed"

    # Fail closed: a limit is asked for but the container cannot install one.
    out=$(timeout 60 docker run --rm --cap-drop ALL --cap-add SETUID --cap-add SETGID \
        --tmpfs /tmp --tmpfs /var/log/snowflake -e SNOWFLAKE_BANDWIDTH=5 \
        -e SNOWFLAKE_PROXY_BIN=/bin/true "$id-img" 2>&1); rc=$?
    if [ "$rc" -ne 0 ] && echo "$out" | grep -q 'not starting' && ! echo "$out" | grep -q 'Starting proxy'; then
        ok "without NET_ADMIN a non-zero limit refuses to start (fail closed)"
    else
        bad "without NET_ADMIN the proxy still started (rc=$rc)"
    fi
    out=$(timeout 60 docker run --rm --cap-drop ALL --cap-add SETUID --cap-add SETGID \
        --tmpfs /tmp --tmpfs /var/log/snowflake -e SNOWFLAKE_BANDWIDTH=0 \
        -e SNOWFLAKE_PROXY_BIN=/bin/true "$id-img" 2>&1); rc=$?
    [ "$rc" -eq 0 ] && echo "$out" | grep -q 'Starting proxy' \
        && ok "SNOWFLAKE_BANDWIDTH=0 runs without NET_ADMIN (nothing to install)" \
        || bad "SNOWFLAKE_BANDWIDTH=0 did not start without NET_ADMIN (rc=$rc)"
    finish
fi

# =============================================================================
# static wiring
# =============================================================================
echo "snowflake limiter: wiring"

block=$(awk '/^  snowflake:/{p=1; next} p && /^  [a-z]/{exit} p' "$COMPOSE")
echo "$block" | grep -q 'SNOWFLAKE_BANDWIDTH=${SNOWFLAKE_BANDWIDTH-5}' \
    && ok "compose default is 5, and an empty value stays empty (= unlimited)" \
    || bad "compose must pass \${SNOWFLAKE_BANDWIDTH-5}: ':-' would turn an explicit empty into 5, '50' was the old mismatch"
for cap in NET_ADMIN SETUID SETGID; do
    echo "$block" | grep -qE "^[[:space:]]+- ${cap}([[:space:]]|$)" \
        && ok "compose grants $cap" || bad "compose does not grant $cap"
done
echo "$block" | grep -q 'no-new-privileges:true' \
    && ok "no-new-privileges stays on (the dropped proxy cannot regain caps)" \
    || bad "no-new-privileges was removed from the snowflake service"
grep -q '^SNOWFLAKE_BANDWIDTH=5$' "$ROOT/.env.example" \
    && ok ".env.example ships SNOWFLAKE_BANDWIDTH=5" || bad ".env.example default is not 5"

grep -qE 'adduser .*-u 60999' "$DOCKERFILE" \
    && ok "the image creates the dedicated uid 60999" || bad "the image has no uid 60999 user"
for pkg in iproute2 nftables su-exec; do
    grep -qE "^[[:space:]]+${pkg}( |$)" "$DOCKERFILE" && ok "the image installs $pkg" || bad "the image does not install $pkg"
done
grep -q 'snowflake-shaper.sh /usr/local/bin/snowflake-shaper' "$DOCKERFILE" \
    && ok "the image ships the limiter script" || bad "the limiter script is not COPY'd into the image"
if grep -qE '^USER ' "$DOCKERFILE"; then
    bad "Dockerfile sets USER: the supervisor must start as root to install the limiter"
else
    ok "the supervisor starts as root (it drops the proxy itself)"
fi

# The bug itself: nothing may add, replace or change a root qdisc on a WAN device.
if grep -nE 'tc qdisc (add|replace|change) dev "?\$(i|IFACE)"? root' "$ENTRY" "$SHAPER" >/dev/null; then
    bad "a script installs a root qdisc on the WAN interface (the whole-host cap)"
else
    ok "no script installs a root qdisc on the WAN interface"
fi
grep -q 'tc qdisc' "$ENTRY" && bad "the entrypoint calls tc itself; that belongs in snowflake-shaper.sh" \
                            || ok "the entrypoint delegates all tc/nft work to snowflake-shaper.sh"

# =============================================================================
# behavior, with tc/nft/ip/su-exec stubbed (runs anywhere, any /bin/sh)
# =============================================================================
echo "snowflake limiter: behavior (stubbed)"

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
BIN="$WORK/bin"; mkdir -p "$BIN"

cat > "$BIN/tc" <<'STUB'
#!/bin/sh
echo "tc $*" >> "$STUB_LOG"
case "$*" in
    "qdisc show dev eth0 root") echo "${STUB_ROOT:-qdisc fq 8001: root refcnt 2 limit 10000p flow_limit 100p}"; exit 0 ;;
    "filter show dev eth0 egress pref 4971")
        [ -f "$STUB_STATE/filter" ] && echo "filter protocol all pref 4971 fw chain 0 handle 0x20000000/0x20000000 action order 1: mirred (Egress Redirect to device moav-sf0) stolen"
        exit 0 ;;
    "filter show dev "*) exit 0 ;;
esac
for pat in ${STUB_TC_FAIL:-}; do case "$*" in *"$pat"*) exit 1 ;; esac; done
case "$*" in
    "filter add dev eth0 egress"*) : > "$STUB_STATE/filter" ;;
    "filter del dev eth0 egress"*) rm -f "$STUB_STATE/filter" ;;
esac
exit 0
STUB
cat > "$BIN/ip" <<'STUB'
#!/bin/sh
echo "ip $*" >> "$STUB_LOG"
case "$*" in
    "-4 -o route show default") echo "default via 192.0.2.1 dev eth0 proto dhcp src 192.0.2.10 metric 100" ;;
    "-o link show")
        echo "1: lo: <LOOPBACK,UP> mtu 65536"; echo "2: eth0: <BROADCAST,UP> mtu 1500"
        [ -f "$STUB_STATE/ifb" ] && echo "3: moav-sf0: <BROADCAST,NOARP,UP> mtu 1500" ;;
    "link add moav-sf0 type ifb") [ -n "${STUB_IP_FAIL:-}" ] && exit 1; : > "$STUB_STATE/ifb" ;;
    "link del moav-sf0") [ -f "$STUB_STATE/ifb" ] || exit 1; rm -f "$STUB_STATE/ifb" ;;
esac
exit 0
STUB
cat > "$BIN/nft" <<'STUB'
#!/bin/sh
echo "nft $*" >> "$STUB_LOG"
if [ "${1:-}" = "-f" ]; then
    [ -n "${STUB_NFT_FAIL:-}" ] && exit 1
    cat > "$STUB_STATE/nft-rules"
elif [ "$*" = "delete table inet moav_snowflake" ]; then
    [ -f "$STUB_STATE/nft-rules" ] || exit 1
    rm -f "$STUB_STATE/nft-rules"
fi
exit 0
STUB
cat > "$BIN/su-exec" <<'STUB'
#!/bin/sh
echo "su-exec $*" >> "$STUB_LOG"
shift; exec "$@"
STUB
cat > "$BIN/fake-proxy" <<'STUB'
#!/bin/sh
echo "proxy $*" >> "$STUB_LOG"
echo "fake proxy up"
case "${FAKE_PROXY:-exit0}" in
    exit0) exit 0 ;;
    exit3) exit 3 ;;
    wait)  trap 'echo "proxy TERM" >> "$STUB_LOG"; exit 0' TERM
           while :; do sleep 0.1; done ;;
esac
STUB
chmod 755 "$BIN"/*

# run <case-name> [VAR=value ...] : runs the entrypoint to completion.
# Sets RC, OUT (stdout+stderr file), LOG (stub call log), STATE (stub state dir).
run() {
    local name="$1"; shift
    STATE="$WORK/$name"; mkdir -p "$STATE/tmp" "$STATE/log"
    LOG="$STATE/calls"; OUT="$STATE/out"; : > "$LOG"
    env -u SNOWFLAKE_BANDWIDTH -u SNOWFLAKE_UID -u SNOWFLAKE_FWMARK \
        PATH="$BIN:$PATH" STUB_LOG="$LOG" STUB_STATE="$STATE" TMPDIR="$STATE/tmp" \
        SNOWFLAKE_LOG_DIR="$STATE/log" SNOWFLAKE_SHAPER="$SHAPER" \
        SNOWFLAKE_PROXY_BIN="$BIN/fake-proxy" "$@" \
        sh "$ENTRY" > "$OUT" 2>&1
    RC=$?
}
installs() { grep -qE '^(ip link add|tc qdisc (add|replace)|tc filter add|nft -f)' "$LOG"; }
started()  { grep -q '^proxy ' "$LOG"; }

# --- 0, empty, unset: unlimited, nothing installed ----------------------------
for spec in "zero:SNOWFLAKE_BANDWIDTH=0" "zero-decimal:SNOWFLAKE_BANDWIDTH=0.0" "empty:SNOWFLAKE_BANDWIDTH=" "unset:IGNORED=1"; do
    run "unl-${spec%%:*}" "${spec#*:}"
    if [ "$RC" -eq 0 ] && started && ! installs; then
        ok "${spec%%:*}: proxy runs, nothing is installed on the host"
    else
        bad "${spec%%:*}: rc=$RC started=$(started && echo y || echo n) installs=$(installs && echo y || echo n)"
    fi
done

# --- not a number: refuse before touching anything ----------------------------
for v in abc 5mbit -5 1.2.3 "5 " .5 5. 0x10; do
    run "bad-$(printf '%s' "$v" | tr -c 'a-zA-Z0-9' '_')" "SNOWFLAKE_BANDWIDTH=$v"
    if [ "$RC" -ne 0 ] && ! started && [ ! -s "$LOG" ] && grep -q 'is not a number' "$OUT"; then
        ok "SNOWFLAKE_BANDWIDTH='$v' refuses to start, host untouched"
    else
        bad "SNOWFLAKE_BANDWIDTH='$v' was accepted (rc=$RC, calls: $(wc -l < "$LOG" | tr -d ' '))"
    fi
done
for spec in "SNOWFLAKE_UID=0" "SNOWFLAKE_UID=root" "SNOWFLAKE_FWMARK=0x0" "SNOWFLAKE_FWMARK=mark" "SNOWFLAKE_FWMARK=0x100000000"; do
    run "badid-$(printf '%s' "$spec" | tr -c 'a-zA-Z0-9' '_')" SNOWFLAKE_BANDWIDTH=5 "$spec"
    [ "$RC" -ne 0 ] && ! started && [ ! -s "$LOG" ] \
        && ok "$spec is refused" || bad "$spec was accepted (rc=$RC)"
done

# --- a limit: scoped objects only, mark rule last, removed when the proxy ends -
run limit5 SNOWFLAKE_BANDWIDTH=5 FAKE_PROXY=exit3
[ "$RC" -eq 3 ] && ok "the proxy's exit status is passed through" || bad "exit status lost (rc=$RC, want 3)"
grep -q '^ip link add moav-sf0 type ifb' "$LOG" && grep -q '^tc qdisc replace dev moav-sf0 root cake bandwidth 5mbit' "$LOG" \
    && ok "CAKE at 5mbit goes on the dedicated ifb" || bad "no cake on moav-sf0"
grep -q '^tc filter add dev eth0 egress pref 4971 protocol all handle 0x20000000/0x20000000 fw action mirred egress redirect dev moav-sf0' "$LOG" \
    && ok "one fwmark filter on eth0's clsact egress redirects to the ifb" || bad "egress filter missing or changed"
if grep -E '^tc qdisc (add|replace|change|del|delete) dev eth0 root' "$LOG" >/dev/null; then
    bad "the WAN root qdisc was touched: $(grep -E '^tc qdisc .* dev eth0 root' "$LOG" | grep -v show | head -1)"
else
    ok "eth0's root qdisc is never added, replaced or deleted"
fi
grep -q '^su-exec 60999:60999 .*fake-proxy' "$LOG" && ok "the proxy runs as uid 60999" || bad "the proxy was not dropped to uid 60999"
f_line=$(grep -n '^tc filter add' "$LOG" | head -1 | cut -d: -f1)
n_line=$(grep -n '^nft -f' "$LOG" | head -1 | cut -d: -f1)
p_line=$(grep -n '^proxy ' "$LOG" | head -1 | cut -d: -f1)
d_line=$(grep -n '^ip link del moav-sf0' "$LOG" | tail -1 | cut -d: -f1)
[ -n "$f_line" ] && [ -n "$n_line" ] && [ "$f_line" -lt "$n_line" ] \
    && ok "the mark rule is installed last (nothing is marked before the limiter exists)" || bad "mark rule installed before the filter"
[ -n "$n_line" ] && [ -n "$p_line" ] && [ "$n_line" -lt "$p_line" ] \
    && ok "the limiter is in place before the proxy starts" || bad "proxy started before the limiter"
[ -n "$d_line" ] && [ -n "$p_line" ] && [ "$d_line" -gt "$p_line" ] && [ ! -e "$STATE/ifb" ] && [ ! -e "$STATE/filter" ] && [ ! -e "$STATE/nft-rules" ] \
    && ok "table, filter and ifb are removed when the proxy exits" || bad "limiter left behind after the proxy exited"
[ -s "$STATE/log/snowflake.log" ] && grep -q 'fake proxy up' "$OUT" \
    && ok "proxy output reaches stdout and the log file" || bad "proxy output lost"

run decimal SNOWFLAKE_BANDWIDTH=2.5
grep -q 'cake bandwidth 2.5mbit' "$LOG" && ok "a decimal limit is accepted (2.5)" || bad "2.5 was not applied"
run custom-uid SNOWFLAKE_BANDWIDTH=5 SNOWFLAKE_UID=61000 SNOWFLAKE_FWMARK=0x40000000
grep -q '^su-exec 61000:61000' "$LOG" && grep -q 'handle 0x40000000/0x40000000' "$LOG" \
    && ok "SNOWFLAKE_UID and SNOWFLAKE_FWMARK overrides are honored" || bad "uid/fwmark overrides ignored"

# The nft rule itself (the stub keeps the last ruleset until it is deleted).
run rules SNOWFLAKE_BANDWIDTH=5 FAKE_PROXY=wait &
runner=$!
for _ in $(seq 1 100); do [ -s "$WORK/rules/nft-rules" ] && grep -q '^proxy ' "$WORK/rules/calls" 2>/dev/null && break; sleep 0.1; done
grep -q 'meta skuid 60999 counter meta mark set meta mark | 0x20000000' "$WORK/rules/nft-rules" 2>/dev/null \
    && ok "nft marks only uid 60999, OR-ing one bit (other marks survive)" || bad "nft rule is not the uid-scoped mark"
grep -q 'hook postrouting' "$WORK/rules/nft-rules" 2>/dev/null \
    && ok "the mark is set in postrouting (after routing; cannot change a route)" || bad "mark rule is not in postrouting"

# --- SIGTERM: the proxy is stopped and the limiter removed -------------------
pkill -TERM -f "sh $ENTRY" 2>/dev/null
wait "$runner" 2>/dev/null
STATE="$WORK/rules"; LOG="$STATE/calls"; OUT="$STATE/out"
grep -q '^proxy TERM' "$LOG" && ok "SIGTERM is forwarded to the proxy" || bad "the proxy never got SIGTERM"
# The supervisor runs without CAP_KILL: only the proxy's own uid may signal it.
grep -q '^su-exec 60999:60999 kill -TERM ' "$LOG" \
    && ok "the proxy is signalled as its own uid (no CAP_KILL needed)" || bad "the proxy is signalled as root, which fails without CAP_KILL"
[ ! -e "$STATE/ifb" ] && [ ! -e "$STATE/filter" ] && [ ! -e "$STATE/nft-rules" ] && grep -q 'bandwidth limiter removed' "$OUT" \
    && ok "stop removes the table, the filter and the ifb" || bad "stop left limiter state behind"
grep -q 'proxy stopped' "$OUT" && ok "a requested stop exits cleanly" || bad "stop did not finish cleanly"

# --- fail closed --------------------------------------------------------------
run fc-filter SNOWFLAKE_BANDWIDTH=5 STUB_TC_FAIL="filter add"
[ "$RC" -ne 0 ] && ! started && [ ! -e "$STATE/ifb" ] && [ ! -e "$STATE/nft-rules" ] && grep -q 'not starting' "$OUT" \
    && ok "filter cannot attach: refuses to start, partial state rolled back" || bad "ran unlimited after a failed filter (rc=$RC)"
run fc-ifb SNOWFLAKE_BANDWIDTH=5 STUB_IP_FAIL=1
[ "$RC" -ne 0 ] && ! started && ok "no ifb: refuses to start" || bad "ran unlimited without an ifb (rc=$RC)"
run fc-nft SNOWFLAKE_BANDWIDTH=5 STUB_NFT_FAIL=1
[ "$RC" -ne 0 ] && ! started && [ ! -e "$STATE/ifb" ] && [ ! -e "$STATE/filter" ] \
    && ok "nft rule fails: refuses to start, ifb and filter rolled back" || bad "ran unlimited after nft failed (rc=$RC)"
run fc-qdisc SNOWFLAKE_BANDWIDTH=5 STUB_TC_FAIL="cake htb tbf"
[ "$RC" -ne 0 ] && ! started && ok "no shaper qdisc at all: refuses to start" || bad "ran unlimited with no qdisc (rc=$RC)"

# --- sch_cake missing: fall back, still on the ifb ----------------------------
run fb-htb SNOWFLAKE_BANDWIDTH=5 STUB_TC_FAIL="cake"
[ "$RC" -eq 0 ] && started && grep -q '^tc class replace dev moav-sf0 .* htb rate 5mbit ceil 5mbit' "$LOG" \
    && ok "without sch_cake it falls back to htb+fq_codel on the ifb" || bad "no htb fallback (rc=$RC)"
run fb-tbf SNOWFLAKE_BANDWIDTH=5 STUB_TC_FAIL="cake htb"
[ "$RC" -eq 0 ] && started && grep -q '^tc qdisc replace dev moav-sf0 root tbf rate 5mbit' "$LOG" \
    && ok "then to tbf, on the ifb (never on the WAN device)" || bad "no tbf fallback (rc=$RC)"

# --- self-heal: only the exact legacy signature is removed --------------------
legacy="qdisc tbf 8001: root refcnt 2 rate 5Mbit burst 4Kb lat 400ms"
for bw in 5 0; do
    run "heal-$bw" SNOWFLAKE_BANDWIDTH=$bw STUB_ROOT="$legacy"
    grep -q '^tc qdisc del dev eth0 root' "$LOG" && started \
        && ok "legacy whole-host tbf is removed on start (SNOWFLAKE_BANDWIDTH=$bw)" \
        || bad "legacy tbf left in place (SNOWFLAKE_BANDWIDTH=$bw)"
done
run heal-50 SNOWFLAKE_BANDWIDTH=5 STUB_ROOT="qdisc tbf 8002: root refcnt 9 rate 50Mbit burst 4Kb lat 400ms"
grep -q '^tc qdisc del dev eth0 root' "$LOG" && ok "legacy tbf from the old 50 Mbit default is removed too" || bad "50 Mbit legacy tbf left in place"
keep() {  # <label> <root qdisc line>
    run "keep-$(printf '%s' "$1" | tr -c 'a-zA-Z0-9' '_')" SNOWFLAKE_BANDWIDTH=5 STUB_ROOT="$2"
    if grep -q '^tc qdisc del dev eth0 root' "$LOG"; then bad "$1 was deleted"; else ok "$1 is left alone"; fi
}
keep "the default fq root"                "qdisc fq 8001: root refcnt 2 limit 10000p flow_limit 100p"
keep "an operator's tbf (other burst)"    "qdisc tbf 8001: root refcnt 2 rate 100Mbit burst 64Kb lat 50ms"
keep "an operator's tbf (other latency)"  "qdisc tbf 8001: root refcnt 2 rate 5Mbit burst 4Kb lat 50ms"
keep "an operator's cake root"            "qdisc cake 8001: root refcnt 2 bandwidth 100Mbit diffserv3"
keep "an operator's htb root"             "qdisc htb 1: root refcnt 2 r2q 10 default 0x20"
keep "an mq root"                         "qdisc mq 0: root"

# The signature the old command really produces is pinned by the live rig, which
# runs the old `tc qdisc add ... tbf rate 5000kbit burst 32kbit latency 400ms`.
grep -q 'tbf rate 5000kbit burst 32kbit latency 400ms' "$ROOT/tests/snowflake-shaper-rig.sh" \
    && ok "the live rig installs the old tbf with the old command" || bad "the live rig no longer exercises the legacy command"

finish
