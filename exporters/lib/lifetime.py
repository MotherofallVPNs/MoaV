"""Lifetime counters for the Prometheus exporters. Stdlib only.

An exporter that keeps its counters in memory starts from zero every time it,
or its container, restarts, and every restart looks like a reset to a dashboard.
This keeps them in a JSON file on a volume instead:

    store = lifetime.Store("singbox")        # <EXPORTER_STATE_DIR>/singbox.json
    store.load()                             # once, at start; never raises
    ...
    delta = lifetime.advance(last_seen, key, raw_value)   # reset-aware
    totals[key] += delta
    ...
    store.save_if_due({"totals": totals, "last_seen": last_seen})
    ...
    store.save(state)                        # on exit (SIGTERM)

Counters the exporter reads from a source that restarts (the Clash API, the Xray
stats API) go through advance(): a value that went DOWN means the source began
again from zero, so the whole new value is added; otherwise only the difference.
The totals therefore never decrease.

The file is written tmp-then-rename, at most every SAVE_INTERVAL seconds and on
exit, never on a scrape. A missing file is a first start. A corrupt or
unreadable one is logged once and ignored: the exporter starts from zero and
overwrites it, it never crashes.

To reset the lifetime counters, stop the exporter and delete its file (see
docs/MONITORING.md).
"""

import json
import os
import signal
import sys
import threading
import time

STATE_DIR = os.environ.get("EXPORTER_STATE_DIR", "/var/lib/moav-exporter-state")
SAVE_INTERVAL = float(os.environ.get("EXPORTER_STATE_SAVE_INTERVAL", "30"))

FORMAT = 1


def advance(last_seen, key, value):
    """Record a source counter's reading; return what it added since the last.

    `last_seen` is a dict key -> the previous raw reading, and is updated. A
    reading below the previous one means the source restarted and counts again
    from zero, so the new value is entirely new.
    """
    prev = last_seen.get(key, 0)
    last_seen[key] = value
    return value - prev if value >= prev else value


def counter_map(raw):
    """A dict of non-negative ints from untrusted JSON; anything else is dropped."""
    if not isinstance(raw, dict):
        return {}
    return {str(k): v for k, v in raw.items()
            if isinstance(v, int) and not isinstance(v, bool) and v >= 0}


def counter_maps(raw):
    """A dict of dict-of-counters, as above, for series with two labels."""
    if not isinstance(raw, dict):
        return {}
    return {str(k): counter_map(v) for k, v in raw.items() if isinstance(v, dict)}


def _log(exporter, msg):
    print("%s-exporter: %s" % (exporter, msg), file=sys.stderr, flush=True)


class Store:
    def __init__(self, exporter, state_dir=None, interval=None):
        self.exporter = exporter
        self.path = os.path.join(STATE_DIR if state_dir is None else state_dir,
                                 exporter + ".json")
        self.interval = SAVE_INTERVAL if interval is None else interval
        self._last_save = 0.0
        self._warned = False
        self._lock = threading.Lock()

    def load(self):
        """The saved state, or {} on a first start, a corrupt file or any error."""
        try:
            with open(self.path) as fh:
                saved = json.load(fh)
            if not isinstance(saved, dict) or saved.get("format") != FORMAT:
                raise ValueError("not a format-%d state file" % FORMAT)
            _log(self.exporter, "resumed lifetime counters from %s" % self.path)
            return saved
        except FileNotFoundError:
            _log(self.exporter, "no state file yet at %s; starting from zero" % self.path)
        except (OSError, ValueError) as exc:
            # Logged once; the next save replaces the file.
            _log(self.exporter, "ignoring unreadable state file %s (%s); starting from zero"
                 % (self.path, type(exc).__name__))
        return {}

    def save(self, state):
        """tmp-then-rename. True on success; failure is logged once, never raised."""
        try:
            data = json.dumps(dict(state, format=FORMAT, saved=int(time.time())))
        except (TypeError, ValueError) as exc:
            _log(self.exporter, "state not serialisable: %s" % exc)
            return False
        with self._lock:
            tmp = self.path + ".tmp"
            try:
                os.makedirs(os.path.dirname(self.path), exist_ok=True)
                # Names users: owner-only, like the rest of the volume's contents.
                fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
                with os.fdopen(fd, "w") as fh:
                    fh.write(data)
                os.replace(tmp, self.path)
            except OSError as exc:
                if not self._warned:
                    _log(self.exporter, "could not persist state to %s: %s" % (self.path, exc))
                    self._warned = True
                return False
            self._warned = False
            self._last_save = time.monotonic()
        return True

    def save_if_due(self, state_fn, now=None):
        """save() at most once per interval. `state_fn` builds the state lazily,
        so a caller holding a lock pays for the copy only when a write happens."""
        now = time.monotonic() if now is None else now
        if self._last_save and now - self._last_save < self.interval:
            return False
        return self.save(state_fn() if callable(state_fn) else state_fn)

    def save_on_signal(self, state_fn, then=None):
        """On SIGTERM: write the state, then run `then` (stop the server) or exit.

        Install from the main thread. The work happens on a thread of its own:
        a signal handler runs on the main thread, which may be in the middle of
        a scrape holding the exporter's lock, and state_fn() would then wait on
        a lock its own thread holds. shutdown() likewise blocks until
        serve_forever() returns, which it cannot while its thread is in here.
        """
        def work():
            self.save(state_fn())
            if then is not None:
                then()
            else:
                os._exit(0)

        def handler(signum, frame):
            threading.Thread(target=work, daemon=True).start()
        signal.signal(signal.SIGTERM, handler)
