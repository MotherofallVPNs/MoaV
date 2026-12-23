#!/bin/bash
# Regression test: the Snowflake dashboard is fed by a hybrid of two sources.
#
# 1. The proxy's own /internal/metrics endpoint (enabled with -metrics) is
#    authoritative for per-country connections and connection failures:
#      tor_snowflake_proxy_connections_total{country}
#      tor_snowflake_proxy_connection_timeouts_total
#      tor_snowflake_proxy_traffic_inbound_bytes_total   (live throughput only)
#      tor_snowflake_proxy_traffic_outbound_bytes_total
#    But its byte/connection counters are IN-MEMORY and reset to zero on every
#    proxy restart -- so a proxy that relayed tens of GB reads near-zero right
#    after a routine restart. Summing them for a lifetime total is wrong.
#
# 2. snowflake-exporter parses the proxy's PERSISTENT summary log (a named
#    volume that survives container recreation) into monotonic counters that
#    survive restarts, and owns the cumulative panels:
#      moav_snowflake_relayed_bytes_total{direction}     (already BYTES)
#      moav_snowflake_completed_connections_total
#
# Two live-measured traps this pins:
#  - connections_total is a CounterVec: with no observations it emits NOTHING,
#    so the per-country panel looks absent until a real connection completes.
#  - the NATIVE traffic counters are KILOBYTES despite the *_bytes_total name,
#    and upstream's kilobyte is 1000 bytes (formatTraffic divides by 1000), so
#    the live-throughput panels must multiply by 1000. Multiplying by 1024 read
#    2.4% high. The exporter already emits bytes, so its panels must NOT scale.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DASH="$ROOT/configs/monitoring/grafana/provisioning/dashboards/snowflake.json"
COMPOSE="$ROOT/docker-compose.yml"
PROM="$ROOT/configs/monitoring/prometheus.yml"
ENTRY="$ROOT/scripts/snowflake-entrypoint.sh"
EXP="$ROOT/exporters/snowflake"
pass=0; fail=0
ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }

echo "snowflake: native per-country/failures + log-based cumulative exporter"

# --- the cumulative exporter exists and is wired -----------------------------
[ -f "$EXP/main.py" ] && [ -f "$EXP/Dockerfile" ] \
    && ok "exporters/snowflake exists (main.py + Dockerfile)" \
    || bad "exporters/snowflake is missing — cumulative totals have no source"
grep -q 'snowflake-exporter:' "$COMPOSE" \
    && ok "docker-compose defines the snowflake-exporter service" \
    || bad "no snowflake-exporter service in compose"
grep -q 'moav_snowflake_logs:/var/log/snowflake:ro' "$COMPOSE" \
    && ok "exporter mounts the persistent snowflake log read-only" \
    || bad "exporter does not mount moav_snowflake_logs — nothing to parse"
grep -q "targets: \['snowflake-exporter:9105'\]" "$PROM" \
    && ok "prometheus scrapes snowflake-exporter:9105" \
    || bad "prometheus does not scrape the cumulative exporter"

# --- the proxy's own endpoint is still wired (per-country + failures) ---------
grep -q '/internal/metrics' "$PROM" \
    && ok "prometheus scrapes /internal/metrics" \
    || bad "the native metrics path is not in the scrape config"
# snowflake runs network_mode: host, so it has no service DNS name on moav_net.
grep -q "targets: \['host.docker.internal:9998'\]" "$PROM" \
    && ok "the native target uses the host gateway (snowflake is network_mode: host)" \
    || bad "the native target is not host.docker.internal — a service name will not resolve"
grep -q '\-metrics' "$ENTRY" \
    && ok "the entrypoint enables -metrics" \
    || bad "the proxy is started without -metrics, so nothing is exposed"
# network_mode: host means -metrics-address 0.0.0.0 publishes the endpoint on the
# PUBLIC IP (an unauthenticated informative responder). It must bind the docker
# bridge gateway / loopback instead, never 0.0.0.0.
grep -vE '^\s*#' "$ENTRY" | grep -q 'metrics-address 0.0.0.0' \
    && bad "metrics bind 0.0.0.0 -- leaks /internal/metrics on the public IP (network_mode: host)" \
    || ok "metrics do not bind 0.0.0.0 (no public-IP leak)"
grep -q 'geoipdb' "$ENTRY" \
    && ok "the entrypoint passes the geoip db (no country label without it)" \
    || bad "no -geoipdb: connections_total would carry country=\"\" forever"

# --- dashboard: cumulative panels use the exporter, live panels use native ----
python3 - "$DASH" <<'PY' > /tmp/sfdash.$$ 2>/dev/null
import json, sys
d = json.load(open(sys.argv[1]))
def panels(ps):
    for p in ps:
        yield p
        for c in p.get("panels", []):
            yield c
for p in panels(d["panels"]):
    f = p.get("fieldConfig", {}).get("defaults", {})
    print("|".join([p.get("type",""), p.get("title",""),
                    " ".join(t.get("expr","") for t in p.get("targets", [])),
                    str(f.get("unit")), str(f.get("min"))]))
PY
dash=/tmp/sfdash.$$
trap 'rm -f "$dash"' EXIT

while IFS='|' read -r type title expr unit min; do
    # A cumulative/lifetime byte-or-connection panel must NOT read the resetting
    # native counters -- those totals come from the exporter now. Live per-hour
    # and rate panels legitimately use the native counter (increase() handles the
    # reset within the window); the tell for the FORBIDDEN case is a range-scoped
    # reduction ($__range) or max_over_time() of a native total.
    case "$expr" in
        *'increase(tor_snowflake_proxy_traffic'*'[$__range]'*|*'max_over_time(tor_snowflake_proxy_connections_total'*)
            case "$title" in
                # per-country + success-rate legitimately reduce the native
                # counter across a range; they are not cumulative-total panels.
                *Country*|*Countries*|*Success*) : ;;
                *) bad "'$title' builds a cumulative total from the resetting native counter" ;;
            esac ;;
    esac
    # NATIVE traffic counters are decimal KB: any panel using them must *1000.
    case "$expr" in
        *traffic_inbound*|*traffic_outbound*)
            case "$expr" in
                *1024*) bad "'$title' scales native KB by 1024 — upstream's KB is 1000 bytes (2.4% high)" ;;
                *'* 1000'*) ok "'$title' scales native KB to bytes (x1000)" ;;
                *)      bad "'$title' uses a native traffic counter without *1000 — off by 1000x" ;;
            esac ;;
    esac
    # The exporter already emits BYTES (both the _total counter and the _window
    # gauge): its panels must NOT scale.
    case "$expr" in
        *moav_snowflake_relayed_bytes*)
            case "$expr" in
                *1024*|*'* 1000'*) bad "'$title' scales the exporter's byte counter — 1000x too high" ;;
                *)      ok "'$title' uses the exporter's byte counter as-is" ;;
            esac ;;
    esac
    # Bytes are shown in the proxy's own decimal units, so a panel and the log agree.
    case "$expr" in
        *traffic_inbound*|*traffic_outbound*|*moav_snowflake_relayed_bytes*)
            case "$unit" in
                decbytes|Bps) ok "'$title' displays decimal units ($unit)" ;;
                *) bad "'$title' displays '$unit' — binary units disagree with the proxy log" ;;
            esac ;;
    esac
done < "$dash"

# --- the panels #183 actually asked for --------------------------------------
grep -q 'by (country)' "$dash" \
    && ok "a per-country panel exists" \
    || bad "no per-country panel — the headline ask of #183"
grep -q 'connection_timeouts_total' "$dash" \
    && ok "failed connections are surfaced" \
    || bad "connection_timeouts_total is exposed but not shown anywhere"
grep -q 'moav_snowflake_completed_connections_total' "$dash" \
    && ok "the People/Connections panels use the cumulative exporter counter" \
    || bad "no panel reads the cumulative connection counter"
# The "last N days" panels must read the log-window gauge, not increase() over
# the backfilled counter (which is flat, so increase() reads 0 -- the bug).
grep -q 'moav_snowflake_relayed_bytes_window' "$dash" \
    && ok "the windowed panels use the exporter's log-timestamp window gauge" \
    || bad "a 'last N days' panel still uses increase() over the flat backfilled counter (reads 0)"
grep -q 'increase(moav_snowflake_relayed_bytes_total' "$dash" \
    && bad "increase() over the backfilled cumulative byte counter reads 0 -- use the window gauge" \
    || ok "no panel does increase() over the flat cumulative byte counter"

# --- exporter parsing unit test ----------------------------------------------
python3 - "$EXP" <<'PY'
import sys, importlib.util
spec = importlib.util.spec_from_file_location("sfexp", sys.argv[1] + "/main.py")
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
# reset shared state, feed sample summary lines (KB=1000, as upstream)
for k in ("connections","inbound_bytes","outbound_bytes","windows"):
    m.state[k] = 0
lines = [
  "2026/08/26 16:37:41 In the last 1m30s, there were 3 completed successful connections. Traffic Relayed ↓ 8667 KB (0.00 KB/s), ↑ 512 KB (0.00 KB/s).",
  "2026/08/26 16:39:11 In the last 1m30s, there were 0 completed successful connections. Traffic Relayed ↓ 0 KB (0.00 KB/s), ↑ 0 KB (0.00 KB/s).",
  "2026/08/26 16:40:41 In the last 1m30s, there were 2 completed successful connections. Traffic Relayed ↓ 1.5 MB (0.00 KB/s), ↑ 256 KB (0.00 KB/s).",
  "2026/08/26 16:41:00 some unrelated proxy log line that is not a summary",
]
for ln in lines:
    m.parse_line(ln)
exp_conn = 5
exp_in = 8667*1000 + int(1.5*1000*1000)
exp_out = (512+256)*1000
assert m.state["connections"] == exp_conn, ("connections", m.state["connections"], exp_conn)
assert m.state["inbound_bytes"] == exp_in, ("inbound", m.state["inbound_bytes"], exp_in)
assert m.state["outbound_bytes"] == exp_out, ("outbound", m.state["outbound_bytes"], exp_out)
assert m.state["windows"] == 3, ("windows", m.state["windows"])   # the non-summary line ignored

# trailing-window rollups computed from the log's own timestamps
import datetime
now = datetime.datetime(2026, 8, 26, 20, 0, 0)
def L(dt, c, dn, up):
    return "%s In the last 1m30s, there were %d completed successful connections. Traffic Relayed ↓ %d KB (0 KB/s), ↑ %d KB (0 KB/s)." % (
        dt.strftime("%Y/%m/%d %H:%M:%S"), c, dn, up)
wlines = [
    L(now - datetime.timedelta(minutes=30), 5, 1000, 100),   # inside every window
    L(now - datetime.timedelta(hours=2),    3,  500,  50),   # 24h, 7d, 14d
    L(now - datetime.timedelta(days=10),    7, 2000, 200),   # 14d only
    L(now - datetime.timedelta(days=20),    9, 9999, 999),   # outside all windows
]
wb, wc = m.compute_windows("\n".join(wlines), now)
assert (wc["1h"], wc["24h"], wc["7d"], wc["14d"]) == (5, 8, 8, 15), wc
assert wb[("inbound", "1h")] == 1000 * 1000, wb[("inbound", "1h")]
assert wb[("inbound", "14d")] == (1000 + 500 + 2000) * 1000, wb[("inbound", "14d")]
assert wb[("outbound", "14d")] == (100 + 50 + 200) * 1000, wb[("outbound", "14d")]
# an IEC spelling, should upstream ever emit one, stays binary
assert m._to_bytes("2", "KiB") == 2048 and m._to_bytes("2", "KB") == 2000
print("PARSE_OK")
PY
if [ $? -eq 0 ]; then ok "exporter parses connections + KB/MB traffic as decimal, ignores non-summary lines"
else bad "exporter parse logic is wrong"; fi

# --- state written with KB=1024 is rescaled once, and only once ----------------
# The lifetime totals live in a state file. A file from before the fix holds
# n*1024 per log KB; resuming it unchanged would keep the old 2.4% forever, and
# rescaling it on every start would shrink the total each restart.
python3 - "$EXP" <<'PY'
import sys, importlib.util, json, os, tempfile
spec = importlib.util.spec_from_file_location("sfexp", sys.argv[1] + "/main.py")
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
m.print = lambda *a, **k: None
tmp = tempfile.mkdtemp()
m.STATE_FILE = os.path.join(tmp, "state.json")
legacy = {"offset": 4242, "inode": 7, "connections": 1637, "windows": 900, "last_summary": 1,
          "inbound_bytes": 215236418 * 1024, "outbound_bytes": 19915226 * 1024}
json.dump(legacy, open(m.STATE_FILE, "w"))
m.load_state()
assert m.state["inbound_bytes"] == 215236418 * 1000, m.state["inbound_bytes"]
assert m.state["outbound_bytes"] == 19915226 * 1000, m.state["outbound_bytes"]
assert m.state["connections"] == 1637 and m.state["offset"] == 4242      # nothing else moves
saved = json.load(open(m.STATE_FILE))
assert saved["byte_base"] == 1000 and saved["inbound_bytes"] == 215236418 * 1000, saved
m.load_state()                                                            # second start: no-op
assert m.state["inbound_bytes"] == 215236418 * 1000, "rescaled twice"
# a fresh install has no state file and must not be scaled at all
os.remove(m.STATE_FILE)
for k in ("inbound_bytes", "outbound_bytes"):
    m.state[k] = 0
m.parse_line("2026/08/26 16:37:41 In the last 1m30s, there were 1 completed successful connections. Traffic Relayed ↓ 10 KB (0.00 KB/s), ↑ 1 KB (0.00 KB/s).")
m.save_state(); m.load_state()
assert m.state["inbound_bytes"] == 10000, m.state["inbound_bytes"]
import shutil; shutil.rmtree(tmp)
PY
if [ $? -eq 0 ]; then ok "a pre-fix state file is rescaled KB=1024 -> 1000 exactly once"
else bad "legacy state is not rescaled (or is rescaled on every start)"; fi

# --- version pin -------------------------------------------------------------
# The compose default is only a default: an installed .env pins the old value and
# wins, which is why a rebuild produced 2.11.0 again on a live server.
want=$(grep -oE '^SNOWFLAKE_VERSION=.*' "$ROOT/.env.example" | cut -d= -f2)
grep -q "SNOWFLAKE_VERSION:-$want" "$COMPOSE" \
    && ok "compose default and .env.example agree on $want" \
    || bad "compose default disagrees with .env.example ($want) — installs would differ"

echo ""
echo "  passed: $pass   failed: $fail"
[ "$fail" -eq 0 ] || exit 1
