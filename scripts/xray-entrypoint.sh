#!/bin/bash
# Xray-core entrypoint script (VLESS+XHTTP+Reality)
set -euo pipefail

CONFIG_FILE="/etc/xray/config.json"

echo "[Xray] Starting Xray-core (VLESS+XHTTP+Reality)..."

# Check for config
if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "[Xray] ERROR: config.json not found at $CONFIG_FILE"
    exit 1
fi

# Egress isolation is applied to a runtime copy: /etc/xray is read-only, and
# this way a toggle change applies on `moav restart` without a re-bootstrap.
RUNTIME_CONFIG="/tmp/xray-config.json"
. /egress-isolation.sh
# umask in a subshell: the copy holds the Reality key; the logs below stay 644.
if ! ( umask 077; egress_xray "$CONFIG_FILE" "$RUNTIME_CONFIG" ); then
    echo "[Xray] ERROR: could not apply egress isolation (EGRESS_ISOLATION=off bypasses)"
    exit 1
fi

echo "[Xray] Configuration:"
echo "  - Config: $CONFIG_FILE"
# `|| true`: `xray version | head -1` raises SIGPIPE (141) once head closes the
# pipe, which pipefail turns into a fatal error -- on a purely cosmetic line.
echo "  - Version: $(xray version 2>/dev/null | head -1 || true)"

# Check for Stats API configuration
if grep -q '"api-in"' "$CONFIG_FILE"; then
    echo "  - Stats API: enabled (port 10085)"
else
    echo "  - Stats API: NOT configured (per-user traffic metrics will be unavailable)"
fi

# Publish stats for the metrics exporter.
#
# The exporter used to run `docker exec moav-xray xray api statsquery`, which
# required mounting the raw Docker socket -- unrestricted Docker API access, i.e.
# a path to host root, for a read-only metrics scrape. The stats API listens on
# 127.0.0.1 inside this container, so the alternative would have been exposing it
# on the container network; publishing a file keeps it internal and uses the same
# mechanism the wireguard/amneziawg exporters now use.
#
# Written tmp-then-rename so a scrape never observes a half-written file; on
# failure the previous snapshot is kept rather than truncated.
METRICS_STATE_DIR="${METRICS_STATE_DIR:-/var/lib/moav-metrics}"
publish_stats() {
    for _pattern in user inbound; do
        _out="$METRICS_STATE_DIR/xray-stats-$_pattern.json"
        if xray api statsquery -s 127.0.0.1:10085 -pattern "$_pattern" \
             > "$_out.tmp" 2>/dev/null; then
            mv -f "$_out.tmp" "$_out" 2>/dev/null || true
        else
            rm -f "$_out.tmp" 2>/dev/null || true
        fi
    done
}

if [ -d "$METRICS_STATE_DIR" ]; then
    # Sleeps FIRST: the stats API is not up until xray is running below. Runs as a
    # background child so `exec` below keeps xray as PID 1 and signal handling
    # unchanged; when PID 1 exits the container stops regardless of this child.
    # The access log on the volume is the scrubbed one (see "Log accounting and
    # scrubbing" below); the exporter counts from the logstats snapshot, not
    # from this file. xray cannot rotate it, so cap it here rather than adding
    # a second moving part: truncating in place is safe for the scrubber's
    # append handle.
    ACCESS_LOG="$METRICS_STATE_DIR/xray-access.log"
    ACCESS_LOG_MAX_BYTES="${ACCESS_LOG_MAX_BYTES:-33554432}"   # 32 MiB
    # Per-user, per-country and per-site counts, taken from the access log
    # before it is scrubbed and published the way the stats snapshots are.
    LOGSTATS_SNAPSHOT="$METRICS_STATE_DIR/xray-logstats.json"
    # Pre-create the log readable. We own the file, so the chmod always works;
    # the loop below re-applies it.
    : >> "$ACCESS_LOG" 2>/dev/null || true
    chmod 644 "$ACCESS_LOG" 2>/dev/null || true
    cap_access_log() {
        [ -f "$ACCESS_LOG" ] || return 0
        chmod 644 "$ACCESS_LOG" 2>/dev/null || true
        _sz=$(stat -c %s "$ACCESS_LOG" 2>/dev/null || stat -f %z "$ACCESS_LOG" 2>/dev/null || echo 0)
        if [ "${_sz:-0}" -gt "$ACCESS_LOG_MAX_BYTES" ]; then
            : > "$ACCESS_LOG"
            echo "[Xray] access log exceeded ${ACCESS_LOG_MAX_BYTES}B - truncated"
        fi
    }
    ( while sleep 15; do publish_stats; cap_access_log; done ) &
    echo "[Xray] Publishing stats to $METRICS_STATE_DIR every 15s"
else
    echo "[Xray] $METRICS_STATE_DIR not mounted - stats publishing disabled"
fi

# --- Log accounting and scrubbing --------------------------------------------
# An access line names the user, the client address and the destination at
# once, and xray's own log on stdout repeats the addresses a few microseconds
# apart ("received request for tcp:host:443"), so either stream alone gives the
# pairing back. Neither is written as xray produced it. Both go through a FIFO
# on tmpfs, the same contract as sing-box (MotherofallVPNs/MoaV#297), and:
#
#   1. the access stream is counted first, in memory, while a line still holds
#      all three: connections per user, per client country and per destination
#      site (logstats.py, with the exporters' own geoip.py and sitestats.py).
#      Only the numbers are published, as a snapshot next to the stats ones.
#   2. it is then scrubbed and written: the client address and the destination
#      are blanked, the user, the inbound and the outbound stay.
#   3. xray's own log loses every address on a connection's lines.
#
# The order is the point: a field is dropped only after it was counted, so no
# metric loses anything, and what is on disk links a user to neither an
# address nor a destination. Traffic counters never touch a log: they come
# from the stats API through publish_stats above.
RAW_ACCESS="/tmp/xray-access.fifo"
RAW_ERROR="/tmp/xray-error.fifo"
LOGSTATS="${XRAY_LOGSTATS:-/app/logstats.py}"

# One program for both streams; `stream` says which.
# shellcheck disable=SC2016
SCRUB_PROG='
# Blank every address in s, word by word: xray "tcp:host:port" notation, a
# name after "lookup" or "domain", and anything shaped like a hostname or an
# IP. The client goes with the rest: with the user still on the access line,
# a client address here would be one timestamp join away from them.
function hide(s,   n, i, w, prev, core, out) {
    n = split(s, w, / /)
    out = ""
    prev = ""
    for (i = 1; i <= n; i++) {
        gsub(/(tcp|udp):(\[[^]]*\]|[^],>])[^],>]*/, "-", w[i])
        named = (prev == "lookup" || prev ~ /^domain:?$/)
        dotted = (w[i] ~ /[A-Za-z0-9_-]\.[A-Za-z0-9_-]/)
        v6 = (w[i] ~ /^\[?[0-9A-Fa-f.]*:[0-9A-Fa-f.]*:[0-9A-Fa-f:.]*\]?(:[0-9]+)?[]),:>]*$/)
        if (named || dotted || v6) {
            core = w[i]
            sub(/[]),:>]+$/, "", core)
            if (core != "") w[i] = "-" substr(w[i], length(core) + 1)
        }
        prev = w[i]
        out = out (i > 1 ? " " : "") w[i]
    }
    return out
}
{
    stamp = ""
    if (match($0, /^[0-9]+\/[0-9]+\/[0-9]+ [0-9:.]+ /)) {
        stamp = substr($0, 1, RLENGTH)
        $0 = substr($0, RLENGTH + 1)
    }
    if (stream == "access") {
        # "from <client> accepted <destination> [in -> out] email: <user>"
        # The word after the leading "from" is the client and the field after
        # "accepted" is the destination, whatever either looks like.
        if (match($0, /^from [^ ]+/)) $0 = "from -" substr($0, RLENGTH + 1)
        if (match($0, / accepted [^ ]+/)) {
            rest = substr($0, RSTART + RLENGTH)
            head = hide(substr($0, 1, RSTART - 1))
            gsub(/(tcp|udp):(\[[^]]*\]|[^] ,>])[^] ,>]*/, "-", rest)
            $0 = head " accepted -" rest
        } else {
            # A rejection, or a shape not seen yet: keep the reason only.
            $0 = hide($0)
        }
    } else if ($0 ~ /^\[[A-Za-z]+\] [A-Za-z0-9\/_-]+: (Xray [^ ]+ started|listening )/) {
        # Startup: the version and the addresses xray itself listens on.
    } else {
        # Everything else may belong to a connection, with or without a
        # session id, so a line we have not seen cannot leak by default.
        $0 = hide($0)
    }
    print stamp $0; fflush()
}'

# mawk fills a 4 KB block from a pipe before it handles a line, which would
# hold the log back on a quiet server. -W interactive makes it read line by
# line. busybox awk (this image) and gawk already do, and do not take the flag.
if awk -W version </dev/null 2>&1 | grep -q '^mawk'; then
    line_awk() { awk -W interactive "$@"; }
else
    line_awk() { awk "$@"; }
fi

# Count, then scrub: the access stream. logstats.py passes every line on
# unchanged once it has counted it, and its only output is the scrubber's
# input, so nothing it does can put a raw line on disk.
#   account_and_scrub <snapshot>     (raw lines on stdin, scrubbed on stdout)
account_and_scrub() {
    python3 "$LOGSTATS" "$1" | line_awk -v stream=access "$SCRUB_PROG"
}

# start_scrubber <stream> <fifo> [file]: without a file it writes to stdout.
# Restarted if it ever dies: xray blocks on a full pipe, so something must
# always be draining.
start_scrubber() {
    ( while true; do
          if [ "$1" = access ]; then
              SITE_ANALYTICS_STATE="$METRICS_STATE_DIR/xray-sitestats.json" \
                  account_and_scrub "$LOGSTATS_SNAPSHOT" < "$2" >> "$3" || true
          else
              line_awk -v stream="$1" "$SCRUB_PROG" < "$2" 2>/dev/null || true
          fi
          sleep 1
      done ) &
}

# Point xray's two logs somewhere else, on the runtime copy only.
set_log() {
    ( umask 077; jq "$@" "$RUNTIME_CONFIG" > "$RUNTIME_CONFIG.log" ) \
        && mv -f "$RUNTIME_CONFIG.log" "$RUNTIME_CONFIG"
}

# Lines written before this existed still pair users with addresses or
# destinations. An upgrade would otherwise keep them until the 32 MiB
# truncation happens to come round. A scrubbed line reads "from - accepted -",
# so a restart keeps its log.
if [ -n "${ACCESS_LOG:-}" ] \
   && grep -qE '^[^ ]+ [^ ]+ from [^-]| accepted [^-]' "$ACCESS_LOG" 2>/dev/null; then
    : > "$ACCESS_LOG" 2>/dev/null \
        && echo "[Xray] Cleared the pre-scrub access log (it still held addresses or destinations)"
fi

# Both halves must be able to run before xray is pointed at them: the awk
# alone for xray's own log, and the counter with the awk behind it for the
# access log.
_raw='from 192.0.2.1:1 accepted tcp:a.example:443 [in -> out] email: u@moav'
_want='from - accepted - [in -> out] email: u@moav'
_probe=$(printf '%s\n' "$_raw" | line_awk -v stream=access "$SCRUB_PROG" 2>/dev/null || true)
_probe_stats=""
if [ -n "${ACCESS_LOG:-}" ] && [ "$_probe" = "$_want" ]; then
    _probe_stats=$(printf '%s\n' "$_raw" \
        | ENABLE_SITE_ANALYTICS=false account_and_scrub /tmp/xray-logstats.probe 2>/dev/null || true)
    # The line came through AND was counted.
    if [ "$_probe_stats" != "$_want" ] \
       || [ "$(jq -r '.user_connections.u // 0' /tmp/xray-logstats.probe 2>/dev/null || true)" != "1" ]; then
        _probe_stats=""
    fi
    rm -f /tmp/xray-logstats.probe /tmp/xray-logstats.probe.tmp 2>/dev/null || true
fi

rm -f "$RAW_ACCESS" "$RAW_ERROR" 2>/dev/null || true
if [ "$_probe" = "$_want" ] \
   && mkfifo -m 600 "$RAW_ACCESS" "$RAW_ERROR" 2>/dev/null; then
    # Hold both FIFOs open read+write for the life of the container. Opening
    # read-write never blocks, so xray's open() returns at once, and a scrubber
    # restart can never hand it EOF or a missing reader.
    ( while true; do sleep 3600; done ) <> "$RAW_ACCESS" 3<> "$RAW_ERROR" 2>/dev/null &

    start_scrubber error "$RAW_ERROR"

    if [ -n "$_probe_stats" ]; then
        start_scrubber access "$RAW_ACCESS" "$ACCESS_LOG"
        _access_sink="$RAW_ACCESS"
        echo "[Xray] Access log: counted per user, country and site, then scrubbed ($LOGSTATS_SNAPSHOT)"
    else
        # No metrics volume, or the counter cannot run. An access log that is
        # not counted first has no reader, so xray does not write one.
        _access_sink="none"
        [ -z "${ACCESS_LOG:-}" ] \
            || echo "[Xray] WARNING: log accounting unavailable - the access log is off (per-user connection, country and site panels will stay empty)"
    fi

    if ! set_log --arg a "$_access_sink" --arg e "$RAW_ERROR" \
            '.log = ((.log // {}) + {access: $a, error: $e})'; then
        echo "[Xray] ERROR: could not route the logs through the scrubber"
        exit 1
    fi
    echo "[Xray] Addresses and destinations are scrubbed from the logs before they are written"
else
    # Without the scrubber the only way to keep addresses and destinations
    # off disk is not to log. This costs the per-user connection panels, never
    # the traffic ones.
    if ! set_log '.log = ((.log // {}) + {access: "none", loglevel: "none"})'; then
        echo "[Xray] ERROR: could not turn logging off after the scrubber failed to start"
        exit 1
    fi
    echo "[Xray] WARNING: log scrubber unavailable - xray logging is off (per-user connection panels will stay empty)"
fi

# Start Xray
exec xray run -c "$RUNTIME_CONFIG"
