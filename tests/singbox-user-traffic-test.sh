#!/bin/bash
# sing-box per-user traffic: who moved how many bytes.
#
# sing-box had per-user connection counts but no per-user bytes: the Clash API
# has the byte counters and no user field, the log has the username and no
# bytes. The MahsaNet dashboard needs "traffic of donated users", and the
# default donated protocols (reality, hysteria2) are both sing-box inbounds.
#
# The two sources share one thing: the client's source address. The log says
# "inbound connection from IP:PORT" and then "[user] inbound connection to -"
# under one connection id; the Clash API reports sourceIP/sourcePort per
# connection. Verified against sing-box 1.14.6 for plain VLESS, Hysteria2 (QUIC:
# every stream reports the client's UDP address) and multiplexed VLESS (inner
# streams carry the outer connection's source and log no user of their own).
#
# Traps this pins:
#  - a source port is reused once its connection closes: a later user on the
#    same address must not inherit a connection that is still open;
#  - the poller can meet a connection before the tailer has read its log line:
#    the bytes it carried meanwhile must be credited once it is attributed;
#  - a multiplexed connection logs its user once and opens streams for hours:
#    its source must not age out of the cache while it is in use;
#  - the per-user bytes must add up to the per-protocol bytes, not double them;
#  - connection counting keeps its single owner and its old semantics.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EXP="$ROOT/exporters/singbox/main.py"
pass=0; fail=0
ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }

echo "sing-box per-user traffic (log user joined to Clash bytes on the source address)"

# The exporter persists lifetime state at import; outside the container the
# default /var/lib/moav-exporter-state is not writable, and the warning it
# prints would be flagged as unexpected test output.
STATE_DIR="$(mktemp -d)"
trap 'rm -rf "$STATE_DIR"' EXIT

out=$(SINGBOX_POLL_INTERVAL=1 CLASH_API="http://127.0.0.1:1" EXPORTER_STATE_DIR="$STATE_DIR" python3 - "$ROOT/exporters" <<'PY' 2>&1
import importlib.util, json, os, sys, threading, time, urllib.request
from http.server import BaseHTTPRequestHandler, HTTPServer

def check(name, cond, detail=""):
    print("%s|%s|%s" % ("OK" if cond else "BAD", name, "" if cond else detail))

# A mock Clash API. `snapshots` is replayed one per /connections request; the
# last one repeats.
snapshots, served = [], []
class Clash(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/connections":
            i = min(len(served), len(snapshots) - 1)
            served.append(i)
            body = {"connections": snapshots[i] if snapshots else []}
        else:
            body = {"version": "1.14.6"}
        raw = json.dumps(body).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(raw))); self.end_headers()
        self.wfile.write(raw)
    def log_message(self, *a): pass
clash = HTTPServer(("127.0.0.1", 0), Clash)
threading.Thread(target=clash.serve_forever, daemon=True).start()
os.environ["CLASH_API"] = "http://127.0.0.1:%d" % clash.server_port

sys.path.insert(0, sys.argv[1] + "/lib")
spec = importlib.util.spec_from_file_location("sbexp", sys.argv[1] + "/singbox/main.py")
m = importlib.util.module_from_spec(spec)
sys.stdout, real = open(os.devnull, "w"), sys.stdout       # the module prints at import
spec.loader.exec_module(m)
sys.stdout = real

# --- the log -------------------------------------------------------------------
# Verbatim shapes from sing-box 1.14.6, as the entrypoint's scrubber leaves them.
LOG = """\
INFO [4060751971 0ms] inbound/vless[vless-reality-in]: inbound connection from 172.26.0.4:60220
INFO [4060751971 0ms] inbound/vless[vless-reality-in]: [mahsa01] inbound connection to -
INFO [4060751971 0ms] outbound/direct[direct]: outbound connection to -
INFO [1604441732 0ms] inbound/hysteria2[hysteria2-in]: inbound connection from 172.26.0.5:50463
INFO [1604441732 0ms] inbound/hysteria2[hysteria2-in]: [bob] inbound connection to -
INFO [2437650005 0ms] inbound/vless[vless-reality-in]: inbound connection from 172.26.0.6:42704
INFO [2437650005 0ms] inbound/vless[vless-reality-in]: [alice] inbound connection to -
INFO [2321646972 0ms] inbound/vless[vless-reality-in]: inbound multiplex connection to -
INFO [3111111111 0ms] inbound/hysteria2[hysteria2-in]: inbound packet connection from 172.26.0.7:40000
INFO [3111111111 0ms] inbound/hysteria2[hysteria2-in]: [udp-only] inbound packet connection to -
INFO [3222222222 0ms] inbound/vless[vless-reality-in]: inbound connection from [2001:db8::7]:51000
INFO [3222222222 0ms] inbound/vless[vless-reality-in]: [v6user] inbound connection to -
ERROR [3406667087 1.37s] inbound/vless[vless-reality-in]: process connection from 178.176.84.148:25746: EOF
""".splitlines()
counted = [l for l in LOG if m.parse_log_line(l)]
check("only a TCP user line counts as a connection (UDP and teardown lines do not)",
      len(counted) == 4 and dict(m.user_connections) == {"mahsa01": 1, "bob": 1, "alice": 1, "v6user": 1},
      dict(m.user_connections))
su = dict(m.source_user)
check("the log maps each source address to its user: TCP, QUIC, UDP and bracketed IPv6",
      su == {("172.26.0.4", "60220"): "mahsa01", ("172.26.0.5", "50463"): "bob", ("172.26.0.6", "42704"): "alice",
             ("172.26.0.7", "40000"): "udp-only", ("2001:db8::7", "51000"): "v6user"}, su)
check("a teardown line ('process connection from ...: EOF') maps nothing",
      ("178.176.84.148", "25746") not in su and "3406667087" not in m.conn_source)
check("the inbound tag is never mistaken for a user", "vless-reality-in" not in su.values() and "hysteria2-in" not in su.values())

# --- attribution ------------------------------------------------------------------
A = m.attribute_connection
check("a Clash connection is attributed by source ip + port (the port arrives as a string)",
      A("c-mahsa", "172.26.0.4", "60220") == "mahsa01" and A("c-bob", "172.26.0.5", 50463) == "bob")
check("an unknown source is nobody, and is not pinned", A("c-x", "10.9.9.9", "1") == "" and "c-x" not in m.conn_user)
check("a missing source port is nobody", A("c-y", "172.26.0.4", None) == "" and A("c-z", "", "60220") == "")
# The port is reused by another user while the first connection is still open.
m.remember_source_user("172.26.0.4", "60220", "carol")
check("an open connection keeps its user after its source port is reused", A("c-mahsa", "172.26.0.4", "60220") == "mahsa01")
check("a new connection from the reused port belongs to the new user", A("c-carol", "172.26.0.4", "60220") == "carol")

# --- crediting --------------------------------------------------------------------
C = m.credit_user_bytes
check("the first credit is everything so far; later ones are deltas",
      C("c1", "u", 100, 1000) == (100, 1000) and C("c1", "u", 150, 1800) == (50, 800) and C("c1", "u", 150, 1800) == (0, 0))
check("a counter that went backwards is a reused id: credit the new value, never a negative",
      C("c1", "u", 20, 30) == (20, 30))
m.forget_closed_connections({"c-mahsa"})
check("state for closed connections is dropped",
      set(m.conn_user) == {"c-mahsa"} and set(m.conn_user_bytes_seen) == set(), (set(m.conn_user), set(m.conn_user_bytes_seen)))

# --- the cache: bounded, and a source in use does not age out ------------------------
m.source_user.clear(); m.conn_user.clear()
m.remember_source_user("10.0.0.1", "1", "muxuser")
for i in range(m.SOURCE_USER_CACHE_MAX - 1):
    m.remember_source_user("10.1.0.0", str(i), "filler")
A("mux-stream-1", "10.0.0.1", "1")                 # a new stream on the long-lived connection
for i in range(10):
    m.remember_source_user("10.2.0.0", str(i), "newer")
check("the source cache is bounded", len(m.source_user) == m.SOURCE_USER_CACHE_MAX, len(m.source_user))
check("a source still opening streams (multiplex) survives eviction",
      A("mux-stream-2", "10.0.0.1", "1") == "muxuser")

# --- end to end: the real poller against a mock Clash API ------------------------------
for store in (m.source_user, m.conn_user, m.conn_user_bytes_seen, m.user_bytes_up, m.user_bytes_down,
              m.protocol_bytes_up, m.protocol_bytes_down, m.conn_bytes_seen, m.user_connections):
    store.clear()
m.counted_connection_ids.clear()
def conn(cid, typ, ip, port, up, down):
    return {"id": cid, "upload": up, "download": down,
            "metadata": {"type": typ, "network": "tcp", "sourceIP": ip, "sourcePort": str(port),
                         "destinationIP": "203.0.113.9", "destinationPort": "443", "host": ""}}
V, H = "vless/vless-reality-in", "hysteria2/hysteria2-in"
snapshots[:] = [
    # poll 1: the tailer has not read "late"'s log line yet
    [conn("a", V, "172.26.0.4", 60220, 100, 1000), conn("b", H, "172.26.0.5", 50463, 10, 300),
     conn("late", V, "172.26.0.9", 7000, 5, 50), conn("anon", "mixed/mixed-in", "172.26.0.1", 9, 1, 1)],
    # poll 2: everything grew; a second stream on bob's QUIC connection; "late" is now known
    [conn("a", V, "172.26.0.4", 60220, 150, 1800), conn("b", H, "172.26.0.5", 50463, 10, 900),
     conn("b2", H, "172.26.0.5", 50463, 7, 70), conn("late", V, "172.26.0.9", 7000, 9, 90),
     conn("anon", "mixed/mixed-in", "172.26.0.1", 9, 2, 2)],
    # poll 3: "a" closed; nothing else moved
    [conn("b", H, "172.26.0.5", 50463, 10, 900), conn("b2", H, "172.26.0.5", 50463, 7, 70),
     conn("late", V, "172.26.0.9", 7000, 9, 90), conn("anon", "mixed/mixed-in", "172.26.0.1", 9, 2, 2)],
]
for l in LOG[:5]:
    m.parse_log_line(l)
sys.stdout = open(os.devnull, "w")
threading.Thread(target=m.poll_clash_connections, daemon=True).start()
deadline = time.time() + 15
while not served and time.time() < deadline:
    time.sleep(0.02)
# between poll 1 and poll 2 the log line for "late" arrives
m.parse_log_line("INFO [5550001 0ms] inbound/vless[vless-reality-in]: inbound connection from 172.26.0.9:7000")
m.parse_log_line("INFO [5550001 0ms] inbound/vless[vless-reality-in]: [mahsa02] inbound connection to -")
while len(served) < 4 and time.time() < deadline:
    time.sleep(0.05)
time.sleep(0.2)
sys.stdout = real
check("the poller ran against the mock Clash API", len(served) >= 4, served)
up, down = dict(m.user_bytes_up), dict(m.user_bytes_down)
check("bytes are credited per user and protocol across polls",
      down.get(("mahsa01", V)) == 1800 and up.get(("mahsa01", V)) == 150, (up, down))
check("streams sharing one QUIC source all go to its user",
      down.get(("bob", H)) == 970 and up.get(("bob", H)) == 17, (up.get(("bob", H)), down.get(("bob", H))))
check("a connection attributed late is credited from zero, not from where the first poll left it",
      down.get(("mahsa02", V)) == 90 and up.get(("mahsa02", V)) == 9, (up.get(("mahsa02", V)), down.get(("mahsa02", V))))
check("a connection with no user (the local mixed inbound) is credited to nobody",
      all(u in ("mahsa01", "bob", "mahsa02") for u, _ in down), sorted(down))
check("both directions exist for every user series (a dashboard adds up + down per series)", set(up) == set(down))
pd = dict(m.protocol_bytes_down)
check("per-user bytes add up to the per-protocol bytes for attributed inbounds",
      sum(v for (u, p), v in down.items() if p == V) == pd.get(V) == 1890
      and sum(v for (u, p), v in down.items() if p == H) == pd.get(H) == 970, (down, pd))
check("the poller does not count connections for log-attributed users (the tailer owns that)",
      dict(m.user_connections) == {"mahsa01": 1, "bob": 1, "mahsa02": 1}, dict(m.user_connections))
check("per-connection state is pruned when a connection closes", "a" not in m.conn_user and "a" not in m.conn_user_bytes_seen)

# --- an exporter restart ------------------------------------------------------------
# The source map is in memory and the tailer starts at the end of the log. After a
# restart a connection that was already open had no owner, for as long as it lived
# (seen on sing-box 1.14.6: 4 MB of 6 MB unattributed). The tail of the log is
# replayed for owners only.
import tempfile
logf = os.path.join(tempfile.mkdtemp(), "sing-box.log")
open(logf, "w").write("\n".join(LOG) + "\n")
with m.source_lock:
    m.source_user.clear()
m.conn_source.clear(); m.conn_user.clear()
before = dict(m.user_connections)
used = m.prime_source_users(logf)
check("a restart relearns who owns the connections already open, from the log on disk",
      used >= 10 and A("after-restart", "172.26.0.4", "60220") == "mahsa01"
      and A("after-restart-udp", "172.26.0.7", "40000") == "udp-only", (used, dict(m.source_user)))
check("replaying the log counts no connection twice", dict(m.user_connections) == before, dict(m.user_connections))
# Only the end of a large log is read, and the line the seek lands in is dropped.
old_cap, m.LOG_PRIME_BYTES = m.LOG_PRIME_BYTES, len("\n".join(LOG[-3:])) + 11    # lands inside the 4th line from the end
with m.source_lock:
    m.source_user.clear()
m.conn_source.clear()
m.prime_source_users(logf)
check("only the tail of a large log is replayed", ("2001:db8::7", "51000") in m.source_user
      and ("172.26.0.4", "60220") not in m.source_user, dict(m.source_user))
m.LOG_PRIME_BYTES = old_cap
check("a missing log is not an error", m.prime_source_users(logf + ".absent") == 0)

# --- exposition ---------------------------------------------------------------------
web = HTTPServer(("127.0.0.1", 0), m.MetricsHandler)
threading.Thread(target=web.serve_forever, daemon=True).start()
text = urllib.request.urlopen("http://127.0.0.1:%d/metrics" % web.server_port, timeout=5).read().decode()
check("singbox_user_bytes_up/down are exposed with user and protocol labels",
      'singbox_user_bytes_down{user="mahsa01",protocol="%s"} 1800' % V in text
      and 'singbox_user_bytes_up{user="bob",protocol="%s"} 17' % H in text
      and "# TYPE singbox_user_bytes_up counter" in text and "# TYPE singbox_user_bytes_down counter" in text)
# #297: a user must never share a series with a destination or a client address.
leak = [l for l in text.splitlines() if "user=" in l and any(x in l for x in ("172.26.", "203.0.113", "host=", "source", "dest"))]
check("no per-user series carries a client address or a destination", not leak, leak[:2])
PY
)
if [ -z "$out" ] || grep -q '^Traceback' <<<"$out"; then
    bad "the tests did not run: $(tail -4 <<<"$out")"
else
    while IFS='|' read -r verdict name detail; do
        case "$verdict" in
            OK)  ok "$name" ;;
            BAD) bad "$name${detail:+ ($detail)}" ;;
            *)   [ -n "$verdict" ] && bad "unexpected test output: $verdict $name" ;;
        esac
    done <<<"$out"
fi

# The tailer must hand UDP session lines to the parser, or a Hysteria2 user who
# only moves UDP never gets a source address.
grep -q '"inbound packet connection" in line' "$EXP" \
    && ok "the tailer passes UDP session lines to the parser" \
    || bad "the tailer filters out 'inbound packet connection' lines"
# Owners are replayed before the tailer seeks to the end, on every attach.
awk '/^def tail_singbox_log/ { f=1; next } f && /^def / { f=0 } f && /prime_source_users\(path\)/ { p=NR } f && /SEEK_END/ { e=NR } END { exit !(p && e && p < e) }' "$EXP" \
    && ok "the tailer replays connection owners before it seeks to the end of the log" \
    || bad "the tailer does not prime connection owners on attach: an exporter restart orphans open connections"

echo ""
echo "  passed: $pass   failed: $fail"
[ "$fail" -eq 0 ] || exit 1
