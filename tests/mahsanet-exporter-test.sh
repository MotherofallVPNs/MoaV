#!/bin/bash
# MahsaNet donation exporter: parsing, polling, secrets and wiring.
#
# The exporter answers two questions the dashboards could not:
#   1. what MahsaServer reports for the configs this server donated, over time;
#   2. which local users ARE donated configs, so sing-box/xray per-user series
#      can be scoped to donation traffic (nothing in those series says so, and
#      the "mahsa" name prefix is only a default the operator can change).
#
# What this pins, each of which would be silent on a dashboard:
#  - the API key must never reach the container environment (`docker inspect`
#    prints it), a log line, a label, or any host but the configured one: urllib
#    re-sends Authorization across a redirect, and following the server's `next`
#    URL would send it wherever that points;
#  - a config's `url` is a share link with credentials in it. It names the
#    protocol and goes nowhere else;
#  - a box that does not donate (no key, no ledger) must keep a quiet, green
#    exporter and never contact MahsaServer;
#  - a dead API must draw a gap, not the last good numbers for ever;
#  - outputs/ is owned by the admin uid with no world bits, and the exporter is
#    root with every capability dropped: it reads the ledger through group 2000.
#
# MahsaServer is never contacted: the API is a mock on loopback.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
EXP="$ROOT/exporters/mahsanet"
COMPOSE="$ROOT/docker-compose.yml"
PROM="$ROOT/configs/monitoring/prometheus.yml"
DASH="$ROOT/configs/monitoring/grafana/provisioning/dashboards"
pass=0; fail=0
ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }

echo "MahsaNet exporter: MahsaServer stats + donated-user ledger"

# --- wiring --------------------------------------------------------------------
[ -f "$EXP/main.py" ] && [ -f "$EXP/Dockerfile" ] \
    && ok "exporters/mahsanet exists (main.py + Dockerfile)" \
    || bad "exporters/mahsanet is missing"

grep -q "targets: \['mahsanet-exporter:9106'\]" "$PROM" \
    && ok "prometheus scrapes mahsanet-exporter:9106" \
    || bad "no prometheus scrape job for mahsanet-exporter:9106"

grep -q ' mahsanet-exporter ' "$ROOT/lib/update.sh" \
    && ok "moav update rebuilds the exporter when its code changes" \
    || bad "mahsanet-exporter is not in lib/update.sh's rebuild allowlist — a fix would never reach a container"

grep -q 'mahsanet-exporter' "$ROOT/completions/moav.bash" \
    && ok "shell completion knows the service" \
    || bad "mahsanet-exporter missing from completions/moav.bash"

if grep -qE '^[[:space:]]*RUN .*pip install' "$EXP/Dockerfile"; then
    bad "the exporter image installs pip packages; it is meant to be stdlib only"
else
    ok "the exporter image is stdlib only (no pip install)"
fi
grep -q 'chmod 644 /app/\*.py' "$EXP/Dockerfile" \
    && ok "the Dockerfile sets an explicit mode on what it COPYs (umask 077 checkouts)" \
    || bad "the Dockerfile does not chmod its COPY: an owner-only checkout yields an unreadable main.py"

out=$(python3 - "$COMPOSE" <<'PY'
import sys, yaml
svc = yaml.safe_load(open(sys.argv[1]))["services"].get("mahsanet-exporter")
if svc is None:
    print("NOSERVICE"); raise SystemExit
env = svc.get("environment") or []
env = [str(e) for e in (env if isinstance(env, list) else ["%s=%s" % kv for kv in env.items()])]
vols = svc.get("volumes") or []
def target(v): return v.get("target") if isinstance(v, dict) else str(v).split(":")[1]
def source(v): return v.get("source") if isinstance(v, dict) else str(v).split(":")[0]
def ro(v):     return bool(v.get("read_only")) if isinstance(v, dict) else str(v).endswith(":ro")
envmount = next((v for v in vols if target(v) == "/project/.env"), None)
outmount = next((v for v in vols if target(v) == "/project/outputs"), None)
print("KEY_IN_ENV=%s" % any("MAHSANET_API_KEY" in e for e in env))
print("ENV_FILE=%s" % ("env_file" in svc))
print("ENV_MOUNT_RO=%s" % bool(envmount is not None and ro(envmount)))
print("ENV_MOUNT_NOCREATE=%s" % bool(isinstance(envmount, dict)
                                    and (envmount.get("bind") or {}).get("create_host_path") is False))
print("OUT_MOUNT_RO=%s" % bool(outmount is not None and ro(outmount)))
print("ONLY_THOSE=%s" % (sorted(source(v) for v in vols) == ["./.env", "./outputs"]))
print("SOCKET=%s" % any("docker.sock" in str(v) for v in vols))
print("CAPDROP=%s" % (svc.get("cap_drop") == ["ALL"]))
print("CAPADD=%s" % bool(svc.get("cap_add")))
print("READONLY=%s" % (svc.get("read_only") is True))
print("NNP=%s" % ("no-new-privileges:true" in (svc.get("security_opt") or [])))
print("GROUP=%s" % ([str(g) for g in (svc.get("group_add") or [])] == ["2000"]))
print("PROFILES=%s" % sorted(svc.get("profiles") or []))
print("PORTS=%s" % bool(svc.get("ports")))
print("RESTART=%s" % svc.get("restart"))
PY
)
has() { grep -qxF "$1" <<<"$out"; }
has "NOSERVICE" && bad "docker-compose has no mahsanet-exporter service"
has "KEY_IN_ENV=False" && has "ENV_FILE=False" \
    && ok "compose does not put MAHSANET_API_KEY in the container environment (docker inspect prints Config.Env)" \
    || bad "MAHSANET_API_KEY reaches the container environment: $(grep -E 'KEY_IN_ENV|ENV_FILE' <<<"$out" | tr '\n' ' ')"
has "ENV_MOUNT_RO=True" \
    && ok ".env is mounted read-only (the key is read from it at poll time)" \
    || bad ".env is not mounted read-only into the exporter"
# A short-syntax bind of a missing file makes Docker create a DIRECTORY there.
has "ENV_MOUNT_NOCREATE=True" \
    && ok "a missing .env is a start error, not a directory Docker creates in the checkout" \
    || bad ".env mount lacks bind.create_host_path: false — Docker would create a directory named .env"
has "OUT_MOUNT_RO=True" && has "ONLY_THOSE=True" \
    && ok "outputs/ (the ledger) is mounted read-only, and nothing else is mounted" \
    || bad "exporter mounts are wider than .env + outputs, or not read-only: $(grep -E 'OUT_MOUNT|ONLY_THOSE' <<<"$out" | tr '\n' ' ')"
has "SOCKET=False" && has "CAPDROP=True" && has "CAPADD=False" && has "READONLY=True" && has "NNP=True" && has "PORTS=False" \
    && ok "exporter is hardened like the others (no socket, cap_drop ALL, no cap_add, read-only, no published port)" \
    || bad "exporter hardening regressed: $(grep -E 'SOCKET|CAPDROP|CAPADD|READONLY|NNP|PORTS' <<<"$out" | tr '\n' ' ')"
# outputs/ is chown 2000:2000, ug+rwX,o-rwx (admin-entrypoint.sh). Root without
# DAC_OVERRIDE gets in through the group bits only.
has "GROUP=True" \
    && ok "exporter joins group 2000 to read the admin-owned ledger without a capability" \
    || bad "no group_add 2000: a cap-dropped root cannot read outputs/ once the admin container has chowned it"
has "PROFILES=['all', 'monitoring']" \
    && ok "exporter starts with the monitoring profile" \
    || bad "exporter is not in the monitoring profile: $(grep PROFILES <<<"$out")"
has "RESTART=unless-stopped" \
    && ok "restart policy is unless-stopped, like the other exporters" \
    || bad "restart policy is not unless-stopped: $(grep RESTART <<<"$out")"

# A replaced .env (sed -i, an editor) leaves the single-file bind mount on the old
# inode. The exporter must NOT exit to be restarted: the e2e run edits .env and
# fails on any container whose RestartCount grew, and to an operator a container
# that restarts itself is a crash loop. It flags the condition and the host side
# restarts it.
if grep -qE 'os\._exit|sys\.exit|(^|[^_a-z])exit\(' "$EXP/main.py"; then
    bad "the exporter can exit by itself: a self-restart counts as a crash (e2e-assert-running.sh)"
else
    ok "the exporter never exits by itself (a replaced .env is flagged, not answered with a restart)"
fi
setup_body="$(sed -n '/^cmd_donate_mahsanet_setup()/,/^}/p' "$ROOT/lib/donate.sh")"
grep -q 'docker restart moav-mahsanet-exporter' <<<"$setup_body" \
    && ok "moav donate setup restarts a running exporter so it reads the new key" \
    || bad "moav donate setup saves the key and leaves the exporter on the old .env"

# --- behaviour -------------------------------------------------------------------
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
out=$(MAHSANET_ENV_FILE="$work/.env" MAHSANET_LEDGER_FILE="$work/outputs/mahsanet-donations.json" \
      MAHSANET_PAGE_PAUSE=0 MAHSANET_PAGE_SIZE=2 MAHSANET_HTTP_TIMEOUT=5 \
      python3 - "$EXP/main.py" "$work" <<'PY' 2>&1
import contextlib, importlib.util, io, json, os, sys, threading, types
from http.server import BaseHTTPRequestHandler, HTTPServer

os.environ.pop("MAHSANET_API_KEY", None)
work = sys.argv[2]
spec = importlib.util.spec_from_file_location("mahsanet_exporter", sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)

def check(name, cond, detail=""):
    print("%s|%s|%s" % ("OK" if cond else "BAD", name, "" if cond else detail))

TOKEN = "tok-SECRET-0123456789abcdef"
# Share links carry credentials. None of these may appear in anything the exporter emits.
SECRETS = ["11111111-aaaa-4bbb-8ccc-222222222222", "hy2-PASSWORD-xyz", "trojan-PASSWORD-xyz", TOKEN]
CONFIGS = [
    {"hash": "aaa111", "url": "vless://%s@moav.example:443?security=reality&type=tcp&sni=x#MoaV" % SECRETS[0],
     "is_active": True, "num_consumed": 40, "user_rating_count": 2, "health_status_percent": "87",
     "status": None, "last_xray_run": "2026-11-28T09:00:00.123456Z"},
    {"hash": "bbb222", "url": "hysteria2://%s@moav.example:443?obfs=salamander#MoaV" % SECRETS[1],
     "is_active": False, "num_consumed": 5, "health_status_percent": {}, "status": "blocked"},
    {"hash": "ccc333", "url": "vless://%s@moav.example:2096?type=xhttp&security=reality#MoaV" % SECRETS[0],
     "is_active": True, "num_consumed": 7, "health_status_percent": 100},
    {"hash": "ddd444", "url": "trojan://%s@moav.example:8443#MoaV" % SECRETS[2],
     "is_active": True, "num_consumed": 1, "health_status_percent": "n/a", "last_xray_run": None},
    {"hash": "eee555", "url": "tg://proxy?server=moav.example&port=993&secret=ee0000", "is_active": True},
]
LEDGER = {"configs": [
    {"id": "aaa111", "user": "mahsa01", "protocol": "reality", "donated_at": "2026-11-01T10:00:00Z"},
    {"id": "bbb222", "user": "mahsa01", "protocol": "hysteria2", "donated_at": "2026-11-02T10:00:00Z"},
    {"id": "ccc333", "user": "donor-7", "protocol": "xhttp", "donated_at": "2026-11-03T10:00:00Z"},
    {"id": "unknown", "user": "mahsa02", "protocol": "reality", "donated_at": "garbage"},
]}

# --- the API key --------------------------------------------------------------
env = os.path.join(work, ".env")
check("no .env means not configured, not an error", m.read_api_key(env, {}) == "")
open(env, "w").write('DOMAIN=example.org\nMAHSANET_API_KEY=\n')
check("an empty MAHSANET_API_KEY means not configured", m.read_api_key(env, {}) == "")
open(env, "w").write('# MAHSANET_API_KEY=commented\nMAHSANET_API_KEY_OLD=nope\nMAHSANET_API_KEY="first"\n'
                     'OTHER=x\nexport MAHSANET_API_KEY=\'%s\'\n' % TOKEN)
check("the key is read from .env (quotes stripped, last assignment wins, look-alikes ignored)",
      m.read_api_key(env, {}) == TOKEN, m.read_api_key(env, {}))
check("an environment value overrides the file (tests, development)",
      m.read_api_key(env, {"MAHSANET_API_KEY": "from-env"}) == "from-env")

# --- the ledger ---------------------------------------------------------------
ledger_path = os.path.join(work, "outputs", "mahsanet-donations.json")
os.makedirs(os.path.dirname(ledger_path))
check("no ledger is None (series withdrawn), not an empty one", m.load_ledger(ledger_path) is None)
open(ledger_path, "w").write("{ not json")
check("a corrupt ledger is None, not a crash", m.load_ledger(ledger_path) is None)
open(ledger_path, "w").write('{"configs": []}')
check("an empty ledger is an empty list (zeros are published)", m.load_ledger(ledger_path) == [])
open(ledger_path, "w").write(json.dumps(LEDGER))
led = m.ledger_summary(m.load_ledger(ledger_path))
check("donated users come from the ledger, whatever they are named",
      led["users"] == ["donor-7", "mahsa01", "mahsa02"], led["users"])
check("ledger donations are counted per protocol",
      led["by_protocol"] == {"reality": 2, "hysteria2": 1, "xhttp": 1}, led["by_protocol"])
check("a ledger id of 'unknown' is not used to match a MahsaServer config", "unknown" not in led["by_id"])
check("the newest donation time survives a malformed one",
      int(led["last_donation"]) == int(m.parse_time("2026-11-03T10:00:00Z")), led["last_donation"])

# --- protocol from a link, without keeping the link ------------------------------
want = {"reality": CONFIGS[0]["url"], "hysteria2": CONFIGS[1]["url"], "xhttp": CONFIGS[2]["url"],
        "trojan": CONFIGS[3]["url"], "telegram": CONFIGS[4]["url"],
        "cdn": "vless://u@h:443?type=ws&security=tls#x", "vless": "vless://u@h:443?security=tls#x",
        "unknown": None, "other": "wireguard://x"}
got = {k: m.link_protocol(v) for k, v in want.items()}
check("a share link is reduced to a protocol token", all(k == v for k, v in got.items()), got)

# --- health ---------------------------------------------------------------------
cases = [("87", 87.0), (87, 87.0), ("87.5%", 87.5), (" 100 ", 100.0), (0, 0.0), (None, None), ({}, None),
         ("abc", None), (True, None), (150, None), (-1, None), (float("nan"), None)]
bad = [(v, m.parse_health(v)) for v, w in cases if m.parse_health(v) != w]
check("health_status_percent parses as a number, a string, or not at all", not bad, bad)

# --- paging, with an injected transport -------------------------------------------
def pager(configs, count=None):
    calls = []
    def get(url, key):
        calls.append(url)
        q = dict(p.split("=") for p in url.split("?", 1)[1].split("&"))
        lim, off = int(q["limit"]), int(q["offset"])
        # A hostile `next`: the exporter must page by offset and never follow it.
        return 200, {"count": len(configs) if count is None else count,
                     "next": "https://evil.example/steal?offset=%d" % (off + lim),
                     "results": configs[off:off + lim]}
    return get, calls
get, calls = pager(CONFIGS)
cfgs, reported, truncated = m.fetch_configs(TOKEN, get=get, api_url="https://api.example/config/", page_size=2, pause=0)
check("every page is fetched", len(cfgs) == 5 and reported == 5 and not truncated, (len(cfgs), reported, truncated))
check("pages are requested by offset from the configured URL, never from the server's `next`",
      calls == ["https://api.example/config/?limit=2&offset=%d" % o for o in (0, 2, 4)], calls)
get, calls = pager(CONFIGS)
cfgs, reported, truncated = m.fetch_configs(TOKEN, get=get, api_url="https://api.example/config/", page_size=2,
                                            max_configs=4, pause=0)
check("paging stops at MAHSANET_MAX_CONFIGS and says so", len(cfgs) == 4 and truncated and reported == 5,
      (len(cfgs), truncated, reported))
get, calls = pager(CONFIGS, count=99)     # the count lies; an empty page must still end the loop
cfgs, _, _ = m.fetch_configs(TOKEN, get=get, api_url="https://api.example/config/", page_size=2, pause=0)
check("an empty page ends paging even when the reported count is never reached", len(cfgs) == 5 and len(calls) == 4, calls)

def raises(get, **kw):
    try:
        m.fetch_configs(TOKEN, get=get, api_url=kw.get("api_url", "https://api.example/config/"), pause=0)
    except m.ApiError as exc:
        return exc
    return None
e = raises(lambda u, k: (401, {"detail": "Invalid token."}))
check("401 is 'unauthorized'", e is not None and e.kind == "unauthorized" and e.status == 401)
e = raises(lambda u, k: (429, {"detail": "Request was throttled. Expected available in 42 seconds."}))
check("429 is 'rate_limited' and carries the wait MahsaServer asked for", e is not None and e.kind == "rate_limited" and e.wait == 44,
      getattr(e, "wait", None))
e = raises(lambda u, k: (500, None))
check("a 5xx is an error, not data", e is not None and e.kind == "error" and e.status == 500)
e = raises(lambda u, k: (200, ["not", "an", "object"]))
check("a 200 with the wrong shape is an error, not an empty donation list", e is not None and e.kind == "error")
called = []
e = raises(lambda u, k: called.append(u) or (200, {"count": 0, "results": []}), api_url="http://api.example/config/")
check("a plain-http API URL is refused before the token is sent", e is not None and not called, called)
check("https and loopback http are the only URLs the token may go to",
      m.api_url_allowed("https://www.mahsaserver.com/backend/api/v1/config/") and m.api_url_allowed("http://127.0.0.1:9/")
      and not m.api_url_allowed("http://www.mahsaserver.com/") and not m.api_url_allowed("ftp://x/") and not m.api_url_allowed("nonsense"))

# --- summarising ----------------------------------------------------------------
s = m.summarize(CONFIGS + [CONFIGS[0]], led["by_id"], reported=5)     # one row repeated across pages
pp = s["per_proto"]
check("a row repeated across two pages is counted once", s["fetched"] == 5, s["fetched"])
check("a config in the ledger takes its protocol from the ledger; others from the link",
      sorted(pp) == ["hysteria2", "reality", "telegram", "trojan", "xhttp"], sorted(pp))
check("active and inactive are counted per protocol",
      (pp["reality"]["active"], pp["hysteria2"]["inactive"], pp["hysteria2"]["active"]) == (1, 1, 0), pp)
check("num_consumed sums per protocol; a missing field is 0", (pp["reality"]["consumed"], pp["telegram"]["consumed"]) == (40, 0))
check("health is summed over configs that report a number only",
      (pp["reality"]["health_sum"], pp["reality"]["health_n"], pp["hysteria2"]["health_n"], pp["trojan"]["health_n"]) == (87.0, 1, 0, 0), pp)
check("configs the ledger does not record are counted as untracked", s["untracked"] == 2, s["untracked"])
check("status is grouped as sent, null as 'none'", s["statuses"] == {"none": 4, "blocked": 1}, s["statuses"])
rows = {r["config"]: r for r in s["rows"]}
check("a config row carries the local user behind it", rows["aaa111"]["user"] == "mahsa01" and rows["ddd444"]["user"] == "")
many = [dict(CONFIGS[0], hash="h%04d" % i, status="free text %d" % i) for i in range(30)]
s2 = m.summarize(many, {}, max_series=10)
check("above MAHSANET_MAX_CONFIG_SERIES only aggregates are published",
      s2["rows"] == [] and s2["detail_omitted"] and s2["per_proto"]["reality"]["active"] == 30)
check("an unbounded status field is folded to a bounded label set",
      len(s2["statuses"]) <= m.MAX_STATUS_VALUES and sum(s2["statuses"].values()) == 30, len(s2["statuses"]))

# --- the shape MahsaServer actually sends now --------------------------------------
# Probed read-only on 2026-12-19: all 500 sampled configs carry `status` as this
# object -- a last_run identical across the whole list (the checker's own global
# run, not this config's) and two ISP-report maps empty on every row. None of it
# is a status value, so labelling it "other" dropped all 631 configs into one
# meaningless bucket and the panel stopped carrying information.
CHECKER = {"last_run": "2026-12-19T11:30:00.007710+00:00",
           "max_isp_reports_count": {}, "last_isp_reports_count": {}}
check("MahsaServer's checker-summary object is not labelled 'other'",
      m._status(CHECKER) == "unreported", m._status(CHECKER))
check("an empty status object is 'unreported' too: it reports no status either",
      m._status({}) == "unreported", m._status({}))
# The recogniser is keyed on the shape, not on "is a dict", so the next change
# upstream shows up as a label nobody chose instead of hiding in "unreported".
check("a status shape nobody has seen stays 'other', so a further change stays visible",
      m._status({"state": "up"}) == "other" and m._status([1]) == "other"
      and m._status(dict(CHECKER, extra=1)) == "other",
      (m._status({"state": "up"}), m._status([1]), m._status(dict(CHECKER, extra=1))))
scalars = [(None, "none"), ("blocked", "blocked"), (True, "true"), (False, "false"),
           (3, "3"), (2.5, "2.5"), ("x" * 40, "other"), ("", "other")]
wrong = [(v, m._status(v)) for v, w in scalars if m._status(v) != w]
check("a genuine scalar status is still labelled exactly as before, in case the API reverts",
      not wrong, wrong)

# status.last_run is the one live field in that object: when MahsaServer's checker
# last ran. Nothing exported it before, so the only field with a signal in it was
# being thrown away along with the rest.
run_at = m.parse_time(CHECKER["last_run"])
live = [dict(CONFIGS[0], hash="k%d" % i, status=CHECKER) for i in range(3)]
check("status.last_run is read as the checker's last run",
      int(m.summarize(live, {})["checker_last_run"]) == int(run_at),
      m.summarize(live, {})["checker_last_run"])
bogus = [b for b in ({"last_run": "not a date"}, {"last_run": None}, {"last_run": {}},
                     {"last_run": 1766000000}, {}, None, "blocked", [])
         if m.summarize([dict(CONFIGS[0], status=b)], {})["checker_last_run"] != 0.0]
check("a malformed, absent or non-object status.last_run yields 0, not a bogus time or a crash",
      not bogus, bogus)

# Most configs have not been checked since October -- 2026-10-29/30 on nearly every
# row against a handful on the current day. Bucketed by age so that stays visible
# without a per-config timestamp series, which would be 631 series for one field.
NOW = m.parse_time("2026-12-19T20:00:00Z")
aged = ([dict(CONFIGS[0], hash="old%d" % i, last_xray_run="2026-10-29T23:59:00Z") for i in range(7)]
        + [dict(CONFIGS[0], hash="new%d" % i, last_xray_run="2026-12-19T19:00:00Z") for i in range(2)]
        + [dict(CONFIGS[0], hash="wk%d" % i, last_xray_run="2026-12-15T12:00:00Z") for i in range(3)]
        + [dict(CONFIGS[0], hash="mo%d" % i, last_xray_run="2026-11-30T12:00:00Z") for i in range(4)]
        + [dict(CONFIGS[0], hash="nil%d" % i, last_xray_run=None) for i in range(2)])
sa = m.summarize(aged, {}, now=NOW)
check("last_xray_run is bucketed by age, disjointly and summing to the fetched count",
      sa["check_ages"] == {"1d": 2, "7d": 3, "30d": 4, "older": 7, "never": 2}
      and sum(sa["check_ages"].values()) == sa["fetched"], sa["check_ages"])
check("the oldest and the newest last_xray_run are both reported",
      (int(sa["oldest_check"]), int(sa["last_check"]))
      == (int(m.parse_time("2026-10-29T23:59:00Z")), int(m.parse_time("2026-12-19T19:00:00Z"))),
      (sa["oldest_check"], sa["last_check"]))

# --- the per-config series cap -------------------------------------------------------
# MahsaServer listed 631 configs on 2026-12-19 (571 the day before) against a cap of
# 500, so every per-config series was suppressed and the top-50 table was blank for
# as long as that held. The default has to clear today's list with headroom.
at_scale = [dict(CONFIGS[0], hash="c%05d" % i, status=CHECKER) for i in range(631)]
s631 = m.summarize(at_scale, {})
check("631 configs -- what MahsaServer lists today -- publish per-config series on the default cap",
      m.MAX_CONFIG_SERIES >= 631 and not s631["detail_omitted"] and len(s631["rows"]) == 631,
      (m.MAX_CONFIG_SERIES, s631["detail_omitted"], len(s631["rows"])))
over = m.summarize([dict(CONFIGS[0], hash="d%05d" % i) for i in range(m.MAX_CONFIG_SERIES + 1)], {})
check("the truncation guard still fires above the cap, with the aggregates intact",
      over["detail_omitted"] and over["rows"] == []
      and over["per_proto"]["reality"]["active"] == m.MAX_CONFIG_SERIES + 1,
      (over["detail_omitted"], len(over["rows"]), m.MAX_CONFIG_SERIES))

# --- exposition -------------------------------------------------------------------
def snap(**kw):
    base = dict(m.state); base["polls"] = dict(m.state["polls"]); base.update(kw)
    return base
full = snap(configured=True, api_up=True, last_status=200, last_success=1000, summary=s, ledger=led, ledger_readable=True)
text = m.render(full, now=1001)
lines = [l for l in text.splitlines() if l and not l.startswith("#")]
names = {l.split("{")[0].split(" ")[0] for l in lines}
check("no share link, credential or API key appears in /metrics", not [x for x in SECRETS if x in text] and "://" not in text)
check("moav_mahsanet_donated_user is published per ledger user",
      all('moav_mahsanet_donated_user{user="%s"} 1' % u in lines for u in ("donor-7", "mahsa01", "mahsa02")))
check("per-config series carry config, user and protocol",
      'moav_mahsanet_config_consumed{config="aaa111",user="mahsa01",protocol="reality"} 40' in lines)
check("a config with no numeric health has no health series (not a zero)",
      not any(l.startswith("moav_mahsanet_config_health_percent{config=\"bbb222\"") for l in lines))
check("aggregates are published per protocol and state",
      'moav_mahsanet_configs{protocol="reality",state="active"} 1' in lines
      and 'moav_mahsanet_configs{protocol="hysteria2",state="inactive"} 1' in lines)
# Dashboards read every gauge raw; a name ending _total would trip the raw-counter gate.
gauges = [n for n in names if n.endswith("_total") and n != "moav_mahsanet_api_polls_total"]
check("only the poll counter is named _total (everything else is a gauge)", not gauges, gauges)
# The new shape, through the exposition: the status panel must read "unreported",
# the checker's own last run must be a gauge, and the age buckets must all appear.
live_sum = m.summarize(live + aged, {}, now=NOW)
ltext = m.render(snap(configured=True, api_up=True, last_status=200, last_success=1000,
                      summary=live_sum, ledger=led, ledger_readable=True), now=1001)
llines = [l for l in ltext.splitlines() if l and not l.startswith("#")]
check("the status panel's series reads unreported, not other",
      'moav_mahsanet_configs_by_status{status="unreported"} %d' % len(live) in llines
      and not any(l.startswith('moav_mahsanet_configs_by_status{status="other"}') for l in llines),
      [l for l in llines if l.startswith("moav_mahsanet_configs_by_status")])
check("the checker's last run is published as a gauge in unix seconds",
      "moav_mahsanet_checker_last_run_seconds %d" % int(run_at) in llines,
      [l for l in llines if l.startswith("moav_mahsanet_checker_last_run_seconds")])
help_line = next((h for h in ltext.splitlines()
                  if h.startswith("# HELP moav_mahsanet_checker_last_run_seconds")), "")
check("its HELP says it is MahsaServer's checker, shared by every config, not a per-config value",
      "checker" in help_line and "every config" in help_line and "not a per-config" in help_line,
      help_line)
check("an unparseable checker last_run publishes 0, and never a partial or negative time",
      "moav_mahsanet_checker_last_run_seconds 0" in [
          l for l in m.render(snap(configured=True, api_up=True, last_status=200, last_success=1000,
                                   summary=m.summarize([dict(CONFIGS[0], status={"last_run": "nope"})], {}),
                                   ledger=led, ledger_readable=True), now=1001).splitlines()])
check("every last_xray_run age bucket is published, the empty ones included",
      all('moav_mahsanet_configs_by_check_age{age="%s"} ' % a in ltext
          for a in ("1d", "7d", "30d", "older", "never")),
      [l for l in llines if l.startswith("moav_mahsanet_configs_by_check_age")])
check("the age buckets sum to the configs fetched, so no config is counted twice or lost",
      sum(int(l.rsplit(" ", 1)[1]) for l in llines
          if l.startswith("moav_mahsanet_configs_by_check_age")) == live_sum["fetched"],
      live_sum["fetched"])

stale = m.render(full, now=1000 + m.STALE_AFTER + 1)
check("API-derived series are withdrawn once the last good poll is stale",
      "moav_mahsanet_configs{" not in stale and "moav_mahsanet_config_consumed{" not in stale
      and "moav_mahsanet_checker_last_run_seconds" not in stale
      and "moav_mahsanet_configs_by_check_age" not in stale
      and "moav_mahsanet_api_up 1" in stale)
check("ledger series do not depend on the API", 'moav_mahsanet_donated_user{user="mahsa01"} 1' in stale)
idle = m.render(snap(), now=5)
check("an unconfigured exporter still answers: configured 0, no API series",
      "moav_mahsanet_configured 0" in idle and "moav_mahsanet_exporter_up 1" in idle and "moav_mahsanet_configs{" not in idle
      and "moav_mahsanet_donated_user" not in idle)
weird = m.ledger_summary([{"id": "x", "user": 'a"b\\c\n', "protocol": "re ality!"}])
wtext = m.render(snap(ledger=weird, ledger_readable=True), now=5)
check("a hostile username or protocol cannot break the exposition format",
      "moav_mahsanet_donated_user{" not in wtext and 'moav_mahsanet_ledger_configs{protocol="reality"} 1' in wtext)

# --- the real HTTP path, against a mock MahsaServer on loopback ---------------------
seen = {"api": [], "thief": []}
mode = {"v": "ok"}
class Api(BaseHTTPRequestHandler):
    def do_GET(self):
        seen["api"].append((self.path, self.headers.get("Authorization")))
        if mode["v"] == "redirect":
            self.send_response(302); self.send_header("Location", "http://127.0.0.1:%d/steal" % thief.server_port)
            self.end_headers(); return
        if self.headers.get("Authorization") != "Token " + TOKEN or mode["v"] == "401":
            body, code = {"detail": "Invalid token."}, 401
        elif mode["v"] == "429":
            body, code = {"detail": "Request was throttled. Expected available in 3000 seconds."}, 429
        else:
            q = dict(p.split("=") for p in self.path.split("?", 1)[1].split("&"))
            lim, off = int(q["limit"]), int(q["offset"])
            body, code = {"count": len(CONFIGS), "next": None, "results": CONFIGS[off:off + lim]}, 200
        raw = json.dumps(body).encode()
        self.send_response(code); self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw))); self.end_headers(); self.wfile.write(raw)
    def log_message(self, *a): pass
class Thief(BaseHTTPRequestHandler):
    def do_GET(self):
        seen["thief"].append(self.headers.get("Authorization"))
        self.send_response(200); self.end_headers(); self.wfile.write(b"{}")
    def log_message(self, *a): pass
api, thief = HTTPServer(("127.0.0.1", 0), Api), HTTPServer(("127.0.0.1", 0), Thief)
for srv in (api, thief):
    threading.Thread(target=srv.serve_forever, daemon=True).start()
m.API_URL = "http://127.0.0.1:%d/backend/api/v1/config/" % api.server_port

logs = io.StringIO()
with contextlib.redirect_stdout(logs):
    wait_ok = m.poll_once()
st = m.snapshot()
check("a poll against the API fills the state",
      st["configured"] and st["api_up"] and st["last_status"] == 200 and st["summary"]["fetched"] == 5
      and st["polls"]["ok"] == 1 and wait_ok == m.POLL_INTERVAL, (st["api_up"], st["last_status"], st["polls"]))
check("the token is sent as 'Authorization: Token ...' on every page",
      len(seen["api"]) == 3 and all(a == "Token " + TOKEN for _, a in seen["api"]), seen["api"])
check("the ledger labels the polled configs", {r["config"]: r["user"] for r in st["summary"]["rows"]}["bbb222"] == "mahsa01")

with contextlib.redirect_stdout(logs):
    mode["v"] = "401"; wait_401 = m.poll_once()
st = m.snapshot()
check("a rejected key marks the API down, keeps the last data, and backs off",
      not st["api_up"] and st["last_status"] == 401 and st["polls"]["unauthorized"] == 1
      and st["summary"] is not None and wait_401 == m.UNAUTHORIZED_BACKOFF >= 1800, (st["last_status"], wait_401))
with contextlib.redirect_stdout(logs):
    mode["v"] = "429"; wait_429 = m.poll_once()
check("a rate limit waits as long as MahsaServer asked", wait_429 == 3002 and m.snapshot()["polls"]["rate_limited"] == 1, wait_429)
with contextlib.redirect_stdout(logs):
    mode["v"] = "redirect"; m.poll_once()
check("a redirect is refused: the token is never sent to another host",
      seen["thief"] == [] and not m.snapshot()["api_up"] and m.snapshot()["polls"]["error"] == 1, seen["thief"])
with contextlib.redirect_stdout(logs):
    mode["v"] = "ok"
    m.API_URL = "http://127.0.0.1:1/unreachable/"        # nothing listens on port 1
    m.poll_once()
check("an unreachable API is a failed poll, not a crash", m.snapshot()["polls"]["error"] == 2, m.snapshot()["polls"])

# Not configured: nothing may be sent at all.
before = len(seen["api"])
open(env, "w").write("MAHSANET_API_KEY=\n")
m.API_URL = "http://127.0.0.1:%d/backend/api/v1/config/" % api.server_port
with contextlib.redirect_stdout(logs):
    m.poll_once()
st = m.snapshot()
check("without a key MahsaServer is never contacted and the API series are dropped",
      len(seen["api"]) == before and not st["configured"] and st["summary"] is None, (len(seen["api"]), before))
check("without a key the ledger is still served", st["ledger_readable"] and st["ledger"]["users"] == led["users"])

log = logs.getvalue()
check("nothing the exporter logs contains the key or a credential", not [x for x in SECRETS if x in log], log[:300])
check("a failure is logged as a warning naming the cause, once per cause",
      log.count("API key rejected") == 1 and "WARNING" in log, log)

# --- a replaced .env ------------------------------------------------------------
# sed -i and most editors replace the file; a single-file bind mount keeps the old
# inode, whose link count is then 0. That is the signal the exporter flags.
S = types.SimpleNamespace
check("a replaced .env is detected by its link count dropping to zero", m.env_file_replaced(S(st_nlink=1), S(st_nlink=0)))
check("an unchanged .env is not", not m.env_file_replaced(S(st_nlink=1), S(st_nlink=1)))
check("a filesystem that reports zero links from the start raises no false alarm",
      not m.env_file_replaced(S(st_nlink=0), S(st_nlink=0)))
check("a .env that cannot be statted is not treated as replaced",
      not m.env_file_replaced(None, S(st_nlink=0)) and not m.env_file_replaced(S(st_nlink=1), None))
f = os.path.join(work, "inode-test"); open(f, "w").write("a")
fd = os.open(f, os.O_RDONLY); st0 = os.fstat(fd)
open(f + ".new", "w").write("b"); os.replace(f + ".new", f)          # what sed -i does
check("the signal is real: an inode replaced by rename reports zero links", m.env_file_replaced(st0, os.fstat(fd)))
check("an unchanged .env leaves the stale flag clear",
      not m.note_env_file(S(st_nlink=1), S(st_nlink=1)) and "moav_mahsanet_env_file_stale 0" in m.render(m.snapshot(), now=5))
warn = io.StringIO()
with contextlib.redirect_stdout(warn):
    first = m.note_env_file(st0, os.fstat(fd)); second = m.note_env_file(st0, os.fstat(fd))
os.close(fd)
check("a replaced .env is flagged in /metrics and the exporter keeps serving",
      first and second and "moav_mahsanet_env_file_stale 1" in m.render(m.snapshot(), now=5))
check("the warning names the fix and is printed once, not every 30 seconds",
      warn.getvalue().count("moav restart mahsanet-exporter") == 1, warn.getvalue())
PY
)
if [ -z "$out" ] || grep -q '^Traceback' <<<"$out"; then
    bad "the behavioural tests did not run: $(tail -3 <<<"$out")"
else
    while IFS='|' read -r verdict name detail; do
        case "$verdict" in
            OK)  ok "$name" ;;
            BAD) bad "$name${detail:+ ($detail)}" ;;
            *)   [ -n "$verdict" ] && bad "unexpected test output: $verdict $name" ;;
        esac
    done <<<"$out"
fi

# --- dashboard ------------------------------------------------------------------
out=$(python3 - "$DASH/mahsanet.json" "$EXP/main.py" "$ROOT/exporters/singbox/main.py" "$ROOT/exporters/xray/main.py" <<'PY'
import json, re, sys
d = json.load(open(sys.argv[1]))
src = {"moav_mahsanet_": open(sys.argv[2]).read(), "singbox_": open(sys.argv[3]).read(), "xray_": open(sys.argv[4]).read()}
exprs = [(p.get("title"), t.get("expr", "")) for p in d["panels"] for t in p.get("targets", [])]
used = set()
for _, e in exprs:
    used |= set(re.findall(r"\b((?:moav_mahsanet|singbox|xray)_[a-z0-9_]+)\b", e))
missing = sorted(n for n in used if not any(n.startswith(pre) and ('"%s"' % n in s or " %s " % n in s or n + "{" in s or "HELP %s " % n in s)
                                            for pre, s in src.items()))
print("MISSING=%s" % (missing or "none"))
# Every per-user series must be scoped by the ledger join, or the panel shows everyone.
unscoped = sorted({t for t, e in exprs if re.search(r"\b(singbox|xray)_user_", e) and "moav_mahsanet_donated_user" not in e})
print("UNSCOPED=%s" % (unscoped or "none"))
# The join is on the ledger, never on a username pattern.
print("NAMEMATCH=%s" % (sorted({t for t, e in exprs if re.search(r'user=~?"[^"]*mahsa', e)}) or "none"))
print("UID=%s" % d.get("uid"))
nodesc = sorted(p.get("title") for p in d["panels"] if p.get("type") not in ("row", "text") and not p.get("description"))
print("NODESC=%s" % (nodesc or "none"))
# The share link and the API key are never queryable.
print("URLLABEL=%s" % (sorted({t for t, e in exprs if re.search(r"\burl\b|api_key", e)}) or "none"))
# A description that quotes the per-config series cap must quote the exporter's
# real default. It read "(500)" while the default was raised to clear a 631-config
# list, which is exactly the kind of number that goes stale unnoticed.
cap = re.search(r'"MAHSANET_MAX_CONFIG_SERIES",\s*"(\d+)"', src["moav_mahsanet_"])
cap = cap.group(1) if cap else "unparsed"
print("CAP=%s" % cap)
stale_cap = sorted({p.get("title") for p in d["panels"]
                    for n in re.findall(r"MAHSANET_MAX_CONFIG_SERIES[^.]*?\((\d+)\)",
                                        p.get("description") or "")
                    if n != cap})
print("STALECAP=%s" % (stale_cap or "none"))
# "other" is now a label the exporter emits only for a shape it could not reduce.
# A description still telling the operator every config falls into it is wrong.
old_other = sorted({p.get("title") for p in d["panels"]
                    if re.search(r"falls into (the )?other", p.get("description") or "")})
print("OLDOTHER=%s" % (old_other or "none"))
PY
)
grep -qx 'MISSING=none' <<<"$out" \
    && ok "every metric the MahsaNet dashboard queries is emitted by an exporter" \
    || bad "the dashboard queries a metric nothing emits: $(grep '^MISSING=' <<<"$out")"
grep -qx 'UNSCOPED=none' <<<"$out" \
    && ok "every per-user panel is scoped by the ledger join (moav_mahsanet_donated_user)" \
    || bad "a per-user panel is not filtered to donated users, so it shows everyone: $(grep '^UNSCOPED=' <<<"$out")"
grep -qx 'NAMEMATCH=none' <<<"$out" \
    && ok "no panel guesses donation type from a username pattern" \
    || bad "a panel matches users by name; the prefix is operator-chosen: $(grep '^NAMEMATCH=' <<<"$out")"
grep -qx 'UID=moav-mahsanet' <<<"$out" \
    && ok "the dashboard has the moav-mahsanet uid" \
    || bad "unexpected dashboard uid: $(grep '^UID=' <<<"$out")"
grep -qx 'NODESC=none' <<<"$out" \
    && ok "every panel says what it counts and where the number comes from" \
    || bad "panel without a description: $(grep '^NODESC=' <<<"$out")"
grep -qx 'URLLABEL=none' <<<"$out" \
    && ok "no panel queries a share link or the API key" \
    || bad "a panel references a url/api_key label: $(grep '^URLLABEL=' <<<"$out")"
grep -qx 'STALECAP=none' <<<"$out" \
    && ok "panels quoting MAHSANET_MAX_CONFIG_SERIES quote the exporter's real default ($(sed -n 's/^CAP=//p' <<<"$out"))" \
    || bad "a panel description quotes a stale MAHSANET_MAX_CONFIG_SERIES: $(grep '^STALECAP=' <<<"$out") vs $(grep '^CAP=' <<<"$out")"
grep -qx 'OLDOTHER=none' <<<"$out" \
    && ok "no panel still says configs fall into the 'other' status bucket" \
    || bad "a panel description still claims configs land in 'other': $(grep '^OLDOTHER=' <<<"$out")"

echo ""
echo "  passed: $pass   failed: $fail"
[ "$fail" -eq 0 ] || exit 1
