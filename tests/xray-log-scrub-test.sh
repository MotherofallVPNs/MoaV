#!/bin/bash
# Regression test: Xray must not write a user's destinations to disk. #297
#
# Xray names the destination of every connection in two places. The access log
# puts it on one line with the user and the client address:
#   from 89.196.4.82:20159 accepted tcp:example.org:443 [in -> direct] email: alice@moav
# and its own log, on stdout, repeats it a few microseconds apart:
#   [Info] [4114514345] proxy/vless/inbound: received request for tcp:example.org:443
# Scrubbing the access log alone would leave the pairing one timestamp join
# away, so both streams are scrubbed before anything is written.
#
# The other half is that nothing may be scrubbed that a metric is counted
# from. The exporter reads the user and the client address out of the access
# log; the same lines are run through it before and after scrubbing here and
# the counts have to be identical.
#
# The awk program under test is extracted from the shipped entrypoint, not
# copied here -- a test with its own copy would keep passing after the real one
# drifted.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENTRY="$ROOT/scripts/xray-entrypoint.sh"
EXPORTER="$ROOT/exporters/xray/main.py"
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

    # Destination IPs too. Client IPs are allowed, so check the known ones by value.
    leaked=""
    for dest in 157.240.196.40 157.240.196.63 2a00:1450::200e 8.8.8.8 intranet; do
        grep -qF "$dest" "$WORK/$s.out" && leaked="$leaked $dest"
    done
    [ -z "$leaked" ] \
        && ok "$s log: no destination IP or bare hostname survives either" \
        || bad "$s log: destination still written:$leaked"
done

grep -q ' accepted - \[vless-xhttp-reality -> direct\] email: alice@moav$' "$WORK/access.out" \
    && ok "an accepted line keeps its shape with the destination blanked" \
    || bad "the accepted line lost more than its destination"

# --- what the exporter and the operator need must survive ----------------------
# Scrubbing too hard is the other failure: it silently empties the dashboards.
grep -q 'from 89.196.4.82:20159 accepted' "$WORK/access.out" \
    && grep -q 'from tcp:89.196.4.82:20170 accepted' "$WORK/access.out" \
    && grep -q 'from \[2001:db8::7\]:5555 accepted' "$WORK/access.out" \
    && ok "the client address is kept, in each notation (country needs it)" \
    || bad "the client address was scrubbed; connections would all count as XX"
grep -q 'email: alice@moav' "$WORK/access.out" && grep -q 'email: john.doe@moav' "$WORK/access.out" \
    && ok "the user is kept, a dotted name included (per-user counting needs it)" \
    || bad "the user was scrubbed; per-user metrics would go empty"
grep -q 'from 178.176.84.148:51764 rejected  proxy/vless/encoding: invalid request user id' "$WORK/access.out" \
    && grep -q 'invalid request from 178.176.84.148:51764 >' "$WORK/error.out" \
    && ok "a rejected client is still named, with the reason" \
    || bad "the rejection lost its client or its reason; probing is undebuggable"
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

# --- the exporter must count the same before and after -------------------------
# The exporter reads the user and the client address from the access log. Run
# its own parser over the raw lines and over the scrubbed ones: every number it
# derives has to be the same. geoip is stubbed to answer with the address
# itself, so a blanked or altered client address shows up as a different key.
cat > "$WORK/geoip.py" <<'PY'
class GeoIPLookup:
    def lookup(self, ip):
        return "ip-" + str(ip)
PY
out=$(python3 - "$EXPORTER" "$WORK" <<'PY'
import importlib.util, json, sys
exporter, work = sys.argv[1], sys.argv[2]
sys.path.insert(0, work)

def count(path):
    spec = importlib.util.spec_from_file_location("xray_exporter", exporter)
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    for line in open(path):
        # the same gate tail_access_log() applies before parsing
        if "accepted" in line and "moav" in line:
            m.parse_log_line(line)
    return {"user_connections": dict(m.user_connections),
            "country_connections": dict(m.country_connections),
            "user_country": dict(m.user_country),
            "users_seen": sorted(m.user_last_seen)}

raw, scrubbed = count(work + "/access.raw"), count(work + "/access.out")
print("SAME=%s" % (raw == scrubbed))
print("ALICE=%s" % scrubbed["user_connections"].get("alice"))
print("USERS=%s" % ",".join(scrubbed["users_seen"]))
print("GEO=%s" % scrubbed["user_country"].get("alice"))
if raw != scrubbed:
    print("RAW=" + json.dumps(raw, sort_keys=True))
    print("SCRUBBED=" + json.dumps(scrubbed, sort_keys=True))
PY
)
grep -q '^SAME=True$' <<<"$out" \
    && ok "the exporter derives identical counts from the raw and the scrubbed log" \
    || bad "scrubbing changed a metric: $(tr '\n' ' ' <<<"$out")"
grep -q '^ALICE=4$' <<<"$out" && grep -q '^USERS=alice,carol,john.doe$' <<<"$out" \
    && ok "per-user connections are counted from the scrubbed log (alice: 4 of 4)" \
    || bad "per-user connection counts are wrong after scrubbing: $(tr '\n' ' ' <<<"$out")"
grep -q '^GEO=ip-89.196.4.82$' <<<"$out" \
    && ok "the client address still reaches the country lookup" \
    || bad "the country lookup no longer gets the client address"

# --- traffic counters never come from a log ------------------------------------
# Per-inbound and per-user bytes are read from the stats API on loopback and
# published as snapshots; the access log has no part in them.
grep -q 'xray api statsquery -s 127.0.0.1:10085 -pattern "$_pattern"' "$ENTRY" \
    && grep -q 'for _pattern in user inbound' "$ENTRY" \
    && ok "byte counters are published from the stats API (127.0.0.1:10085)" \
    || bad "the stats snapshots are no longer published from the stats API"
out=$(python3 - "$EXPORTER" "$WORK" <<'PY'
import importlib.util, sys
exporter, work = sys.argv[1], sys.argv[2]
sys.path.insert(0, work)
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
sed -n '/^start_scrubber() {/,/^}/p' "$ENTRY" | grep -q 'sleep 1' \
    && ok "a scrubber is restarted if it dies (a full pipe blocks xray)" \
    || bad "no restart loop around the scrubber"
grep -q '{access: "none", loglevel: "none"}' "$ENTRY" \
    && ok "if the scrubber cannot start, xray logs nothing instead of logging raw" \
    || bad "without the scrubber xray would fall back to writing destinations"

# The pre-scrub check must fire on a raw log and stay quiet on a scrubbed one,
# or every restart would throw the log away.
CHECK=$(grep -o "grep -q '[^']*' \"\$ACCESS_LOG\"" "$ENTRY" | head -1 | sed "s/^grep -q '//; s/' \"\$ACCESS_LOG\"\$//")
if [ -z "$CHECK" ]; then
    bad "could not find the pre-scrub check in the entrypoint"
else
    grep -q "$CHECK" "$WORK/access.raw" && ! grep -q "$CHECK" "$WORK/access.out" \
        && ok "the pre-scrub check matches a raw log and not a scrubbed one" \
        || bad "the pre-scrub check cannot tell a raw log from a scrubbed one"
fi

# --- a line must not wait for a full block --------------------------------------
# The scrubber reads a FIFO that the writer never closes. An awk that reads a
# pipe a block at a time (mawk does, 4 KB) would hold a quiet server's log and
# its per-user counters back by several connections. Run the shipped wrapper
# with one line held in an open FIFO, on the awk installed here and on mawk
# when there is one.
WRAPPER=$(sed -n '/^if awk -W version/,/^fi$/p' "$ENTRY")
one_line() {    # <label> [dir to put first on PATH]
    local dir="$WORK/lag-$1" seen="" scrubber writer
    mkdir -p "$dir"; mkfifo "$dir/raw"
    (
        [ -n "${2:-}" ] && PATH="$2:$PATH"
        eval "$WRAPPER"
        line_awk -v stream=access "$PROG" < "$dir/raw" > "$dir/out"
    ) &
    scrubber=$!
    # The writer keeps the FIFO open, as xray does: no EOF to flush on.
    ( printf '%s\n' '2026/12/09 01:25:49.618644 from 89.196.4.82:20159 accepted tcp:example.org:443 [in -> direct] email: alice@moav'; sleep 5 ) > "$dir/raw" &
    writer=$!
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
        [ -s "$dir/out" ] && { seen=1; break; }
        sleep 0.2
    done
    kill "$writer" "$scrubber" 2>/dev/null; wait "$writer" "$scrubber" 2>/dev/null
    [ -n "$seen" ] && grep -q 'accepted - \[in -> direct\] email: alice@moav$' "$dir/out"
}
if [ -z "$WRAPPER" ]; then
    bad "could not find the line_awk wrapper in the entrypoint"
else
    one_line system \
        && ok "a single line is scrubbed and written at once" \
        || bad "a single line sat in the read buffer; per-user metrics would lag"
    if command -v mawk >/dev/null 2>&1; then
        mkdir -p "$WORK/mawk-bin"; ln -s "$(command -v mawk)" "$WORK/mawk-bin/awk"
        one_line mawk "$WORK/mawk-bin" \
            && ok "under mawk a single line is scrubbed and written at once" \
            || bad "under mawk a single line sat in the read buffer; per-user metrics would lag"
    else
        ok "skipped: mawk is not installed here, so the block-read case cannot be run"
    fi
fi

echo ""
echo "  passed: $pass   failed: $fail"
[ "$fail" -eq 0 ] || exit 1
