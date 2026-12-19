#!/usr/bin/env python3
"""
MahsaNet (mahsaserver.com) donation Prometheus exporter.

MoaV donates individual proxy configs to the Mahsa VPN pool (`moav donate`,
lib/donate.sh). Two questions had no answer on a dashboard:

  1. What does MahsaServer say about the configs this server donated -- how many
     are still active, how healthy its checker finds them, how often it handed
     them out -- and how does that move over time?
  2. Which of this server's users ARE donated configs? sing-box and xray emit
     per-user series, but nothing marks a user as donated, so no panel could be
     scoped to "donation traffic".

Two sources, one for each:

  * The MahsaServer API (GET /backend/api/v1/config/, limit/offset paginated).
    Its public schema (https://www.mahsaserver.com/backend/api/schema/) exposes
    per config: is_active, health_status_percent, num_consumed,
    user_rating_count, status, last_xray_run. There is no bytes, quota or
    usage endpoint, so this exporter publishes exactly those fields and nothing
    it would have to invent. Polled only when MAHSANET_API_KEY is set.

  * The donations ledger (outputs/mahsanet-donations.json), written by the CLI
    and the admin dashboard on every successful donation. It is the only record
    of which local user backs which donated config. Published as
    moav_mahsanet_donated_user{user="..."} 1, so a dashboard scopes any per-user
    series to donated users with a PromQL join:

        singbox_user_connections * on (user) group_left () moav_mahsanet_donated_user

    The username prefix ("mahsa" by default) is operator-chosen, so matching on
    the name would be a guess. The ledger is not.

Secrets:
  * The API key is read from the mounted .env at poll time. It is never placed
    in the container environment by compose (docker inspect prints Config.Env),
    never logged, and never sent anywhere but the configured API host:
    redirects are refused and pagination is driven by offset, not by following
    the `next` URL the server returns.
  * A config's `url` is a share link with credentials in it. It is read only to
    name the protocol and is never logged, stored or used as a label.

No key, no ledger, an unreachable API: every one of those is a warning and an
idle exporter, never a crash. A box that does not donate keeps a green target.

It never exits by itself either. .env is a single-file bind mount, and a bind
mount follows the inode: `sed -i` (what `moav donate setup` uses) and most
editors replace the file, so a running container keeps reading the old copy --
the old key, or no key -- until it is restarted. The exporter cannot repair
that from inside, and exiting to be restarted would look like a crash to
everything that counts restarts (the e2e run edits .env and fails on any
container whose restart count grew). So it says so once, publishes
moav_mahsanet_env_file_stale 1, and keeps serving; `moav donate setup` restarts
it after saving a key, and `moav restart mahsanet-exporter` does the same by
hand.
"""

import datetime
import json
import os
import re
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import HTTPServer, BaseHTTPRequestHandler

API_URL = os.environ.get("MAHSANET_API_URL", "https://www.mahsaserver.com/backend/api/v1/config/")
ENV_FILE = os.environ.get("MAHSANET_ENV_FILE", "/project/.env")
LEDGER_FILE = os.environ.get("MAHSANET_LEDGER_FILE", "/project/outputs/mahsanet-donations.json")
PORT = int(os.environ.get("MAHSANET_EXPORTER_PORT", "9106"))
# MahsaServer rate-limits (the donate path already meets 429s), and none of
# these numbers move by the second. Five minutes, never faster than one.
POLL_INTERVAL = max(60, int(os.environ.get("MAHSANET_POLL_INTERVAL", "300")))
PAGE_SIZE = max(1, min(500, int(os.environ.get("MAHSANET_PAGE_SIZE", "100"))))
PAGE_PAUSE = float(os.environ.get("MAHSANET_PAGE_PAUSE", "1"))
# Stop paging here; the aggregates then cover what was fetched and say so.
MAX_CONFIGS = max(1, int(os.environ.get("MAHSANET_MAX_CONFIGS", "5000")))
# Per-config series are the only unbounded ones. Above this, only aggregates.
# The donation API key is shared across servers, so this counts the whole
# MahsaServer account, not this server's donations: 631 configs on 2026-12-19,
# up from 571 a day earlier. A 500 cap suppressed every per-config series
# permanently. 1000 publishes today's list with room for it to keep growing;
# each config costs five series, so the ceiling is ~5k, which Prometheus and
# the top-50 table both carry comfortably.
MAX_CONFIG_SERIES = max(0, int(os.environ.get("MAHSANET_MAX_CONFIG_SERIES", "1000")))
HTTP_TIMEOUT = float(os.environ.get("MAHSANET_HTTP_TIMEOUT", "20"))
# API-derived series are withdrawn once the last good poll is this old, so a
# dead API draws a gap instead of a flat line that looks like live data.
STALE_AFTER = max(900, 3 * POLL_INTERVAL)
# The ledger is a local file; re-read it more often than the API is polled.
LEDGER_INTERVAL = max(5, int(os.environ.get("MAHSANET_LEDGER_INTERVAL", "30")))

# A rejected key will not start working by itself; do not knock every 5 minutes.
UNAUTHORIZED_BACKOFF = max(POLL_INTERVAL, 1800)

UNKNOWN = "unknown"
MAX_STATUS_VALUES = 12

# MahsaServer replaced the per-config `status` scalar with its checker's own
# summary object: a `last_run` that is identical on every config (the checker's
# global last run, not this config's) plus two ISP-report maps that have been
# empty on every config observed. None of the three says anything about the
# config carrying it, so there is no per-config status to label.
CHECKER_STATUS_KEYS = frozenset(("last_run", "last_isp_reports_count", "max_isp_reports_count"))
# Its own bucket, not "other": "other" has to keep meaning "a value this
# exporter could not reduce", so that a genuinely new shape stays visible as a
# change instead of hiding inside a label that already has 631 configs in it.
STATUS_UNREPORTED = "unreported"

# Buckets for last_xray_run, disjoint so they sum to the fetched count.
# (label, maximum age in seconds); anything older falls into "older".
CHECK_AGE_BUCKETS = (("1d", 86400), ("7d", 7 * 86400), ("30d", 30 * 86400))
CHECK_AGE_OLDER = "older"
CHECK_AGE_NEVER = "never"

state_lock = threading.Lock()
state = {
    "configured": False,      # an API key was found
    "api_up": False,          # the last poll succeeded
    "last_status": 0,         # HTTP status of the last poll (0: no response)
    "last_success": 0,        # epoch of the last successful poll
    "last_duration": 0.0,
    "polls": {"ok": 0, "error": 0, "rate_limited": 0, "unauthorized": 0},
    "summary": None,          # summarize() output from the last good poll
    "ledger": None,           # ledger_summary() output
    "ledger_readable": False,
    "last_note": "",          # why the last poll failed (log once per change)
    "env_stale": False,       # the mounted .env was replaced on the host since start
}


# --- inputs ------------------------------------------------------------------

def read_api_key(env_file=None, environ=None):
    """MAHSANET_API_KEY from the environment, else from a KEY=VALUE env file.

    The file is MoaV's .env: only this one key is taken from it. Returns "" when
    unset, unreadable or absent -- every one of those means "donation is not
    configured here", which is a normal state, not an error.
    """
    environ = os.environ if environ is None else environ
    key = (environ.get("MAHSANET_API_KEY") or "").strip()
    if key:
        return _unquote(key)
    path = ENV_FILE if env_file is None else env_file
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            found = ""
            for line in fh:
                line = line.strip()
                if line.startswith("export "):
                    line = line[7:].lstrip()
                if line.startswith("MAHSANET_API_KEY="):
                    found = _unquote(line.split("=", 1)[1].strip())   # last one wins
        _note_access(path, None)
        return found
    except OSError as exc:
        _note_access(path, exc)
        return ""


_access_problem = {}


def _note_access(path, exc):
    """Say once when a mounted file exists but cannot be read, and once when it can again.

    A missing file is normal (no donation yet). "Permission denied" is not: the
    exporter is root with every capability dropped, so it reads only what its
    uid or its supplementary group (2000, the admin uid) may read.
    """
    denied = isinstance(exc, PermissionError)
    if denied and not _access_problem.get(path):
        print(f"mahsanet-exporter: WARNING cannot read {path}: permission denied. "
              "It must be readable by root or by group 2000; until then this "
              "exporter reports nothing from it.")
    elif not denied and _access_problem.get(path):
        print(f"mahsanet-exporter: {path} is readable again")
    _access_problem[path] = denied


def env_file_replaced(st_start, st_now):
    """True when the bind-mounted .env was replaced on the host since start.

    Only a transition counts: a filesystem that reports a zero link count from
    the start (seen on some desktop file sharing) must not raise a false alarm.
    """
    if st_start is None or st_now is None:
        return False
    return st_start.st_nlink > 0 and st_now.st_nlink == 0


def _stat(path):
    try:
        return os.stat(path)
    except OSError:
        return None


def _unquote(value):
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
        return value[1:-1]
    return value


def load_ledger(path=None):
    """The ledger's entries, or None when there is no readable ledger.

    None (no file, unreadable, not JSON) is different from [] (a ledger that
    records no donations): the first withdraws the ledger series, the second
    publishes zeros.
    """
    path = LEDGER_FILE if path is None else path
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            data = json.load(fh)
        _note_access(path, None)
    except OSError as exc:
        _note_access(path, exc)
        return None
    except ValueError:
        return None
    configs = data.get("configs") if isinstance(data, dict) else None
    if not isinstance(configs, list):
        return None
    return [c for c in configs if isinstance(c, dict)]


def parse_time(value):
    """Epoch seconds from an ISO-8601 timestamp, or None."""
    if not isinstance(value, str) or not value.strip():
        return None
    text = value.strip()
    if text.endswith(("Z", "z")):
        text = text[:-1] + "+00:00"
    # 3.11's fromisoformat takes any fraction length; trim to 6 for older ones.
    text = re.sub(r"(\.\d{6})\d+", r"\1", text)
    try:
        dt = datetime.datetime.fromisoformat(text)
    except ValueError:
        return None
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=datetime.timezone.utc)
    return dt.timestamp()


def ledger_summary(entries):
    """Fold ledger entries into what the dashboard needs.

    by_id maps a MahsaServer config hash to the (user, protocol) that backs it,
    which is how a row from the API gets its user and protocol labels.
    """
    users, by_protocol, by_id, last = set(), {}, {}, 0.0
    for e in entries:
        user = e.get("user")
        proto = _label(e.get("protocol")) or UNKNOWN
        if isinstance(user, str) and user:
            users.add(user)
        by_protocol[proto] = by_protocol.get(proto, 0) + 1
        # Normalised exactly as summarize() normalises the API's hash, so the two
        # sides of the lookup cannot disagree over a stray character.
        cid = _label(e.get("id"))
        if cid and cid != UNKNOWN:
            by_id[cid] = (user if isinstance(user, str) else "", proto)
        ts = parse_time(e.get("donated_at"))
        if ts and ts > last:
            last = ts
    return {"users": sorted(users), "by_protocol": by_protocol, "by_id": by_id,
            "entries": len(entries), "last_donation": last}


# --- the MahsaServer response --------------------------------------------------

def link_protocol(url):
    """Name the protocol of a share link without keeping any of it.

    Only the scheme and two transport parameters are looked at. The tokens match
    MAHSANET_PROTOCOLS (reality, xhttp, cdn, hysteria2, trojan, telegram) where
    the link says enough to tell; a bare "vless" otherwise.
    """
    if not isinstance(url, str) or "://" not in url:
        return UNKNOWN
    scheme = url.split("://", 1)[0].strip().lower()
    if scheme in ("hysteria2", "hy2"):
        return "hysteria2"
    if scheme == "trojan":
        return "trojan"
    if scheme in ("tg", "telegram"):
        return "telegram"
    if scheme == "ss":
        return "shadowsocks"
    if scheme == "anytls":
        return "anytls"
    if scheme == "vless":
        query = url.split("?", 1)[1].split("#", 1)[0] if "?" in url else ""
        try:
            params = urllib.parse.parse_qs(query)
        except ValueError:
            params = {}
        transport = (params.get("type") or [""])[0].lower()
        security = (params.get("security") or [""])[0].lower()
        if transport == "xhttp":
            return "xhttp"
        if transport in ("ws", "httpupgrade"):
            return "cdn"
        if security == "reality":
            return "reality"
        return "vless"
    if scheme == "https" and "t.me/proxy" in url:
        return "telegram"
    return "other"


def parse_health(value):
    """health_status_percent as a float in [0, 100], or None.

    The schema calls it a string; the API has also sent numbers, null and
    objects (the CLI and the admin page both special-case that).
    """
    if isinstance(value, bool):
        return None
    if isinstance(value, (int, float)):
        num = float(value)
    elif isinstance(value, str):
        try:
            num = float(value.strip().rstrip("%").strip())
        except ValueError:
            return None
    else:
        return None
    if num != num or num < 0 or num > 100:      # NaN or out of range
        return None
    return num


def _count(value):
    """A non-negative integer field, 0 when absent or malformed."""
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return 0
    return max(0, int(value))


def is_checker_status(value):
    """True when `status` is MahsaServer's checker-summary object, not a status.

    Matched on its keys rather than on "is a dict", so that a shape nobody has
    seen yet still lands in "other" and shows up as something to look at. An
    empty object counts: it carries no per-config status either.
    """
    return isinstance(value, dict) and set(value) <= CHECKER_STATUS_KEYS


def checker_last_run(configs):
    """Newest parseable status.last_run across the rows, or 0.0.

    It is the same timestamp on every config -- MahsaServer's checker ran once
    and stamped the whole list -- so any row would do; the newest is taken in
    case a paged fetch straddles a run.
    """
    newest = 0.0
    for c in configs:
        if not isinstance(c, dict):
            continue
        st = c.get("status")
        if not isinstance(st, dict):
            continue
        ts = parse_time(st.get("last_run"))
        if ts and ts > newest:
            newest = ts
    return newest


def check_age_bucket(checked, now):
    """Which CHECK_AGE_BUCKETS label a last_xray_run epoch falls in."""
    if not checked:
        return CHECK_AGE_NEVER
    age = now - checked
    for label, limit in CHECK_AGE_BUCKETS:
        if age <= limit:
            return label
    return CHECK_AGE_OLDER


def _status(value):
    """`status` is nullable and untyped in the schema: keep short scalars only.

    A scalar is labelled exactly as it was before MahsaServer changed the field,
    so the panel keeps working if the API reverts.
    """
    if value is None:
        return "none"
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, (int, float)):
        return str(int(value)) if float(value).is_integer() else str(value)
    if isinstance(value, str):
        text = _label(value)
        return text if text and len(text) <= 32 else "other"
    if is_checker_status(value):
        return STATUS_UNREPORTED
    return "other"


def _label(value):
    """A value safe to use as a label: [A-Za-z0-9_.-], everything else dropped."""
    if not isinstance(value, (str, int)) or isinstance(value, bool):
        return ""
    return re.sub(r"[^A-Za-z0-9_.\-]", "", str(value))[:64]


def summarize(configs, ledger_by_id=None, reported=None, truncated=False,
              max_series=None, now=None):
    """Fold the API's config rows into aggregates and (capped) per-config rows.

    Pure given `now` (epoch seconds, defaulted from the clock), which only the
    last_xray_run age buckets use. `configs` is the list of result objects;
    `ledger_by_id` maps a hash to (user, protocol). A config in the ledger takes
    its protocol from there (the ledger knows "reality" from "xhttp" without
    reading the link); one that is not is named from its link's scheme and
    counted as untracked.
    """
    ledger_by_id = ledger_by_id or {}
    max_series = MAX_CONFIG_SERIES if max_series is None else max_series
    now = time.time() if now is None else now
    per_proto = {}
    statuses = {}
    # Every bucket is published even at zero, so a panel keeps its series when a
    # bucket empties instead of dropping the line.
    check_ages = {label: 0 for label, _ in CHECK_AGE_BUCKETS}
    check_ages[CHECK_AGE_OLDER] = 0
    check_ages[CHECK_AGE_NEVER] = 0
    rows = []
    untracked = 0
    last_check = 0.0
    oldest_check = 0.0
    seen = set()
    for c in configs:
        if not isinstance(c, dict):
            continue
        cid = _label(c.get("hash") if c.get("hash") is not None else c.get("id"))
        if cid and cid in seen:
            continue                       # a row repeated across two pages
        if cid:
            seen.add(cid)
        user, proto = ledger_by_id.get(cid, ("", ""))
        if not proto:
            proto = link_protocol(c.get("url"))
        if cid not in ledger_by_id:
            untracked += 1
        active = c.get("is_active") is True
        consumed = _count(c.get("num_consumed"))
        ratings = c.get("user_rating_count")
        ratings = int(ratings) if isinstance(ratings, (int, float)) and not isinstance(ratings, bool) else 0
        health = parse_health(c.get("health_status_percent"))
        checked = parse_time(c.get("last_xray_run"))

        p = per_proto.setdefault(proto, {"active": 0, "inactive": 0, "consumed": 0, "ratings": 0,
                                         "health_sum": 0.0, "health_n": 0})
        p["active" if active else "inactive"] += 1
        p["consumed"] += consumed
        p["ratings"] += ratings
        if health is not None:
            p["health_sum"] += health
            p["health_n"] += 1
        st = _status(c.get("status"))
        statuses[st] = statuses.get(st, 0) + 1
        check_ages[check_age_bucket(checked, now)] += 1
        if checked and checked > last_check:
            last_check = checked
        if checked and (oldest_check == 0.0 or checked < oldest_check):
            oldest_check = checked
        rows.append({"config": cid or UNKNOWN, "user": _label(user), "protocol": proto,
                     "active": 1 if active else 0, "consumed": consumed, "ratings": ratings,
                     "health": health, "checked": checked})

    # An untyped field could be free text: keep the commonest values, fold the rest.
    if len(statuses) > MAX_STATUS_VALUES:
        keep = sorted(statuses, key=lambda k: (-statuses[k], k))[:MAX_STATUS_VALUES - 1]
        folded = {k: statuses[k] for k in keep}
        folded["other"] = folded.get("other", 0) + sum(v for k, v in statuses.items() if k not in keep)
        statuses = folded

    fetched = len(rows)
    detail = rows if fetched <= max_series else []
    return {
        "fetched": fetched,
        "reported": fetched if reported is None else int(reported),
        "truncated": bool(truncated),
        "per_proto": per_proto,
        "statuses": statuses,
        "untracked": untracked,
        "last_check": last_check,
        "oldest_check": oldest_check,
        "check_ages": check_ages,
        "checker_last_run": checker_last_run(configs),
        "rows": detail,
        "detail_omitted": fetched > max_series,
    }


# --- polling -------------------------------------------------------------------

class ApiError(Exception):
    """A poll that did not produce data. `kind` is the polls_total label."""

    def __init__(self, kind, status=0, wait=0, note=""):
        super().__init__(note or kind)
        self.kind, self.status, self.wait, self.note = kind, status, wait, note


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    # urllib re-sends every header, Authorization included, to wherever a 30x
    # points -- another host if the server says so. The token goes to the
    # configured API and nowhere else, so a redirect is an error.
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def _http_get(url, api_key):
    """(status, parsed JSON body or None). Raises ApiError on transport failure."""
    req = urllib.request.Request(url, method="GET")
    req.add_header("Authorization", "Token " + api_key)
    req.add_header("Accept", "application/json")
    req.add_header("User-Agent", "moav-mahsanet-exporter")
    opener = urllib.request.build_opener(_NoRedirect)
    try:
        with opener.open(req, timeout=HTTP_TIMEOUT) as resp:
            status, raw = resp.status, resp.read()
    except urllib.error.HTTPError as exc:
        status = exc.code
        try:
            raw = exc.read()
        except Exception:
            raw = b""
    except Exception as exc:                 # DNS, TLS, timeout, reset
        # The class name only: an exception's text can carry the request URL.
        raise ApiError("error", 0, note=type(exc).__name__)
    try:
        body = json.loads(raw.decode("utf-8", "replace")) if raw else None
    except ValueError:
        body = None
    return status, body


def _retry_after(body):
    """Seconds MahsaServer asked for in a 429 ("... available in 42 seconds")."""
    detail = body.get("detail", "") if isinstance(body, dict) else ""
    m = re.search(r"(\d+)\s*second", str(detail))
    return int(m.group(1)) + 2 if m else 60


def api_url_allowed(url):
    """https only, so the token is never sent in clear. Loopback http is for tests."""
    try:
        parts = urllib.parse.urlsplit(url)
    except ValueError:
        return False
    if parts.scheme == "https" and parts.hostname:
        return True
    return parts.scheme == "http" and parts.hostname in ("127.0.0.1", "localhost", "::1")


def fetch_configs(api_key, get=None, api_url=None, page_size=None, max_configs=None,
                  pause=None, sleep=time.sleep):
    """Every config the API lists for this key: (configs, reported_count, truncated).

    Pages with limit/offset and stops at the reported count, an empty page, or
    max_configs. `get(url, key) -> (status, body)` is injectable for tests.
    """
    get = _http_get if get is None else get
    api_url = API_URL if api_url is None else api_url
    page_size = PAGE_SIZE if page_size is None else page_size
    max_configs = MAX_CONFIGS if max_configs is None else max_configs
    pause = PAGE_PAUSE if pause is None else pause
    if not api_url_allowed(api_url):
        raise ApiError("error", 0, note="MAHSANET_API_URL must be https")

    sep = "&" if "?" in api_url else "?"
    configs, reported, offset = [], None, 0
    while True:
        status, body = get(f"{api_url}{sep}limit={page_size}&offset={offset}", api_key)
        if status in (401, 403):
            raise ApiError("unauthorized", status, note="API key rejected")
        if status == 429:
            raise ApiError("rate_limited", status, wait=_retry_after(body), note="rate limited")
        if status != 200:
            raise ApiError("error", status, note=f"HTTP {status}")
        if not isinstance(body, dict) or not isinstance(body.get("results"), list):
            raise ApiError("error", status, note="unexpected response shape")
        page = body["results"]
        if isinstance(body.get("count"), int) and not isinstance(body.get("count"), bool):
            reported = body["count"]
        configs.extend(page)
        offset += len(page)
        if not page or (reported is not None and offset >= reported):
            break
        if len(configs) >= max_configs:
            return configs[:max_configs], reported, True
        if pause:
            sleep(pause)
    return configs, reported, False


def refresh_ledger():
    entries = load_ledger()
    with state_lock:
        state["ledger_readable"] = entries is not None
        state["ledger"] = ledger_summary(entries) if entries is not None else None


def poll_once(get=None):
    """One poll of the API. Returns seconds to wait before the next one."""
    refresh_ledger()
    api_key = read_api_key()
    with state_lock:
        was_configured = state["configured"]
        state["configured"] = bool(api_key)
        by_id = dict(state["ledger"]["by_id"]) if state["ledger"] else {}
    if not api_key:
        if was_configured:
            print("mahsanet-exporter: MAHSANET_API_KEY is no longer set; API polling stopped")
        with state_lock:
            state["api_up"] = False
            state["summary"] = None
        return POLL_INTERVAL

    started = time.time()
    wait = POLL_INTERVAL
    try:
        configs, reported, truncated = fetch_configs(api_key, get=get)
        summary = summarize(configs, by_id, reported=reported, truncated=truncated)
        with state_lock:
            first = state["last_success"] == 0 or not state["api_up"]
            state.update(api_up=True, last_status=200, last_success=int(time.time()),
                         summary=summary, last_note="")
            state["polls"]["ok"] += 1
        if first:
            print(f"mahsanet-exporter: MahsaServer API reachable, "
                  f"{summary['fetched']} config(s) fetched of {summary['reported']} reported")
        if truncated:
            print(f"mahsanet-exporter: stopped paging at MAHSANET_MAX_CONFIGS={MAX_CONFIGS}; "
                  f"aggregates cover the first {summary['fetched']} of {summary['reported']}")
    except ApiError as exc:
        with state_lock:
            changed = state["api_up"] or state.get("last_note") != exc.note
            had_data = state["summary"] is not None
            state["api_up"] = False
            state["last_status"] = exc.status
            state["last_note"] = exc.note
            state["polls"][exc.kind] = state["polls"].get(exc.kind, 0) + 1
        if changed:                          # once per kind of failure, not every poll
            kept = f"; keeping the last good data for up to {STALE_AFTER}s" if had_data else ""
            print(f"mahsanet-exporter: WARNING poll failed ({exc.note}){kept}")
        if exc.kind == "rate_limited":
            wait = max(POLL_INTERVAL, exc.wait)
        elif exc.kind == "unauthorized":
            wait = UNAUTHORIZED_BACKOFF
    except Exception as exc:                 # a bug here must not kill the loop
        with state_lock:
            state["api_up"] = False
            state["polls"]["error"] += 1
        print(f"mahsanet-exporter: poll failed ({type(exc).__name__})")
    with state_lock:
        state["last_duration"] = time.time() - started
    return wait


def note_env_file(st_start, st_now):
    """Record, and say once, that the mounted .env was replaced on the host.

    Never exits: a container that restarts itself is indistinguishable from a
    crash loop. The flag stays set until the container is restarted, which is
    also the only thing that clears the condition.
    """
    if not env_file_replaced(st_start, st_now):
        return False
    with state_lock:
        first = not state["env_stale"]
        state["env_stale"] = True
    if first:
        print(f"mahsanet-exporter: WARNING {ENV_FILE} was replaced on the host; this "
              "container still reads the old copy, so a new MAHSANET_API_KEY is not "
              "seen. Run `moav restart mahsanet-exporter`.")
    return True


def poll_loop():
    env_at_start = _stat(ENV_FILE)
    while True:
        wait = poll_once()
        # Sleep in ledger-sized steps so a new donation shows up within seconds
        # even though the API is asked only every few minutes.
        deadline = time.time() + wait
        while True:
            remaining = deadline - time.time()
            if remaining <= 0:
                break
            time.sleep(min(LEDGER_INTERVAL, remaining))
            refresh_ledger()
            note_env_file(env_at_start, _stat(ENV_FILE))


# --- exposition ----------------------------------------------------------------

def _esc(value):
    return str(value).replace("\\", "\\\\").replace('"', '\\"').replace("\n", " ")


def _num(value):
    if isinstance(value, float):
        return repr(round(value, 3)) if not value.is_integer() else str(int(value))
    return str(value)


def render(snap, now=None):
    """The /metrics body for a state snapshot. Pure."""
    now = time.time() if now is None else now
    out = []

    def metric(name, kind, help_text, samples):
        out.append(f"# HELP {name} {help_text}")
        out.append(f"# TYPE {name} {kind}")
        for labels, value in samples:
            if labels:
                inner = ",".join(f'{k}="{_esc(v)}"' for k, v in labels)
                out.append(f"{name}{{{inner}}} {_num(value)}")
            else:
                out.append(f"{name} {_num(value)}")

    metric("moav_mahsanet_exporter_up", "gauge", "1 while the exporter is serving.", [((), 1)])
    metric("moav_mahsanet_configured", "gauge",
           "1 when MAHSANET_API_KEY is set, so the MahsaServer API is polled.",
           [((), 1 if snap["configured"] else 0)])
    metric("moav_mahsanet_env_file_stale", "gauge",
           "1 when the mounted .env was replaced on the host after this exporter started, so it still reads the old copy. Cleared by `moav restart mahsanet-exporter`.",
           [((), 1 if snap.get("env_stale") else 0)])
    metric("moav_mahsanet_api_up", "gauge", "1 when the last poll of the MahsaServer API succeeded.",
           [((), 1 if snap["api_up"] else 0)])
    metric("moav_mahsanet_api_last_status", "gauge",
           "HTTP status of the last poll (0: no response, or never polled).",
           [((), snap["last_status"])])
    metric("moav_mahsanet_api_last_success_timestamp_seconds", "gauge",
           "Unix time of the last successful poll (0: never).", [((), snap["last_success"])])
    metric("moav_mahsanet_api_poll_duration_seconds", "gauge",
           "How long the last poll took, all pages.", [((), float(snap["last_duration"]))])
    metric("moav_mahsanet_api_polls_total", "counter", "Polls of the MahsaServer API by outcome.",
           [((("result", r),), n) for r, n in sorted(snap["polls"].items())])

    summary = snap["summary"]
    fresh = summary is not None and snap["last_success"] and now - snap["last_success"] <= STALE_AFTER
    if fresh:
        pp = summary["per_proto"]
        protos = sorted(pp)
        metric("moav_mahsanet_configs", "gauge",
               "Donated configs MahsaServer lists for this API key, by protocol and state.",
               [((("protocol", p), ("state", s)), pp[p][s]) for p in protos for s in ("active", "inactive")])
        metric("moav_mahsanet_configs_reported", "gauge",
               "Config count MahsaServer reports for this API key.", [((), summary["reported"])])
        metric("moav_mahsanet_configs_fetched", "gauge",
               "Configs read this poll. Below the reported count when paging stopped at MAHSANET_MAX_CONFIGS.",
               [((), summary["fetched"])])
        metric("moav_mahsanet_configs_untracked", "gauge",
               "Configs on MahsaServer that this server's ledger does not record (donated from elsewhere, or the ledger was reset).",
               [((), summary["untracked"])])
        metric("moav_mahsanet_consumed", "gauge",
               "Sum of num_consumed over the listed configs, by protocol. MahsaServer does not document the field; it falls when a config is deleted.",
               [((("protocol", p),), pp[p]["consumed"]) for p in protos])
        metric("moav_mahsanet_user_ratings", "gauge",
               "Sum of user_rating_count over the listed configs, by protocol.",
               [((("protocol", p),), pp[p]["ratings"]) for p in protos])
        metric("moav_mahsanet_health_percent_sum", "gauge",
               "Sum of health_status_percent over configs that report one. Divide by moav_mahsanet_health_reported_configs for the mean.",
               [((("protocol", p),), float(pp[p]["health_sum"])) for p in protos])
        metric("moav_mahsanet_health_reported_configs", "gauge",
               "Configs whose health_status_percent is a number.",
               [((("protocol", p),), pp[p]["health_n"]) for p in protos])
        metric("moav_mahsanet_configs_by_status", "gauge",
               "Configs by MahsaServer's status field, as sent (\"none\" when null, \"unreported\" when MahsaServer sends its checker-summary object in place of a per-config status, \"other\" when the value is a shape this exporter cannot reduce to a label).",
               [((("status", s),), n) for s, n in sorted(summary["statuses"].items())])
        metric("moav_mahsanet_checker_last_run_seconds", "gauge",
               "Unix time of the last run of MahsaServer's own config checker, from status.last_run. One timestamp for MahsaServer's whole checker, identical on every config and shared by all of them: it is not when this server's configs were checked, and not a per-config value (0: not sent, or unparseable).",
               [((), int(summary.get("checker_last_run") or 0))])
        metric("moav_mahsanet_last_check_timestamp_seconds", "gauge",
               "Newest last_xray_run among the listed configs (0: none checked).",
               [((), int(summary["last_check"]))])
        metric("moav_mahsanet_oldest_check_timestamp_seconds", "gauge",
               "Oldest last_xray_run among the listed configs that carry one (0: none checked).",
               [((), int(summary.get("oldest_check") or 0))])
        metric("moav_mahsanet_configs_by_check_age", "gauge",
               "Listed configs by how long ago MahsaServer's checker last ran Xray against them (last_xray_run), in disjoint buckets that sum to moav_mahsanet_configs_fetched: \"1d\", \"7d\", \"30d\" are at most that old, \"older\" is older than 30 days, \"never\" has no usable timestamp.",
               [((("age", a),), n) for a, n in sorted((summary.get("check_ages") or {}).items())])
        metric("moav_mahsanet_config_detail_omitted", "gauge",
               "1 when there are more configs than MAHSANET_MAX_CONFIG_SERIES, so per-config series are not published.",
               [((), 1 if summary["detail_omitted"] else 0)])

        rows = summary["rows"]

        def per_config(name, help_text, field, keep=lambda v: v is not None):
            metric(name, "gauge", help_text,
                   [((("config", r["config"]), ("user", r["user"]), ("protocol", r["protocol"])), r[field])
                    for r in rows if keep(r[field])])

        per_config("moav_mahsanet_config_active", "1 when MahsaServer lists the config as active.", "active")
        per_config("moav_mahsanet_config_consumed", "num_consumed MahsaServer reports for the config.", "consumed")
        per_config("moav_mahsanet_config_user_ratings", "user_rating_count MahsaServer reports for the config.", "ratings")
        per_config("moav_mahsanet_config_health_percent",
                   "health_status_percent MahsaServer reports for the config (absent when it is not a number).", "health")
        per_config("moav_mahsanet_config_last_check_timestamp_seconds",
                   "last_xray_run MahsaServer reports for the config (absent when never checked).",
                   "checked", keep=lambda v: bool(v))

    metric("moav_mahsanet_ledger_readable", "gauge",
           "1 when the donations ledger exists and parses.", [((), 1 if snap["ledger_readable"] else 0)])
    ledger = snap["ledger"]
    if ledger is not None:
        metric("moav_mahsanet_ledger_configs", "gauge",
               "Donations recorded in this server's ledger, by protocol.",
               [((("protocol", p),), n) for p, n in sorted(ledger["by_protocol"].items())])
        metric("moav_mahsanet_ledger_users", "gauge",
               "Distinct local users the ledger records a donation for.", [((), len(ledger["users"]))])
        metric("moav_mahsanet_ledger_last_donation_timestamp_seconds", "gauge",
               "Unix time of the newest donation in the ledger (0: none).",
               [((), int(ledger["last_donation"]))])
        metric("moav_mahsanet_donated_user", "gauge",
               "1 for every local user the ledger records a donation for. Join on (user) to scope a per-user series to donated users.",
               [((("user", u),), 1) for u in ledger["users"] if _label(u) == u])
    return "\n".join(out) + "\n"


def snapshot():
    with state_lock:
        snap = dict(state)
        snap["polls"] = dict(state["polls"])
    return snap


class MetricsHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/health":
            body = b"OK"
            ctype = "text/plain"
        elif self.path == "/metrics":
            body = render(snapshot()).encode("utf-8")
            ctype = "text/plain; version=0.0.4; charset=utf-8"
        else:
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass  # Prometheus scrapes every 30s; stay quiet.


def main():
    refresh_ledger()
    if read_api_key():
        print(f"mahsanet-exporter: API key found; polling MahsaServer every {POLL_INTERVAL}s")
    else:
        print("mahsanet-exporter: MAHSANET_API_KEY is not set; MahsaServer is not polled "
              "(run `moav donate setup` to enable). Ledger metrics are still served.")
    with state_lock:
        readable = state["ledger_readable"]
    if not readable:
        print(f"mahsanet-exporter: no readable ledger at {LEDGER_FILE} yet; "
              "donated-user series appear after the first donation")
    threading.Thread(target=poll_loop, daemon=True).start()
    print(f"mahsanet-exporter: serving /metrics on :{PORT}")
    HTTPServer(("0.0.0.0", PORT), MetricsHandler).serve_forever()


if __name__ == "__main__":
    main()
