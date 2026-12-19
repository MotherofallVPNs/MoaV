#!/usr/bin/env python3
"""
Xray User Prometheus Exporter

Renders two kinds of snapshot the xray container publishes to the shared
metrics volume. Neither is a log:

  * xray-stats-{user,inbound}.json -- the Stats API (gRPC on 127.0.0.1:10085
    inside the xray container): bytes per user and per inbound.
  * xray-logstats.json -- connections per user, per client country and per
    destination site, counted from the access log by logstats.py inside the
    xray container before the log is scrubbed. This process never sees a
    client address or a destination.

The counters are lifetime totals. Both sources start again from zero when xray
restarts, so each reading is folded in by its difference from the last
(lifetime.advance), and the totals, with those last readings, are kept in a
state file on the moav_exporter_state volume (exporters/lib/lifetime.py). A
restart of this exporter or its container then loses nothing and double-counts
nothing. Gauges (active users) are live and are not saved.
"""

import json
import os
import sys
import time
import threading
from http.server import HTTPServer, BaseHTTPRequestHandler
from collections import defaultdict

try:
    import lifetime
except ImportError:      # run from a checkout: the module sits next to this directory
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "lib"))
    import lifetime

# Metrics storage. Lifetime counters (saved by state_snapshot) first.
user_connections = defaultdict(int)  # user -> total connections
user_upload = defaultdict(int)  # user -> upload bytes (lifetime)
user_download = defaultdict(int)  # user -> download bytes (lifetime)
# Server-wide totals, advanced by per-user deltas. Summing the per-user values
# instead dips each time a user reappears after an xray restart.
traffic_total = {"up": 0, "down": 0}
inbound_upload = defaultdict(int)  # inbound_tag -> upload bytes (lifetime)
inbound_download = defaultdict(int)  # inbound_tag -> download bytes (lifetime)
country_connections = defaultdict(int)  # country -> total connections
# Live gauges, not saved.
active_users = set()  # users seen in last 5 minutes
active_users_by_country = {}  # country -> users active in the last 5 minutes
site_metric_lines = []  # moav_site_* exposition lines, as sitestats rendered them

# What the stats API said last time, per key. The API's counters begin again
# when xray restarts, so the series above advance by the difference from these
# (reset-aware), and never go down. Saved with the totals: without them an
# exporter restart would add each whole counter a second time.
last_user_up = {}
last_user_down = {}
last_inbound_up = {}
last_inbound_down = {}

# The logstats snapshot counts from zero each time its writer starts. These
# hold the last value read per key, so the series above only ever advance.
logstats_epoch = None
logstats_seen_users = {}
logstats_seen_countries = {}

# Lock for thread safety
metrics_lock = threading.Lock()
store = lifetime.Store("xray")


def state_snapshot():
    """Everything worth keeping across a restart, as one consistent copy."""
    with metrics_lock:
        return {
            "user_connections": dict(user_connections),
            "country_connections": dict(country_connections),
            "user_upload": dict(user_upload),
            "user_download": dict(user_download),
            "inbound_upload": dict(inbound_upload),
            "inbound_download": dict(inbound_download),
            "traffic_total": dict(traffic_total),
            "last_user_up": dict(last_user_up),
            "last_user_down": dict(last_user_down),
            "last_inbound_up": dict(last_inbound_up),
            "last_inbound_down": dict(last_inbound_down),
            "logstats_epoch": logstats_epoch,
            "logstats_seen_users": dict(logstats_seen_users),
            "logstats_seen_countries": dict(logstats_seen_countries),
        }


def restore_state(saved):
    """Seed the lifetime counters from a saved snapshot. Bad entries are dropped."""
    global logstats_epoch
    if not isinstance(saved, dict):
        return
    with metrics_lock:
        for target, key in ((user_connections, "user_connections"),
                            (country_connections, "country_connections"),
                            (user_upload, "user_upload"),
                            (user_download, "user_download"),
                            (inbound_upload, "inbound_upload"),
                            (inbound_download, "inbound_download"),
                            (last_user_up, "last_user_up"),
                            (last_user_down, "last_user_down"),
                            (last_inbound_up, "last_inbound_up"),
                            (last_inbound_down, "last_inbound_down"),
                            (logstats_seen_users, "logstats_seen_users"),
                            (logstats_seen_countries, "logstats_seen_countries")):
            target.update(lifetime.counter_map(saved.get(key)))
        totals = lifetime.counter_map(saved.get("traffic_total"))
        for d in ("up", "down"):
            traffic_total[d] = totals.get(d, 0)
        epoch = saved.get("logstats_epoch")
        logstats_epoch = epoch if isinstance(epoch, str) else None

# A logstats snapshot older than this says nothing about who is active now
# (its writer republishes at least every 15s while xray runs).
LOGSTATS_STALE = 90

# Stats query interval (seconds)
STATS_INTERVAL = float(os.environ.get("XRAY_STATS_INTERVAL", "15"))

# Track first successful stats query for diagnostics
stats_query_count = 0


def read_logstats(now=None):
    """Fold the log-derived snapshot into the counters. True if one was read.

    logstats.py, in the xray container, counts each access line while it still
    names the user, the client and the destination, and publishes the totals
    only. Counters are advanced by the difference from the last reading, the
    way the stats API byte counters are, so a restart of xray does not reset
    what this exporter reports. A writer that starts again hands over the
    final totals of the one before it ("previous"), so what was counted between
    the last reading and the restart is not lost either.
    """
    global logstats_epoch, active_users, active_users_by_country, site_metric_lines
    state_dir = os.environ.get("XRAY_STATE_DIR", "/var/lib/moav-metrics")
    path = os.path.join(state_dir, "xray-logstats.json")
    try:
        with open(path) as fh:
            snap = json.load(fh)
    except (OSError, ValueError):
        return False
    if not isinstance(snap, dict):
        return False

    now = time.time() if now is None else now
    fresh = now - float(snap.get("written") or 0) <= LOGSTATS_STALE
    epoch = snap.get("epoch")

    def fold(totals):
        for counts, seen, key in ((user_connections, logstats_seen_users, "user_connections"),
                                  (country_connections, logstats_seen_countries, "country_connections")):
            for name, value in (totals.get(key) or {}).items():
                if isinstance(value, int):
                    counts[name] += _advance(seen, name, value)

    with metrics_lock:
        if epoch != logstats_epoch:
            # The writer started again and counts from zero. First settle what
            # the one we were reading counted after our last look at it.
            previous = snap.get("previous")
            if (logstats_epoch is not None and isinstance(previous, dict)
                    and previous.get("epoch") == logstats_epoch):
                fold(previous)
            logstats_seen_users.clear()
            logstats_seen_countries.clear()
            logstats_epoch = epoch
        fold(snap)
        active_users = set(snap.get("active_users") or []) if fresh else set()
        active_users_by_country = dict(snap.get("active_users_by_country") or {}) if fresh else {}
        # Rendered by sitestats.py in the xray container; passed through as is.
        site_metric_lines = [l for l in (snap.get("site_metrics") or [])
                             if isinstance(l, str)
                             and l.startswith(("moav_site_", "# HELP moav_site_", "# TYPE moav_site_"))]
    return True


def _run_statsquery(pattern):
    """Read a stats snapshot published by the xray container.

    Previously this ran `docker exec moav-xray xray api statsquery`, which needed
    the raw Docker socket mounted -- unrestricted Docker API access, i.e. a path
    to host root, for a read-only scrape. The stats API listens on 127.0.0.1
    inside the xray container, so rather than exposing it on the container
    network the container publishes snapshots to a shared volume (same mechanism
    as the wireguard/amneziawg exporters). Returns the raw output, or None.
    """
    state_dir = os.environ.get("XRAY_STATE_DIR", "/var/lib/moav-metrics")
    path = os.path.join(state_dir, f"xray-stats-{pattern}.json")
    try:
        with open(path) as fh:
            data = fh.read()
    except FileNotFoundError:
        print(f"xray stats snapshot not found yet: {path} "
              f"(the xray container publishes it every 15s)")
        return None
    except OSError as exc:
        print(f"cannot read {path}: {exc}")
        return None
    if not data.strip():
        print(f"xray stats snapshot is empty: {path}")
        return None
    return data

def query_xray_stats():
    """Query Xray Stats API for per-user and per-inbound traffic data."""
    # User stats
    try:
        user_output = _run_statsquery("user")
        if user_output is None:
            return

        if stats_query_count == 0:
            print(f"Stats snapshot: {len(user_output)} bytes")
            print(f"Stats preview: {user_output[:200]}")

        # Snapshot file contents (the docker-exec stderr fallback died with the
        # socket removal; a leftover `result.stderr` reference here raised
        # NameError on every poll).
        output = user_output.strip()
        if not output:
            return

        parse_stats_output(output)
    except Exception as e:
        print(f"Stats API error: {e}")

    # Inbound stats (separate query)
    inbound_output = _run_statsquery("inbound")
    if inbound_output:
        parse_inbound_stats(inbound_output)


# A lower value than the last reading means xray restarted and that counter
# began again; see lifetime.advance().
_advance = lifetime.advance


def parse_stats_output(output: str):
    """Parse JSON stats output from xray api statsquery (cumulative values)."""
    global stats_query_count
    parsed_count = 0

    try:
        data = json.loads(output)
    except json.JSONDecodeError:
        stats_query_count += 1
        if stats_query_count <= 3:
            print(f"Stats query #{stats_query_count}: failed to parse JSON")
        return

    for entry in data.get("stat", []):
        name = entry.get("name", "")
        value = entry.get("value", 0)

        parts = name.split(">>>")
        if len(parts) == 4 and parts[0] == "user" and parts[2] == "traffic":
            username = parts[1].replace("@moav", "")
            direction = parts[3]

            with metrics_lock:
                if direction == "uplink":
                    added = _advance(last_user_up, username, value)
                    user_upload[username] += added
                    traffic_total["up"] += added
                elif direction == "downlink":
                    added = _advance(last_user_down, username, value)
                    user_download[username] += added
                    traffic_total["down"] += added
            parsed_count += 1

    stats_query_count += 1
    if stats_query_count <= 3 or stats_query_count % 100 == 0:
        total_up = sum(user_upload.values())
        total_down = sum(user_download.values())
        print(f"Stats query #{stats_query_count}: parsed {parsed_count} entries, "
              f"users with traffic: {len(user_upload)}, total: {total_up + total_down} bytes")


def parse_inbound_stats(output: str):
    """Parse inbound-level stats (traffic per inbound tag)."""
    try:
        data = json.loads(output)
    except json.JSONDecodeError:
        return

    for entry in data.get("stat", []):
        name = entry.get("name", "")
        value = entry.get("value", 0)

        # Format: inbound>>>tag>>>traffic>>>uplink/downlink
        parts = name.split(">>>")
        if len(parts) == 4 and parts[0] == "inbound" and parts[2] == "traffic":
            tag = parts[1]
            direction = parts[3]
            # Skip api-in
            if tag == "api-in":
                continue
            with metrics_lock:
                if direction == "uplink":
                    inbound_upload[tag] += _advance(last_inbound_up, tag, value)
                elif direction == "downlink":
                    inbound_download[tag] += _advance(last_inbound_down, tag, value)


def periodic_update():
    """Periodically read the snapshots the xray container publishes."""
    warned = False
    while True:
        if not read_logstats() and not warned:
            print("xray logstats snapshot not readable yet "
                  "(the xray container publishes it; per-user connection, "
                  "country and site series stay empty until it does)")
            warned = True
        time.sleep(STATS_INTERVAL)
        query_xray_stats()
        store.save_if_due(state_snapshot)


class MetricsHandler(BaseHTTPRequestHandler):
    """HTTP handler for Prometheus metrics endpoint."""

    def do_GET(self):
        if self.path == '/metrics':
            self.send_response(200)
            self.send_header('Content-Type', 'text/plain; charset=utf-8')
            self.end_headers()

            output = []

            with metrics_lock:
                # Active users count
                output.append('# HELP xray_active_users Number of users active in last 5 minutes')
                output.append('# TYPE xray_active_users gauge')
                output.append(f'xray_active_users {len(active_users)}')

                # Total unique users
                output.append('# HELP xray_total_users Total number of unique users seen')
                output.append('# TYPE xray_total_users counter')
                output.append(f'xray_total_users {len(user_connections)}')

                # Total connections
                output.append('# HELP xray_total_connections Total number of user connections')
                output.append('# TYPE xray_total_connections counter')
                output.append(f'xray_total_connections {sum(user_connections.values())}')

                # Per-user connections
                output.append('# HELP xray_user_connections Total connections per user')
                output.append('# TYPE xray_user_connections counter')
                for user, count in sorted(user_connections.items()):
                    output.append(f'xray_user_connections{{user="{user}"}} {count}')

                # Per-user active status
                output.append('# HELP xray_user_active Whether user is active (1) or inactive (0)')
                output.append('# TYPE xray_user_active gauge')
                for user in user_connections:
                    is_active = 1 if user in active_users else 0
                    output.append(f'xray_user_active{{user="{user}"}} {is_active}')

                # Per-user upload bytes
                output.append('# HELP xray_user_upload_bytes Total upload bytes per user')
                output.append('# TYPE xray_user_upload_bytes counter')
                for user, bytes_val in sorted(user_upload.items()):
                    output.append(f'xray_user_upload_bytes{{user="{user}"}} {bytes_val}')

                # Per-user download bytes
                output.append('# HELP xray_user_download_bytes Total download bytes per user')
                output.append('# TYPE xray_user_download_bytes counter')
                for user, bytes_val in sorted(user_download.items()):
                    output.append(f'xray_user_download_bytes{{user="{user}"}} {bytes_val}')

                # Total upload/download
                total_up = traffic_total["up"]
                total_down = traffic_total["down"]
                output.append('# HELP xray_upload_bytes_total Total upload bytes across all users')
                output.append('# TYPE xray_upload_bytes_total counter')
                output.append(f'xray_upload_bytes_total {total_up}')

                output.append('# HELP xray_download_bytes_total Total download bytes across all users')
                output.append('# TYPE xray_download_bytes_total counter')
                output.append(f'xray_download_bytes_total {total_down}')

                # Per-inbound traffic
                output.append('# HELP xray_inbound_upload_bytes Upload bytes per inbound')
                output.append('# TYPE xray_inbound_upload_bytes counter')
                for tag, bytes_val in sorted(inbound_upload.items()):
                    output.append(f'xray_inbound_upload_bytes{{inbound="{tag}"}} {bytes_val}')

                output.append('# HELP xray_inbound_download_bytes Download bytes per inbound')
                output.append('# TYPE xray_inbound_download_bytes counter')
                for tag, bytes_val in sorted(inbound_download.items()):
                    output.append(f'xray_inbound_download_bytes{{inbound="{tag}"}} {bytes_val}')

                # Connections by country
                output.append('# HELP xray_connections_by_country Total connections by source country')
                output.append('# TYPE xray_connections_by_country counter')
                for country, count in sorted(country_connections.items()):
                    output.append(f'xray_connections_by_country{{country="{country}"}} {count}')

                # Active users by country
                output.append('# HELP xray_active_users_by_country Active users by source country')
                output.append('# TYPE xray_active_users_by_country gauge')
                for country, count in sorted(active_users_by_country.items()):
                    output.append(f'xray_active_users_by_country{{country="{country}"}} {count}')

                # Destination sites: aggregate and k-anonymous, the same series
                # the sing-box exporter emits. See exporters/lib/sitestats.py.
                output.extend(site_metric_lines)

            self.wfile.write('\n'.join(output).encode())

        elif self.path == '/health':
            self.send_response(200)
            self.send_header('Content-Type', 'text/plain')
            self.end_headers()
            self.wfile.write(b'OK')
        else:
            self.send_response(404)
            self.end_headers()

    def log_message(self, format, *args):
        pass


def main():
    port = int(os.environ.get("XRAY_EXPORTER_PORT", "9103"))

    # Lifetime counters from the last run, before anything can count.
    restore_state(store.load())

    # Start periodic update thread (logstats snapshot + stats API snapshots)
    update_thread = threading.Thread(target=periodic_update, daemon=True)
    update_thread.start()

    # Start HTTP server
    server = HTTPServer(('0.0.0.0', port), MetricsHandler)
    print(f"Xray user exporter listening on port {port}")
    print(f"Metrics available at http://localhost:{port}/metrics")

    # docker stop sends SIGTERM: write what has been counted, then leave.
    store.save_on_signal(state_snapshot, then=server.shutdown)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nShutting down...")
        server.shutdown()
    finally:
        store.save(state_snapshot())


if __name__ == '__main__':
    main()
