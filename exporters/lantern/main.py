#!/usr/bin/env python3
"""
Lantern (lantern-box) Prometheus exporter.

lantern-box is a sing-box fork that serves five protocols from one process
(Shadowsocks-2022, Samizdat, Reflex, Hysteria2, ALGeneva), so the question a
dashboard has to answer is "which of the five carries the traffic". Two sources:

  * lantern-box's Clash API, GET /connections. The release binary is built with
    with_clash_api (and without with_v2ray_api, so there is no stats service).
    Each OPEN connection carries `metadata.type` = "<inbound type>/<inbound
    tag>" ("shadowsocks/shadowsocks-in", "http/algeneva-in", ...), its byte
    counters and the client's source address; the answer also carries the
    process-wide uploadTotal/downloadTotal. The inbound tag is the breakdown.

  * The state file the lantern entrypoint publishes on every start
    (/var/lib/moav-metrics/lantern.json): which protocols are served, how many
    users are provisioned, and the Clash API port and secret.

What is NOT here, because nothing exposes it:

  * Per-user series. The Clash API has no user field. lantern-box's log names
    the user for Shadowsocks, Hysteria2 and ALGeneva only (Samizdat and Reflex
    never log who connected), and only at `info`, where every line also carries
    the destination. A per-user chart that silently misses two of the five
    protocols would be wrong, so there is none.
  * The bytes of a connection that opens and closes between two polls, by
    protocol. /connections lists open connections only. The process totals do
    count them, so the difference is published as lantern_unattributed_bytes_*
    rather than hidden: totals are exact, the per-protocol split is a sample.

Secrets and privacy:
  * The Clash API secret is minted by the lantern entrypoint on every start and
    handed over in the state file (owner-only, on a volume only the two
    containers mount). It is never in this container's environment (`docker
    inspect` prints Config.Env), never logged, and sent only to the configured
    host: redirects are refused.
  * A connection's source address is used to count distinct clients and to look
    up a country, and its destination is never read. Neither is ever a label,
    a log line or stored.

Idle unless ENABLE_LANTERN=true: no polling, lantern_enabled 0, a green target.
"""

import json
import os
import re
import threading
import time
import urllib.error
import urllib.request
from collections import defaultdict
from http.server import HTTPServer, BaseHTTPRequestHandler

try:
    from geoip import GeoIPLookup
except ImportError:                      # the module is optional outside the image
    GeoIPLookup = None

PORT = int(os.environ.get("LANTERN_EXPORTER_PORT", "9107"))
ENABLED = os.environ.get("ENABLE_LANTERN", "false").strip().lower() == "true"
STATE_FILE = os.environ.get("LANTERN_STATE_FILE", "/var/lib/moav-metrics/lantern.json")
CLASH_HOST = os.environ.get("LANTERN_CLASH_HOST", "moav-lantern")
# Open connections only are visible, so a faster poll attributes more of the
# traffic to a protocol. One small local request; never faster than 2 seconds.
POLL_INTERVAL = max(2, min(300, int(os.environ.get("LANTERN_POLL_INTERVAL", "5"))))
HTTP_TIMEOUT = float(os.environ.get("LANTERN_HTTP_TIMEOUT", "5"))
# /connections grows with the number of open connections (about 400 bytes
# each). Refuse to parse an answer that would not fit this container's memory.
MAX_BODY_BYTES = max(65536, int(os.environ.get("LANTERN_MAX_BODY_BYTES", str(16 * 1024 * 1024))))

# The protocol label is one of these, or "other": the cardinality is fixed no
# matter what the API returns.
PROTOCOLS = ("shadowsocks", "samizdat", "reflex", "hysteria2", "algeneva")
OTHER = "other"

SECRET_RE = re.compile(r"^[A-Za-z0-9]{16,128}$")
COUNTRY_RE = re.compile(r"^[A-Z]{2}$")
VERSION_RE = re.compile(r"[^A-Za-z0-9_.+-]")

lock = threading.Lock()
geoip = GeoIPLookup() if GeoIPLookup else None


def new_metrics():
    return {
        "up": 0,                                   # the last poll succeeded
        "version": "",
        "users": 0,                                # provisioned (state file)
        "served": set(),                           # protocols the bearer serves
        "active_connections": defaultdict(int),    # protocol -> open now
        "active_clients": defaultdict(int),        # protocol -> distinct source addresses now
        "active_clients_total": 0,                 # distinct source addresses across protocols
        "connections": defaultdict(int),           # protocol -> connections first seen
        "bytes_up": defaultdict(int),              # protocol -> client-to-destination bytes
        "bytes_down": defaultdict(int),            # protocol -> destination-to-client bytes
        "total_up": 0,                             # process totals, accumulated across restarts
        "total_down": 0,
        "unattributed_up": 0,                      # total minus the per-protocol sum
        "unattributed_down": 0,
        "country": defaultdict(int),               # country -> connections first seen
    }


metrics = new_metrics()

# Poller state. Byte counters are per OPEN connection, so deltas are accumulated
# per connection id: summing raw values would re-count everything still open.
conn_seen = {}            # connection id -> (upload, download) already credited
prev_totals = None        # (uploadTotal, downloadTotal) at the last poll
instance = None           # the bearer process the above belongs to
primed = False            # the first poll after start only sets baselines
STARTED_AT = time.time()  # a bearer that started after this did nothing unseen


# --- inputs ------------------------------------------------------------------

def read_state(path=None):
    """The state file the lantern entrypoint publishes, or None.

    None covers every "nothing to poll" case: no file yet, unreadable, not
    JSON, or a bearer that published enabled=false. A malformed field is
    dropped, never guessed.
    """
    try:
        with open(STATE_FILE if path is None else path, "r", encoding="utf-8") as fh:
            raw = json.load(fh)
    except (OSError, ValueError):
        return None
    if not isinstance(raw, dict) or raw.get("enabled") is not True:
        return None
    port = raw.get("clash_port")
    secret = raw.get("clash_secret")
    if not isinstance(port, int) or isinstance(port, bool) or not 1 <= port <= 65535:
        return None
    # The secret goes into a header: anything but the shape the entrypoint
    # mints is refused, so a damaged file cannot smuggle a header in.
    if not isinstance(secret, str) or not SECRET_RE.match(secret):
        return None
    protocols = raw.get("protocols")
    users = raw.get("users")
    return {
        "port": port,
        "secret": secret,
        "protocols": [p for p in protocols if p in PROTOCOLS] if isinstance(protocols, list) else [],
        "users": users if isinstance(users, int) and not isinstance(users, bool) and users >= 0 else 0,
        "started": raw.get("started") if isinstance(raw.get("started"), (int, float)) else 0,
    }


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    # urllib re-sends every header, Authorization included, to wherever a 30x
    # points. The secret goes to the bearer and nowhere else.
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class PollError(Exception):
    """A poll that produced no data. The text never carries a URL or a secret."""


def clash_get(path, state, host=None):
    """GET <path> from the bearer's Clash API and return the parsed JSON."""
    url = "http://%s:%d%s" % (CLASH_HOST if host is None else host, state["port"], path)
    req = urllib.request.Request(url, method="GET")
    req.add_header("Authorization", "Bearer " + state["secret"])
    req.add_header("Accept", "application/json")
    # No proxy from the environment either: this is a container-to-container call.
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), _NoRedirect)
    try:
        with opener.open(req, timeout=HTTP_TIMEOUT) as resp:
            raw = resp.read(MAX_BODY_BYTES + 1)
    except urllib.error.HTTPError as exc:
        raise PollError("HTTP %d" % exc.code)
    except Exception as exc:                 # refused, DNS, timeout, reset
        raise PollError(type(exc).__name__)  # the class only: the text can carry the URL
    if len(raw) > MAX_BODY_BYTES:
        raise PollError("answer larger than LANTERN_MAX_BODY_BYTES")
    try:
        return json.loads(raw.decode("utf-8", "replace"))
    except ValueError:
        raise PollError("answer is not JSON")


# --- accounting ----------------------------------------------------------------

def protocol_of(conn_type):
    """The protocol label for a Clash `metadata.type`.

    lantern-box reports "<inbound type>/<inbound tag>". The tag names the
    protocol ("algeneva-in" is reported with the type "http"), so the tag wins.
    Anything that is not one of the five is "other".
    """
    if not isinstance(conn_type, str):
        return OTHER
    kind, _, tag = conn_type.partition("/")
    name = tag[:-3] if tag.endswith("-in") else tag
    if name in PROTOCOLS:
        return name
    return kind if kind in PROTOCOLS else OTHER


def _count(value):
    return value if isinstance(value, int) and not isinstance(value, bool) and value >= 0 else 0


def _delta(now, before):
    # A counter that went backwards belongs to a new process or a reused id.
    return now - before if now >= before else now


def ingest(data, state, lookup=None):
    """Account one /connections answer. Returns the number of open connections."""
    global prev_totals, instance, primed

    # Anything but the documented shape is a failed poll: accounting half an
    # answer would move the baselines and credit the same bytes twice later.
    if not isinstance(data, dict) or not isinstance(data.get("connections"), (list, type(None))):
        raise PollError("unexpected answer")
    for key in ("uploadTotal", "downloadTotal"):
        if not isinstance(data.get(key), int) or isinstance(data.get(key), bool) or data[key] < 0:
            raise PollError("unexpected answer")

    this = (state.get("started"), state.get("secret"))
    restarted = instance is not None and this != instance
    if restarted:
        # A new bearer process: its counters and connection ids start again,
        # and everything it reports happened after the previous poll.
        conn_seen.clear()
        prev_totals = (0, 0)
    instance = this
    # The very first answer is a baseline: the bearer may have been running for
    # days, and crediting its lifetime to one scrape would draw a spike. Not so
    # for a bearer that started after this exporter did.
    older = not isinstance(this[0], (int, float)) or this[0] <= STARTED_AT
    baseline = not primed and not restarted and older
    primed = True

    conns = data.get("connections") or []

    open_now = defaultdict(int)
    clients = defaultdict(set)
    new_conns = defaultdict(int)
    new_country = defaultdict(int)
    d_up = defaultdict(int)
    d_down = defaultdict(int)
    current = set()

    for conn in conns:
        if not isinstance(conn, dict):
            continue
        meta = conn.get("metadata") if isinstance(conn.get("metadata"), dict) else {}
        proto = protocol_of(meta.get("type"))
        source_ip = meta.get("sourceIP") if isinstance(meta.get("sourceIP"), str) else ""
        open_now[proto] += 1
        if source_ip:
            clients[proto].add(source_ip)

        cid = conn.get("id")
        if not isinstance(cid, str) or not cid:
            continue
        current.add(cid)
        up, down = _count(conn.get("upload")), _count(conn.get("download"))
        before = conn_seen.get(cid)
        conn_seen[cid] = (up, down)
        if baseline:
            continue
        if before is None:
            before = (0, 0)
            new_conns[proto] += 1
            if lookup is not None and source_ip:
                country = lookup(source_ip)
                new_country[country if isinstance(country, str) and COUNTRY_RE.match(country) else "XX"] += 1
        d_up[proto] += _delta(up, before[0])
        d_down[proto] += _delta(down, before[1])

    # Forget closed connections so the map cannot grow without bound.
    for gone in [cid for cid in conn_seen if cid not in current]:
        del conn_seen[gone]

    totals = (data["uploadTotal"], data["downloadTotal"])
    if baseline:
        t_up = t_down = 0
    else:
        before = prev_totals or (0, 0)
        t_up, t_down = _delta(totals[0], before[0]), _delta(totals[1], before[1])
    prev_totals = totals

    everyone = set()
    for addrs in clients.values():
        everyone |= addrs

    with lock:
        m = metrics
        m["up"] = 1
        m["users"] = state.get("users", 0)
        m["served"] = set(state.get("protocols") or [])
        m["active_connections"] = open_now
        m["active_clients"] = defaultdict(int, {p: len(a) for p, a in clients.items()})
        m["active_clients_total"] = len(everyone)
        for proto, n in new_conns.items():
            m["connections"][proto] += n
        for proto, n in d_up.items():
            m["bytes_up"][proto] += n
        for proto, n in d_down.items():
            m["bytes_down"][proto] += n
        for country, n in new_country.items():
            m["country"][country] += n
        m["total_up"] += t_up
        m["total_down"] += t_down
        # Total minus what was attributed: connections that came and went
        # between two polls, and the last bytes of one that closed. Kept from
        # ever falling, so a snapshot read mid-transfer cannot dent a counter.
        m["unattributed_up"] = max(m["unattributed_up"], m["total_up"] - sum(m["bytes_up"].values()))
        m["unattributed_down"] = max(m["unattributed_down"], m["total_down"] - sum(m["bytes_down"].values()))
    return len(conns)


def mark_down(state=None):
    """No answer from the bearer: nothing is open as far as this exporter knows."""
    with lock:
        metrics["up"] = 0
        metrics["active_connections"] = defaultdict(int)
        metrics["active_clients"] = defaultdict(int)
        metrics["active_clients_total"] = 0
        if state is not None:
            metrics["users"] = state.get("users", 0)
            metrics["served"] = set(state.get("protocols") or [])


def poll_forever():
    last_note = None
    polls = 0
    while True:
        polls += 1
        state = read_state()
        note = ""
        if state is None:
            mark_down()
            note = "no state file from the lantern container yet (is the bearer running?)"
        else:
            try:
                if polls == 1 or polls % 720 == 0 or not metrics["version"]:
                    version = clash_get("/version", state).get("version", "")
                    with lock:
                        metrics["version"] = VERSION_RE.sub("", str(version).replace("sing-box ", ""))[:32]
                ingest(clash_get("/connections", state), state,
                       lookup=geoip.lookup if geoip else None)
            except PollError as exc:
                mark_down(state)
                note = "Clash API: %s" % exc
            except Exception as exc:                 # never let the poller die
                mark_down(state)
                note = "poll failed: %s" % type(exc).__name__
        # Log a change of state once, not every poll.
        if note != last_note:
            print("[lantern-exporter] %s" % (note or "polling the lantern Clash API"), flush=True)
            last_note = note
        time.sleep(POLL_INTERVAL)


# --- output ------------------------------------------------------------------

def render():
    out = []

    def metric(name, kind, text, samples):
        out.append("# HELP %s %s" % (name, text))
        out.append("# TYPE %s %s" % (name, kind))
        for labels, value in samples:
            out.append("%s%s %s" % (name, "{%s}" % labels if labels else "", value))

    with lock:
        m = metrics
        # Always the five, so a protocol with no traffic is a zero, not a gap.
        seen = set(m["connections"]) | set(m["bytes_up"]) | set(m["bytes_down"]) | set(m["active_connections"])
        protos = list(PROTOCOLS) + ([OTHER] if OTHER in seen else [])

        def per_protocol(table):
            return [('protocol="%s"' % p, table.get(p, 0)) for p in protos]

        metric("lantern_enabled", "gauge", "1 when ENABLE_LANTERN=true (the exporter polls), else 0",
               [("", 1 if ENABLED else 0)])
        metric("lantern_up", "gauge", "1 when the last poll of the lantern-box Clash API succeeded",
               [("", m["up"])])
        if m["version"]:
            metric("lantern_version_info", "gauge", "lantern-box version", [('version="%s"' % m["version"], 1)])
        metric("lantern_provisioned_users", "gauge", "Users provisioned on the Lantern bearer",
               [("", m["users"])])
        metric("lantern_protocol_enabled", "gauge", "1 when the bearer serves this protocol",
               [('protocol="%s"' % p, 1 if p in m["served"] else 0) for p in PROTOCOLS])
        metric("lantern_active_connections", "gauge", "Connections open right now",
               [("", sum(m["active_connections"].values()))])
        metric("lantern_protocol_active_connections", "gauge", "Connections open right now, per protocol",
               per_protocol(m["active_connections"]))
        metric("lantern_active_clients", "gauge",
               "Distinct client addresses with an open connection (an address, not a user)",
               [("", m["active_clients_total"])])
        metric("lantern_protocol_active_clients", "gauge",
               "Distinct client addresses with an open connection, per protocol",
               per_protocol(m["active_clients"]))
        metric("lantern_protocol_connections", "counter", "Connections seen, per protocol",
               per_protocol(m["connections"]))
        metric("lantern_protocol_bytes_up", "counter",
               "Upload bytes of connections seen open, per protocol", per_protocol(m["bytes_up"]))
        metric("lantern_protocol_bytes_down", "counter",
               "Download bytes of connections seen open, per protocol", per_protocol(m["bytes_down"]))
        metric("lantern_bytes_up", "counter", "Upload bytes, every connection (process total)",
               [("", m["total_up"])])
        metric("lantern_bytes_down", "counter", "Download bytes, every connection (process total)",
               [("", m["total_down"])])
        metric("lantern_unattributed_bytes_up", "counter",
               "Upload bytes no protocol was credited with (connections shorter than a poll)",
               [("", m["unattributed_up"])])
        metric("lantern_unattributed_bytes_down", "counter",
               "Download bytes no protocol was credited with (connections shorter than a poll)",
               [("", m["unattributed_down"])])
        metric("lantern_connections_by_country", "counter", "Connections seen, by client country",
               [('country="%s"' % c, n) for c, n in sorted(m["country"].items())])
    return "\n".join(out) + "\n"


class MetricsHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/metrics":
            body = render().encode()
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.end_headers()
            self.wfile.write(body)
        elif self.path == "/health":
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.end_headers()
            self.wfile.write(b"OK")
        else:
            self.send_response(404)
            self.end_headers()

    def log_message(self, format, *args):
        pass


def main():
    server = HTTPServer(("0.0.0.0", PORT), MetricsHandler)
    print("[lantern-exporter] listening on port %d" % PORT, flush=True)
    if ENABLED:
        print("[lantern-exporter] polling http://%s (Clash API) every %ds" % (CLASH_HOST, POLL_INTERVAL), flush=True)
        threading.Thread(target=poll_forever, daemon=True).start()
    else:
        print("[lantern-exporter] ENABLE_LANTERN is not 'true': idle, nothing is polled", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        server.shutdown()


if __name__ == "__main__":
    main()
