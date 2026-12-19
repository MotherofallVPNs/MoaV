#!/bin/bash
# Behavioural gate: run the dashboards' own queries through the REAL PromQL
# engine (promtool, pinned to .env.example) on synthetic series.
#
# The static checks cannot tell a right query from a plausible one. Two scenarios:
#  1. Snowflake per-country. Wrong twice: increase() missed every country's first
#     connection, then max_over_time() ignored the time picker. Has both traps
#     plus a proxy restart and a failed scrape at the edge of the range.
#  2. Traffic totals. The Research totals must equal the per-protocol dashboards'
#     tiles on the same data, across an engine restart, with Snowflake's
#     1000-byte units scaled once.
#
# Downloads promtool once (cached). In CI a download failure is fatal; run
# locally without network it SKIPs (tests/dashboard-timerange-test.sh still runs).
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DASHDIR="$ROOT/configs/monitoring/grafana/provisioning/dashboards"
DASH="$DASHDIR/snowflake.json"
pass=0; fail=0
ok()   { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }
skip() { printf '  SKIP  %s\n' "$1"; }

echo "dashboards: queries on the real PromQL engine"

VER="$(grep -E '^PROMETHEUS_VERSION=' "$ROOT/.env.example" | head -1 | cut -d= -f2 | tr -d ' ')"
[ -n "$VER" ] || { echo "cannot read PROMETHEUS_VERSION from .env.example"; exit 1; }
echo "  pinned prometheus: $VER"

promtool="$(command -v promtool || true)"
if [ -z "$promtool" ]; then
    os="$(uname -s | tr '[:upper:]' '[:lower:]')"; arch="$(uname -m)"
    case "$arch" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) skip "unsupported arch $arch"; echo "PASSED (skipped)"; exit 0 ;; esac
    case "$os" in linux|darwin) : ;; *) skip "unsupported os $os"; echo "PASSED (skipped)"; exit 0 ;; esac
    url="https://github.com/prometheus/prometheus/releases/download/v${VER}/prometheus-${VER}.${os}-${arch}.tar.gz"
    cache="${PROMTOOL_BIN_CACHE:-/tmp/promtool-bin-cache}"; mkdir -p "$cache"
    promtool="$cache/promtool-${VER}-${os}-${arch}"
    if [ ! -x "$promtool" ]; then
        tmp="$(mktemp -d)"; got=""
        for _ in 1 2 3; do
            if curl -fsSL --retry 2 -o "$tmp/prom.tar.gz" "$url"; then got=1; break; fi
            sleep 2
        done
        if [ -z "$got" ]; then
            rm -rf "$tmp"
            if [ -n "${CI:-}" ]; then bad "could not download $url"; echo "FAILED (1 failed, $pass passed)"; exit 1; fi
            skip "no network to fetch promtool (the static dashboard test still covers you)"; echo "PASSED (skipped)"; exit 0
        fi
        tar -xzf "$tmp/prom.tar.gz" -C "$tmp"
        found="$(find "$tmp" -type f -name promtool | head -1)"
        [ -n "$found" ] || { rm -rf "$tmp"; bad "promtool not found in tarball"; echo "FAILED"; exit 1; }
        cp "$found" "$promtool"; chmod 755 "$promtool"; rm -rf "$tmp"
    fi
fi
"$promtool" --version >/dev/null 2>&1 && ok "promtool runs" || { bad "promtool won't run"; echo "FAILED"; exit 1; }

work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
echo "groups: []" > "$work/rules.yml"

# One sample a minute. The range under test is the last hour (t60..t120) and the
# proxy restarts at t90, so every country series goes stale and comes back at 1.
python3 - "$DASH" "$work/test.yml" <<'PY' || { bad "could not build the promtool scenario"; echo "FAILED"; exit 1; }
import json, sys
d = json.load(open(sys.argv[1]))
def expr(title):
    e = next(t["expr"] for p in d["panels"] if p.get("title") == title for t in p["targets"])
    return e.replace("$__range", "60m").replace("$__interval", "10m")
pie, reached = expr("Share of Connections by Country (top 10)"), expr("Countries Reached")
bars = "sum_over_time((%s)[60m:10m]) > 0" % expr("Connections by Country over Time")

M = "tor_snowflake_proxy_connections_total"
series = {
    # 100 before the range, +3 in it, restart, back with 2 more: 5 (not 103, not 2)
    "US": "100x64 101x6 102x15 103x1 stale _x6 1x13 2x9",
    # first seen inside the range, 4 before the restart and 3 after: 7
    "IR": "_x69 1x4 2x4 3x4 4x5 stale _x9 1x7 2x9 3x2",
    # a single connection: the series is born at 1 and never moves
    "ZZ": "_x109 1x10",
    # 40 before the range, nothing in it: must not appear
    "OLD": "40x89 stale",
    # one before the restart, one after: the reset is invisible (1 -> 1)
    "RB": "_x79 1x9 stale _x14 1x15",
    # geoip miss: charted as Unknown, never counted as a country
    "??": "_x63 1x25 stale",
    # scrape fails exactly as the range opens; +2 in range, not 52
    "GP": "50x58 stale stale 50x20 51x20 52x19",
}
# Eight busier countries, first seen after the restart with 11..18 connections,
# push the pie past ten named countries so the smallest three fold into Other.
BUSY = {"C%02d" % k: k for k in range(11, 19)}
for c, k in BUSY.items():
    series[c] = "_x100 1+1x%d %dx%d" % (k - 1, k, 20 - k)
y = json.dumps
out = ["rule_files: [rules.yml]", "evaluation_interval: 1m", "tests:", "  - interval: 1m", "    input_series:"]
for c, v in series.items():
    out += ["      - series: %s" % y('%s{country="%s"}' % (M, c)), "        values: %s" % y(v)]
out.append("    promql_expr_test:")
def case(e, want):
    out.extend(["      - expr: %s" % y(e), "        eval_time: 120m", "        exp_samples:"])
    for labels, val in want:
        out.extend(["          - labels: %s" % y(labels), "            value: %s" % val])
country = lambda c, v: ('{country="%s"}' % c, v)
busy = [country(c, k) for c, k in BUSY.items()]
# RB reads 1 in the range total (documented blind spot) and 2 in the bars.
# Top ten = the eight busy ones, IR and US. Other = GP 2 + ZZ 1 + RB 1: folded, not dropped.
case(pie, busy + [country("IR", 7), country("US", 5), country("Other", 4), country("Unknown", 1)])
case("sum(%s)" % pie, [("{}", sum(BUSY.values()) + 5 + 7 + 1 + 1 + 1 + 2)])   # every connection, once
case(reached, [("{}", 13)])
case(bars, busy + [country("US", 5), country("IR", 7), country("ZZ", 1), country("RB", 2),
                   country("Unknown", 1), country("GP", 2)])
open(sys.argv[2], "w").write("\n".join(out) + "\n")
PY

res="$( cd "$work" && "$promtool" test rules test.yml 2>&1 )"; rc=$?
if [ "$rc" -eq 0 ]; then
    ok "pie counts in-range connections across a restart (first-seen, pre-existing, failed scrape)"
    ok "pie keeps the top ten and folds the rest into Other without losing a connection"
    ok "Countries Reached leaves out the geoip-miss bucket"
    ok "the per-interval bars add up to the same per-country totals"
else
    bad "a per-country query returns the wrong numbers:"
    printf '%s\n' "$res" | sed 's/^/        /' | cut -c1-400
fi

# --- scenario 2: traffic totals reconcile across dashboards ---------------------
# Every engine moves bytes at a steady rate and restarts once inside the range.
# The expected figures are worked out here from the same samples, so the test
# fails if a dashboard reads a different counter, scales it differently, or
# differences a sum instead of summing differences.
python3 - "$DASHDIR" "$work/traffic.yml" <<'PY' || { bad "could not build the traffic scenario"; echo "FAILED"; exit 1; }
import json, os, sys
D = sys.argv[1]
def load(fn): return json.load(open(os.path.join(D, fn)))
def panels(d):
    for p in d["panels"]:
        yield p
        for n in p.get("panels", []): yield n
def expr(d, title, ref=None):
    for p in panels(d):
        if p.get("title") == title:
            for t in p["targets"]:
                if ref in (None, t["refId"]):
                    return t["expr"].replace("$__range", "60m")
    raise SystemExit("panel not found: %s" % title)

N = 121                                        # one sample a minute, t0..t120
def counter(per_min, restart=None):
    v, out = 0, []
    for t in range(N):
        if t == restart: v = 0
        out.append(v); v += per_min
    return out
def increase(vals):
    """What increase(x[60m]) returns at t120: samples t61..t120, reset-corrected, extrapolated."""
    w = vals[61:121]
    s = sum(b - a if b >= a else b for a, b in zip(w, w[1:]))
    return s * 60.0 / 59.0

S = {}                                         # series -> samples
def add(name, per_min, restart=None): S[name] = counter(per_min, restart)
add('singbox_protocol_bytes_up{protocol="vless/vless-reality-in"}', 1000, 90)
add('singbox_protocol_bytes_down{protocol="vless/vless-reality-in"}', 9000, 90)
add('singbox_protocol_bytes_up{protocol="hysteria2/hysteria2-in"}', 200, 90)
add('singbox_protocol_bytes_down{protocol="hysteria2/hysteria2-in"}', 3000, 90)
add('xray_inbound_upload_bytes{inbound="vless-xhttp-reality"}', 500, 80)
add('xray_inbound_download_bytes{inbound="vless-xhttp-reality"}', 4000, 80)
add('wireguard_peer_transfer_rx_bytes{name="a"}', 30)
add('wireguard_peer_transfer_tx_bytes{name="a"}', 70)
add('wireguard_peer_transfer_rx_bytes{name="b"}', 10, 100)
add('wireguard_peer_transfer_tx_bytes{name="b"}', 20, 100)
add('amneziawg_peer_transfer_rx_bytes{name="a"}', 40)
add('amneziawg_peer_transfer_tx_bytes{name="a"}', 60)
add('trusttunnel_inbound_traffic_bytes{protocol_type="http2"}', 300, 85)
add('trusttunnel_outbound_traffic_bytes{protocol_type="http2"}', 2500, 85)
add('trusttunnel_inbound_traffic_bytes{protocol_type="http3"}', 100, 85)
add('trusttunnel_outbound_traffic_bytes{protocol_type="http3"}', 900, 85)
add('telemt_api_octets_total', 600, 75)        # one figure, both directions
add('conduit_bytes_uploaded', 800, 70)
add('conduit_bytes_downloaded', 7000, 70)
# Snowflake counts in units of 1000 bytes: 2 and 5 "KB" a minute
add('tor_snowflake_proxy_traffic_outbound_bytes_total', 2, 95)
add('tor_snowflake_proxy_traffic_inbound_bytes_total', 5, 95)
# Lantern: five protocols on one process. The per-protocol counters are sampled
# from open connections, so they fall short of lantern-box's own totals; the
# exporter publishes the rest as "unattributed". Per protocol plus unattributed
# is the total, by construction here as in the exporter.
LANTERN = {"shadowsocks": (100, 2000), "samizdat": (300, 2500), "reflex": (50, 400),
           "hysteria2": (200, 900), "algeneva": (0, 0)}
for proto, (up, down) in LANTERN.items():
    add('lantern_protocol_bytes_up{protocol="%s"}' % proto, up, 88)
    add('lantern_protocol_bytes_down{protocol="%s"}' % proto, down, 88)
add('lantern_unattributed_bytes_up', 50, 88)
add('lantern_unattributed_bytes_down', 200, 88)
add('lantern_bytes_up', sum(u for u, _ in LANTERN.values()) + 50, 88)
add('lantern_bytes_down', sum(d for _, d in LANTERN.values()) + 200, 88)
# The trap: Xray's sum-of-users total dips from 900000 to 400 when a user comes
# back after the restart. increase() of it would read that as +400 on a reset.
S['xray_upload_bytes_total'] = [900000 if t < 80 else 400 + 500 * (t - 80) for t in range(N)]

inc = lambda *names: sum(increase(S[n]) * (1000 if "snowflake" in n else 1) for n in names)
pick = lambda sub: [n for n in S if sub in n and "bytes_total{" not in n and n != "xray_upload_bytes_total"]
want = {
    "sing-box":  inc(*pick("singbox_")),
    "xray":      inc(*pick("xray_inbound")),
    "WireGuard": inc(*pick("wireguard_")),
    "AmneziaWG": inc(*pick("amneziawg_")),
    "TrustTunnel": inc(*pick("trusttunnel_")),
    "Telegram MTProxy": inc(*pick("telemt_api_octets")),
    "Conduit (bridge)":   inc(*pick("conduit_")),
    "Snowflake (bridge)": inc(*pick("snowflake")),
}
total = sum(want.values())
vpn = sum(want[k] for k in ("sing-box", "xray", "WireGuard", "AmneziaWG", "TrustTunnel", "Telegram MTProxy"))

# Peers by country: two peers in use, one that stopped before the range, and
# provisioned peers that never connected (no endpoint, so the exporter says XX).
# Counting every provisioned peer read 97% XX on a live server.
def gauge(name, on):
    S[name] = [1 if a <= t < b else 0 for t in range(N) for a, b in [on]]
for kind in ("wireguard", "amneziawg"):
    gauge('%s_peer_active{name="a",country="IR"}' % kind, (0, N))
    gauge('%s_peer_active{name="b",country="IR"}' % kind, (70, 80))
    gauge('%s_peer_active{name="c",country="DE"}' % kind, (100, 110))
    gauge('%s_peer_active{name="gone",country="RU"}' % kind, (0, 30))
    for i in range(5):
        gauge('%s_peer_active{name="unused%d",country="XX"}' % (kind, i), (0, 0))

r, sb, xr, wg, awg, cd = (load(f) for f in ("research.json", "singbox.json", "xray.json", "wireguard.json",
                                            "amneziawg.json", "conduit.json"))
ln = load("lantern.json")
y = json.dumps
# fuzzy_compare: the extrapolated figures differ from Python's in the last float digit
out = ["rule_files: [rules.yml]", "evaluation_interval: 1m", "fuzzy_compare: true", "tests:", "  - interval: 1m",
       "    input_series:"]
for name, vals in S.items():
    out += ["      - series: %s" % y(name), "        values: %s" % y(" ".join(str(v) for v in vals))]
out.append("    promql_expr_test:")
def case(e, want):
    out.extend(["      - expr: %s" % y(e), "        eval_time: 120m", "        exp_samples:"])
    for labels, val in want:
        out.extend(["          - labels: %s" % y(labels), "            value: %r" % val])

# Research: tile, bridges split, engine pie, and the per-protocol table's Total column.
case(expr(r, "Total protocol traffic"), [("{}", total)])
case(expr(r, "Your VPN users"), [("{}", vpn)])
case(expr(r, "Bridges (Conduit + Snowflake)"), [("{}", total - vpn)])
case(expr(r, "Traffic by engine (selected range)"), [('{proto="%s"}' % k, v) for k, v in want.items()])
case("sum(%s)" % expr(r, "Traffic by protocol (selected range)", "C"), [("{}", total)])
case(expr(r, "Traffic by protocol (selected range)", "C"), [
    ('{proto="vless-reality", via="sing-box"}', inc(*pick('protocol="vless/'))),
    ('{proto="hysteria2", via="sing-box"}', inc(*pick('protocol="hysteria2/'))),
    ('{proto="vless-xhttp-reality", via="xray"}', want["xray"]),
    ('{proto="WireGuard", via="WireGuard"}', want["WireGuard"]),
    ('{proto="AmneziaWG", via="AmneziaWG"}', want["AmneziaWG"]),
    ('{proto="TrustTunnel", via="Research"}', want["TrustTunnel"]),
    ('{proto="Telegram MTProxy", via="Telegram"}', want["Telegram MTProxy"]),
    ('{proto="Conduit (bridge)", via="Conduit"}', want["Conduit (bridge)"]),
    ('{proto="Snowflake (bridge)", via="Snowflake"}', want["Snowflake (bridge)"]),
])
case(expr(r, "Snowflake relayed (range)"), [("{}", want["Snowflake (bridge)"])])
# The engine dashboards' own tiles add up to the same figures.
both = lambda d, a, b: "(%s) + (%s)" % (expr(d, a), expr(d, b))
case(both(sb, "Uploaded (range)", "Downloaded (range)"), [("{}", want["sing-box"])])
case(expr(xr, "Total Traffic (range)"), [("{}", want["xray"])])
case(both(xr, "Uploaded (range)", "Downloaded (range)"), [("{}", want["xray"])])
case(both(wg, "Received (range)", "Sent (range)"), [("{}", want["WireGuard"])])
case(both(awg, "Received (range)", "Sent (range)"), [("{}", want["AmneziaWG"])])
case(both(cd, "D/L (range)", "U/L (range)"), [("{}", want["Conduit (bridge)"])])
# TrustTunnel splits by direction in the table; Telegram has a total only.
only_tt = ' and on (proto) label_replace(vector(1), "proto", "TrustTunnel", "", "")'
for ref, way in (("A", "outbound"), ("B", "inbound")):
    case("(%s)%s" % (expr(r, "Traffic by protocol (selected range)", ref), only_tt),
         [('{proto="TrustTunnel", via="Research"}', inc(*pick("trusttunnel_" + way)))])
for d, kind in ((wg, "wireguard"), (awg, "amneziawg")):
    case(expr(d, "Connected Peers by Country (selected range)"), [('{country="IR"}', 2), ('{country="DE"}', 1)])
# Lantern: the tiles read lantern-box's own totals; the per-protocol chart plus
# its "Not attributed" series adds up to them, and the table has all five rows.
ln_total = inc("lantern_bytes_up", "lantern_bytes_down")
whole = lambda title, ref: expr(ln, title, ref).replace("$__interval", "60m")
case(both(ln, "Uploaded (range)", "Downloaded (range)"), [("{}", ln_total)])
case("sum(%s) + (%s)" % (whole("Traffic by Protocol", "A"), whole("Traffic by Protocol", "B")), [("{}", ln_total)])
case(whole("Traffic by Protocol", "A"),
     [('{protocol="%s"}' % p, inc(*pick('protocol="%s"' % p))) for p in LANTERN])
for ref, way in (("E", "up"), ("F", "down")):
    case(expr(ln, "Protocols", ref),
         [('{protocol="%s"}' % p, inc('lantern_protocol_bytes_%s{protocol="%s"}' % (way, p))) for p in LANTERN])
open(sys.argv[2], "w").write("\n".join(out) + "\n")
PY

res="$( cd "$work" && "$promtool" test rules traffic.yml 2>&1 )"; rc=$?
if [ "$rc" -eq 0 ]; then
    ok "Research's total, VPN/bridge split, engine pie and protocol table agree with each other"
    ok "each engine dashboard's range tiles equal its slice on Research, across a restart"
    ok "Snowflake's 1000-byte counters are scaled to bytes exactly once"
    ok "TrustTunnel and Telegram MTProxy are in the total, the table and the pie; Conduit's tiles follow the range"
    ok "peers by country counts peers connected in the range, not every provisioned peer"
    ok "Lantern's per-protocol chart plus its unattributed series equals its total tiles, all five protocols present"
else
    bad "a traffic total does not reconcile:"
    printf '%s\n' "$res" | sed 's/^/        /' | cut -c1-600
fi

# --- scenario 3: stacked-over-time charts keep every event ----------------------
# Top 10 plus Other, per interval. Thirteen users (or countries) count at 1..13 a
# minute, so three fold into Other. Three traps: the busiest restarts with its
# exporter, one has a 16-minute scrape gap across an interval boundary, and
# one is first seen inside the range and never moves again.
python3 - "$DASHDIR" "$work/stacked.yml" <<'PY' || { bad "could not build the stacked scenario"; echo "FAILED"; exit 1; }
import json, os, sys
D = sys.argv[1]
def expr(fn, title):
    d = json.load(open(os.path.join(D, fn)))
    e = next(t["expr"] for p in d["panels"] if p.get("title") == title for t in p["targets"])
    return (e.replace("$__range", "60m").replace("$__interval", "10m")
             .replace("$client_state", "conduit_region_connected_clients"))
bars = lambda e: "sum_over_time((%s)[60m:10m])" % e           # what the legend's Total adds up

N = 121
S = {}
COUNTS = (("singbox.json", "Connections by User", "singbox_user_connections", "user"),
          ("singbox.json", "Connections by Country over Time", "singbox_connections_by_country", "country"),
          ("xray.json", "Connections by User", "xray_user_connections", "user"),
          ("xray.json", "Connections by Country over Time", "xray_connections_by_country", "country"))
for _, _, metric, label in COUNTS:
    for i in range(1, 14):
        v = [i * t for t in range(N)]
        if i == 13:        # exporter restart: gone at t90, back from zero at t92
            v = [13 * t for t in range(90)] + ["stale", "_"] + [13 * (t - 91) for t in range(92, N)]
        if i == 12:        # scrapes fail t91..t106; the counter keeps counting
            v = [("_" if 91 <= t <= 106 else 12 * t) for t in range(N)]
        S['%s{%s="k%02d"}' % (metric, label, i)] = v
    S['%s{%s="new"}' % (metric, label)] = ["_"] * 95 + [7] * (N - 95)
# bytes: user i moves 100*i up and 1000*i down a minute; twelve users, two fold
for i in range(1, 13):
    S['xray_user_upload_bytes{user="b%02d"}' % i] = [100 * i * t for t in range(N)]
    S['xray_user_download_bytes{user="b%02d"}' % i] = [1000 * i * t for t in range(N)]
# a gauge: region i holds i clients; two idle regions must not take a slot
for i in range(0, 13):
    S['conduit_region_connected_clients{region="r%02d"}' % i] = [i] * N
S['conduit_region_connected_clients{region="idle"}'] = [0] * N

y = json.dumps
out = ["rule_files: [rules.yml]", "evaluation_interval: 1m", "fuzzy_compare: true", "tests:", "  - interval: 1m",
       "    input_series:"]
for name, vals in S.items():
    out += ["      - series: %s" % y(name), "        values: %s" % y(" ".join(str(v) for v in vals))]
out.append("    promql_expr_test:")
def case(e, want, at="120m"):
    out.extend(["      - expr: %s" % y(e), "        eval_time: %s" % at, "        exp_samples:"])
    for labels, val in want:
        out.extend(["          - labels: %s" % y(labels), "            value: %r" % val])

for fn, title, metric, label in COUNTS:
    one = lambda k, v: ('{%s="%s"}' % (label, k), v)
    e = expr(fn, title)
    # k13 loses the interval its exporter restarted in (130 of 754), nothing else.
    # k12's gap moves its count to the next bar: 240 there, 720 in all, no spike.
    want = [one("k%02d" % i, 60 * i) for i in range(4, 13)] + [one("k13", 637)]
    # Other is k01..k03 plus the newcomer's 7: folded, never dropped.
    case(bars(e), want + [one("Other", 60 * (1 + 2 + 3) + 7)])
    case("sum(%s)" % bars(e), [("{}", 60 * sum(range(1, 13)) + 637 + 7)])
    # the bar after the gap carries both intervals; the cumulative 1320 would be the bug
    case('(%s) and on (%s) label_replace(vector(1), "%s", "k12", "", "")' % (e, label, label),
         [one("k12", 240)], at="110m")
e = expr("xray.json", "Traffic by User")
case(bars(e), [('{user="b%02d"}' % i, 66000.0 * i) for i in range(3, 13)] + [('{user="Other"}', 66000.0 * 3)])
e = expr("conduit.json", "Top Regions by ${client_state:text}")
case(e, [('{region="r%02d"}' % i, i) for i in range(3, 13)] + [('{region="Other"}', 3)])
open(sys.argv[2], "w").write("\n".join(out) + "\n")
PY

res="$( cd "$work" && "$promtool" test rules stacked.yml 2>&1 )"; rc=$?
if [ "$rc" -eq 0 ]; then
    ok "per-interval bars add up to every connection: Top 10 named, the rest folded into Other"
    ok "a series first seen inside the range is counted, and lands in Other rather than vanishing"
    ok "an exporter restart costs one interval; a scrape gap moves the count and does not spike"
    ok "Traffic by User and Conduit's region chart fold the same way and keep the total"
else
    bad "a stacked-over-time chart returns the wrong numbers:"
    printf '%s\n' "$res" | sed 's/^/        /' | cut -c1-600
fi

# --- scenario 4: the MahsaNet board counts donated users, and only them ----------
# Nothing in sing-box or Xray marks a user as donated; the board joins every
# per-user series on moav_mahsanet_donated_user (the donations ledger). Traps:
# the busiest user on the box is NOT donated, a donated user never connected,
# one user is on both engines, twelve donated users must fold to ten plus Other,
# and MahsaServer's num_consumed is a gauge that drops when a config is deleted.
# Second group: no ledger series at all (exporter down, or nothing donated). The
# donated half must then read empty, never the whole server's traffic.
python3 - "$DASHDIR" "$work/mahsanet.yml" <<'PY' || { bad "could not build the MahsaNet scenario"; echo "FAILED"; exit 1; }
import json, os, sys
D = sys.argv[1]
d = json.load(open(os.path.join(D, "mahsanet.json")))
def expr(title, ref="A"):
    for p in d["panels"]:
        if p.get("title") == title:
            for t in p["targets"]:
                if t["refId"] == ref:
                    return (t["expr"].replace("$__rate_interval", "5m").replace("$__range", "60m")
                            .replace("$__interval", "10m"))
    raise SystemExit("panel not found: %s" % title)
bars = lambda e: "sum_over_time((%s)[60m:10m])" % e

N = 121
S = {}
def counter(name, per_min): S[name] = [per_min * t for t in range(N)]
def const(name, v): S[name] = [v] * N
SB = {  # (user, protocol): (up, down) bytes a minute
    ("mahsa01", "vless/vless-reality-in"): (100, 1000),
    ("mahsa01", "hysteria2/hysteria2-in"): (10, 300),
    ("mahsa02", "vless/vless-reality-in"): (50, 500),
    ("alice", "vless/vless-reality-in"): (400, 4000),      # busiest user on the box, NOT donated
}
for i in range(1, 11):                                      # ten small donated users: two fold into Other
    SB[("k%02d" % i, "vless/vless-reality-in")] = (0, i)
XR = {"mahsa01": (20, 200), "bob": (700, 7000)}             # bob is not donated
for (u, p), (up, down) in SB.items():
    counter('singbox_user_bytes_up{user="%s",protocol="%s"}' % (u, p), up)
    counter('singbox_user_bytes_down{user="%s",protocol="%s"}' % (u, p), down)
for u, (up, down) in XR.items():
    counter('xray_user_upload_bytes{user="%s"}' % u, up)
    counter('xray_user_download_bytes{user="%s"}' % u, down)
for p in ("vless/vless-reality-in", "hysteria2/hysteria2-in"):
    counter('singbox_protocol_bytes_up{protocol="%s"}' % p, sum(v[0] for (u, q), v in SB.items() if q == p))
    counter('singbox_protocol_bytes_down{protocol="%s"}' % p, sum(v[1] for (u, q), v in SB.items() if q == p))
counter('xray_inbound_upload_bytes{inbound="vless-xhttp-reality"}', sum(v[0] for v in XR.values()))
counter('xray_inbound_download_bytes{inbound="vless-xhttp-reality"}', sum(v[1] for v in XR.values()))
for u, r in (("mahsa01", 2), ("mahsa02", 1), ("alice", 5)):
    counter('singbox_user_connections{job="singbox-users",user="%s"}' % u, r)
for u, r in (("mahsa01", 1), ("bob", 3)):
    counter('xray_user_connections{job="xray-users",user="%s"}' % u, r)
for u, a in (("mahsa01", 1), ("mahsa02", 0), ("alice", 1)):
    const('singbox_user_active{job="singbox-users",user="%s"}' % u, a)
for u, a in (("mahsa01", 1), ("bob", 1)):
    const('xray_user_active{job="xray-users",user="%s"}' % u, a)
DONATED = ["mahsa01", "mahsa02", "mahsa03"] + ["k%02d" % i for i in range(1, 11)]   # mahsa03 never connected
for u in DONATED:
    const('moav_mahsanet_donated_user{user="%s"}' % u, 1)
const("moav_mahsanet_ledger_users", len(DONATED))
const("moav_mahsanet_configured", 1); const("moav_mahsanet_api_up", 1)
const("moav_mahsanet_exporter_up", 1); const("moav_mahsanet_env_file_stale", 0)
# num_consumed is a gauge: it climbs 2 a minute, and a config is deleted at t100 (-500).
S['moav_mahsanet_consumed{protocol="reality"}'] = [1000 + 2 * t - (500 if t >= 100 else 0) for t in range(N)]
S['moav_mahsanet_consumed{protocol="hysteria2"}'] = [50 + t for t in range(N)]
# The served panels only count a step when MahsaServer returned its whole list at
# both ends of it. Here every poll is complete, so the gate changes no number --
# which is the point: it must not cost anything on a healthy fetch.
const("moav_mahsanet_configs_reported", 571); const("moav_mahsanet_configs_fetched", 571)
# MahsaServer's checker stamps every config with the same last_run; here it ran
# five minutes before the end of the range.
const("moav_mahsanet_checker_last_run_seconds", 6900)
# And it has not re-checked most of the list: 625 of 631 configs were last run
# against Xray in October, 6 on the current day. Disjoint buckets, so they sum.
for age, n in (("1d", 6), ("7d", 0), ("30d", 0), ("older", 625), ("never", 0)):
    const('moav_mahsanet_configs_by_check_age{age="%s"}' % age, n)
const('moav_mahsanet_health_percent_sum{protocol="reality"}', 170); const('moav_mahsanet_health_reported_configs{protocol="reality"}', 2)
const('moav_mahsanet_health_percent_sum{protocol="hysteria2"}', 90); const('moav_mahsanet_health_reported_configs{protocol="hysteria2"}', 1)

y = json.dumps
def group(series):
    g = ["  - interval: 1m", "    input_series:"]
    for name, vals in series.items():
        g += ["      - series: %s" % y(name), "        values: %s" % y(" ".join(str(v) for v in vals))]
    g.append("    promql_expr_test:")
    return g
out = ["rule_files: [rules.yml]", "evaluation_interval: 1m", "fuzzy_compare: true", "tests:"] + group(S)
def case(e, want, at="120m"):
    out.extend(["      - expr: %s" % y(e), "        eval_time: %s" % at])
    if want:
        out.append("        exp_samples:")
        for labels, val in want:
            out.extend(["          - labels: %s" % y(labels), "            value: %r" % val])

don_down = 60 * (1000 + 300 + 500 + 200 + sum(range(1, 11)))
don_up = 60 * (100 + 10 + 50 + 20)
server = 60 * (sum(a + b for a, b in SB.values()) + sum(a + b for a, b in XR.values()))
case(expr("Downloaded (range)"), [("{}", don_down)])
case(expr("Uploaded (range)"), [("{}", don_up)])
case(expr("Connections (range)"), [("{}", 60 * (2 + 1 + 1))])
case(expr("Share of sing-box + Xray traffic (range)"), [("{}", 100.0 * (don_down + don_up) / server)])
case(expr("Active donated users (now)"), [("{}", 1)])
case(expr("MahsaServer API (now)"), [("{}", 2)])
user = lambda u, v: ('{user="%s"}' % u, v)
case(bars(expr("Traffic by donated user")),
     [user("mahsa01", 60 * (1100 + 310 + 220)), user("mahsa02", 60 * 550)]
     + [user("k%02d" % i, 60 * i) for i in range(3, 11)] + [user("Other", 60 * 3)])
case(bars(expr("Connections by donated user")), [user("mahsa01", 180), user("mahsa02", 60)])
proto = lambda p, v: ('{proto="%s"}' % p, v)
case(bars(expr("Traffic by protocol, donated users")),
     [proto("vless-reality", 60 * (1100 + 550 + 55)), proto("hysteria2", 60 * 310), proto("xhttp", 60 * 220)])
case(expr("Traffic rate, donated users", "B"), [("{}", don_down / 3600.0)])
case(expr("Donated users (selected range)", "B"),
     [user("mahsa01", 60 * 1500), user("mahsa02", 60 * 500)] + [user("k%02d" % i, 60 * i) for i in range(1, 11)])
# num_consumed: only growth counts. increase() would read the deletion as a reset.
case(expr("Served (selected range)"), [("{}", 11 * 10 + 12 * 5)])
case(bars(expr("Times served, by protocol")), [('{protocol="reality"}', 5 * 20), ('{protocol="hysteria2"}', 6 * 10)])
case(expr("Mean health (now)"), [("{}", 260 / 3.0)])
case(expr("Mean health, by protocol"), [('{protocol="reality"}', 85), ('{protocol="hysteria2"}', 90)])
case(expr("MahsaServer checker last run"), [("{}", 300)])
case(expr("Configs by last Xray check (now)"),
     [('{age="1d"}', 6), ('{age="7d"}', 0), ('{age="30d"}', 0),
      ('{age="older"}', 625), ('{age="never"}', 0)])

# The exporter is down or the box never donated: no donated-user series at all.
# Every panel in the donated half must read empty, never the whole server's traffic.
out += group({k: v for k, v in S.items() if not k.startswith("moav_mahsanet_")})
for title in ("Downloaded (range)", "Uploaded (range)", "Connections (range)", "Active donated users (now)",
              "Share of sing-box + Xray traffic (range)"):
    case(expr(title), [])
for title in ("Traffic by donated user", "Connections by donated user", "Traffic by protocol, donated users"):
    case(bars(expr(title)), [])
# A key saved while the exporter was running: it still reads the old .env (no key).
# The status tile must say so instead of "Not configured". With a key that still
# works the stale flag changes nothing an operator has to act on.
stale = {"moav_mahsanet_exporter_up": [1] * N, "moav_mahsanet_env_file_stale": [1] * N}
out += group(dict(stale, moav_mahsanet_configured=[0] * N, moav_mahsanet_api_up=[0] * N))
case(expr("MahsaServer API (now)"), [("{}", -3)])
out += group(dict(stale, moav_mahsanet_configured=[1] * N, moav_mahsanet_api_up=[1] * N))
case(expr("MahsaServer API (now)"), [("{}", -1)])
# An exporter image from before the flag existed (dashboard updated first).
out += group({"moav_mahsanet_configured": [1] * N, "moav_mahsanet_api_up": [0] * N, "moav_mahsanet_exporter_up": [1] * N})
case(expr("MahsaServer API (now)"), [("{}", 1)])

# A short page from MahsaServer. num_consumed is summed over the configs that
# came back, so a partial fetch collapses it for one poll and the next poll
# restores it. The rebound is not traffic: it is the missing configs' lifetime
# totals reappearing. Counting it read 52.6M served over 6h in production when
# the all-time total across every protocol was 53.3M.
# Here the dip costs 9000 and spans one whole 5m step. Ungated the panel would
# report 9110; the gate drops the collapse and the rebound and leaves the ten
# untouched steps, so it must read 100.
SP = {"moav_mahsanet_configs_reported": [571] * N,
      "moav_mahsanet_configs_fetched": [502 if 80 <= t <= 84 else 571 for t in range(N)]}
SP['moav_mahsanet_consumed{protocol="reality"}'] = [
    1000 + 2 * t - (9000 if 80 <= t <= 84 else 0) for t in range(N)]
out += group(SP)
case(expr("Served (selected range)"), [("{}", 10 * 10)])

# MahsaServer sent no parseable status.last_run, so the exporter publishes 0 --
# the same convention as its other timestamp gauges. The tile subtracts the
# timestamp from now, so an unguarded 0 would read as the whole Unix epoch
# elapsed ("56 years ago") and look like a real, very stale answer. The `> 0`
# guard has to drop the sample so the tile falls back to n/a instead.
out += group({"moav_mahsanet_checker_last_run_seconds": [0] * N})
case(expr("MahsaServer checker last run"), [])
open(sys.argv[2], "w").write("\n".join(out) + "\n")
PY

res="$( cd "$work" && "$promtool" test rules mahsanet.yml 2>&1 )"; rc=$?
if [ "$rc" -eq 0 ]; then
    ok "MahsaNet: range tiles, rate and share count donated users only, across both engines"
    ok "MahsaNet: per-user and per-protocol bars add up to the tiles; ten named, the rest in Other"
    ok "MahsaNet: a deleted config does not inflate times served (num_consumed is a gauge)"
    ok "MahsaNet: a short page from MahsaServer does not inflate times served when it rebounds"
    ok "MahsaNet: the checker tile reads its age in seconds, and n/a rather than 56 years on a 0 timestamp"
    ok "MahsaNet: the last-Xray-check buckets are disjoint and account for every config"
    ok "MahsaNet: without the ledger series the donated half is empty, not the whole server"
    ok "MahsaNet: a .env replaced under a running exporter reads 'Restart exporter', not 'Not configured'"
else
    bad "a MahsaNet panel returns the wrong numbers:"
    printf '%s\n' "$res" | sed 's/^/        /' | cut -c1-600
fi

echo ""
echo "  passed: $pass   failed: $fail"
[ "$fail" -eq 0 ] || exit 1
