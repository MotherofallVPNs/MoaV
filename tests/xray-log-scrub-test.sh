#!/bin/bash
# Regression test: what Xray writes to disk links a user to neither an address
# nor a destination. #297
#
# Xray names all three at once. The access log puts them on one line:
#   from 89.196.4.82:20159 accepted tcp:example.org:443 [in -> direct] email: alice@moav
# and its own log, on stdout, repeats the addresses a few microseconds apart:
#   [Info] [4114514345] proxy/vless/inbound: received request for tcp:example.org:443
# Scrubbing one stream alone would leave the pairing one timestamp join away,
# so both are scrubbed before anything is written: the access log keeps the
# user and loses the client address and the destination, and xray's own log
# loses every address on a connection's lines.
#
# The numbers the dashboards show are counted from the access line BEFORE it
# is scrubbed, by exporters/xray/logstats.py; tests/xray-logstats-test.sh
# proves those counts match the raw log. This file covers what is left on disk
# and that the pipeline is wired count-first.
#
# The awk program under test is extracted from the shipped entrypoint, not
# copied here -- a test with its own copy would keep passing after the real one
# drifted.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENTRY="$ROOT/scripts/xray-entrypoint.sh"
EXPORTER="$ROOT/exporters/xray/main.py"
# shellcheck disable=SC2034  # read by account_and_scrub, eval'd from the entrypoint
LOGSTATS="$ROOT/exporters/xray/logstats.py"
pass=0; fail=0
ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }

echo "xray log scrubbing (#297)"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# Access log. The first six lines are verbatim shapes from Xray 26.11.9 (with
# the addresses changed); the rest are shapes it can produce that the sample
# did not contain.
cat > "$WORK/access.raw" <<'LOG'
2026/12/09 01:25:49.618644 from 89.196.4.82:20159 accepted tcp:scontent.cdninstagram.com:443 [vless-xhttp-reality -> direct] email: alice@moav
2026/12/09 01:25:49.698302 from 89.196.4.82:20161 accepted tcp:157.240.196.40:443 [vless-xhttp-reality -> direct] email: alice@moav
2026/12/09 01:25:57.261213 from 5.160.12.7:49208 accepted tcp:[2a00:1450::200e]:443 [vless-xhttp-reality -> block-ipv6] email: john.doe@moav
2026/12/09 01:25:57.321529 from 5.160.12.7:49228 accepted udp:8.8.8.8:53 [vless-xdns -> direct] email: john.doe@moav
2026/12/09 01:25:58.463837 from 178.176.84.148:51764 rejected  proxy/vless/encoding: invalid request user id: ff10d455-17f3-449c-b188-67812358bb86
2026/12/09 01:26:00.352919 from 127.0.0.1:47866 accepted tcp:127.0.0.1:10085 [api-in -> api]
2026/12/09 01:26:01.000001 from tcp:89.196.4.82:20170 accepted tcp:graph.facebook.com:443 [vless-xhttp-reality -> direct] email: alice@moav
2026/12/09 01:26:02.000002 from [2001:db8::7]:5555 accepted tcp:mtalk.google.com:5228 [vless-xhttp-reality -> direct] email: carol@moav
2026/12/09 01:26:03.000003 from 89.196.4.82:20171 accepted intranet [vless-xhttp-reality -> direct] email: alice@moav
2026/12/09 01:26:04.000004 localhost got answer: z-m-gateway.facebook.com -> [157.240.196.63] 4ms
LOG

# Xray's own log (stdout). Verbatim shapes from the same run, plus the Go
# network errors that carry an address.
cat > "$WORK/error.raw" <<'LOG'
2026/12/09 01:25:45.321561 [Info] transport/internet/tcp: listening tcp on 127.0.0.1:10085
2026/12/09 01:25:45.321647 [Info] transport/internet/splithttp: listening tcp for XHTTP on 0.0.0.0:2096
2026/12/09 01:25:45.321836 [Warning] core: Xray 26.11.9 started
2026/12/09 01:25:49.618614 [Info] [4114514345] proxy/vless/inbound: firstLen = 121
2026/12/09 01:25:49.618624 [Info] [4114514345] proxy/vless/inbound: received request for tcp:scontent.cdninstagram.com:443
2026/12/09 01:25:49.618626 [Info] [4114514345] app/dispatcher: taking detour [direct] for [tcp:scontent.cdninstagram.com:443]
2026/12/09 01:25:49.629593 [Info] [4114514345] transport/internet/tcp: dialing TCP to tcp:scontent.cdninstagram.com:443
2026/12/09 01:25:49.631053 [Info] [4114514345] transport/internet: replace destination with tcp:157.240.196.40:443
2026/12/09 01:25:49.641514 [Info] [4114514345] proxy/freedom: connection opened to tcp:scontent.cdninstagram.com:443, local endpoint 172.27.0.2:32916, remote endpoint 157.240.196.40:443
2026/12/09 01:25:57.261205 [Info] [3950149667] proxy/vless/inbound: received request for tcp:[2a00:1450::200e]:443
2026/12/09 01:25:57.261209 [Info] [3950149667] app/dispatcher: taking detour [block-ipv6] for [tcp:[2a00:1450::200e]:443]
2026/12/09 01:25:57.337836 [Info] [3798976076] proxy/freedom: failed to get IP address for domain badhost.example.org > lookup badhost.example.org on 127.0.0.11:53: no such host
2026/12/09 01:25:57.340870 [Error] [3798976076] transport/internet: failed to resolve ip > lookup badhost.example.org on 127.0.0.11:53: no such host
2026/12/09 01:25:58.419728 [Info] [3798976076] app/proxyman/outbound: app/proxyman/outbound: failed to process outbound traffic > proxy/freedom: failed to open connection to tcp:badhost.example.org:443 > common/retry: [transport/internet/tcp: failed to dial to dest > dial tcp: lookup badhost.example.org on 127.0.0.11:53: no such host] > common/retry: all retry attempts failed
2026/12/09 01:25:58.463834 [Info] [3318207012] app/proxyman/inbound: connection ends > proxy/vless/inbound: invalid request from 178.176.84.148:51764 > proxy/vless/encoding: invalid request user id: ff10d455-17f3-449c-b188-67812358bb86
2026/12/09 01:25:59.000001 [Info] [3318207013] app/proxyman/outbound: failed to process outbound traffic > proxy/freedom: failed to open connection to tcp:graph.facebook.com:443 > dial tcp 157.240.196.63:443: i/o timeout
2026/12/09 01:25:59.000002 [Info] [3318207014] app/proxyman/inbound: connection ends > read tcp 172.27.0.2:40112->157.240.196.63:443: read: connection reset by peer
2026/12/09 01:25:59.000003 [Info] [3318207015] app/dispatcher: sniffed domain: mtalk.google.com
2026/12/09 01:25:59.000004 [Info] [3318207016] proxy/freedom: failed to get IP address for domain intranet > lookup intranet on 127.0.0.11:53: no such host
2026/12/09 01:25:59.000005 [Info] [3318207017] proxy/freedom: dialing to udp:[2a00:1450::200e]:443
2026/12/09 01:25:59.000006 [Info] [3318207018] proxy/freedom: connection opened to 2a00:1450::200e, remote endpoint [2a00:1450::200e]:443
2026/12/09 01:25:59.000007 [Info] app/dns: UDP:8.8.8.8:53 got answer: z-m-gateway.facebook.com. TypeA -> [157.240.196.63] 4.2ms
2026/12/09 01:25:59.000008 [Warning] transport/internet/splithttp: failed to forward to tcp:graph.facebook.com:443
LOG

# Pull the scrubber out of the entrypoint so this tests what actually ships.
PROG=$(python3 - "$ENTRY" <<'PY'
import re, sys
s = open(sys.argv[1]).read()
m = re.search(r"SCRUB_PROG='\n(.*?\n\})'\n", s, re.S)
sys.stdout.write(m.group(1) if m else "")
PY
)
if [ -z "$PROG" ]; then
    bad "could not find the scrubber awk program in the entrypoint"
    echo "  passed: $pass   failed: $fail"; exit 1
fi
ok "the scrubber is defined in the shipped entrypoint"

awk -v stream=access "$PROG" "$WORK/access.raw" > "$WORK/access.out"
awk -v stream=error  "$PROG" "$WORK/error.raw"  > "$WORK/error.out"

[ "$(wc -l < "$WORK/access.out")" -eq "$(wc -l < "$WORK/access.raw")" ] \
    && [ "$(wc -l < "$WORK/error.out")" -eq "$(wc -l < "$WORK/error.raw")" ] \
    && ok "every line comes out the other side (nothing is dropped)" \
    || bad "the scrubber dropped or split lines"

# --- no destination may survive, in either stream ------------------------------
for s in access error; do
    # The user is not a destination: take the email field off before looking,
    # or a dotted user name reads as a domain.
    leaked=$(sed 's/ email: .*$//' "$WORK/$s.out" \
             | grep -oE '[a-z0-9-]+\.[a-z0-9.-]*[a-z]{2,}' | sort -u | tr '\n' ' ')
    [ -z "$leaked" ] \
        && ok "$s log: no domain-shaped token survives, in any line shape" \
        || bad "$s log: destination still written: $leaked"

    leaked=""
    for dest in 157.240.196.40 157.240.196.63 2a00:1450::200e 8.8.8.8 intranet; do
        grep -qF "$dest" "$WORK/$s.out" && leaked="$leaked $dest"
    done
    [ -z "$leaked" ] \
        && ok "$s log: no destination IP or bare hostname survives either" \
        || bad "$s log: destination still written:$leaked"

    # The client. With the user still on the access line, a client address in
    # either stream would pair the two: on the same line, or through a
    # timestamp a few microseconds away.
    leaked=""
    for client in 89.196.4.82 5.160.12.7 178.176.84.148 2001:db8::7 172.27.0.2; do
        grep -qF "$client" "$WORK/$s.out" && leaked="$leaked $client"
    done
    [ -z "$leaked" ] \
        && ok "$s log: no client address survives, in any notation" \
        || bad "$s log: client address still written:$leaked"
done

# Whatever the fixture forgot: nothing shaped like an IP address is left on a
# line that belongs to a connection. Only xray's own listeners are.
leaked=$(grep -E '([0-9]{1,3}\.){3}[0-9]{1,3}|[0-9A-Fa-f]{1,4}(:[0-9A-Fa-f]{0,4}){3,}' "$WORK/access.out" \
         | grep -vE '^[0-9/]+ [0-9:]+\.[0-9]+ from - (accepted|rejected) ' | head -3)
[ -z "$leaked" ] && ! grep -E ' from [^-]' "$WORK/access.out" >/dev/null \
    && ok "access log: no address of any kind is left, and every 'from' reads '-'" \
    || bad "access log: an address is still written: $leaked"
leaked=$(grep -vE '\] [A-Za-z0-9/_-]+: (listening |Xray [^ ]+ started)' "$WORK/error.out" \
         | sed 's/^[0-9/]* [0-9:.]* //' \
         | grep -E '([0-9]{1,3}\.){3}[0-9]{1,3}|[0-9A-Fa-f]{1,4}(:[0-9A-Fa-f]{0,4}){3,}' | head -3)
[ -z "$leaked" ] \
    && ok "console log: no address is left outside xray's own startup lines" \
    || bad "console log: an address is still written: $leaked"

# The pairing itself: a line that names a user names nothing else.
paired=$(grep 'email: ' "$WORK/access.out" \
         | grep -vcE '^[0-9/]+ [0-9:.]+ from - accepted - \[[^]]+\] email: [^ ]+@moav$')
[ "$paired" -eq 0 ] && [ "$(grep -c 'email: ' "$WORK/access.out")" -eq 7 ] \
    && ok "every line that names a user reads 'from - accepted -' (7 of 7)" \
    || bad "$paired user line(s) carry more than the user, the inbound and the outbound"

grep -q ' from - accepted - \[vless-xhttp-reality -> direct\] email: alice@moav$' "$WORK/access.out" \
    && ok "an accepted line keeps its shape with the client and the destination blanked" \
    || bad "the accepted line lost its shape"

# --- what the operator needs must survive ---------------------------------------
# Scrubbing too hard is the other failure: a log nobody can debug from.
grep -q 'email: alice@moav' "$WORK/access.out" && grep -q 'email: john.doe@moav' "$WORK/access.out" \
    && grep -q '\[vless-xdns -> direct\] email: john.doe@moav' "$WORK/access.out" \
    && ok "the user, the inbound and the outbound are kept (a dotted name included)" \
    || bad "the user or the route was scrubbed; the log says nothing about who connects"
grep -q 'from - rejected  proxy/vless/encoding: invalid request user id' "$WORK/access.out" \
    && grep -q 'invalid request from - > proxy/vless/encoding: invalid request user id' "$WORK/error.out" \
    && ok "a rejection keeps its reason, without the client address" \
    || bad "the rejection lost its reason; probing is undebuggable"
grep -q 'listening tcp on 127.0.0.1:10085' "$WORK/error.out" \
    && grep -q 'listening tcp for XHTTP on 0.0.0.0:2096' "$WORK/error.out" \
    && grep -q 'core: Xray 26.11.9 started' "$WORK/error.out" \
    && ok "startup lines (listeners, version) are untouched" \
    || bad "startup lines were scrubbed; a failed start is undebuggable"
grep -q '\[4114514345\] proxy/freedom: connection opened to -, local endpoint -, remote endpoint -$' "$WORK/error.out" \
    && grep -q 'lookup - on -: no such host' "$WORK/error.out" \
    && grep -q 'dial tcp -: i/o timeout' "$WORK/error.out" \
    && grep -q 'read: connection reset by peer' "$WORK/error.out" \
    && ok "a connection line keeps its session id, its verb and the failure reason" \
    || bad "scrubbing took the reason with the address"

# --- counted first, scrubbed second ----------------------------------------------
# The scrubbed log cannot feed a per-country or a per-site count any more, so
# the access stream is counted while it is still raw. The counter's only output
# is the scrubber's input: nothing it does can put a raw line on disk.
FN=$(sed -n '/^account_and_scrub() {/,/^}/p' "$ENTRY")
grep -q 'python3 "$LOGSTATS" "$1" | line_awk -v stream=access "$SCRUB_PROG"' <<<"$FN" \
    && ok "the access stream is counted (logstats.py) and then scrubbed, in that order" \
    || bad "the access pipeline is not count-then-scrub: $FN"
sed -n '/^start_scrubber() {/,/^}/p' "$ENTRY" \
    | grep -q 'account_and_scrub "$LOGSTATS_SNAPSHOT" < "$2" >> "$3"' \
    && ok "only the scrubbed side of that pipeline is appended to the access log" \
    || bad "the access log is not written from the count-then-scrub pipeline"
grep -q 'LOGSTATS_SNAPSHOT="$METRICS_STATE_DIR/xray-logstats.json"' "$ENTRY" \
    && grep -q '"xray-logstats.json"' "$EXPORTER" \
    && ok "the counts are published as a snapshot on the metrics volume, which the exporter reads" \
    || bad "the exporter and the entrypoint disagree on where the counts are published"
! grep -qE 'xray-access\.log|tail_access_log|geoip' "$EXPORTER" \
    && ok "the exporter no longer reads the access log or resolves an address" \
    || bad "the exporter still reads the access log or does GeoIP itself"

# --- traffic counters never come from a log ------------------------------------
# Per-inbound and per-user bytes are read from the stats API on loopback and
# published as snapshots; the access log has no part in them.
grep -q 'xray api statsquery -s 127.0.0.1:10085 -pattern "$_pattern"' "$ENTRY" \
    && grep -q 'for _pattern in user inbound' "$ENTRY" \
    && ok "byte counters are published from the stats API (127.0.0.1:10085)" \
    || bad "the stats snapshots are no longer published from the stats API"
out=$(python3 - "$EXPORTER" <<'PY'
import importlib.util, sys
exporter = sys.argv[1]
spec = importlib.util.spec_from_file_location("xray_exporter", exporter)
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
# No access log exists anywhere here: only a stats snapshot.
m.parse_inbound_stats('{"stat":[{"name":"inbound>>>vless-xhttp-reality>>>traffic>>>uplink","value":244},'
                      '{"name":"inbound>>>vless-xhttp-reality>>>traffic>>>downlink","value":933},'
                      '{"name":"inbound>>>api-in>>>traffic>>>uplink","value":9}]}')
m.parse_stats_output('{"stat":[{"name":"user>>>alice@moav>>>traffic>>>uplink","value":175},'
                     '{"name":"user>>>alice@moav>>>traffic>>>downlink","value":931}]}')
print("IN=%s/%s" % (m.inbound_upload.get("vless-xhttp-reality"), m.inbound_download.get("vless-xhttp-reality")))
print("USER=%s/%s" % (m.user_upload.get("alice"), m.user_download.get("alice")))
PY
)
grep -q '^IN=244/933$' <<<"$out" && grep -q '^USER=175/931$' <<<"$out" \
    && ok "per-inbound and per-user bytes are filled from a snapshot alone, with no log" \
    || bad "the byte counters did not come out of the stats snapshot: $(tr '\n' ' ' <<<"$out")"

# --- the raw streams must never touch a volume or the console ------------------
grep -q '^RAW_ACCESS="/tmp/' "$ENTRY" && grep -q '^RAW_ERROR="/tmp/' "$ENTRY" \
    && ok "both unscrubbed streams are FIFOs on tmpfs, never the metrics volume" \
    || bad "a raw log path is not under /tmp; unscrubbed lines could persist"
grep -q "{access: \$a, error: \$e}" "$ENTRY" \
    && grep -q 'set_log --arg a "$_access_sink" --arg e "$RAW_ERROR"' "$ENTRY" \
    && ok "xray is pointed at the FIFOs for its access log and for its own log" \
    || bad "one of xray's two logs is not routed through the scrubber"
grep -q 'sleep 3600; done ) <> "$RAW_ACCESS" 3<> "$RAW_ERROR"' "$ENTRY" \
    && ok "the FIFOs are held open, so xray never blocks on open()" \
    || bad "nothing pins the FIFOs open; xray could block or see EOF"
grep -q 'Cleared the pre-scrub access log' "$ENTRY" \
    && ok "an upgrade clears the access log written before scrubbing existed" \
    || bad "the pre-scrub access log survives the upgrade that fixed it"
grep -q '_access_sink="none"' "$ENTRY" \
    && grep -q 'if \[ -n "$_probe_stats" \]; then' "$ENTRY" \
    && ok "if the counter cannot run, xray writes no access log (never an uncounted or a raw one)" \
    || bad "without the counter the access log would still be written"
sed -n '/^start_scrubber() {/,/^}/p' "$ENTRY" | grep -q 'sleep 1' \
    && ok "a scrubber is restarted if it dies (a full pipe blocks xray)" \
    || bad "no restart loop around the scrubber"
grep -q '{access: "none", loglevel: "none"}' "$ENTRY" \
    && ok "if the scrubber cannot start, xray logs nothing instead of logging raw" \
    || bad "without the scrubber xray would fall back to writing destinations"

# The pre-scrub check must fire on a raw log and stay quiet on a scrubbed one,
# or every restart would throw the log away.
CHECK=$(grep -o "grep -qE '[^']*' \"\$ACCESS_LOG\"" "$ENTRY" | head -1 | sed "s/^grep -qE '//; s/' \"\$ACCESS_LOG\"\$//")
if [ -z "$CHECK" ]; then
    bad "could not find the pre-scrub check in the entrypoint"
else
    grep -qE "$CHECK" "$WORK/access.raw" && ! grep -qE "$CHECK" "$WORK/access.out" \
        && ok "the pre-scrub check matches a raw log and not a scrubbed one" \
        || bad "the pre-scrub check cannot tell a raw log from a scrubbed one"
    # A log from the first version of the scrubber kept the client address.
    printf '%s\n' '2026/12/09 01:36:58.960489 from 172.27.0.3:34544 accepted - [vless-xhttp-reality -> direct] email: alice@moav' \
        | grep -qE "$CHECK" \
        && ok "a log that still holds client addresses is cleared too" \
        || bad "a log scrubbed of destinations only would be kept, client addresses and all"
fi

# --- a line must not wait for a full block --------------------------------------
# The pipeline reads a FIFO that the writer never closes. A stage that reads a
# pipe a block at a time (mawk does, 4 KB; a buffered Python reader would too)
# would hold a quiet server's log and its counters back by several
# connections. Run the shipped count-then-scrub function with one line held in
# an open FIFO, on the awk installed here and on mawk when there is one: the
# scrubbed line has to be written and the connection counted at once.
WRAPPER=$(sed -n '/^if awk -W version/,/^fi$/p' "$ENTRY")
one_line() {    # <label> [dir to put first on PATH]
    local dir="$WORK/lag-$1" seen="" pipeline writer
    mkdir -p "$dir"; mkfifo "$dir/raw"
    (
        [ -n "${2:-}" ] && PATH="$2:$PATH"
        eval "$WRAPPER"
        eval "$FN"
        # shellcheck disable=SC2034  # read by the function eval'd above
        SCRUB_PROG="$PROG"
        export PYTHONPATH="$ROOT/exporters/lib" XRAY_LOGSTATS_INTERVAL=0.2
        account_and_scrub "$dir/snap.json" < "$dir/raw" > "$dir/out" 2>/dev/null
    ) &
    pipeline=$!
    # The writer keeps the FIFO open, as xray does: no EOF to flush on.
    ( printf '%s\n' '2026/12/09 01:25:49.618644 from 89.196.4.82:20159 accepted tcp:example.org:443 [in -> direct] email: alice@moav'; exec sleep 5 ) > "$dir/raw" &
    writer=$!
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
        [ -s "$dir/out" ] && grep -q '"alice": 1' "$dir/snap.json" 2>/dev/null && { seen=1; break; }
        sleep 0.2
    done
    # Closing the FIFO ends the pipeline; wait for it so nothing outlives the test.
    kill "$writer" 2>/dev/null; wait "$writer" "$pipeline" 2>/dev/null
    [ -n "$seen" ] && grep -q 'from - accepted - \[in -> direct\] email: alice@moav$' "$dir/out"
}
if [ -z "$WRAPPER" ] || [ -z "$FN" ]; then
    bad "could not find the line_awk wrapper or account_and_scrub in the entrypoint"
else
    one_line system \
        && ok "a single line is counted, scrubbed and written at once" \
        || bad "a single line sat in a read buffer; the log and the counters would lag"
    if command -v mawk >/dev/null 2>&1; then
        mkdir -p "$WORK/mawk-bin"; ln -s "$(command -v mawk)" "$WORK/mawk-bin/awk"
        one_line mawk "$WORK/mawk-bin" \
            && ok "under mawk a single line is counted, scrubbed and written at once" \
            || bad "under mawk a single line sat in a read buffer; the log and the counters would lag"
    else
        ok "skipped: mawk is not installed here, so the block-read case cannot be run"
    fi
fi

echo ""
echo "  passed: $pass   failed: $fail"
[ "$fail" -eq 0 ] || exit 1
