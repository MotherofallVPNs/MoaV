#!/bin/bash
# Behavioural gate: run the Snowflake dashboard's per-country queries through the
# REAL PromQL engine (promtool, pinned to .env.example) on a synthetic proxy.
#
# The static checks cannot tell a right query from a plausible one, and this
# panel has been wrong twice: increase() missed every country's first connection,
# then max_over_time() ignored the time picker. The scenario below has both
# traps plus a proxy restart and a failed scrape at the edge of the range.
#
# Downloads promtool once (cached). In CI a download failure is fatal; run
# locally without network it SKIPs (tests/dashboard-timerange-test.sh still runs).
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DASH="$ROOT/configs/monitoring/grafana/provisioning/dashboards/snowflake.json"
pass=0; fail=0
ok()   { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }
skip() { printf '  SKIP  %s\n' "$1"; }

echo "snowflake: per-country queries on the real PromQL engine"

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
pie, reached = expr("Share of Connections by Country"), expr("Countries Reached")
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
# RB reads 1 in the range total (documented blind spot) and 2 in the bars.
case(pie, [country("US", 5), country("IR", 7), country("ZZ", 1), country("RB", 1),
           country("Unknown", 1), country("GP", 2)])
case(reached, [("{}", 5)])
case(bars, [country("US", 5), country("IR", 7), country("ZZ", 1), country("RB", 2),
            country("Unknown", 1), country("GP", 2)])
open(sys.argv[2], "w").write("\n".join(out) + "\n")
PY

res="$( cd "$work" && "$promtool" test rules test.yml 2>&1 )"; rc=$?
if [ "$rc" -eq 0 ]; then
    ok "pie counts in-range connections across a restart (first-seen, pre-existing, failed scrape)"
    ok "Countries Reached leaves out the geoip-miss bucket"
    ok "the per-interval bars add up to the same per-country totals"
else
    bad "a per-country query returns the wrong numbers:"
    printf '%s\n' "$res" | sed 's/^/        /' | cut -c1-400
fi

echo ""
echo "  passed: $pass   failed: $fail"
[ "$fail" -eq 0 ] || exit 1
