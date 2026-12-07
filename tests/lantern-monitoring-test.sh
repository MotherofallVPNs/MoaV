#!/bin/bash
# Lantern monitoring: the exporter, its data path, and the wiring around it.
#
# lantern-box serves five protocols from one process, so the dashboard's job is
# the split between them. The only place lantern-box reports that is its Clash
# API (per-connection `metadata.type` = "<inbound type>/<inbound tag>"), which
# the bearer did not open before. What this pins, each of which would be silent
# on a dashboard or worse:
#  - the pinned lantern-box really reports all five inbound tags the exporter
#    maps (a Renovate bump that renames one would empty a protocol's series);
#  - the Clash API is never published to the host, answers nothing without a
#    secret, and that secret is minted per start and reaches the exporter in a
#    file: never an environment variable (`docker inspect` prints Config.Env),
#    never a command line, never a log line;
#  - the secret goes to the bearer and nowhere else (redirects are refused);
#  - a client address or a destination is never a label;
#  - the protocol label is one of five names or "other", whatever the API says;
#  - counters never fall, a bearer restart is summed across, and per-protocol
#    bytes plus the unattributed remainder equal lantern-box's own total;
#  - a server without Lantern keeps a quiet exporter and a green target.
#
# No Docker. The live part runs the release binary on loopback (downloaded with
# the same pinned sha256 as the image); offline it is skipped, in CI it is not.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EXP="$ROOT/exporters/lantern"
ENTRY="$ROOT/scripts/lantern-entrypoint.sh"
LIB="$ROOT/scripts/lib/lantern.sh"
TEMPLATE="$ROOT/configs/lantern/server.template.json"
SUMS="$ROOT/dockerfiles/checksums/lantern-box.sha256"
COMPOSE="$ROOT/docker-compose.yml"
PROM="$ROOT/configs/monitoring/prometheus.yml"
DASH="$ROOT/configs/monitoring/grafana/provisioning/dashboards/lantern.json"
PROTOCOLS="shadowsocks samizdat reflex hysteria2 algeneva"
pass=0; fail=0
ok()   { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }
skip() { printf '  SKIP  %s\n' "$1"; }
check() { if "${@:2}" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fi; }

echo "lantern monitoring: exporter, Clash API hand-off, dashboard"
for tool in jq openssl python3 curl; do
    command -v "$tool" >/dev/null || { echo "  $tool required"; exit 1; }
done
TMP="$(mktemp -d)"
PIDS=""
cleanup() {
    local pid
    for pid in $PIDS; do kill "$pid" 2>/dev/null; done
    wait 2>/dev/null
    rm -rf "$TMP"
}
trap cleanup EXIT
mode_of() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }

# --- 1. wiring -----------------------------------------------------------------------
[ -f "$EXP/main.py" ] && [ -f "$EXP/Dockerfile" ] \
    && ok "exporters/lantern exists (main.py + Dockerfile)" || bad "exporters/lantern is missing"
check "the exporter compiles" python3 -c "import ast,sys; ast.parse(open(sys.argv[1]).read())" "$EXP/main.py"
check "the Dockerfile sets an explicit mode on what it COPYs (umask 077 checkouts)" \
    grep -q 'chmod 644 /app/\*.py' "$EXP/Dockerfile"
check "the image is built from the exporters/ context (shared geoip module)" \
    sh -c "grep -qx 'COPY lib/geoip.py .' '$EXP/Dockerfile' && grep -qx 'COPY lantern/main.py .' '$EXP/Dockerfile'"
if grep -qE 'docker-cli|docker\.sock' "$EXP/Dockerfile" "$EXP/main.py"; then
    bad "the exporter reaches for the container runtime"
else
    ok "no docker CLI and no socket in the exporter or its image"
fi
check "prometheus scrapes lantern-exporter:9107" grep -q "targets: \['lantern-exporter:9107'\]" "$PROM"
check "moav update rebuilds the exporter when its code changes" grep -q ' lantern-exporter ' "$ROOT/lib/update.sh"
check "a change to the shared exporter modules rebuilds it too" \
    sh -c "grep -F 'exporters/lib/*)' '$ROOT/lib/update.sh' | grep -q 'lantern-exporter'"
check "shell completion knows the service" grep -q 'lantern-exporter' "$ROOT/completions/moav.bash"

out="$(python3 - "$COMPOSE" <<'PY'
import sys, yaml
d = yaml.safe_load(open(sys.argv[1]))
svc, vols = d["services"], d.get("volumes") or {}
e, l = svc.get("lantern-exporter") or {}, svc.get("lantern") or {}
def show(key, cond): print("%s=%s" % (key, "yes" if cond else "no"))
env = e.get("environment") or []
names = [str(x).split("=", 1)[0] for x in env]
show("PROFILES", sorted(e.get("profiles") or []) == ["all", "monitoring"])
show("RESTART", e.get("restart") == "unless-stopped")
show("HARDENED", e.get("cap_drop") == ["ALL"] and e.get("security_opt") == ["no-new-privileges:true"]
     and e.get("read_only") is True and bool(e.get("mem_limit")) and bool(e.get("cpus")) and not e.get("cap_add"))
show("NOPORTS", not e.get("ports") and (e.get("expose") or []) == ["9107"])
show("GATED", "ENABLE_LANTERN=${ENABLE_LANTERN:-false}" in env)
# The secret must not come through the environment, under any name.
show("NOSECRETENV", not any(w in n.upper() for n in names for w in ("SECRET", "TOKEN", "CLASH", "KEY", "PASSWORD")))
mounts = [str(v) for v in (e.get("volumes") or [])]
show("STATE_RO", "moav_lantern_metrics:/var/lib/moav-metrics:ro" in mounts)
show("NOSOCKET", not any("docker.sock" in m for m in mounts))
# Not the bearer's config directory: that holds every server key.
show("NOCONFIG", not any("configs/lantern" in m for m in mounts))
show("STATE_RW", "moav_lantern_metrics:/var/lib/moav-metrics" in [str(v) for v in (l.get("volumes") or [])])
show("VOLUME", "moav_lantern_metrics" in vols)
holders = sorted(n for n, s in svc.items()
                 if any(str(v).startswith("moav_lantern_metrics:") for v in (s.get("volumes") or [])))
show("ONLYTWO", holders == ["lantern", "lantern-exporter"])
# The Clash API stays on the Docker network: the bearer publishes VPN ports only.
show("NOAPIPORT", not any("9090" in str(p) for p in (l.get("ports") or [])))
PY
)"
want() { grep -qx "$1=yes" <<<"$out" && ok "$2" || bad "$3"; }
want PROFILES    "lantern-exporter is in the monitoring and all profiles" "lantern-exporter's profiles are not monitoring + all"
want RESTART     "it restarts like its neighbours (unless-stopped)" "lantern-exporter has no restart policy"
want HARDENED    "hardened: cap_drop ALL, no-new-privileges, read-only root, memory and CPU caps" "lantern-exporter is missing part of the exporter hardening"
want NOPORTS     "it exposes 9107 to the Docker network and publishes nothing" "lantern-exporter publishes a port or does not expose 9107"
want GATED       "it is gated on ENABLE_LANTERN" "lantern-exporter does not receive ENABLE_LANTERN"
want NOSECRETENV "no secret reaches the exporter through its environment (docker inspect prints it)" "a secret-like variable is in lantern-exporter's environment"
want STATE_RO    "the exporter mounts the state volume read-only" "lantern-exporter does not mount moav_lantern_metrics read-only"
want NOSOCKET    "the exporter has no Docker socket" "lantern-exporter mounts the Docker socket"
want NOCONFIG    "the exporter cannot read ./configs/lantern (the server keys)" "lantern-exporter mounts the bearer's config directory"
want STATE_RW    "the bearer mounts the state volume read-write" "the lantern service cannot publish its state"
want VOLUME      "the state volume is declared" "moav_lantern_metrics is not declared"
want ONLYTWO     "only the bearer and its exporter mount the volume that carries the secret" "another service mounts moav_lantern_metrics"
want NOAPIPORT   "compose publishes no Clash API port for the bearer" "the lantern service publishes 9090"

check "the bearer image has the state mountpoint" grep -q 'mkdir -p /config /var/lib/moav-metrics' "$ROOT/dockerfiles/Dockerfile.lantern"

# --- 2. dashboard ----------------------------------------------------------------------
out="$(python3 - "$DASH" "$EXP/main.py" <<'PY'
import json, re, sys
d = json.load(open(sys.argv[1])); src = open(sys.argv[2]).read()
def show(key, items): print("%s=%s" % (key, sorted(set(items)) or "none"))
five = ["shadowsocks", "samizdat", "reflex", "hysteria2", "algeneva"]
show("IDENT", [] if (d.get("uid"), d.get("title")) == ("moav-lantern", "MoaV - Lantern")
     and d.get("tags") == ["moav", "lantern", "proxy"] else ["uid/title/tags"])
# Every metric a panel reads is one the exporter emits.
emitted = set(re.findall(r'metric\("(lantern_[a-z_]+)"', src))
read = set()
for p in d["panels"]:
    for t in p.get("targets", []):
        read |= set(re.findall(r"\blantern_[a-z_]+", t.get("expr", "")))
show("ORPHAN", read - emitted)
show("UNREAD", emitted - read - {"lantern_enabled", "lantern_up"})
# The per-protocol panels: one series per protocol, the same colour everywhere.
by = {p.get("title"): p for p in d["panels"]}
need = ["Open Connections by Protocol", "Connections by Protocol", "Protocols", "Traffic by Protocol",
        "Connections by Protocol over Time", "Active Clients by Protocol"]
show("MISSING", [t for t in need if t not in by])
split, colours = [], {}
for t in need:
    p = by.get(t)
    if not p:
        continue
    if not all("protocol" in x.get("expr", "") or "unattributed" in x.get("expr", "") for x in p["targets"]):
        split.append(t)
    if p["type"] == "table":
        continue
    got = {o["matcher"]["options"]: o["properties"][0]["value"]["fixedColor"]
           for o in p["fieldConfig"]["overrides"] if o["matcher"]["id"] == "byName"}
    if any(x not in got for x in five):
        split.append(t + " (colours)")
    colours.setdefault(json.dumps(sorted((k, v) for k, v in got.items() if k in five)), []).append(t)
show("SPLIT", split)
show("COLOURS", [] if len(colours) == 1 else ["differ"])
# The totals read lantern-box's own counters, and the chart shows the remainder.
tiles = " ".join(t["expr"] for n in ("Uploaded (range)", "Downloaded (range)") for t in by[n]["targets"])
show("TOTALS", [] if "lantern_bytes_up[$__range]" in tiles and "lantern_bytes_down[$__range]" in tiles else ["tiles"])
chart = " ".join(t["expr"] for t in by["Traffic by Protocol"]["targets"])
show("REMAINDER", [] if "lantern_unattributed_bytes_up" in chart and "lantern_unattributed_bytes_down" in chart else ["chart"])
show("NODESC", [p["title"] for p in d["panels"] if p["type"] != "row" and p.get("title") != "Version" and not p.get("description")])
# Clients are addresses. A panel that calls them users would be a lie.
show("USERS", [p["title"] for p in d["panels"] if "active_clients" in " ".join(t.get("expr", "") for t in p.get("targets", []))
               and "user" in p["title"].lower()])
PY
)"
none() { if grep -q "^$1=none\$" <<<"$out"; then ok "$2"; else bad "$3: $(grep "^$1=" <<<"$out" | head -c 300)"; fi; }
none IDENT     "the dashboard is MoaV - Lantern (uid moav-lantern)" "dashboard identity is off"
none ORPHAN    "every metric a panel reads is emitted by the exporter" "a panel reads a metric nothing produces"
none UNREAD    "every metric the exporter emits is on the dashboard" "the exporter emits a series no panel shows"
none MISSING   "the per-protocol panels exist" "a per-protocol panel is missing"
none SPLIT     "each of them splits by protocol and names all five" "a per-protocol panel does not cover the five protocols"
none COLOURS   "a protocol has the same colour on every panel" "a protocol changes colour between panels"
none TOTALS    "the range tiles read lantern-box's own totals" "the Uploaded/Downloaded tiles do not read lantern_bytes_*"
none REMAINDER "Traffic by Protocol shows what could not be attributed" "the unattributed bytes are hidden"
none NODESC    "every panel says what it counts" "a panel has no description"
none USERS     "no panel presents client addresses as users" "a panel calls client addresses users"

# --- 3. the bearer's side: Clash API and state file ---------------------------------------
check "entrypoint parses" bash -n "$ENTRY"
fn() { sed -n "/^$1() {/,/^}\$/p" "$ENTRY"; }
for f in metrics_available publish_state clash_api_config render_config; do
    [ -n "$(fn "$f")" ] || bad "entrypoint has no $f function"
    eval "$(fn "$f")"
done

echo '{"inbounds":[{"type":"shadowsocks","tag":"shadowsocks-in"}]}' > "$TMP/in.json"
if LANTERN_CLASH_SECRET=0123456789abcdef clash_api_config "$TMP/in.json" 9090 > "$TMP/api.json" 2>/dev/null \
   && [ "$(jq -c '.experimental' "$TMP/api.json")" = '{"clash_api":{"external_controller":"0.0.0.0:9090","secret":"0123456789abcdef"}}' ] \
   && [ "$(jq -c '.inbounds' "$TMP/api.json")" = "$(jq -c '.inbounds' "$TMP/in.json")" ]; then
    ok "clash_api_config adds the Clash API with the secret and touches nothing else"
else
    bad "clash_api_config output: $(jq -c . "$TMP/api.json" 2>/dev/null)"
fi
if ( unset LANTERN_CLASH_SECRET; clash_api_config "$TMP/in.json" 9090 ) >/dev/null 2>&1 \
   || LANTERN_CLASH_SECRET="" clash_api_config "$TMP/in.json" 9090 >/dev/null 2>&1; then
    bad "clash_api_config opens the API with no secret"
else
    ok "no secret, no API: an unauthenticated control port is never opened"
fi
# shellcheck disable=SC2016  # literal text of the entrypoint
check "the secret reaches jq through the environment, not a command line" \
    sh -c "grep -q 'LANTERN_CLASH_SECRET=\"\$clash_secret\" clash_api_config' '$ENTRY' && ! grep -qE -- '--arg[a-z]* [a-z_]* \"\\\$clash_secret\"' '$ENTRY'"
# shellcheck disable=SC2016
check "the secret is minted on every start (never stored in ./configs/lantern)" \
    sh -c "grep -qxF '    clash_secret=\"\$(_lantern_rand_hex 32)\"' '$ENTRY' && ! grep -q 'CLASH' '$LIB'"
leaks="$(grep -nE '^[[:space:]]*(echo|printf).*\$\{?(clash_secret|LANTERN_CLASH_SECRET)' "$ENTRY" || true)"
[ -z "$leaks" ] && ok "the secret is never written to the log" || bad "the entrypoint prints the Clash secret: $leaks"

METRICS_DIR="$TMP/metrics"; METRICS_STATE_FILE="$METRICS_DIR/lantern.json"
metrics_available && bad "metrics_available is true with no directory" || ok "no state volume: metrics_available is false"
# shellcheck disable=SC2016
check "without the volume the Clash API is not opened at all" \
    sh -c "grep -B1 -F 'clash_secret=\"\$(_lantern_rand_hex 32)\"' '$ENTRY' | grep -qx 'if metrics_available; then'"
mkdir -p "$METRICS_DIR"
metrics_available && ok "a writable state volume: metrics_available is true" || bad "metrics_available is false for a writable directory"
( umask 022; echo '{"enabled":true,"clash_secret":"s"}' | publish_state )
[ "$(cat "$METRICS_STATE_FILE" 2>/dev/null)" = '{"enabled":true,"clash_secret":"s"}' ] && [ "$(mode_of "$METRICS_STATE_FILE")" = 600 ] \
    && ok "publish_state writes the state owner-only, whatever the umask" \
    || bad "state file is mode $(mode_of "$METRICS_STATE_FILE" 2>/dev/null)"
[ "$(find "$METRICS_DIR" -type f | wc -l | tr -d ' ')" = 1 ] && ok "nothing is left beside it (no temp file)" || bad "publish_state leaves files behind: $(ls "$METRICS_DIR")"
# shellcheck disable=SC2016
check "the state is published atomically (tmp then rename)" \
    grep -qF 'mv -f "$METRICS_STATE_FILE.tmp" "$METRICS_STATE_FILE"' "$ENTRY"

line() { grep -nF -- "$1" "$ENTRY" | head -1 | cut -d: -f1; }
before() { local a b; a="$(line "$1")"; b="$(line "$2")"; [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; }
# shellcheck disable=SC2016
before 'clash_api_config "$RUNTIME_CONFIG" "$LANTERN_CLASH_PORT"' 'check_out="$(lantern-box check --config "$RUNTIME_CONFIG"' \
    && ok "the Clash API is in the config before lantern-box validates it" || bad "the Clash API is added after validation"
# shellcheck disable=SC2016
before 'echo "[lantern] Configuration valid"' '| publish_state; then' && before '| publish_state; then' 'exec setpriv' \
    && ok "the state is published once the config is valid and before lantern-box starts" \
    || bad "the state is published at the wrong point"
# shellcheck disable=SC2016
check "the API goes into the runtime copy only (never the config kept in ./configs/lantern)" \
    sh -c "! grep -E 'clash_api_config \"\\\$CONFIG_FILE\"' '$ENTRY'"
check "a disabled bearer withdraws the state an earlier run published" \
    sh -c "grep -A8 -F 'Lantern disabled, idling' '$ENTRY' | grep -qF '{\"enabled\":false}'"
# shellcheck disable=SC2016
check "moav doctor's config check leaves the API out (it must not contend for the live port)" \
    grep -qF "jq 'del(.experimental) | .inbounds |= map(.listen = \"127.0.0.1\" | .listen_port = 0)' \"\$RUNTIME_CONFIG\"" "$ENTRY"
check "the Clash port is validated against the protocol ports" \
    grep -qF 'is also a Lantern protocol port' "$ENTRY"

# --- 4. the exporter, run for real against a mock Clash API ---------------------------------
if python3 - "$ROOT/exporters" "$TMP" > "$TMP/unit.out" 2>&1 <<'PY'
import importlib.util, json, os, sys, threading
from http.server import BaseHTTPRequestHandler, HTTPServer

EXPORTERS, TMP = sys.argv[1], sys.argv[2]
sys.path.insert(0, EXPORTERS + "/lib")
os.environ.pop("ENABLE_LANTERN", None)
SECRET = "c0ffee" * 8

def load(**env):
    os.environ.update(env)
    spec = importlib.util.spec_from_file_location("lanexp", EXPORTERS + "/lantern/main.py")
    m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
    m.STARTED_AT = 1000.0
    return m

fails = []
def expect(label, cond):
    print("  %s  %s" % ("ok  " if cond else "FAIL", label))
    if not cond: fails.append(label)

def series(text):
    out = {}
    for ln in text.splitlines():
        if ln and not ln.startswith("#"):
            k, v = ln.rsplit(" ", 1); out[k] = float(v)
    return out

# --- idle without ENABLE_LANTERN ---
m = load()
s = series(m.render())
expect("ENABLE_LANTERN unset: the exporter is idle (lantern_enabled 0, lantern_up 0)",
       m.ENABLED is False and s["lantern_enabled"] == 0 and s["lantern_up"] == 0)
expect("idle or not, the five protocols are always there, at zero",
       all(s['lantern_protocol_bytes_down{protocol="%s"}' % p] == 0 for p in m.PROTOCOLS) and len(m.PROTOCOLS) == 5)

m = load(ENABLE_LANTERN="true")
expect("ENABLE_LANTERN=true: the exporter polls", m.ENABLED is True and series(m.render())["lantern_enabled"] == 1)

# --- the protocol label ---
P = m.protocol_of
expect("the inbound tag names the protocol (ALGeneva reports the type 'http')",
       [P("shadowsocks/shadowsocks-in"), P("samizdat/samizdat-in"), P("reflex/reflex-in"),
        P("hysteria2/hysteria2-in"), P("http/algeneva-in")] == list(m.PROTOCOLS))
expect("an untagged inbound falls back to its type", P("hysteria2") == "hysteria2")
expect("anything else is 'other': the label set is fixed",
       {P(x) for x in ("mixed/mixed-in", "vless/x-in", "", None, 7, "a/b/c", 'x"} 1\nevil{', "http")} == {"other"})

# --- the state file ---
def state_file(doc):
    path = os.path.join(TMP, "state.json")
    with open(path, "w") as fh:
        fh.write(doc if isinstance(doc, str) else json.dumps(doc))
    return path
good = {"enabled": True, "protocols": ["shadowsocks", "samizdat", "bogus"], "users": 3,
        "clash_port": 9090, "clash_secret": SECRET, "started": 2000}
st = m.read_state(state_file(good))
expect("a published state is read (unknown protocol names dropped)",
       st == {"port": 9090, "secret": SECRET, "protocols": ["shadowsocks", "samizdat"], "users": 3, "started": 2000})
expect("no file, not JSON, enabled=false: nothing to poll",
       m.read_state(os.path.join(TMP, "absent.json")) is None and m.read_state(state_file("{")) is None
       and m.read_state(state_file({"enabled": False})) is None)
bad_secrets = ["", "short", "ab\r\nX-Evil: 1" + "a" * 20, "a" * 200, None, 5]
expect("a secret of the wrong shape is refused (it goes into a header)",
       all(m.read_state(state_file(dict(good, clash_secret=x))) is None for x in bad_secrets))
expect("a port out of range is refused",
       all(m.read_state(state_file(dict(good, clash_port=x))) is None for x in (0, 70000, "9090", None, True)))

# --- accounting ---
def conn(cid, kind, up, down, ip="198.51.100.7", **meta):
    return {"id": cid, "upload": up, "download": down,
            "metadata": dict({"type": kind, "sourceIP": ip, "sourcePort": "4242", "host": "secret.example",
                              "destinationIP": "203.0.113.50"}, **meta)}
def snap(conns, up, down):
    return {"connections": conns, "uploadTotal": up, "downloadTotal": down}
state = {"port": 1, "secret": SECRET, "protocols": list(m.PROTOCOLS), "users": 3, "started": 500}
lookup = lambda ip: {"198.51.100.7": "IR", "198.51.100.8": "DE"}.get(ip, "XX")
get = lambda: series(m.render())
history = []
def step(data, st=state):
    m.ingest(data, st, lookup=lookup)
    history.append(get())
    return history[-1]

# The bearer was already running (started before the exporter): a baseline.
s = step(snap([conn("a", "shadowsocks/shadowsocks-in", 100, 9000)], 5000, 90000))
expect("the first answer from a bearer that was already running is a baseline, not a spike",
       s["lantern_bytes_down"] == 0 and s['lantern_protocol_bytes_down{protocol="shadowsocks"}'] == 0
       and s['lantern_protocol_connections{protocol="shadowsocks"}'] == 0)
expect("but what is open is shown at once",
       s["lantern_active_connections"] == 1 and s['lantern_protocol_active_connections{protocol="shadowsocks"}'] == 1
       and s["lantern_active_clients"] == 1 and s["lantern_up"] == 1 and s["lantern_provisioned_users"] == 3)

# a moves on; b (samizdat), c (algeneva) and d (same client, hysteria2) open;
# 700 down / 70 up moved on a connection that came and went between the polls.
s = step(snap([conn("a", "shadowsocks/shadowsocks-in", 150, 9500),
               conn("b", "samizdat/samizdat-in", 10, 2000, ip="198.51.100.8"),
               conn("c", "http/algeneva-in", 5, 300),
               conn("d", "hysteria2/hysteria2-in", 1, 40)],
              5000 + 50 + 10 + 5 + 1 + 70, 90000 + 500 + 2000 + 300 + 40 + 700))
expect("an open connection is credited with what it moved since the last poll",
       s['lantern_protocol_bytes_down{protocol="shadowsocks"}'] == 500 and s['lantern_protocol_bytes_up{protocol="shadowsocks"}'] == 50)
expect("a new connection is credited from zero and counted once, under its inbound tag",
       s['lantern_protocol_bytes_down{protocol="samizdat"}'] == 2000 and s['lantern_protocol_connections{protocol="samizdat"}'] == 1
       and s['lantern_protocol_bytes_down{protocol="algeneva"}'] == 300 and s['lantern_protocol_connections{protocol="algeneva"}'] == 1
       and s['lantern_protocol_connections{protocol="shadowsocks"}'] == 0)
expect("the totals are lantern-box's own, so they include the connection no poll saw",
       s["lantern_bytes_down"] == 3540 and s["lantern_bytes_up"] == 136)
expect("and what no protocol was credited with is published, not hidden",
       s["lantern_unattributed_bytes_down"] == 700 and s["lantern_unattributed_bytes_up"] == 70)
expect("distinct client addresses: two clients, one of them on three protocols",
       s["lantern_active_clients"] == 2 and s['lantern_protocol_active_clients{protocol="shadowsocks"}'] == 1
       and s['lantern_protocol_active_clients{protocol="hysteria2"}'] == 1
       and s['lantern_protocol_active_clients{protocol="samizdat"}'] == 1)
expect("new connections are counted by client country",
       s['lantern_connections_by_country{country="IR"}'] == 2 and s['lantern_connections_by_country{country="DE"}'] == 1)

# b closes after 400 more bytes nobody polled; the same poll again changes nothing.
s = step(snap([conn("a", "shadowsocks/shadowsocks-in", 150, 9500), conn("c", "http/algeneva-in", 5, 300),
               conn("d", "hysteria2/hysteria2-in", 1, 40)], 5136, 93540 + 400))
expect("the last bytes of a connection that closed land in the unattributed remainder",
       s["lantern_unattributed_bytes_down"] == 1100 and s['lantern_protocol_bytes_down{protocol="samizdat"}'] == 2000
       and s['lantern_protocol_active_connections{protocol="samizdat"}'] == 0)
before = s
s = step(snap([conn("a", "shadowsocks/shadowsocks-in", 150, 9500), conn("c", "http/algeneva-in", 5, 300),
               conn("d", "hysteria2/hysteria2-in", 1, 40)], 5136, 93940))
expect("an unchanged poll adds nothing (open connections are not re-counted)", s == before)

# The bearer restarts (every user add does this): new secret, counters from zero.
state2 = dict(state, secret="d00d" * 12, started=3000)
s = step(snap([conn("z", "reflex/reflex-in", 20, 800)], 25, 900), state2)
expect("a bearer restart is summed across: its counters start again, the exporter's do not",
       s["lantern_bytes_down"] == before["lantern_bytes_down"] + 900
       and s['lantern_protocol_bytes_down{protocol="reflex"}'] == 800
       and s['lantern_protocol_connections{protocol="reflex"}'] == 1
       and s['lantern_protocol_bytes_down{protocol="shadowsocks"}'] == 500)

# A hostile or broken answer: unknown inbounds, junk values, no ids.
junk = [conn("j%d" % i, "weird%d/evil-%d-in" % (i, i), 1, 1) for i in range(300)]
junk += [{"id": 5}, "nope", {"metadata": "x"}, conn("neg", "reflex/reflex-in", -5, "many"), conn("", "reflex/reflex-in", 9, 9)]
s = step(snap(junk, 400, 1300), state2)
labels = {k.split('protocol="')[1].split('"')[0] for k in s if 'protocol="' in k}
expect("300 unknown inbound tags make one 'other' series, not 300",
       labels == set(m.PROTOCOLS) | {"other"} and s['lantern_protocol_connections{protocol="other"}'] == 300)
s = step(snap(None, 400, 1300), state2)
expect("an answer with no connections (null) is an empty one", s["lantern_up"] == 1 and s["lantern_active_connections"] == 0)
# Half an answer must not move the baselines: the next good poll would credit
# the whole total a second time.
refused = 0
for broken in ("not a dict", {"connections": []}, {"connections": {}, "uploadTotal": 1, "downloadTotal": 1},
               snap([], "1", 2), snap([], -1, 2), snap([], True, 2)):
    try:
        m.ingest(broken, state2, lookup=lookup)
    except m.PollError:
        refused += 1
again = step(snap([], 400, 1300), state2)
expect("a malformed answer is a failed poll and moves no baseline",
       refused == 6 and again["lantern_bytes_down"] == s["lantern_bytes_down"] and again["lantern_bytes_up"] == s["lantern_bytes_up"])

mono = [k for k in history[-1] if "active" not in k and ("bytes" in k or "connections{" in k or "by_country" in k)]
expect("no counter ever falls, across all of the above",
       all(a.get(k, 0) <= b.get(k, 0) for a, b in zip(history, history[1:]) for k in mono))
up_sum = lambda s, way: sum(v for k, v in s.items() if k.startswith("lantern_protocol_bytes_%s{" % way))
expect("per-protocol bytes plus the unattributed remainder equal the total, at every step",
       all(up_sum(s, w) + s["lantern_unattributed_bytes_%s" % w] == s["lantern_bytes_%s" % w]
           for s in history for w in ("up", "down")))

text = m.render()
expect("no client address, destination or secret is in the output",
       not any(x in text for x in ("198.51.100", "203.0.113", "secret.example", SECRET, "d00d", "4242")))
m.mark_down(state2)
s = get()
expect("an unreachable bearer reads as down with nothing open, counters kept",
       s["lantern_up"] == 0 and s["lantern_active_connections"] == 0 and s["lantern_bytes_down"] > 0)

# A bearer that starts after the exporter did nothing unseen: no baseline.
m2 = load(ENABLE_LANTERN="true")
m2.ingest(snap([conn("n", "reflex/reflex-in", 4, 60)], 4, 60), dict(state, started=m2.STARTED_AT + 50), lookup=None)
s = series(m2.render())
expect("a bearer that started after the exporter is counted from its first byte",
       s["lantern_bytes_down"] == 60 and s['lantern_protocol_connections{protocol="reflex"}'] == 1)

# --- over HTTP: auth, redirects, size ---
seen = {"auth": [], "elsewhere": 0}
class Elsewhere(BaseHTTPRequestHandler):
    def do_GET(self):
        seen["elsewhere"] += 1
        self.send_response(200); self.end_headers(); self.wfile.write(b'{"connections": []}')
    def log_message(self, *a): pass
class Clash(BaseHTTPRequestHandler):
    mode = "ok"
    def do_GET(self):
        seen["auth"].append(self.headers.get("Authorization"))
        if self.headers.get("Authorization") != "Bearer " + SECRET:
            self.send_response(401); self.end_headers(); return
        if Clash.mode == "redirect":
            self.send_response(302); self.send_header("Location", "http://127.0.0.1:%d/connections" % other.server_port)
            self.end_headers(); return
        body = b'{"version": "sing-box 0.0.256"}' if self.path == "/version" else json.dumps(
            snap([conn("h", "samizdat/samizdat-in", 1, 2)], 1, 2)).encode()
        if Clash.mode == "huge":
            body = b'{"connections": [' + b" " * (m.MAX_BODY_BYTES + 10) + b"]}"
        self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a): pass
api, other = HTTPServer(("127.0.0.1", 0), Clash), HTTPServer(("127.0.0.1", 0), Elsewhere)
for srv in (api, other):
    threading.Thread(target=srv.serve_forever, daemon=True).start()
st = {"port": api.server_port, "secret": SECRET, "protocols": [], "users": 0, "started": 1}
data = m.clash_get("/connections", st, host="127.0.0.1")
expect("the Clash API is polled with the secret as a bearer token",
       data["connections"][0]["id"] == "h" and seen["auth"][-1] == "Bearer " + SECRET)
expect("the version is read from /version", m.clash_get("/version", st, host="127.0.0.1")["version"] == "sing-box 0.0.256")
def refused(**over):
    try:
        m.clash_get("/connections", dict(st, **over), host="127.0.0.1")
    except m.PollError as exc:
        return str(exc)
    return None
note = refused(secret="wrongwrongwrongwrong")
expect("a rejected secret is a failed poll that names the status, not the secret", note == "HTTP 401")
Clash.mode = "redirect"
note = refused()
expect("a redirect is refused: the secret is never sent to another host",
       note is not None and seen["elsewhere"] == 0)
Clash.mode = "huge"
m.MAX_BODY_BYTES = 65536
expect("an answer too large to parse is refused, not read into memory", "LANTERN_MAX_BODY_BYTES" in (refused() or ""))
note = refused(port=1)
expect("an unreachable API is a failed poll whose note carries no URL", note is not None and "127.0.0.1" not in note and "http" not in note.lower())

print("FAILS=%d" % len(fails))
sys.exit(1 if fails else 0)
PY
then
    sed -n '/^  ok  /p' "$TMP/unit.out" | while IFS= read -r l; do printf '  ok    %s\n' "${l#  ok    }"; done
    pass=$((pass + $(grep -c '^  ok  ' "$TMP/unit.out")))
else
    sed 's/^/        /' "$TMP/unit.out"
    bad "the exporter's unit checks failed ($(grep -c '^  FAIL' "$TMP/unit.out") of them, or it crashed)"
fi

# --- 5. the pinned lantern-box really reports what the exporter reads -------------------
# shellcheck source=scripts/lib/common.sh
source "$ROOT/scripts/lib/common.sh"
# shellcheck source=scripts/lib/keys.sh
source "$ROOT/scripts/lib/keys.sh"
# shellcheck source=scripts/lib/lantern.sh
source "$LIB"
ver="$(get_env_val LANTERN_VERSION "$ROOT/.env.example")"
os="$(uname -s | tr '[:upper:]' '[:lower:]')"; arch="$(uname -m)"
case "$arch" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) arch="" ;; esac
case "$os" in linux|darwin) : ;; *) os="" ;; esac
bin=""
if [ -z "$os" ] || [ -z "$arch" ]; then
    skip "live lantern-box checks (no release binary for $(uname -s)/$(uname -m))"
else
    asset="lantern-box_${ver}_${os}_${arch}.tar.gz"
    url="https://github.com/getlantern/lantern-box/releases/download/v${ver}/${asset}"
    cache="${LANTERN_BIN_CACHE:-/tmp/lantern-box-bin-cache}"; mkdir -p "$cache"
    bin="$cache/lantern-box-${ver}-${os}-${arch}"
    if [ ! -x "$bin" ]; then
        # Same pinned-sha256 download the Dockerfile uses; 4 = download failed.
        dl="$(mktemp -d)"; rc=4
        for _ in 1 2 3; do
            sh "$ROOT/dockerfiles/fetch-verified.sh" fetch "$SUMS" "$ver" "$url" "$dl/lantern-box.tar.gz" >"$dl/fetch.log" 2>&1; rc=$?
            [ "$rc" -eq 4 ] || break
            sleep 2
        done
        if [ "$rc" -eq 0 ] && grep -q 'MOAV-CHECKSUM-UNPINNED' "$dl/fetch.log"; then
            bad "no sha256 pin for $asset: the test binary would run unverified"; bin=""
        elif [ "$rc" -eq 0 ]; then
            tar -xzf "$dl/lantern-box.tar.gz" -C "$dl" lantern-box && cp "$dl/lantern-box" "$bin" && chmod +x "$bin"
        elif [ "$rc" -eq 4 ] && [ -z "${CI:-}" ]; then
            skip "live lantern-box checks (no network to fetch $asset; everything above still ran)"; bin=""
        elif [ "$rc" -eq 4 ]; then
            bad "could not download $url"; bin=""
        else
            bad "lantern-box $ver tarball failed its pinned sha256 check"; bin=""
        fi
        rm -rf "$dl"
    fi
fi

if [ -n "$bin" ] && [ -x "$bin" ]; then
    free_ports() {   # <n>
        python3 -c '
import socket, sys
socks = [socket.socket() for _ in range(int(sys.argv[1]))]
for s in socks: s.bind(("127.0.0.1", 0))
print(" ".join(str(s.getsockname()[1]) for s in socks))' "$1"
    }
    read -r P_SS P_SAM P_REF P_HY2 P_ALG P_WWW P_API P_C1 P_C2 P_C3 P_C4 P_C5 <<<"$(free_ports 12)"
    L="$TMP/live"; D="$L/cfg"; mkdir -p "$D" "$L/server" "$L/client" "$L/metrics"
    export LANTERN_CONFIG_DIR="$D" SERVER_IP=203.0.113.9 LANTERN_MASQUERADE_HOST=dl.google.com
    unset LANTERN_ALGENEVA_STRATEGY SERVER_IPV6 REALITY_TARGET
    # All five, by name: ALGeneva is not in the default set, and the exporter
    # must still count it when an operator opts in.
    export LANTERN_PROTOCOLS="$PROTOCOLS"
    PORT_LANTERN=8446 PORT_LANTERN_SAMIZDAT=8447 PORT_LANTERN_REFLEX=8448 PORT_LANTERN_HYSTERIA2=8449 PORT_LANTERN_ALGENEVA=8450

    # The server config as the entrypoint builds it: keys, template, one user,
    # then the Clash API and the state file from the entrypoint's own functions.
    lantern_ensure_keys "$D" dl.google.com >/dev/null 2>&1
    (
        export LANTERN_LOG_LEVEL=warn LANTERN_MASQUERADE_HOST \
               PORT_LANTERN PORT_LANTERN_SAMIZDAT PORT_LANTERN_REFLEX PORT_LANTERN_HYSTERIA2 PORT_LANTERN_ALGENEVA \
               LANTERN_SS_PSK LANTERN_SS_USER_PSK LANTERN_SAMIZDAT_PRIVATE_KEY LANTERN_SAMIZDAT_SHORT_ID \
               LANTERN_REFLEX_TOKEN LANTERN_PASSWORD
        export LANTERN_CERT_FILE="$D/cert.pem" LANTERN_KEY_FILE="$D/key.pem"
        render_config "$TEMPLATE" "$PROTOCOLS" > "$D/config.json"
    )
    lantern_add_user alice >/dev/null 2>&1
    lantern_config_sync "$D/config.json" "$D" 2>/dev/null
    secret="$(_lantern_rand_hex 32)"
    METRICS_DIR="$L/metrics"; METRICS_STATE_FILE="$METRICS_DIR/lantern.json"
    LANTERN_CLASH_SECRET="$secret" clash_api_config "$D/config.json" "$P_API" > "$L/with-api.json"

    ( cd "$L" && jq '.inbounds |= map(.listen = "127.0.0.1" | .listen_port = 0)' "$L/with-api.json" > "$L/check.json" \
        && "$bin" check --config "$L/check.json" ) >"$L/check.err" 2>&1 \
        && ok "lantern-box $ver accepts the server config with the Clash API (built with with_clash_api)" \
        || { bad "lantern-box check rejects the config with the Clash API:"; sed 's/^/        /' "$L/check.err"; }

    # The API is opened on loopback for the test; in the container it is the Docker network.
    jq --argjson ss "$P_SS" --argjson sam "$P_SAM" --argjson ref "$P_REF" --argjson hy "$P_HY2" --argjson alg "$P_ALG" --argjson api "$P_API" '
        {"shadowsocks-in": $ss, "samizdat-in": $sam, "reflex-in": $ref, "hysteria2-in": $hy, "algeneva-in": $alg} as $ports
        | .inbounds |= map(.listen = "127.0.0.1" | .listen_port = $ports[.tag])
        | .experimental.clash_api.external_controller = "127.0.0.1:\($api)"' "$L/with-api.json" > "$L/server/config.json"
    LANTERN_CLASH_SECRET="$secret" jq -cn --arg protocols "$PROTOCOLS" --argjson port "$P_API" --argjson started "$(date +%s)" \
        '{enabled: true, protocols: ($protocols | split(" ")), users: 1, clash_port: $port,
          clash_secret: env.LANTERN_CLASH_SECRET, started: $started}' | publish_state

    # A destination that answers slowly, so a poll finds the connection open.
    cat > "$L/slow.py" <<'PY'
import sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
CHUNK = b"m" * 8192
class H(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200); self.send_header("Content-Length", str(len(CHUNK) * 12)); self.end_headers()
        for _ in range(12):
            self.wfile.write(CHUNK); self.wfile.flush(); time.sleep(0.2)
    def log_message(self, *a): pass
ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
    python3 "$L/slow.py" "$P_WWW" >/dev/null 2>&1 &
    PIDS="$PIDS $!"
    ( cd "$L/server" && exec "$bin" run --config "$L/server/config.json" --geo-city-url "" --geo-isp-url "" >"$L/server.log" 2>&1 ) &
    SERVER_PID=$!; PIDS="$PIDS $SERVER_PID"
    lantern_client_config alice > "$L/alice.json"
    jq --argjson c1 "$P_C1" --argjson c2 "$P_C2" --argjson c3 "$P_C3" --argjson c4 "$P_C4" --argjson c5 "$P_C5" \
       --argjson ss "$P_SS" --argjson sam "$P_SAM" --argjson ref "$P_REF" --argjson hy "$P_HY2" --argjson alg "$P_ALG" '
        {shadowsocks: $c1, samizdat: $c2, reflex: $c3, hysteria2: $c4, algeneva: $c5} as $local
        | {shadowsocks: $ss, samizdat: $sam, reflex: $ref, hysteria2: $hy, algeneva: $alg} as $remote
        | .outbounds |= map(if .server then .server = "127.0.0.1" | .server_port = $remote[.tag] else . end)
        | .inbounds = [$local | to_entries[] | {type: "mixed", tag: (.key + "-in"), listen: "127.0.0.1", listen_port: .value}]
        | .route.rules = ([.route.rules[] | select(has("ip_is_private") | not)]
                          + [$local | keys[] | {inbound: [. + "-in"], outbound: .}])' "$L/alice.json" > "$L/client/config.json"
    ( cd "$L/client" && exec "$bin" run --config "$L/client/config.json" --geo-city-url "" --geo-isp-url "" >"$L/client.log" 2>&1 ) &
    CLIENT_PID=$!; PIDS="$PIDS $CLIENT_PID"
    up=""
    for _ in $(seq 1 50); do
        if (exec 3<>"/dev/tcp/127.0.0.1/$P_API") 2>/dev/null && (exec 3<>"/dev/tcp/127.0.0.1/$P_C5") 2>/dev/null \
           && (exec 3<>"/dev/tcp/127.0.0.1/$P_ALG") 2>/dev/null; then up=1; break; fi
        sleep 0.2
    done

    if [ -z "$up" ]; then
        bad "live: lantern-box server or client did not start: $(tail -2 "$L/server.log" "$L/client.log" 2>/dev/null | tr '\n' ' ' | cut -c1-300)"
    else
        code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:$P_API/connections")"
        [ "$code" = 401 ] && ok "live: the Clash API answers nothing without the secret (401)" || bad "live: unauthenticated /connections answered $code"
        # The exporter's own code does the polling: a baseline, then one slow
        # download through each protocol while it polls, then the result.
        if LANTERN_STATE_FILE="$METRICS_STATE_FILE" LANTERN_CLASH_HOST=127.0.0.1 ENABLE_LANTERN=true \
           python3 - "$ROOT/exporters" "http://127.0.0.1:$P_WWW/" "$P_C1 $P_C2 $P_C3 $P_C4 $P_C5" "$L/live.json" > "$L/live.out" 2>&1 <<'PY'
import importlib.util, json, subprocess, sys, time
sys.path.insert(0, sys.argv[1] + "/lib")
spec = importlib.util.spec_from_file_location("lanexp", sys.argv[1] + "/lantern/main.py")
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
m.STARTED_AT = time.time() + 3600               # treat the bearer as already running
state = m.read_state()
assert state is not None, "the exporter cannot read the state file the entrypoint's publish_state wrote"
version = m.clash_get("/version", state).get("version", "")
m.ingest(m.clash_get("/connections", state), state)          # baseline
types = set()
def poll():
    data = m.clash_get("/connections", state)
    types.update((c.get("metadata") or {}).get("type", "") for c in data.get("connections") or [])
    m.ingest(data, state)
# One download per protocol, retried once: a first dial can race the listener.
for attempt in (1, 2):
    curls = [subprocess.Popen(["curl", "-s", "-o", "/dev/null", "--max-time", "20", "-x", "socks5h://127.0.0.1:" + p, sys.argv[2]])
             for p in sys.argv[3].split()]
    while any(c.poll() is None for c in curls):
        poll(); time.sleep(0.25)
    time.sleep(0.3); poll()
    if all(c.returncode == 0 for c in curls):
        break
out = {}
for ln in m.render().splitlines():
    if ln and not ln.startswith("#"):
        k, v = ln.rsplit(" ", 1); out[k] = float(v)
json.dump({"version": version, "types": sorted(types), "metrics": out, "curl": [c.returncode for c in curls]},
          open(sys.argv[4], "w"))
PY
        then
            live() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); m=d["metrics"]; sys.exit(0 if eval(sys.argv[2]) else 1)' "$L/live.json" "$1" 2>/dev/null; }
            live 'd["curl"] == [0, 0, 0, 0, 0]' && ok "live: a download passes over each of the five protocols" \
                || bad "live: a download failed: $(jq -c .curl "$L/live.json")"
            live 'd["types"] == ["http/algeneva-in", "hysteria2/hysteria2-in", "reflex/reflex-in", "samizdat/samizdat-in", "shadowsocks/shadowsocks-in"]' \
                && ok "live: lantern-box $ver reports the five inbound tags the exporter maps" \
                || bad "live: /connections metadata.type values are $(jq -c .types "$L/live.json")"
            for p in $PROTOCOLS; do
                live "m['lantern_protocol_connections{protocol=\"$p\"}'] >= 1 and m['lantern_protocol_bytes_down{protocol=\"$p\"}'] >= 8192" \
                    && ok "live: $p traffic is counted under protocol=\"$p\"" \
                    || bad "live: nothing counted for $p: $(jq -c --arg p "$p" '.metrics | with_entries(select(.key | contains($p)))' "$L/live.json")"
            done
            live '"lantern_protocol_connections{protocol=\"other\"}" not in m' \
                && ok "live: nothing fell into 'other'" || bad "live: some traffic was labelled other"
            live 'm["lantern_bytes_down"] >= 5 * 12 * 8192' \
                && ok "live: the total covers all five downloads" || bad "live: total is $(jq '.metrics.lantern_bytes_down' "$L/live.json")"
            live 'all(sum(v for k, v in m.items() if k.startswith("lantern_protocol_bytes_%s{" % w)) + m["lantern_unattributed_bytes_%s" % w] == m["lantern_bytes_%s" % w] for w in ("up", "down"))' \
                && ok "live: per-protocol bytes plus the remainder equal lantern-box's total" || bad "live: the split does not add up to the total"
            live "d['version'] == 'sing-box $ver'" && ok "live: /version reports the pinned release" || bad "live: /version is $(jq -c .version "$L/live.json")"
        else
            bad "live: the exporter could not poll the running lantern-box:"; sed 's/^/        /' "$L/live.out" | tail -8
        fi
        grep -qF "$secret" "$L/server.log" "$L/client.log" "$L/live.out" 2>/dev/null \
            && bad "live: the Clash secret appears in a log" || ok "live: the Clash secret is in no log"
    fi
    kill "$CLIENT_PID" "$SERVER_PID" 2>/dev/null; wait "$CLIENT_PID" "$SERVER_PID" 2>/dev/null
fi

echo ""
echo "  passed: $pass   failed: $fail"
[ "$fail" -eq 0 ]
