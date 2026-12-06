#!/bin/bash
# Regression test: one byte means the same thing on every dashboard.
#
# The Research dashboard's totals did not match the per-protocol dashboards.
# Measured on a live server, none of the causes looked wrong on screen:
#  - Snowflake's counters are in units of 1000 bytes. One dashboard multiplied
#    by 1024 (2.4% high), another did not scale at all (1000x low).
#  - The same bytes were shown in GiB on one dashboard and GB on the next (7%).
#  - Xray's total is a sum of per-user counters that dips while users reconnect
#    after a restart; increase() read each dip as a reset (569 GB for a real 57).
#  - A host-network container reports the whole server's interfaces as its own.
#  - Totals read a counter raw, so they counted from the last restart, not the
#    selected range.
#  - WireGuard's country pie counted every provisioned peer; one that never
#    connected has no endpoint, so the pie was 97% XX.
# Static checks only; tests/dashboard-promql-test.sh evaluates the queries.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DASH="$ROOT/configs/monitoring/grafana/provisioning/dashboards"
pass=0; fail=0
ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }
# check KEY "passes when KEY=none" "fails with the offenders"
check() {
    if grep -q "^$1=none\$" <<<"$out"; then ok "$2"
    else bad "$3: $(grep "^$1=" <<<"$out" | head -c 300)"; fi
}

echo "dashboards: byte units, counters and totals agree across dashboards"

out=$(python3 - "$DASH" <<'PY'
import json, os, re, sys

D = sys.argv[1]
dash = {}
broken = []
for fn in sorted(os.listdir(D)):
    if fn.endswith(".json"):
        try:
            dash[fn] = json.load(open(os.path.join(D, fn)))
        except ValueError as exc:
            broken.append("%s: %s" % (fn, exc))

def panels(d):
    for p in d.get("panels", []):
        yield p
        for n in p.get("panels", []):
            yield n

def exprs(p):
    return [t.get("expr", "") for t in p.get("targets", []) if t.get("expr")]

def show(key, items):
    print("%s=%s" % (key, sorted(set(items)) or "none"))

show("BROKEN", broken)

# --- structure: ids, refIds, datasource ---------------------------------------
dup_ids, dup_refs, no_ds = [], [], []
for fn, d in dash.items():
    ids = [p.get("id") for p in panels(d)]
    dup_ids += ["%s#%s" % (fn, i) for i in set(ids) if ids.count(i) > 1]
    for p in panels(d):
        refs = [t.get("refId") for t in p.get("targets", [])]
        if len(refs) != len(set(refs)):
            dup_refs.append("%s/%s" % (fn, p.get("title")))
        for t in p.get("targets", []):
            if t.get("expr") and (t.get("datasource") or {}).get("uid") != "prometheus":
                no_ds.append("%s/%s" % (fn, p.get("title")))
show("DUPID", dup_ids)
show("DUPREF", dup_refs)   # Grafana keeps one of two targets that share a refId
show("NODS", no_ds)

# --- byte base: traffic is decimal everywhere; binary is for memory and disk ---
BINARY = {"bytes", "binBps", "kbytes", "mbytes", "gbytes", "binbps"}
STORAGE = re.compile(r"memory|Mem[A-Z]|filesystem|node_disk|_fs_")
mixed = []
for fn, d in dash.items():
    for p in panels(d):
        fc = p.get("fieldConfig", {})
        units = {fc.get("defaults", {}).get("unit")}
        for o in fc.get("overrides", []):
            # a per-column override in a mixed table is judged by its own name
            name = str(o.get("matcher", {}).get("options", ""))
            for pr in o.get("properties", []):
                if pr.get("id") == "unit" and pr.get("value") in BINARY and not re.search("(?i)memory", name):
                    mixed.append("%s/%s[%s]=%s" % (fn, p.get("title"), name, pr["value"]))
        es = exprs(p)
        if units & BINARY and es and not all(STORAGE.search(e) for e in es):
            mixed.append("%s/%s=%s" % (fn, p.get("title"), sorted(units & BINARY)))
show("BINARY", mixed)

# --- Snowflake's native traffic counters are units of 1000 bytes, everywhere ---
sf = []
for fn, d in dash.items():
    for p in panels(d):
        for e in exprs(p):
            for m in re.finditer(r"tor_snowflake_proxy_traffic_(?:in|out)bound_bytes_total\[[^\]]+\]\)+", e):
                tail = e[m.end():m.end() + 8]
                if not tail.startswith(" * 1000"):
                    sf.append("%s/%s" % (fn, p.get("title")))
            if "tor_snowflake_proxy_traffic" in e and "1024" in e:
                sf.append("%s/%s (1024)" % (fn, p.get("title")))
show("SFKB", sf)

# --- a country's first Snowflake connection must be counted --------------------
first = []
for fn, d in dash.items():
    for p in panels(d):
        for e in exprs(p):
            if ("tor_snowflake_proxy_connections_total" in e
                    and not ("min_over_time(" in e or "max_over_time(" in e)):
                first.append("%s/%s" % (fn, p.get("title")))
show("FIRSTSEEN", first)

# --- Xray's sum-of-users totals dip, so no query may difference them -----------
dips = ["%s/%s" % (fn, p.get("title")) for fn, d in dash.items() for p in panels(d)
        for e in exprs(p) if re.search(r"xray_(upload|download)_bytes_total", e)]
show("XRAYSUM", dips)

# --- a host-network container's interface counters are the whole server's ------
HOSTNET = ("moav-snowflake",)
def selects(sel, name):
    for lab, op, val in re.findall(r'(\w+)\s*(=~|!~|!=|=)\s*"((?:[^"\\]|\\.)*)"', sel):
        if lab == "id":
            return False                       # the root cgroup, i.e. the host itself
        if lab != "name":
            continue
        if op == "=" and val != name: return False
        if op == "!=" and val == name: return False
        if op == "=~" and not re.fullmatch(val, name): return False
        if op == "!~" and re.fullmatch(val, name): return False
    return True
host = []
for fn, d in dash.items():
    for p in panels(d):
        for e in exprs(p):
            for sel in re.findall(r"container_network_\w+\{([^}]*)\}", e):
                if any(selects(sel, h) for h in HOSTNET):
                    host.append("%s/%s" % (fn, p.get("title")))
show("HOSTNET", host)

# max by (name) over a range keeps one incarnation of a recreated container: a
# 7-day total read 72 GB for sing-box where the two incarnations summed to 143.
show("RECREATE", ["%s/%s" % (fn, p.get("title")) for fn, d in dash.items() for p in panels(d)
                  for e in exprs(p) if re.search(r"max by \(name\) \(increase\(container_network_", e)])

# node-exporter is not on the host network: its interface counters are its own.
show("NODENET", ["%s/%s" % (fn, p.get("title")) for fn, d in dash.items() for p in panels(d)
                 for e in exprs(p) if "node_network_" in e])

# --- protocol byte counters restart with their engine: never read raw in a tile -
COUNTERS = re.compile(r"\b(singbox_protocol_bytes_(?:up|down)|xray_inbound_(?:upload|download)_bytes|"
                      r"lantern_(?:protocol_|unattributed_)?bytes_(?:up|down)|"
                      r"(?:wireguard|amneziawg)_peer_transfer_[rt]x_bytes|conduit_(?:region_)?bytes_(?:up|down)loaded|"
                      r"trusttunnel_(?:in|out)bound_traffic_bytes|telemt_api_octets_total)\b(?!\[)")
# Per-peer tables mirror `wg show` and say so. Conduit's lifetime tiles read a
# recording rule (conduit_bytes_*_lifetime), which is a different series.
raw = []
for fn, d in dash.items():
    for p in panels(d):
        if p.get("type") == "table":
            continue
        for e in exprs(p):
            if COUNTERS.search(e):
                raw.append("%s/%s" % (fn, p.get("title")))
show("RAWBYTES", raw)

# A fixed window in a range panel: Conduit's region table said "cumulative" and read 1h.
show("FIXEDWIN", ["%s/%s" % (fn, p.get("title")) for fn, d in dash.items() for p in panels(d)
                  if p.get("type") in ("table", "stat")
                  for e in exprs(p) if re.search(r"increase\(conduit_\w+\[\d+[smhdw]\]", e)])

# --- a peer that never connected has no endpoint, hence no country -------------
show("PEERXX", ["%s/%s" % (fn, p.get("title")) for fn, d in dash.items() for p in panels(d)
                for e in exprs(p) if re.search(r"by \(country\) \((?:wireguard|amneziawg)_peer_active\)", e)])

# --- site counters advance once per bucket: a short-window rate reads 0 or spikes
show("SITERATE", ["%s/%s" % (fn, p.get("title")) for fn, d in dash.items() for p in panels(d)
                  for e in exprs(p) if "moav_site_" in e and ("$__rate_interval" in e or "$__interval" in e)])

# --- Research's total is built from the counters the engine dashboards show ----
ENGINES = {
    "singbox.json":   ("singbox_protocol_bytes_up", "singbox_protocol_bytes_down"),
    "xray.json":      ("xray_inbound_upload_bytes", "xray_inbound_download_bytes"),
    "wireguard.json": ("wireguard_peer_transfer_rx_bytes", "wireguard_peer_transfer_tx_bytes"),
    "amneziawg.json": ("amneziawg_peer_transfer_rx_bytes", "amneziawg_peer_transfer_tx_bytes"),
}
BRIDGES = ("conduit_bytes_downloaded", "conduit_bytes_uploaded",
           "tor_snowflake_proxy_traffic_inbound_bytes_total", "tor_snowflake_proxy_traffic_outbound_bytes_total")
# Transports with a byte counter but no dashboard of their own.
NODASH = ("trusttunnel_inbound_traffic_bytes", "trusttunnel_outbound_traffic_bytes", "telemt_api_octets_total")
def find(d, title):
    return next((p for p in panels(d) if p.get("title") == title), None)
r = dash.get("research.json", {})
total, pie, table = (find(r, t) for t in ("Total protocol traffic", "Traffic by engine (selected range)",
                                          "Traffic by protocol (selected range)"))
gap = []
if not (total and pie and table):
    gap.append("research.json: a total/pie/table panel is missing")
else:
    for fn, ms in list(ENGINES.items()) + [("research.json", BRIDGES + NODASH)]:
        for m in ms:
            want = "increase(%s[$__range])" % m
            for name, p in (("total", total), ("pie", pie), ("table", table)):
                if want not in " ".join(exprs(p)):
                    gap.append("research %s lacks %s" % (name, m))
            if fn != "research.json" and not any(want in e for p in panels(dash[fn])
                                                 if p.get("type") == "stat" for e in exprs(p)):
                gap.append("%s has no range tile on %s" % (fn, m))
# Conduit's own tiles read the same counters over the same range as Research.
c = dash.get("conduit.json", {})
for m in BRIDGES[:2]:
    if not any("increase(%s[$__range])" % m in e for p in panels(c) if p.get("type") == "stat" for e in exprs(p)):
        gap.append("conduit.json has no range tile on %s" % m)
show("RECONCILE", gap)

# --- the port panels must say how much of the traffic they describe ------------
cov = find(r, "Port coverage")
show("PORTCOV", [] if cov and all(m in " ".join(exprs(cov)) for m in
                                  ("moav_site_port_bytes_total", "moav_site_traffic_bytes_total"))
     else ["research.json: no Port coverage tile (port bytes over site bytes)"])
PY
)

check BROKEN    "every dashboard is valid JSON" "a dashboard does not parse"
check DUPID     "panel ids are unique within each dashboard" "duplicate panel id"
check DUPREF    "refIds are unique within each panel" "two targets share a refId, so one is dropped"
check NODS      "every target keeps the prometheus datasource" "target without the prometheus datasource"
check BINARY    "traffic panels use decimal units (binary only for memory and disk)" \
                "a traffic panel shows binary units, so it disagrees with the other dashboards by 7% per GB"
check SFKB      "Snowflake's native counters are scaled x1000 on every dashboard" \
                "Snowflake's KB counter is read as bytes or scaled by 1024"
check FIRSTSEEN "every Snowflake per-country query counts a country's first connection" \
                "increase() alone on the per-country counter misses first connections"
check XRAYSUM   "no query reads Xray's dipping sum-of-users total" \
                "reads xray_*_bytes_total, which dips after an Xray restart and inflates increase()/rate()"
check HOSTNET   "no container-network panel includes a host-network container" \
                "includes a host-network container, whose counters are the whole server's interfaces"
check RECREATE  "container range totals add up every incarnation of a recreated container" \
                "max by (name) over a range drops all but one incarnation of a recreated container"
check NODENET   "no panel reads node-exporter's interface counters (its own namespace, not the host's)" \
                "reads node_network_*, which is the node-exporter container's own traffic"
check RAWBYTES  "no tile or chart reads a protocol byte counter raw" \
                "reads a counter that restarts with its engine, so it ignores the time picker"
check FIXEDWIN  "no Conduit tile or table uses a hard-coded window in place of the time picker" \
                "reads a fixed window, so it does not follow the selected range"
check PEERXX    "peers-by-country panels count connected peers, not every provisioned peer" \
                "counts every provisioned peer by country; never-connected peers have no endpoint and read XX"
check PORTCOV   "Research shows how much of sing-box's traffic the port panels cover" \
                "the port panels do not say what share of the traffic they describe"
check SITERATE  "no panel takes a short-window rate of the bucketed site counters" \
                "a short-window rate on a bucketed counter reads 0 or spikes"
check RECONCILE "Research's total, pie and table read the counters the engine dashboards show" \
                "Research and a per-protocol dashboard no longer read the same counters"

# --- the Xray exporter's total must not dip when users reconnect ----------------
python3 - "$ROOT/exporters" >/dev/null <<'PY'
import sys, json, importlib.util
sys.path.insert(0, sys.argv[1] + "/lib")
spec = importlib.util.spec_from_file_location("xrexp", sys.argv[1] + "/xray/main.py")
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
def snap(**users):
    return json.dumps({"stat": [{"name": "user>>>%s@moav>>>traffic>>>uplink" % u, "value": v}
                                for u, v in users.items()]})
seen = []
m.parse_stats_output(snap(a=1000, b=5000));  seen.append(m.traffic_total["up"])
m.parse_stats_output(snap(a=1500, b=5000));  seen.append(m.traffic_total["up"])
# xray restarts: only `a` has reconnected, `b` is absent from the snapshot
m.parse_stats_output(snap(a=10));            seen.append(m.traffic_total["up"])
m.parse_stats_output(snap(a=40, b=7));       seen.append(m.traffic_total["up"])
assert seen == [6000, 6500, 6510, 6547], seen
assert all(y >= x for x, y in zip(seen, seen[1:])), "total went backwards"
PY
[ $? -eq 0 ] \
    && ok "xray exporter's total keeps climbing across an Xray restart" \
    || bad "xray_upload_bytes_total dips when users reconnect after a restart"

# --- every counter Research reads must be produced by something -----------------
if grep -q '"telemt_api_octets_total"' "$ROOT/exporters/telemt/main.py"; then
    ok "telemt_api_octets_total is emitted by the telemt exporter"
else
    bad "Research reads telemt_api_octets_total, which the telemt exporter does not emit"
fi
# shellcheck disable=SC2016  # literal relabel text
if grep -q "replacement: 'trusttunnel_\${1}'" "$ROOT/configs/monitoring/prometheus.yml" \
   && grep -q 'inbound_traffic_bytes|outbound_traffic_bytes' "$ROOT/configs/monitoring/prometheus.yml"; then
    ok "trusttunnel_*_traffic_bytes come from the trusttunnel scrape job's relabel"
else
    bad "Research reads trusttunnel_*_traffic_bytes, but prometheus.yml does not produce those names"
fi

# --- the telemt exporter's byte total must not dip either -----------------------
python3 - "$ROOT/exporters" >/dev/null <<'PY'
import sys, importlib.util
spec = importlib.util.spec_from_file_location("tgexp", sys.argv[1] + "/telemt/main.py")
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
users = lambda **kw: [{"username": u, "total_octets": v} for u, v in kw.items()]
seen = [m.add_user_octets(users(a=1000, b=5000)), m.add_user_octets(users(a=1500, b=5000)),
        # telemt restarts: every user starts again from zero
        m.add_user_octets(users(a=10, b=0)),
        # a user missing from one answer, then back; a malformed row is skipped
        m.add_user_octets(users(a=40)), m.add_user_octets(users(a=40, b=7, c=None))]
assert seen == [6000, 6500, 6510, 6540, 6547], seen
PY
[ $? -eq 0 ] \
    && ok "telemt exporter's byte total keeps climbing across a telemt restart" \
    || bad "telemt_api_octets_total dips when telemt restarts or a user drops out"

# --- an IPv6 endpoint must reach the geoip lookup as a bare address -------------
python3 - "$ROOT/exporters" >/dev/null <<'PY'
import sys, importlib.util
sys.path.insert(0, sys.argv[1] + "/lib")
for kind in ("wireguard", "amneziawg"):
    spec = importlib.util.spec_from_file_location(kind + "exp", "%s/%s/main.py" % (sys.argv[1], kind))
    m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
    f = m.extract_ip_from_endpoint
    assert f("203.0.113.9:51820") == "203.0.113.9", kind
    assert f("[2001:db8::1]:51820") == "2001:db8::1", kind       # was "[2001:db8::1]": every lookup missed
    assert f("[fe80::1%eth0]:51820") == "fe80::1", kind
    assert f("") == "", kind
PY
[ $? -eq 0 ] \
    && ok "WireGuard and AmneziaWG exporters geolocate IPv6 endpoints" \
    || bad "an IPv6 peer endpoint keeps its brackets, so its country always reads XX"

echo ""
echo "  passed: $pass   failed: $fail"
[ "$fail" -eq 0 ] || exit 1
