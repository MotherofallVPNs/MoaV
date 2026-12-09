#!/bin/bash
# Regression test: the sing-box and Xray exporters keep LIFETIME counters.
#
# Both used to hold their cumulative series in memory, so every restart of the
# exporter (or of its container) read as a reset: per-user connections, country
# counts and byte totals went back to zero on the dashboards. They now keep them
# in a state file on the moav_exporter_state volume, through
# exporters/lib/lifetime.py, the way the Snowflake and Conduit exporters do.
#
# This runs the real exporters as processes against stand-ins for what they read
# (a Clash API server and a log for sing-box; the snapshot files the xray
# container publishes for Xray), and restarts them:
#   * a SIGTERM restart and a SIGKILL restart both lose nothing and count
#     nothing twice, including bytes of connections that stayed open across it
#   * a source reset (a Clash byte counter that goes down, the xray stats API
#     starting again, the logstats writer's epoch changing, even while the
#     exporter was down) never lowers a series
#   * gauges stay live: active users are not carried over
#   * a corrupt, wrong-shaped or missing state file is logged once and ignored:
#     start from zero, never crash
# plus the helper's own contract (tmp-then-rename, owner-only, at most one
# write per interval) and the compose / image wiring.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pass=0; fail=0
ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }

echo "exporters: lifetime counters survive restarts and source resets"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

consume() {
    local out="$1"
    if [ -z "$out" ] || grep -q '^Traceback' "$WORK"/*.err; then
        bad "the tests did not run: $(tail -4 "$WORK"/*.err)"
        return
    fi
    while IFS='|' read -r verdict name detail; do
        case "$verdict" in
            OK)  ok "$name" ;;
            BAD) bad "$name${detail:+ ($detail)}" ;;
            *)   [ -n "$verdict" ] && bad "unexpected test output: $verdict $name" ;;
        esac
    done <<<"$out"
}

# --- the helper, on its own --------------------------------------------------------
out=$(python3 -I - "$ROOT/exporters/lib" "$WORK" <<'PY' 2>"$WORK/helper.err"
import json, os, stat, sys, time
sys.path.insert(0, sys.argv[1])
import lifetime
work = sys.argv[2]

def check(name, cond, detail=""):
    print("%s|%s|%s" % ("OK" if cond else "BAD", name, "" if cond else " ".join(str(detail).split())[:400]))

seen = {}
steps = [lifetime.advance(seen, "a", v) for v in (100, 150, 150, 30, 40)]
check("advance: a counter that went down is all new, the rest are differences",
      steps == [100, 50, 0, 30, 10], str(steps))
total = sum(steps)
check("advance: the running total never decreases", total == 190, str(total))

check("counter_map keeps non-negative ints and drops the rest",
      lifetime.counter_map({"a": 1, "b": -1, "c": "x", "d": True, "e": 2.5, 3: 4})
      == {"a": 1, "3": 4}, str(lifetime.counter_map({"a": 1, "b": -1, "c": "x", "d": True, "e": 2.5, 3: 4})))
check("counter_map of a non-dict is empty", lifetime.counter_map([1, 2]) == {} and lifetime.counter_map(None) == {})

d = os.path.join(work, "helper")
st = lifetime.Store("demo", state_dir=d, interval=0.3)
check("a missing file loads as empty", st.load() == {})
check("save writes, load reads it back",
      st.save({"n": {"x": 5}}) and st.load().get("n") == {"x": 5})
path = os.path.join(d, "demo.json")
check("the state file is one file per exporter, named after it", os.listdir(d) == ["demo.json"], str(os.listdir(d)))
check("the state file is owner-only", stat.S_IMODE(os.stat(path).st_mode) == 0o600,
      oct(stat.S_IMODE(os.stat(path).st_mode)))

# At most one write per interval: save_if_due, as the poll loops call it.
calls = []
st2 = lifetime.Store("burst", state_dir=d, interval=0.3)
for _ in range(20):
    st2.save_if_due(lambda: calls.append(1) or {"k": 1})
check("save_if_due writes once, not on every call", len(calls) == 1, str(len(calls)))
time.sleep(0.35)
st2.save_if_due(lambda: calls.append(1) or {"k": 1})
check("...and again once the interval has passed", len(calls) == 2, str(len(calls)))

# tmp-then-rename: a reader never sees a half-written file, and none is left.
check("no temporary file is left behind", not [f for f in os.listdir(d) if f.endswith(".tmp")], str(os.listdir(d)))

# Corrupt state: ignored, once, never raised.
for label, body in (("truncated JSON", '{"format": 1, "n": {"x"'), ("binary junk", "\x00\xff\xfe"),
                    ("a list", "[1, 2]"), ("another format", '{"format": 99, "n": {"x": 1}}'),
                    ("an empty file", "")):
    with open(path, "w", errors="replace") as fh:
        fh.write(body)
    check("a corrupt state file (%s) loads as empty, no exception" % label, st.load() == {})

# An unwritable volume: logged once, never raised.
bad_store = lifetime.Store("nope", state_dir="/proc/definitely/not/writable")
check("an unwritable state dir makes save return False, not raise",
      bad_store.save({"a": 1}) is False and bad_store.save({"a": 2}) is False)
PY
)
consume "$out"

# --- the real exporters, restarted ---------------------------------------------------
out=$(python3 -I - "$ROOT" "$WORK" <<'PY' 2>"$WORK/drivers.err"
import json, os, re, signal, socket, subprocess, sys, threading, time, urllib.request
from http.server import BaseHTTPRequestHandler, HTTPServer

ROOT, W = sys.argv[1], sys.argv[2]

def check(name, cond, detail=""):
    print("%s|%s|%s" % ("OK" if cond else "BAD", name, "" if cond else " ".join(str(detail).split())[:400]))

def free_port():
    s = socket.socket(); s.bind(("127.0.0.1", 0)); p = s.getsockname()[1]; s.close(); return p

def scrape(port):
    try:
        body = urllib.request.urlopen("http://127.0.0.1:%d/metrics" % port, timeout=3).read().decode()
    except Exception:
        return None
    series, counters = {}, set()
    for line in body.splitlines():
        if line.startswith("# TYPE") and line.endswith(" counter"):
            counters.add(line.split()[2])
        elif line and not line.startswith("#"):
            key, _, val = line.rpartition(" ")
            series[key] = float(val)
    return {k: v for k, v in series.items() if k.split("{")[0] in counters}, series

def counters_of(port):
    r = scrape(port)
    return r[0] if r else {}

def all_of(port):
    r = scrape(port)
    return r[1] if r else {}

def wait_for(pred, timeout=10.0):
    end = time.time() + timeout
    while time.time() < end:
        try:
            if pred():
                return True
        except Exception:
            pass
        time.sleep(0.1)
    return False

class Exporter:
    def __init__(self, tag, script, env, port):
        self.port, self.err = port, os.path.join(W, "%s.log" % tag)
        e = dict(os.environ, **env)
        self.out = open(self.err, "w")
        self.p = subprocess.Popen([sys.executable, "-u", script], env=e,
                                  stdout=self.out, stderr=subprocess.STDOUT, cwd=W)
        self.up = wait_for(lambda: scrape(port) is not None)
    def log(self):
        self.out.flush(); return open(self.err, errors="replace").read()
    def term(self):
        self.p.send_signal(signal.SIGTERM)
        try:
            return self.p.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.p.kill(); return "hung"
    def kill9(self):
        self.p.kill(); self.p.wait()

def series_ge(before, after):
    """Names of series that went DOWN between two readings."""
    return [k for k, v in before.items() if after.get(k, 0) < v]

# ============================== sing-box ====================================================
STUB = os.path.join(W, "stub"); os.makedirs(STUB)
open(os.path.join(STUB, "geoip.py"), "w").write(
    'T = {"1.1.1.1": "IR", "2.2.2.2": "DE", "3.3.3.3": "IR"}\n'
    'class GeoIPLookup:\n    def lookup(self, ip):\n        return T.get(ip, "XX")\n')

CONNS = []
class Clash(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.startswith("/connections"):
            body = json.dumps({"connections": CONNS}).encode()
        elif self.path.startswith("/version"):
            body = b'{"version": "test"}'
        else:
            self.send_response(404); self.end_headers(); return
        self.send_response(200); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
clash = HTTPServer(("127.0.0.1", 0), Clash)
threading.Thread(target=clash.serve_forever, daemon=True).start()

def conn(cid, ip, port, inbound, up, down):
    return {"id": cid, "upload": up, "download": down,
            "metadata": {"sourceIP": ip, "sourcePort": str(port), "inboundName": inbound,
                         "network": "tcp", "destinationIP": "9.9.9.9", "host": "example.org",
                         "destinationPort": "443"}}

SB_LOG = os.path.join(W, "sing-box.log")
open(SB_LOG, "w").close()
def log_conn(cid, ip, port, inbound, user):
    with open(SB_LOG, "a") as fh:
        fh.write("2026/12/09 01:00:00 INFO [%s 0ms] inbound/vless[%s]: inbound connection from %s:%s\n"
                 % (cid, inbound, ip, port))
        fh.write("2026/12/09 01:00:00 INFO [%s 1ms] inbound/vless[%s]: [%s] inbound connection to example.org:443\n"
                 % (cid, inbound, user))

sb_port = free_port()
sb_env = {"PYTHONPATH": "%s:%s" % (STUB, os.path.join(ROOT, "exporters", "lib")),
          "CLASH_API": "http://127.0.0.1:%d" % clash.server_port, "CLASH_TOKEN": "t",
          "SINGBOX_POLL_INTERVAL": "0.2", "SINGBOX_LOG_PATH": SB_LOG,
          "SINGBOX_EXPORTER_PORT": str(sb_port),
          "EXPORTER_STATE_DIR": os.path.join(W, "sb-state"), "EXPORTER_STATE_SAVE_INTERVAL": "0.2",
          "SITE_ANALYTICS_STATE": os.path.join(W, "sb-sitestats.json")}
SB = os.path.join(ROOT, "exporters", "singbox", "main.py")
SB_STATE = os.path.join(W, "sb-state", "singbox.json")

def sb_start(tag):
    e = Exporter(tag, SB, sb_env, sb_port)
    wait_for(lambda: "Log tailer attached" in e.log())
    return e

def val(series, name):
    return series.get(name, 0)

UP = 'singbox_protocol_bytes_up{protocol="vless-in"}'
DOWN = 'singbox_protocol_bytes_down{protocol="vless-in"}'
UUP = 'singbox_user_bytes_up{user="alice",protocol="vless-in"}'

e1 = sb_start("sb1")
check("sing-box: a first start with no state file serves, and says so",
      e1.up and "no state file yet" in e1.log(), e1.log()[-300:])
CONNS[:] = [conn("c1", "1.1.1.1", 5001, "vless-in", 1000, 5000),
            conn("c2", "2.2.2.2", 6000, "hy2-in", 200, 300)]
log_conn("111111", "1.1.1.1", 5001, "vless-in", "alice")
log_conn("222222", "2.2.2.2", 6000, "hy2-in", "bob")
ok1 = wait_for(lambda: (lambda s: val(s, 'singbox_user_connections{user="alice"}') == 1
                        and val(s, 'singbox_user_connections{user="bob"}') == 1
                        and val(s, UP) == 1000 and val(s, UUP) == 1000)(counters_of(sb_port)))
s = counters_of(sb_port)
check("sing-box: connections, countries, protocol and per-user bytes are counted",
      ok1 and val(s, 'singbox_connections_by_country{country="IR"}') == 1
      and val(s, 'singbox_connections_by_country{country="DE"}') == 1
      and val(s, 'singbox_protocol_connections{protocol="vless-in"}') == 1, str(s))
check("sing-box: active users is live while the exporter runs",
      val(all_of(sb_port), "singbox_active_users") == 2)

# A source reset: sing-box (or a reused id) hands back a smaller upload counter.
samples = [s]
CONNS[0] = conn("c1", "1.1.1.1", 5001, "vless-in", 100, 6000)
wait_for(lambda: val(counters_of(sb_port), UP) == 1100)
samples.append(counters_of(sb_port))
CONNS[0] = conn("c1", "1.1.1.1", 5001, "vless-in", 400, 6000)
wait_for(lambda: val(counters_of(sb_port), UP) == 1400)
samples.append(counters_of(sb_port))
s = samples[-1]
check("sing-box: a Clash byte counter that goes down adds the new value and lowers nothing",
      val(samples[1], UP) == 1100 and val(samples[1], DOWN) == 6000 and val(s, UP) == 1400
      and val(s, UUP) == 1400 and not any(series_ge(a, b) for a, b in zip(samples, samples[1:])),
      str([val(x, UP) for x in samples]))

before = counters_of(sb_port)
time.sleep(0.6)                                 # one more save interval
code = e1.term()
check("sing-box: SIGTERM stops it cleanly and leaves a state file", code == 0 and os.path.exists(SB_STATE), str(code))
try:
    saved = json.load(open(SB_STATE))
except Exception as exc:
    saved = {}
check("sing-box: the state file holds the lifetime counters",
      saved.get("user_connections") == {"alice": 1, "bob": 1} and saved.get("protocol_bytes_up", {}).get("vless-in") == 1400,
      str(saved)[:300])

# Restart with sing-box unchanged: c1 and c2 are still open.
e2 = sb_start("sb2")
after = counters_of(sb_port)
check("sing-box: after an exporter restart every counter is where it was (nothing zeroed)",
      e2.up and after == before and len(before) > 8, "%s != %s" % (after, before))
time.sleep(1.0)                                  # five polls over the still-open connections
after = counters_of(sb_port)
check("sing-box: connections still open across the restart are not counted a second time",
      after == before, str({k: (before.get(k), v) for k, v in after.items() if before.get(k) != v}))
live = all_of(sb_port)
check("sing-box: gauges are live, not carried over (no active users, users still totalled)",
      val(live, "singbox_active_users") == 0 and val(live, "singbox_total_users") == 2,
      "%s/%s" % (val(live, "singbox_active_users"), val(live, "singbox_total_users")))

CONNS[0] = conn("c1", "1.1.1.1", 5001, "vless-in", 900, 6000)
CONNS.append(conn("c3", "3.3.3.3", 7000, "vless-in", 50, 60))
log_conn("333333", "3.3.3.3", 7000, "vless-in", "alice")
wait_for(lambda: val(counters_of(sb_port), UP) == 1950 and val(counters_of(sb_port), UUP) == 1950
         and val(counters_of(sb_port), 'singbox_user_connections{user="alice"}') == 2)
s = counters_of(sb_port)
check("sing-box: counting resumes on top of the restored totals",
      val(s, UP) == 1950 and val(s, 'singbox_user_connections{user="alice"}') == 2
      and val(s, 'singbox_connections_by_country{country="IR"}') == 2
      and val(s, 'singbox_protocol_connections{protocol="vless-in"}') == 2 and val(s, UUP) == 1950,
      str({k: v for k, v in s.items() if "alice" in k or "vless" in k or "IR" in k}))

# A hard kill (OOM, docker kill): only what came after the last periodic write can be lost.
time.sleep(0.8)
before = counters_of(sb_port)
e2.kill9()
e3 = sb_start("sb3")
after = counters_of(sb_port)
check("sing-box: a SIGKILL restart resumes from the last periodic write",
      e3.up and after == before, str({k: (before.get(k), v) for k, v in after.items() if before.get(k) != v}))
e3.term()

# Corrupt state: logged once, ignored, no crash; the file is replaced by the next write.
open(SB_STATE, "w").write('{"format": 1, "user_connections": {"alice"')
e4 = sb_start("sb4")
s4 = counters_of(sb_port)
wait_for(lambda: (lambda d: isinstance(d, dict) and d.get("format") == 1)(
    json.load(open(SB_STATE)) if os.path.exists(SB_STATE) else None))
try:
    healed = isinstance(json.load(open(SB_STATE)), dict)
except Exception:
    healed = False
check("sing-box: a corrupt state file is logged once and ignored; the exporter serves",
      e4.up and e4.p.poll() is None and e4.log().count("ignoring unreadable state file") == 1
      and 'singbox_user_connections{user="alice"}' not in s4, e4.log()[-300:])
check("sing-box: ...and the next write replaces it with a valid one", healed)
e4.term()

# Wrong-shaped values are dropped one by one; the good ones are kept.
os.makedirs(os.path.dirname(SB_STATE), exist_ok=True)
json.dump({"format": 1, "user_connections": {"carol": 4, "bad": "x", "neg": -1},
           "protocol_bytes_up": [1, 2], "country_connections": {"IR": True, "DE": 7},
           "conn_bytes_seen": {"c9": [1, "x"], "c8": [3, 4]}}, open(SB_STATE, "w"))
CONNS[:] = []
e5 = sb_start("sb5")
s5 = counters_of(sb_port)
check("sing-box: wrong-shaped entries in a state file are dropped, valid ones kept",
      e5.up and val(s5, 'singbox_user_connections{user="carol"}') == 4
      and 'singbox_user_connections{user="bad"}' not in s5 and 'singbox_user_connections{user="neg"}' not in s5
      and val(s5, 'singbox_connections_by_country{country="DE"}') == 7
      and 'singbox_connections_by_country{country="IR"}' not in s5, str(s5))
e5.term()

# ============================== Xray ========================================================
XM = os.path.join(W, "xray-metrics"); os.makedirs(XM)
def put(name, obj):
    tmp = os.path.join(XM, name + ".tmp")
    json.dump(obj, open(tmp, "w")); os.replace(tmp, os.path.join(XM, name))

def stats(users, inbounds):
    ent = []
    for u, (up, down) in users.items():
        ent += [{"name": "user>>>%s@moav>>>traffic>>>uplink" % u, "value": up},
                {"name": "user>>>%s@moav>>>traffic>>>downlink" % u, "value": down}]
    put("xray-stats-user.json", {"stat": ent})
    ent = []
    for t, (up, down) in inbounds.items():
        ent += [{"name": "inbound>>>%s>>>traffic>>>uplink" % t, "value": up},
                {"name": "inbound>>>%s>>>traffic>>>downlink" % t, "value": down}]
    put("xray-stats-inbound.json", {"stat": ent})

def logsnap(epoch, users, countries, previous=None):
    put("xray-logstats.json", {"version": 1, "epoch": epoch, "written": time.time(),
                               "user_connections": users, "active_users": sorted(users),
                               "country_connections": countries,
                               "active_users_by_country": {}, "site_metrics": [],
                               "previous": previous})

xr_port = free_port()
xr_env = {"XRAY_STATE_DIR": XM, "XRAY_STATS_INTERVAL": "0.2", "XRAY_EXPORTER_PORT": str(xr_port),
          "EXPORTER_STATE_DIR": os.path.join(W, "xr-state"), "EXPORTER_STATE_SAVE_INTERVAL": "0.2"}
XR = os.path.join(ROOT, "exporters", "xray", "main.py")
XR_STATE = os.path.join(W, "xr-state", "xray.json")
def xr_start(tag):
    return Exporter(tag, XR, xr_env, xr_port)

AUP = 'xray_user_upload_bytes{user="alice"}'
ADOWN = 'xray_user_download_bytes{user="alice"}'
IUP = 'xray_inbound_upload_bytes{inbound="vless-xhttp"}'
IDOWN = 'xray_inbound_download_bytes{inbound="vless-xhttp"}'
ACONN = 'xray_user_connections{user="alice"}'
IR = 'xray_connections_by_country{country="IR"}'

stats({"alice": (1000, 4000), "bob": (10, 20)}, {"vless-xhttp": (1010, 4020), "api-in": (5, 5)})
logsnap("E1", {"alice": 3, "bob": 1}, {"IR": 3, "DE": 1})
x1 = xr_start("xr1")
wait_for(lambda: val(counters_of(xr_port), AUP) == 1000 and val(counters_of(xr_port), ACONN) == 3)
s = counters_of(xr_port)
check("xray: bytes per user and inbound, and the log-derived counts, are served",
      x1.up and val(s, AUP) == 1000 and val(s, IUP) == 1010 and val(s, 'xray_upload_bytes_total') == 1010
      and val(s, ACONN) == 3 and val(s, IR) == 3 and not any("api-in" in k for k in s), str(s))

# xray restarts: its stats API starts again, and the logstats writer begins epoch E2
# after handing over what the epoch the exporter was reading counted at the end.
samples = [s]
stats({"alice": (50, 90), "bob": (10, 20)}, {"vless-xhttp": (60, 100)})
logsnap("E2", {"alice": 2}, {"IR": 2},
        previous={"epoch": "E1", "user_connections": {"alice": 5, "bob": 1}, "country_connections": {"IR": 5, "DE": 1}})
wait_for(lambda: val(counters_of(xr_port), AUP) == 1050 and val(counters_of(xr_port), ACONN) == 7 and val(counters_of(xr_port), IUP) == 1070)
s = counters_of(xr_port)
samples.append(s)
check("xray: a restart of xray (stats API starts again) lowers no byte series",
      val(s, AUP) == 1050 and val(s, ADOWN) == 4090 and val(s, IUP) == 1070 and val(s, IDOWN) == 4120
      and val(s, 'xray_upload_bytes_total') == 1060 and val(s, 'xray_download_bytes_total') == 4110
      and not series_ge(samples[0], samples[1]), str({k: v for k, v in s.items() if "bytes" in k}))
check("xray: ...and the connections its logstats writer counted before the epoch change are kept",
      val(s, ACONN) == 7 and val(s, IR) == 7 and val(s, 'xray_user_connections{user="bob"}') == 1
      and val(s, 'xray_total_connections') == 8, str({k: v for k, v in s.items() if "conn" in k}))

time.sleep(0.5)
before = counters_of(xr_port)
code = x1.term()
check("xray: SIGTERM stops it cleanly and leaves a state file", code == 0 and os.path.exists(XR_STATE), str(code))
x2 = xr_start("xr2")
after = counters_of(xr_port)
check("xray: after an exporter restart every counter is where it was (nothing zeroed)",
      x2.up and after == before and len(before) > 8, "%s != %s" % (after, before))
time.sleep(1.0)
after = counters_of(xr_port)
check("xray: the same snapshots read again after the restart add nothing (no double count)",
      after == before, str({k: (before.get(k), v) for k, v in after.items() if before.get(k) != v}))

stats({"alice": (80, 90), "bob": (10, 20)}, {"vless-xhttp": (90, 100)})
logsnap("E2", {"alice": 4}, {"IR": 4},
        previous={"epoch": "E1", "user_connections": {"alice": 5, "bob": 1}, "country_connections": {"IR": 5, "DE": 1}})
wait_for(lambda: val(counters_of(xr_port), AUP) == 1080 and val(counters_of(xr_port), ACONN) == 9 and val(counters_of(xr_port), IUP) == 1100)
s = counters_of(xr_port)
check("xray: counting resumes on top of the restored totals",
      val(s, AUP) == 1080 and val(s, IUP) == 1100 and val(s, ACONN) == 9 and val(s, IR) == 9, str(s))
time.sleep(0.6)
x2.term()

# xray restarts WHILE the exporter is down: the new writer carries the old one's final totals.
stats({"alice": (30, 40), "bob": (10, 20)}, {"vless-xhttp": (30, 40)})
logsnap("E3", {"alice": 1}, {"IR": 1},
        previous={"epoch": "E2", "user_connections": {"alice": 6}, "country_connections": {"IR": 6}})
x3 = xr_start("xr3")
wait_for(lambda: val(counters_of(xr_port), ACONN) == 12 and val(counters_of(xr_port), AUP) == 1110)
s = counters_of(xr_port)
check("xray: an xray restart while the exporter was down loses neither bytes nor connections",
      val(s, AUP) == 1110 and val(s, IUP) == 1130 and val(s, ACONN) == 12 and val(s, IR) == 12
      and val(s, 'xray_connections_by_country{country="DE"}') == 1, str(s))
before = counters_of(xr_port)
time.sleep(0.8)
x3.kill9()
x4 = xr_start("xr4")
after = counters_of(xr_port)
check("xray: a SIGKILL restart resumes from the last periodic write",
      x4.up and after == before, str({k: (before.get(k), v) for k, v in after.items() if before.get(k) != v}))
x4.term()

open(XR_STATE, "w").write("\x00\x00not json")
stats({"alice": (7, 8)}, {})
logsnap("E9", {"alice": 1}, {"IR": 1})
x5 = xr_start("xr5")
wait_for(lambda: val(counters_of(xr_port), ACONN) == 1 and val(counters_of(xr_port), AUP) == 7)
s = counters_of(xr_port)
check("xray: a corrupt state file is logged once and ignored; counting starts from zero",
      x5.up and x5.p.poll() is None and x5.log().count("ignoring unreadable state file") == 1
      and val(s, ACONN) == 1 and val(s, AUP) == 7, x5.log()[-300:])
x5.term()
check("xray: ...and the next write replaced it with a valid one", isinstance(json.load(open(XR_STATE)), dict))

clash.shutdown()
PY
)
consume "$out"

# --- wiring: volume, images, update mapping, metric names ------------------------------
C="$ROOT/docker-compose.yml"
svc_block() { awk -v n="$1" '$0 ~ "^  " n ":$" {f=1; next} f && /^  [a-z0-9_-]+:$/ {exit} f' "$C"; }
for s in singbox-exporter xray-exporter; do
    svc_block "$s" | grep -q '^      - moav_exporter_state:/var/lib/moav-exporter-state$' \
        && ok "$s mounts moav_exporter_state at /var/lib/moav-exporter-state" \
        || bad "$s does not mount the exporter state volume"
    svc_block "$s" | grep -q '^    read_only: true$' && svc_block "$s" | grep -q '^      - ALL$' \
        && ok "$s stays read_only with cap_drop ALL" \
        || bad "$s lost read_only / cap_drop ALL"
    svc_block "$s" | grep -qE 'EXPORTER_STATE_DIR' \
        && bad "$s overrides EXPORTER_STATE_DIR; the default is the mounted volume" \
        || ok "$s uses the default state dir (the mounted volume)"
done
grep -q 'COPY lib/lifetime.py' "$ROOT/exporters/singbox/Dockerfile" \
    && grep -q 'COPY lib/lifetime.py' "$ROOT/exporters/xray/Dockerfile" \
    && ok "both exporter images carry lifetime.py" \
    || bad "an exporter image does not COPY lib/lifetime.py"
grep -qE '^  moav_exporter_state:' "$C" && ok "the moav_exporter_state volume is declared" || bad "moav_exporter_state is not declared"

echo ""
echo "  passed: $pass   failed: $fail"
[ "$fail" -eq 0 ] || exit 1
