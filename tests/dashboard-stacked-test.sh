#!/bin/bash
# Regression test: breakdown charts are stacked per interval with a bounded
# number of series, and Conduit has no wall-of-rows panel.
#
# Seen on a live server with 64 users and 178 Conduit regions:
#  - "Connections by User" and "Traffic by User" drew a running total per user:
#    64 (or 128) lines that only climb, the same on every time range.
#  - Conduit's two region tables listed every region ever seen, mostly zeros,
#    in panels 62 and 37 grid rows tall, beside a chart with 249 overrides.
# Static checks only; tests/dashboard-promql-test.sh evaluates the queries.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DASH="$ROOT/configs/monitoring/grafana/provisioning/dashboards"
pass=0; fail=0
ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }
check() {
    if grep -q "^$1=none\$" <<<"$out"; then ok "$2"
    else bad "$3: $(grep "^$1=" <<<"$out" | head -c 300)"; fi
}

echo "dashboards: stacked-over-time breakdowns and a compact Conduit page"

out=$(python3 - "$DASH" <<'PY'
import json, os, re, sys

D = sys.argv[1]
dash = {fn: json.load(open(os.path.join(D, fn))) for fn in sorted(os.listdir(D)) if fn.endswith(".json")}

def show(key, items):
    print("%s=%s" % (key, sorted(set(items)) or "none"))

def find(fn, title):
    return next((p for p in dash[fn]["panels"] if p.get("title") == title), None)

# Every per-interval breakdown, and whether it can have more series than fit a legend.
STACKED = [
    ("snowflake.json", "Connections by Country over Time", False),
    ("singbox.json", "Connections by User", True),
    ("singbox.json", "Traffic by Protocol", False),
    ("singbox.json", "Connections by Country over Time", True),
    ("xray.json", "Connections by User", True),
    ("xray.json", "Traffic by User", True),
    ("xray.json", "Traffic by Protocol", False),
    ("xray.json", "Connections by Country over Time", True),
    ("conduit.json", "Top Regions by ${client_state:text}", True),
    ("mahsanet.json", "Times served, by protocol", False),
    ("mahsanet.json", "Connections by donated user", True),
    ("mahsanet.json", "Traffic by donated user", True),
    ("mahsanet.json", "Traffic by protocol, donated users", False),
    ("lantern.json", "Traffic by Protocol", False),
    ("lantern.json", "Connections by Protocol over Time", False),
]
missing, style, unfolded, raw, nodesc = [], [], [], [], []
for fn, title, many in STACKED:
    p = find(fn, title)
    name = "%s/%s" % (fn, title)
    if p is None:
        missing.append(name); continue
    fc, opt = p.get("fieldConfig", {}), p.get("options", {})
    cust, leg = fc.get("defaults", {}).get("custom", {}), opt.get("legend", {})
    want = {
        "bars": cust.get("drawStyle") == "bars",
        "stacked": cust.get("stacking", {}).get("mode") == "normal",
        "legend table on the right": leg.get("displayMode") == "table" and leg.get("placement") == "right",
        "legend sorted, largest first": bool(leg.get("sortBy")) and leg.get("sortDesc") is True and bool(leg.get("calcs")),
        "tooltip hides zeros": opt.get("tooltip", {}).get("hideZeros") is True,
        "colour by series name": fc.get("defaults", {}).get("color", {}).get("mode") == "palette-classic-by-name",
        "all-zero series hidden": any(o.get("matcher", {}).get("options", {}) == {"reducer": "allIsZero", "op": "gte", "value": 0}
                                      for o in fc.get("overrides", []) if o.get("matcher", {}).get("id") == "byValue"),
        "bounded bar count": 0 < (p.get("maxDataPoints") or 0) <= 120,
    }
    style += ["%s: %s" % (name, k) for k, v in want.items() if not v]
    e = " ".join(t.get("expr", "") for t in p.get("targets", []))
    if many:
        grey = any(o.get("matcher", {}).get("options") == "Other" for o in fc.get("overrides", []))
        if not ("topk(" in e and '"Other"' in e and " unless on " in e and grey):
            unfolded.append(name)
    # a bar is what happened in its interval, never a counter's running value
    if "conduit" not in fn and "$__interval" not in e:
        raw.append(name)
    if not p.get("description"):
        nodesc.append(name)
show("MISSING", missing)
show("STYLE", style)
show("UNFOLDED", unfolded)
show("RAW", raw)
show("NODESC", nodesc)

# One series per user, country or region is unbounded: it must be capped.
loose = []
for fn in ("singbox.json", "xray.json", "conduit.json", "mahsanet.json", "lantern.json"):
    for p in dash[fn]["panels"]:
        if p.get("type") != "timeseries":
            continue
        for t in p.get("targets", []):
            if re.search(r"\{\{(user|country|region)\}\}", t.get("legendFormat", "")) and "topk(" not in t.get("expr", ""):
                loose.append("%s/%s" % (fn, p.get("title")))
show("UNCAPPED", loose)

# The country charts use the colours the pies use: one country, one colour.
ref = {o["matcher"]["options"]: o["properties"][0]["value"]["fixedColor"]
       for o in find("snowflake.json", "Connections by Country over Time")["fieldConfig"]["overrides"]
       if o["matcher"]["id"] == "byName"}
off = []
for fn in ("singbox.json", "xray.json"):
    p = find(fn, "Connections by Country over Time")
    got = {o["matcher"]["options"]: o["properties"][0]["value"]["fixedColor"]
           for o in (p or {}).get("fieldConfig", {}).get("overrides", []) if o["matcher"]["id"] == "byName"}
    off += ["%s: %s" % (fn, c) for c, h in ref.items() if got.get(c) != h]
show("COLOURS", off)

# --- Conduit: no giant panel, tables capped and free of empty rows --------------
c = dash["conduit.json"]
tall, uncapped, zeros, heavy = [], [], [], []
for p in c["panels"]:
    if p.get("type") == "row":
        continue
    if p["gridPos"]["h"] > 12:
        tall.append("%s (h=%d)" % (p.get("title"), p["gridPos"]["h"]))
    if len(p.get("fieldConfig", {}).get("overrides", [])) > 60:
        heavy.append(p.get("title"))
    if p.get("type") == "table":
        tf = {t["id"]: t.get("options", {}) for t in p.get("transformations", [])}
        if not 0 < tf.get("limit", {}).get("limitField", 0) <= 25:
            uncapped.append(p.get("title"))
        flt = tf.get("filterByValue", {}).get("filters", [])
        if not any(f.get("config", {}).get("id") == "greater" and f["config"].get("options", {}).get("value") == 0 for f in flt):
            zeros.append(p.get("title"))
show("TALL", tall)
show("HEAVY", heavy)
show("NOLIMIT", uncapped)
show("ZEROROWS", zeros)

# The regions chart sits beside Client Connections, half the page each.
a, b = find("conduit.json", "Client Connections"), find("conduit.json", "Top Regions by ${client_state:text}")
side = bool(a and b) and (a["gridPos"]["y"], a["gridPos"]["h"]) == (b["gridPos"]["y"], b["gridPos"]["h"]) \
    and (a["gridPos"]["x"], a["gridPos"]["w"], b["gridPos"]["x"], b["gridPos"]["w"]) == (0, 12, 12, 12)
show("SPLIT", [] if side else ["Client Connections and the regions chart do not share a row at half width"])

# --- layout: panels must not overlap or run off the 24-column grid --------------
clash = []
for fn in ("singbox.json", "xray.json", "conduit.json", "mahsanet.json", "lantern.json"):
    boxes = [(p.get("title"), p["gridPos"]) for p in dash[fn]["panels"]]
    for i, (ta, ga) in enumerate(boxes):
        if ga["x"] + ga["w"] > 24:
            clash.append("%s/%s is wider than the grid" % (fn, ta))
        for tb, gb in boxes[i + 1:]:
            if (ga["x"] < gb["x"] + gb["w"] and gb["x"] < ga["x"] + ga["w"]
                    and ga["y"] < gb["y"] + gb["h"] and gb["y"] < ga["y"] + ga["h"]):
                clash.append("%s: %s overlaps %s" % (fn, ta, tb))
show("OVERLAP", clash)
PY
)

check MISSING  "every stacked-over-time panel this test names still exists" \
               "a stacked panel was renamed or removed and is no longer covered"
check STYLE    "they share one look: stacked bars, sorted table legend on the right, zeros hidden" \
               "a breakdown chart drifted from the shared format"
check UNFOLDED "charts by user, country or region draw the Top 10 and fold the rest into Other" \
               "an unbounded breakdown has no Top-N plus Other fold"
check RAW      "each bar is what happened in its interval, not a counter's running value" \
               "a breakdown chart does not use the interval, so it ignores the time picker"
check NODESC   "each says in its description what it counts and over what" \
               "no description, so the reader cannot tell what a bar means"
check UNCAPPED "no chart on these dashboards draws one series per user, country or region" \
               "an uncapped per-user/country/region chart draws every series it finds"
check COLOURS  "the country charts use the same country colours as the pies" \
               "a country is a different colour on the over-time chart than on the pie"
check TALL     "no Conduit panel is taller than 12 grid rows" \
               "a Conduit panel is taller than the screen"
check HEAVY    "no Conduit panel carries a per-region override list" \
               "a Conduit panel has one override per region"
check NOLIMIT  "Conduit's region tables are capped (and scroll)" \
               "a Conduit region table lists every region"
check ZEROROWS "Conduit's region tables leave out regions with nothing in the range" \
               "a Conduit region table keeps all-zero rows"
check SPLIT    "the Conduit regions chart sits beside Client Connections at half width" \
               "the Conduit top row is not split"
check OVERLAP  "no panels overlap on the sing-box, Xray, Conduit, MahsaNet and Lantern dashboards" \
               "panels overlap or leave the grid"

echo ""
echo "  passed: $pass   failed: $fail"
[ "$fail" -eq 0 ] || exit 1
