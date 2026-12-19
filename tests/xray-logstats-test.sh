#!/bin/bash
# Regression test: the numbers Xray's dashboards show are counted from the
# access log BEFORE it is scrubbed, and none is lost. #297
#
# The scrubbed access log names a user and nothing else, so it cannot say
# which country a connection came from or which site it went to. Those counts
# are taken first, in the xray container, by exporters/xray/logstats.py:
#
#   xray -> FIFO -> logstats.py (count) -> awk (scrub) -> xray-access.log
#                        |
#                        +-> xray-logstats.json -> exporters/xray/main.py
#
# This runs that pipeline as the entrypoint builds it, over one raw log, and
# checks both ends against the raw log itself:
#   * what the exporter serves (per user, per client country, per site) equals
#     what an independent count of the raw lines gives -- nothing lost
#   * what was written (the scrubbed log, the snapshot, the site state) holds
#     no client address and no destination below the k threshold
# and that each count really does come from the field that is about to be
# scrubbed: blank that field first and the count has to break.
#
# Client country uses exporters/lib/geoip.py and sites use
# exporters/lib/sitestats.py, the modules the sing-box exporter uses. geoip is
# replaced here by a table, since CI has no database; the lookup call is the
# same.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENTRY="$ROOT/scripts/xray-entrypoint.sh"
EXPORTER="$ROOT/exporters/xray/main.py"
LOGSTATS="$ROOT/exporters/xray/logstats.py"
pass=0; fail=0
ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }

echo "xray log accounting: counted before the scrub, nothing lost (#297)"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# Seven users behind seven clients in three countries (and one the database
# does not know). One site is reached by five distinct clients, which is the
# default threshold; the other destinations by one or two.
cat > "$WORK/access.raw" <<'LOG'
2026/12/09 01:25:49.618644 from 89.196.4.82:20159 accepted tcp:cdn.popular-site.net:443 [vless-xhttp-reality -> direct] email: alice@moav
2026/12/09 01:25:49.698302 from 89.196.4.82:20161 accepted tcp:www.popular-site.net:443 [vless-xhttp-reality -> direct] email: alice@moav
2026/12/09 01:25:50.100001 from 89.196.4.82:20163 accepted tcp:host.rare-site.org:443 [vless-xhttp-reality -> direct] email: alice@moav
2026/12/09 01:25:51.200002 from 5.160.12.7:49208 accepted tcp:cdn.popular-site.net:443 [vless-xhttp-reality -> direct] email: bob@moav
2026/12/09 01:25:51.300003 from 5.160.12.7:49210 accepted tcp:157.240.196.40:443 [vless-xhttp-reality -> direct] email: bob@moav
2026/12/09 01:25:52.400004 from [2001:db8::7]:5555 accepted tcp:img.popular-site.net:443 [vless-xhttp-reality -> direct] email: carol@moav
2026/12/09 01:25:53.500005 from 185.51.200.2:40100 accepted tcp:popular-site.net:80 [vless-xhttp-reality -> direct] email: dave@moav
2026/12/09 01:25:54.600006 from 91.99.1.1:33000 accepted tcp:cdn.popular-site.net:443 [vless-xhttp-reality -> direct] email: erin@moav
2026/12/09 01:25:55.700007 from 8.8.4.4:41000 accepted tcp:host.rare-site.org:443 [vless-xhttp-reality -> direct] email: frank@moav
2026/12/09 01:25:56.800008 from 203.0.113.9:42000 accepted udp:8.8.8.8:53 [vless-xdns -> direct] email: john.doe@moav
2026/12/09 01:25:57.900009 from tcp:89.196.4.82:20170 accepted tcp:[2a00:1450::200e]:443 [vless-xhttp-reality -> block-ipv6] email: alice@moav
2026/12/09 01:25:58.463837 from 178.176.84.148:51764 rejected  proxy/vless/encoding: invalid request user id: ff10d455-17f3-449c-b188-67812358bb86
2026/12/09 01:26:00.352919 from 127.0.0.1:47866 accepted tcp:127.0.0.1:10085 [api-in -> api]
2026/12/09 01:26:04.000004 localhost got answer: z-m-gateway.facebook.com -> [157.240.196.63] 4ms
LOG

# client address -> country, for the stub and for the independent count below.
cat > "$WORK/countries.tsv" <<'TSV'
89.196.4.82	IR
5.160.12.7	IR
185.51.200.2	IR
91.99.1.1	DE
2001:db8::7	DE
8.8.4.4	US
TSV
mkdir -p "$WORK/stub"
cat > "$WORK/stub/geoip.py" <<PY
TABLE = dict(l.split("\t") for l in open("$WORK/countries.tsv").read().splitlines())
class GeoIPLookup:
    def lookup(self, ip):
        return TABLE.get(ip, "XX")
PY

# Pull the pipeline out of the entrypoint so this tests what actually ships.
PROG=$(python3 - "$ENTRY" <<'PY'
import re, sys
s = open(sys.argv[1]).read()
m = re.search(r"SCRUB_PROG='\n(.*?\n\})'\n", s, re.S)
sys.stdout.write(m.group(1) if m else "")
PY
)
FN=$(sed -n '/^account_and_scrub() {/,/^}/p' "$ENTRY")
if [ -z "$PROG" ] || [ -z "$FN" ]; then
    bad "could not find the scrubber or account_and_scrub in the entrypoint"
    echo "  passed: $pass   failed: $fail"; exit 1
fi
ok "the count-then-scrub pipeline is defined in the shipped entrypoint"
# shellcheck disable=SC2034  # both are read by the function eval'd from the entrypoint
SCRUB_PROG="$PROG"
line_awk() { awk "$@"; }
eval "$FN"

# The settings the entrypoint and compose give the counter, with a one-second
# bucket so the site counters (which only advance on a bucket boundary) can be
# read without waiting an hour.
counter_env() {
    env PYTHONPATH="$WORK/stub:$ROOT/exporters/lib" \
        ENABLE_SITE_ANALYTICS=true SITE_ANALYTICS_MIN_CLIENTS=5 \
        SITE_ANALYTICS_BUCKET_SECONDS=1 XRAY_LOGSTATS_INTERVAL=0.2 \
        SITE_ANALYTICS_STATE="$1/xray-sitestats.json" "${@:2}"
}

# run_pipeline <dir> [filter]: the raw log, optionally through a filter first,
# then the shipped pipeline. Leaves <dir>/xray-access.log and the snapshots.
run_pipeline() {
    local dir="$1" filter="${2:-cat}"
    mkdir -p "$dir"
    export -f account_and_scrub line_awk
    export LOGSTATS SCRUB_PROG
    # The input stays open across a bucket boundary, as a running xray's does.
    ( $filter < "$WORK/access.raw"; sleep 1.3 ) \
        | counter_env "$dir" bash -c 'account_and_scrub "$1"' _ "$dir/xray-logstats.json" \
        > "$dir/xray-access.log" 2>"$dir/stderr"
}

# metrics_for <dir>: what the exporter serves from that directory's snapshots,
# through its real HTTP handler.
metrics_for() {
    XRAY_STATE_DIR="$1" python3 - "$EXPORTER" <<'PY'
import importlib.util, sys, threading, urllib.request
from http.server import HTTPServer
spec = importlib.util.spec_from_file_location("xray_exporter", sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
m.read_logstats()
srv = HTTPServer(("127.0.0.1", 0), m.MetricsHandler)
threading.Thread(target=srv.serve_forever, daemon=True).start()
print(urllib.request.urlopen("http://127.0.0.1:%d/metrics" % srv.server_port, timeout=5).read().decode())
srv.shutdown()
PY
}
# The log-derived series, sorted, one per line. moav_site_clients is left to
# its own check below: it is a gauge of the LAST bucket, so with the
# one-second buckets used here a second, empty bucket may already have closed.
derived() {
    grep -E '^(xray_user_connections|xray_connections_by_country|xray_active_users_by_country|xray_user_active|moav_site_connections_total)\{' \
        | sort
}

# --- what the raw log implies ---------------------------------------------------
# Counted here independently, with awk over the raw lines: a user's connection
# is an "accepted" line that names them. The site that clears the threshold is
# worked out from the distinct clients per site, not assumed.
awk -v table="$WORK/countries.tsv" '
BEGIN { while ((getline l < table) > 0) { split(l, f, "\t"); cc[f[1]] = f[2] } }
/ accepted / && /email: [^ ]+@moav/ {
    user = $0; sub(/.*email: /, "", user); sub(/@moav.*/, "", user)
    client = $4; sub(/^(tcp|udp):/, "", client)
    if (client ~ /^\[/) { sub(/^\[/, "", client); sub(/\].*/, "", client) } else sub(/:[0-9]+$/, "", client)
    dest = $6; sub(/^(tcp|udp):/, "", dest)
    if (dest ~ /^\[/) { sub(/^\[/, "", dest); sub(/\].*/, "", dest) } else sub(/:[0-9]+$/, "", dest)
    country = (client in cc) ? cc[client] : "XX"
    # registrable name: the last two labels of a hostname, nothing for an IP
    site = "other"
    if (dest !~ /:/ && dest !~ /^[0-9.]+$/ && (n = split(dest, lab, ".")) >= 2) site = lab[n-1] "." lab[n]
    users[user]++; countries[country]++; ucountry[user] = country
    conns[site]++; if (!((site, client) in seenc)) { seenc[site, client] = 1; clients[site]++ }
    total++
}
END {
    for (u in users) { printf "xray_user_connections{user=\"%s\"} %d\n", u, users[u]
                       printf "xray_user_active{user=\"%s\"} 1\n", u; active[ucountry[u]]++ }
    for (c in countries) printf "xray_connections_by_country{country=\"%s\"} %d\n", c, countries[c]
    for (c in active)    printf "xray_active_users_by_country{country=\"%s\"} %d\n", c, active[c]
    for (s in conns) {
        if (s != "other" && clients[s] >= 5) {
            printf "moav_site_connections_total{site=\"%s\"} %d\n", s, conns[s]
            printf "moav_site_clients{site=\"%s\"} %d\n", s, clients[s]
        } else other += conns[s]
    }
    if (other) printf "moav_site_connections_total{site=\"other\"} %d\n", other
    printf "TOTAL %d\n", total > "/dev/stderr"
}' "$WORK/access.raw" 2>"$WORK/total" | sort > "$WORK/expected.all"
grep -v '^moav_site_clients' "$WORK/expected.all" > "$WORK/expected"
TOTAL=$(awk '{print $2}' "$WORK/total")
[ "$TOTAL" -eq 11 ] && [ "$(wc -l < "$WORK/expected")" -gt 20 ] \
    && ok "the raw log holds 11 user connections to count (the reference is built from it)" \
    || bad "the reference count of the raw log looks wrong: total=$TOTAL"

# --- the shipped pipeline, in the shipped order ----------------------------------
run_pipeline "$WORK/vol"
metrics_for "$WORK/vol" > "$WORK/metrics" 2>"$WORK/metrics.err"
derived < "$WORK/metrics" > "$WORK/actual"

if diff "$WORK/expected" "$WORK/actual" > "$WORK/diff"; then
    ok "per-user, per-country and per-site counts equal the raw log's, series for series ($(wc -l < "$WORK/actual" | tr -d ' ') series)"
else
    bad "a count differs from the raw log: $(tr '\n' ' ' < "$WORK/diff")"
fi
for want in 'xray_user_connections{user="alice"} 4' 'xray_user_connections{user="john.doe"} 1' \
            'xray_connections_by_country{country="IR"} 7' 'xray_connections_by_country{country="DE"} 2' \
            'xray_connections_by_country{country="XX"} 1' 'xray_active_users_by_country{country="IR"} 3' \
            'moav_site_connections_total{site="popular-site.net"} 6' \
            'moav_site_connections_total{site="other"} 5' 'xray_total_connections 11' 'xray_total_users 7' \
            'xray_active_users 7'; do
    grep -qxF "$want" "$WORK/metrics" || { bad "expected series missing: $want"; want=""; break; }
done
[ -n "$want" ] && ok "the values are the ones the fixture was written to give (alice 4, IR 7, the popular site 6)"

# Distinct clients per named site, with the roll driven by hand so exactly one
# bucket closes (the counter rolls on the real clock itself; see the boundary
# case below, so this one starts on it and rolls an hour ahead). The client is the address, port and notation aside: alice's
# three source ports and her "tcp:" line are one client.
out=$(counter_env "$WORK/clients" env PYTHONPATH="$WORK/stub:$ROOT/exporters/lib:$ROOT/exporters/xray" \
      SITE_ANALYTICS_BUCKET_SECONDS=3600 python3 - "$WORK/access.raw" <<'PY'
import sys, time
import logstats, sitestats
from geoip import GeoIPLookup
site = sitestats.SiteStats()
st = logstats.LogStats(geoip=GeoIPLookup(), site_stats=site)
for l in open(sys.argv[1]):
    st.account(l)
print("BEFORE_ROLL=%d" % len([l for l in site.render() if not l.startswith("#")]))
site.maybe_roll(now=time.time() + 3601)
print("\n".join(l for l in site.render() if l.startswith("moav_site_clients{")))
PY
)
grep -qx 'BEFORE_ROLL=0' <<<"$out" \
    && ok "nothing about sites is exposed before a bucket has closed" \
    || bad "site counters are exposed mid-bucket: $(tr '\n' ' ' <<<"$out")"
[ "$(grep '^moav_site_clients' <<<"$out")" = "$(grep '^moav_site_clients' "$WORK/expected.all")" ] \
    && grep -qxF 'moav_site_clients{site="popular-site.net"} 5' <<<"$out" \
    && ok "distinct clients per named site equal the raw log's (5, across ports and notations)" \
    || bad "the per-site client count differs from the raw log: $(tr '\n' ' ' <<<"$out")"

# A connection that arrives after a bucket boundary belongs to the NEW bucket.
# The old one was still open in memory (it is only rolled on the publish tick),
# holding one lone client of the site; the two clients that follow must not be
# counted into it. Rolled on arrival: the site is named with exactly its two
# new clients, and the lone one stays under "other". Without the roll the
# three are one bucket and the lone client is named along with them.
out=$(counter_env "$WORK/boundary" env PYTHONPATH="$WORK/stub:$ROOT/exporters/lib:$ROOT/exporters/xray" \
      SITE_ANALYTICS_BUCKET_SECONDS=3600 SITE_ANALYTICS_MIN_CLIENTS=2 python3 - <<'PY'
import time
import logstats, sitestats
from geoip import GeoIPLookup
site = sitestats.SiteStats(now=time.time() - 7200)
site.record("203.0.113.1", "pop.example-site.net", 0, 0, new_conn=True)    # the old bucket
st = logstats.LogStats(geoip=GeoIPLookup(), site_stats=site)
for ip in ("89.196.4.82", "91.99.1.1"):
    st.account("2026/12/09 01:25:49.6 from %s:1 accepted tcp:pop.example-site.net:443 "
               "[in -> out] email: u@moav" % ip)
site.maybe_roll(now=time.time() + 3601)
print("\n".join(l for l in site.render() if l.startswith("moav_site_connections_total{")))
PY
)
grep -qxF 'moav_site_connections_total{site="example-site.net"} 2' <<<"$out" \
    && grep -qxF 'moav_site_connections_total{site="other"} 1' <<<"$out" \
    && ok "a connection past a bucket boundary is counted in the new bucket, not the one that just ended" \
    || bad "a connection is attributed to the bucket that ended before it: $(tr '\n' ' ' <<<"$out")"

sum_of() { grep -E "^$1\{" "$WORK/metrics" | awk '{s += $NF} END {print s + 0}'; }
[ "$(sum_of xray_user_connections)" -eq "$TOTAL" ] \
    && [ "$(sum_of xray_connections_by_country)" -eq "$TOTAL" ] \
    && [ "$(sum_of moav_site_connections_total)" -eq "$TOTAL" ] \
    && ok "each of the three adds up to the $TOTAL connections in the raw log: none is lost" \
    || bad "a counter does not add up to the raw log's $TOTAL connections"

grep -q 'country="DE"} 2' "$WORK/actual" \
    && ok "an IPv6 client and a 'tcp:'-prefixed client are resolved to a country like any other" \
    || bad "a client notation is not resolved (IPv6 or the tcp: prefix)"
! grep -q 'rare-site' "$WORK/metrics" && ! grep -q 'site="157' "$WORK/metrics" \
    && ok "a site below the threshold, or a bare IP, is counted under 'other' and never named" \
    || bad "a destination reached by fewer than 5 clients is named in the metrics"
! grep -q 'moav_site_traffic_bytes_total' "$WORK/metrics" \
    && ok "no byte series is invented for sites (xray's log has connections, not bytes)" \
    || bad "a per-site byte series is emitted with nothing behind it"

# --- what was written -----------------------------------------------------------
[ "$(wc -l < "$WORK/vol/xray-access.log")" -eq "$(wc -l < "$WORK/access.raw")" ] \
    && ok "every line still reaches the access log (counting drops none)" \
    || bad "lines went missing between the counter and the log"
leaked=""
for f in xray-access.log xray-logstats.json xray-sitestats.json; do
    for secret in 89.196.4.82 5.160.12.7 185.51.200.2 91.99.1.1 2001:db8::7 8.8.4.4 203.0.113.9 178.176.84.148 \
                  rare-site cdn.popular www.popular img.popular 157.240.196 2a00:1450 facebook 8.8.8.8; do
        grep -qF "$secret" "$WORK/vol/$f" 2>/dev/null && leaked="$leaked $f:$secret"
    done
done
[ -z "$leaked" ] && [ -s "$WORK/vol/xray-sitestats.json" ] \
    && ok "no client address and no unnamed destination is in the log, the snapshot or the site state" \
    || bad "written to the volume:$leaked"
grep 'email: ' "$WORK/vol/xray-access.log" \
    | grep -qvE '^[0-9/]+ [0-9:.]+ from - accepted - \[[^]]+\] email: [^ ]+@moav$' \
    && bad "a user line in the access log carries more than the user and the route" \
    || ok "every user line in the access log reads 'from - accepted -'"
out=$(python3 - "$WORK/vol/xray-logstats.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
print("KEYS=%s" % ",".join(sorted(d)))
# A user may appear as a count and in the active list, never next to a country.
flat = json.dumps({k: v for k, v in d.items() if k not in ("user_connections", "active_users")})
print("USER_OUTSIDE=%s" % any(u in flat for u in d["user_connections"]))
print("COUNTRY_KEYS=%s" % ",".join(sorted(d["country_connections"])))
PY
)
grep -qx 'KEYS=active_users,active_users_by_country,country_connections,epoch,previous,site_metrics,user_connections,version,written' <<<"$out" \
    && grep -qx 'USER_OUTSIDE=False' <<<"$out" && grep -qx 'COUNTRY_KEYS=DE,IR,US,XX' <<<"$out" \
    && ok "the snapshot holds totals only: users with a count, countries with a count, no pair of the two" \
    || bad "the snapshot holds more than aggregates: $(tr '\n' ' ' <<<"$out")"
! grep -q '^[0-9]\{4\}/' "$WORK/vol/stderr" && ! grep -qE 'accepted|@moav' "$WORK/vol/stderr" \
    && ok "the counter writes no log line to its own stderr (the container console)" \
    || bad "the counter echoed a raw line to stderr: $(head -1 "$WORK/vol/stderr")"

# --- the order is load-bearing ---------------------------------------------------
# Each count comes from a field the scrubber is about to blank. Blank it BEFORE
# the counter instead and that count has to break -- otherwise the comparison
# above could not tell a pipeline that counts first from one that does not.
scrub_first() { awk -v stream=access "$PROG"; }
run_pipeline "$WORK/m-order" scrub_first
metrics_for "$WORK/m-order" 2>/dev/null | derived > "$WORK/m-order/actual"
if diff -q "$WORK/expected" "$WORK/m-order/actual" >/dev/null; then
    bad "scrubbing before counting gave the same numbers: the test cannot see the order"
else
    grep -q 'xray_connections_by_country{country="XX"} 11' "$WORK/m-order/actual" \
        && ! grep -q 'popular-site' "$WORK/m-order/actual" \
        && ok "mutation: scrub first, count second -> every country is XX and no site is named (caught)" \
        || bad "scrub-then-count broke in an unexpected way: $(tr '\n' ' ' < "$WORK/m-order/actual")"
fi

mutation() {    # <label> <sed expression> <series that must break> <series that must hold>
    local dir="$WORK/m-$1"
    # shellcheck disable=SC2317  # called through run_pipeline
    drop_field() { sed -E "$MUT"; }
    MUT="$2" run_pipeline "$dir" drop_field
    metrics_for "$dir" 2>/dev/null | derived > "$dir/actual"
    local broke held
    broke=$(diff <(grep "^$3" "$WORK/expected") <(grep "^$3" "$dir/actual") >/dev/null && echo no || echo yes)
    held=$(diff <(grep "^$4" "$WORK/expected") <(grep "^$4" "$dir/actual") >/dev/null && echo yes || echo no)
    [ "$broke" = yes ] && [ "$held" = yes ]
}
export MUT=""
mutation client 's/ from [^ ]+ / from - /' xray_connections_by_country xray_user_connections \
    && ok "mutation: client blanked before the counter -> the country counts break, the user counts hold" \
    || bad "blanking the client before the counter did not break the country counts"
mutation dest 's/ accepted [^ ]+ / accepted - /' moav_site_connections_total xray_connections_by_country \
    && ok "mutation: destination blanked before the counter -> the site counts break, the country counts hold" \
    || bad "blanking the destination before the counter did not break the site counts"
mutation user 's/ email: .*$//' xray_user_connections moav_site_folded_nothing_ \
    && ok "mutation: user blanked before the counter -> the user counts break" \
    || bad "blanking the user before the counter did not break the user counts"

# --- a restart of xray loses nothing ---------------------------------------------
# The exporter advances its series by the difference between two readings and
# the counter starts from zero each time. What the old counter saw after the
# exporter's last reading rides along in the new one's snapshot ("previous").
out=$(PYTHONPATH="$WORK/stub:$ROOT/exporters/lib:$ROOT/exporters/xray" XRAY_STATE_DIR="$WORK/restart" \
      python3 - "$EXPORTER" "$WORK/access.raw" "$WORK/restart" <<'PY'
import importlib.util, os, sys, time
import logstats
from geoip import GeoIPLookup
exporter, raw, vol = sys.argv[1:4]
os.makedirs(vol)
snap = os.path.join(vol, "xray-logstats.json")
spec = importlib.util.spec_from_file_location("xray_exporter", exporter)
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
lines = [l for l in open(raw) if "email:" in l]            # 11 user connections

first = logstats.LogStats(geoip=GeoIPLookup())
for l in lines[:4]: first.account(l)
first.publish(snap); m.read_logstats()
print("AFTER_FIRST=%d" % sum(m.user_connections.values()))
for l in lines[4:9]: first.account(l)
first.publish(snap)                                         # the exporter does not look

second = logstats.LogStats(geoip=GeoIPLookup())             # xray restarted
second.carry(snap)
for l in lines[9:]: second.account(l)
second.publish(snap); m.read_logstats()
print("AFTER_RESTART=%d" % sum(m.user_connections.values()))
print("COUNTRIES=%d" % sum(m.country_connections.values()))
print("ALICE=%d" % m.user_connections["alice"])
m.read_logstats(); m.read_logstats()                        # reading again adds nothing
print("REREAD=%d" % sum(m.user_connections.values()))

# A snapshot nobody refreshes says nothing about who is active now.
print("ACTIVE_FRESH=%d" % len(m.active_users))
m.read_logstats(now=time.time() + 600)
print("ACTIVE_STALE=%d/%d" % (len(m.active_users), len(m.active_users_by_country)))
print("TOTAL_STALE=%d" % sum(m.user_connections.values()))
PY
)
grep -qx 'AFTER_FIRST=4' <<<"$out" && grep -qx 'AFTER_RESTART=11' <<<"$out" \
    && grep -qx 'COUNTRIES=11' <<<"$out" && grep -qx 'ALICE=4' <<<"$out" \
    && ok "connections counted between the exporter's last reading and an xray restart are kept (11 of 11)" \
    || bad "a restart of xray lost counts: $(tr '\n' ' ' <<<"$out")"
grep -qx 'REREAD=11' <<<"$out" \
    && ok "reading the same snapshot again adds nothing" \
    || bad "the exporter recounts a snapshot it has already read: $(tr '\n' ' ' <<<"$out")"
grep -qx 'ACTIVE_FRESH=2' <<<"$out" && grep -qx 'ACTIVE_STALE=0/0' <<<"$out" && grep -qx 'TOTAL_STALE=11' <<<"$out" \
    && ok "a snapshot that stopped being refreshed shows no active users, and keeps the totals" \
    || bad "a stale snapshot still reports active users: $(tr '\n' ' ' <<<"$out")"

# --- the same shapes as sing-box --------------------------------------------------
# Both exporters feed the same dashboards; a log-derived xray series has a
# sing-box twin with the same name after the prefix and the same labels, and
# the site series are the very ones sitestats.py renders for sing-box.
out=$(python3 - "$EXPORTER" "$ROOT/exporters/singbox/main.py" "$WORK/metrics" <<'PY'
import re, sys
xray, sb, served = (open(p).read() for p in sys.argv[1:4])
def shapes(src, prefix):
    out = {}
    for name, labels in re.findall(r"f'(%s_[a-z_]+)(?:\{\{(.*?)\}\})? " % prefix, src):
        out[name[len(prefix) + 1:]] = tuple(sorted(re.findall(r'(\w+)="', labels)))
    return out
x, s = shapes(xray, "xray"), shapes(sb, "singbox")
twins = ["active_users", "total_users", "total_connections", "user_connections",
         "user_active", "connections_by_country", "active_users_by_country"]
print("MISMATCH=%s" % ([t for t in twins if t not in x or x.get(t) != s.get(t)] or "none"))
site = sorted(set(re.findall(r"^(moav_site_[a-z_]+)", served, re.M)))
print("SITE=%s" % ",".join(site))
print("SITE_LABELS=%s" % ",".join(sorted(set(re.findall(r"^moav_site_[a-z_]+\{(\w+)=", served, re.M)))))
PY
)
grep -qx 'MISMATCH=none' <<<"$out" \
    && ok "each log-derived xray series has a sing-box twin with the same name and labels" \
    || bad "an xray series differs from its sing-box twin: $(grep '^MISMATCH' <<<"$out")"
grep -qE '^SITE=(moav_site_clients,)?moav_site_connections_total,moav_site_folded_clients_max,moav_site_folded_sites$' <<<"$out" \
    && grep -qx 'SITE_LABELS=site' <<<"$out" \
    && grep -q 'import sitestats' "$LOGSTATS" && grep -q 'from geoip import GeoIPLookup' "$LOGSTATS" \
    && ok "site series are sitestats.py's own (moav_site_*, label 'site'); country comes from geoip.py" \
    || bad "the site series are not the shared module's: $(tr '\n' ' ' <<<"$out")"

# --- the image and compose give the counter what it needs -------------------------
DF="$ROOT/dockerfiles/Dockerfile.xray"; C="$ROOT/docker-compose.yml"
grep -qE 'apk add .*python3 py3-maxminddb' "$DF" \
    && grep -q 'COPY exporters/xray/logstats.py exporters/lib/geoip.py exporters/lib/sitestats.py /app/' "$DF" \
    && ok "the xray image carries python, maxminddb, the counter and the two shared modules" \
    || bad "the xray image cannot run the counter"
xray_block=$(awk '/^  xray:$/{f=1; next} f && /^  [a-z0-9_-]+:$/{f=0} f' "$C")
grep -q 'moav_geoip:/geoip:ro' <<<"$xray_block" \
    && grep -q 'ENABLE_SITE_ANALYTICS=${ENABLE_SITE_ANALYTICS:-false}' <<<"$xray_block" \
    && grep -q 'SITE_ANALYTICS_MIN_CLIENTS=${SITE_ANALYTICS_MIN_CLIENTS:-5}' <<<"$xray_block" \
    && ok "xray mounts the GeoIP database read-only and gets the site-analytics settings (off by default)" \
    || bad "the xray service lacks the GeoIP mount or the site-analytics settings"
exp_block=$(awk '/^  xray-exporter:$/{f=1; next} f && /^  [a-z0-9_-]+:$/{f=0} f' "$C")
! grep -q 'geoip' <<<"$exp_block" && ! grep -qE 'geoip|maxminddb' "$ROOT/exporters/xray/Dockerfile" \
    && ok "the xray exporter has no GeoIP database any more: it never sees an address" \
    || bad "the xray exporter still carries GeoIP"

echo ""
echo "  passed: $pass   failed: $fail"
[ "$fail" -eq 0 ] || exit 1
