#!/usr/bin/env python3
"""Xray access log -> aggregate counters, taken before the line is scrubbed.

Runs inside the xray container, between xray and the scrubber:

    xray -> FIFO on tmpfs -> logstats.py -> awk scrubber -> xray-access.log

An access line names the user, the client address and the destination at once.
None of the three may reach the disk together, but the dashboards count from
all of them. So each line is counted here, in memory, while it still holds
them, and is then passed on unchanged for the scrubber to blank. What is
published is the numbers only:

  * connections per user, and who was active in the last five minutes
  * connections per client country (geoip.py, the same database and lookup the
    sing-box exporter uses), and active users per country
  * connections per destination site, through sitestats.py: off unless
    ENABLE_SITE_ANALYTICS=true, a site is named only after
    SITE_ANALYTICS_MIN_CLIENTS distinct clients reached it in one bucket, the
    rest count as "other"

The snapshot holds no address, no destination below that threshold and no
user-to-country pair. exporters/xray/main.py reads it from the metrics volume,
the way it reads the stats API snapshots.

stdout is the pipe to the scrubber and carries the log lines and nothing else;
everything this process says goes to stderr.
"""

import ipaddress
import json
import os
import re
import select
import sys
import time
from collections import OrderedDict, defaultdict

from geoip import GeoIPLookup

try:
    import sitestats
except ImportError:
    sitestats = None

# "from <client> accepted <destination> [in -> out] email: <user>@moav"
ACCEPT_PATTERN = re.compile(r'(?:^|\s)from\s+(\S+)\s+accepted\s+(\S+)')
ACCEPTED_ONLY_PATTERN = re.compile(r'(?:^|\s)accepted\s+(\S+)')
EMAIL_PATTERN = re.compile(r'email:\s*(\S+?)@moav')
BRACKET_PATTERN = re.compile(r'\[([^\]]+?)@moav\]')

ACTIVE_WINDOW = 300          # seconds a user stays "active" after a connection
PUBLISH_MIN = float(os.environ.get("XRAY_LOGSTATS_INTERVAL", "2"))
PUBLISH_MAX = 15.0           # heartbeat: active users age out with no new line
GEO_CACHE_MAX = 4096
LINE_MAX = 1 << 20


def split_host(token):
    """'tcp:[2001:db8::1]:443' -> ('tcp', '2001:db8::1', '443')."""
    network = ""
    if token[:4] in ("tcp:", "udp:"):
        network, token = token[:3], token[4:]
    if token.startswith("["):
        host, _, rest = token[1:].partition("]")
        return network, host, rest.lstrip(":")
    if token.count(":") == 1:
        host, _, port = token.partition(":")
        return network, host, port
    if token.count(":") > 1:
        # An unbracketed IPv6 address, with or without a port after it.
        head, _, tail = token.rpartition(":")
        for host, port in ((token, ""), (head, tail)):
            try:
                ipaddress.ip_address(host)
                return network, host, port
            except ValueError:
                pass
    return network, token, ""


def client_ip(host):
    """The address in a form geoip can look up, or '' when it is not one."""
    try:
        return str(ipaddress.ip_address(host))
    except ValueError:
        return ""


class LogStats:
    def __init__(self, geoip=None, site_stats=None):
        self.geoip = geoip
        self.site_stats = site_stats
        self.epoch = "%d-%d" % (os.getpid(), time.time_ns())
        self.user_connections = defaultdict(int)
        self.country_connections = defaultdict(int)
        # In memory only, never published: the pairs the aggregates are built from.
        self._last_seen = {}       # user -> time of the last connection
        self._user_country = {}    # user -> country of the last connection
        self._geo_cache = OrderedDict()
        self.lines = 0
        self.dirty = True
        self._publish_failed = False
        self.previous = None       # see carry()

    def carry(self, path):
        """Hand over the final totals of the writer that ran before this one.

        This process counts from zero. The exporter advances its series by the
        difference between two readings, so whatever the last writer counted
        after the exporter's last reading would be lost when this one
        overwrites its snapshot. Its totals ride along for one generation
        instead; the exporter settles them when it sees the new epoch.
        """
        try:
            with open(path) as fh:
                old = json.load(fh)
            self.previous = {
                "epoch": old["epoch"],
                "user_connections": dict(old.get("user_connections") or {}),
                "country_connections": dict(old.get("country_connections") or {}),
            }
        except (OSError, ValueError, KeyError, TypeError):
            self.previous = None

    def _country(self, ip):
        if not ip or self.geoip is None:
            return "XX"
        hit = self._geo_cache.get(ip)
        if hit is None:
            hit = self.geoip.lookup(ip) or "XX"
            self._geo_cache[ip] = hit
            while len(self._geo_cache) > GEO_CACHE_MAX:
                self._geo_cache.popitem(last=False)
        else:
            self._geo_cache.move_to_end(ip)
        return hit

    def account(self, line, now=None):
        """Count one access line. True if it was a user's connection."""
        if "accepted" not in line:
            return False
        user = EMAIL_PATTERN.search(line) or BRACKET_PATTERN.search(line)
        if not user:
            return False           # the stats API's own loopback calls, mostly
        username = user.group(1)

        client = dest = ""
        m = ACCEPT_PATTERN.search(line)
        if m:
            client, dest = m.group(1), m.group(2)
        else:
            m = ACCEPTED_ONLY_PATTERN.search(line)
            if m:
                dest = m.group(1)
        client_host = split_host(client)[1] if client else ""
        ip = client_ip(client_host)
        country = self._country(ip)

        self.user_connections[username] += 1
        self._last_seen[username] = time.time() if now is None else now
        self.country_connections[country] += 1
        if ip:
            self._user_country[username] = country

        # The destination, as an aggregate that cannot be traced to the client:
        # see sitestats.py. xray's log has no byte count, so this is a
        # connection and nothing else.
        if self.site_stats is not None and dest and client_host:
            # Close a finished bucket first: otherwise a connection just past
            # the boundary is counted in the old one until the next publish.
            self.site_stats.maybe_roll()
            host = split_host(dest)[1]
            self.site_stats.record(ip or client_host, host, 0, 0, new_conn=True)

        self.lines += 1
        self.dirty = True
        return True

    def snapshot(self, now=None):
        now = time.time() if now is None else now
        cutoff = now - ACTIVE_WINDOW
        active = sorted(u for u, seen in self._last_seen.items() if seen > cutoff)
        by_country = defaultdict(int)
        for user in active:
            by_country[self._user_country.get(user, "XX")] += 1
        return {
            "version": 1,
            # A new value means the counters below began again from zero.
            "epoch": self.epoch,
            "written": now,
            "user_connections": dict(self.user_connections),
            "active_users": active,
            "country_connections": dict(self.country_connections),
            "active_users_by_country": dict(by_country),
            "site_metrics": self.site_stats.render() if self.site_stats is not None else [],
            "previous": self.previous,
        }

    def publish(self, path, now=None):
        """tmp-then-rename, so the exporter never reads half a file."""
        if self.site_stats is not None:
            self.site_stats.maybe_roll(now)
        tmp = path + ".tmp"
        try:
            with open(tmp, "w") as fh:
                json.dump(self.snapshot(now), fh)
            # The exporter is another container and reads through the world bits.
            os.chmod(tmp, 0o644)
            os.replace(tmp, path)
            self.dirty = False
            self._publish_failed = False
            return True
        except OSError as exc:
            if not self._publish_failed:    # once, not every two seconds
                print("[xray-logstats] cannot publish %s: %s" % (path, exc), file=sys.stderr)
            self._publish_failed = True
            return False


def run(stats, snapshot_path, pipe, fd=0):
    """Count each line, then hand it on. Returns when the input ends."""
    buf = b""
    stats.publish(snapshot_path)
    last = time.monotonic()
    while True:
        try:
            ready, _, _ = select.select([fd], [], [], PUBLISH_MIN)
        except InterruptedError:
            continue
        if ready:
            chunk = os.read(fd, 65536)
            if not chunk:
                break
            buf += chunk
            lines = buf.split(b"\n")
            buf = lines.pop()
            if len(buf) > LINE_MAX:     # not a log line; pass it on uncounted
                lines.append(buf)
                buf = b""
            if lines:
                for raw in lines:
                    try:
                        stats.account(raw.decode("utf-8", "replace"))
                    except Exception as exc:        # never the line itself
                        print("[xray-logstats] a line was not counted: %s"
                              % type(exc).__name__, file=sys.stderr)
                # Counted; now the scrubber may have them.
                pipe.write(b"\n".join(lines) + b"\n")
        since = time.monotonic() - last
        if (stats.dirty and since >= PUBLISH_MIN) or since >= PUBLISH_MAX:
            stats.publish(snapshot_path)
            last = time.monotonic()
    if buf:
        try:
            stats.account(buf.decode("utf-8", "replace"))
        except Exception:
            pass
        pipe.write(buf + b"\n")
    stats.publish(snapshot_path)


def main(argv):
    if len(argv) != 2:
        print("usage: logstats.py <snapshot.json>   (access log on stdin)", file=sys.stderr)
        return 2
    # The line pipe, unbuffered. fd 1 is then pointed at stderr, so nothing
    # else in this process (geoip.py reports how it loaded) can write into it.
    pipe = os.fdopen(os.dup(1), "wb", buffering=0)
    os.dup2(2, 1)
    sys.stdout = sys.stderr
    site = sitestats.SiteStats() if sitestats is not None else None
    stats = LogStats(geoip=GeoIPLookup(), site_stats=site)
    stats.carry(argv[1])
    try:
        run(stats, argv[1], pipe)
    except BrokenPipeError:
        return 1                   # the scrubber went away; the entrypoint restarts both
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
