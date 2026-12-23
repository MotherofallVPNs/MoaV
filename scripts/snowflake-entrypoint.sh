#!/bin/sh
# =============================================================================
# Snowflake Proxy supervisor: scoped bandwidth limit, privilege drop, logging
# =============================================================================
# Runs as root with NET_ADMIN only to install a Snowflake-only limiter, starts
# the proxy as an unprivileged UID, and removes the limiter when the proxy ends.

set -eu
# `set` is a POSIX SPECIAL builtin: a failed `set -o pipefail` exits a
# non-interactive shell outright and `|| true` does NOT save it. Probe in a
# subshell, where the exit is contained, then enable it only if supported.
if ( set -o pipefail 2>/dev/null ); then set -o pipefail; fi

SNOWFLAKE_BANDWIDTH="${SNOWFLAKE_BANDWIDTH:-}"
SNOWFLAKE_CAPACITY="${SNOWFLAKE_CAPACITY:-20}"
SNOWFLAKE_UID="${SNOWFLAKE_UID:-60999}"
SNOWFLAKE_FWMARK="${SNOWFLAKE_FWMARK:-0x20000000}"
LOG_DIR="${SNOWFLAKE_LOG_DIR:-/var/log/snowflake}"
LOG_FILE="${LOG_DIR}/snowflake.log"
SHAPER="${SNOWFLAKE_SHAPER:-/usr/local/bin/snowflake-shaper}"
PROXY_BIN="${SNOWFLAKE_PROXY_BIN:-/bin/proxy}"
FIFO="${TMPDIR:-/tmp}/snowflake-log.fifo"

die() { echo "[snowflake] ERROR: $*" >&2; exit 1; }

# --- validate (before anything touches the host) ------------------------------
# Empty or zero = unlimited. Anything that is not a plain number is refused.
case "$SNOWFLAKE_BANDWIDTH" in
    *[!0-9.]*|*.*.*|.*|*.)
        die "SNOWFLAKE_BANDWIDTH='${SNOWFLAKE_BANDWIDTH}' is not a number (Mbit/s, e.g. 5; 0 = unlimited)" ;;
esac
LIMITED=1
[ -z "$(printf '%s' "$SNOWFLAKE_BANDWIDTH" | tr -d '0.')" ] && LIMITED=0

# UID 0 would mark all root traffic on the host.
case "$SNOWFLAKE_UID" in
    ''|*[!0-9]*|0*) die "SNOWFLAKE_UID='${SNOWFLAKE_UID}' must be a non-root numeric UID" ;;
esac
case "$SNOWFLAKE_FWMARK" in
    0x*) case "${SNOWFLAKE_FWMARK#0x}" in
             ''|*[!0-9a-fA-F]*) die "SNOWFLAKE_FWMARK='${SNOWFLAKE_FWMARK}' is not a hex mask" ;;
         esac ;;
    *) die "SNOWFLAKE_FWMARK='${SNOWFLAKE_FWMARK}' must be a hex mask like 0x20000000" ;;
esac
if [ "$((SNOWFLAKE_FWMARK))" -le 0 ] || [ "$((SNOWFLAKE_FWMARK))" -gt 4294967295 ]; then
    die "SNOWFLAKE_FWMARK='${SNOWFLAKE_FWMARK}' must be a non-zero 32-bit mask"
fi
export SNOWFLAKE_BANDWIDTH SNOWFLAKE_UID SNOWFLAKE_FWMARK

mkdir -p "$LOG_DIR"

echo "[snowflake] Starting Tor Snowflake Proxy"
if [ "$LIMITED" = 1 ]; then
    echo "[snowflake] Bandwidth limit: ${SNOWFLAKE_BANDWIDTH} Mbit/s (Snowflake traffic only)"
else
    echo "[snowflake] Bandwidth limit: none (SNOWFLAKE_BANDWIDTH is 0 or empty)"
fi
echo "[snowflake] Max clients: ${SNOWFLAKE_CAPACITY}"
echo "[snowflake] Log file: ${LOG_FILE}"

# --- supervisor state ----------------------------------------------------------
as_proxy_user() { su-exec "${SNOWFLAKE_UID}:${SNOWFLAKE_UID}" "$@"; }

PROXY_PID=""
TEE_PID=""
WATCHDOG_PID=""
STOPPING=0
GOT_SIGNAL=0
CLEANED=0

cleanup() {
    if [ "$CLEANED" = 1 ]; then return 0; fi
    CLEANED=1
    if [ -n "$WATCHDOG_PID" ]; then kill "$WATCHDOG_PID" 2>/dev/null || true; fi
    if [ "$LIMITED" = 1 ]; then
        "$SHAPER" remove || true
        echo "[snowflake] bandwidth limiter removed"
    fi
    rm -f "$FIFO"
    return 0
}

# The supervisor has no CAP_KILL, so it signals the proxy as the proxy's own UID.
signal_proxy() { as_proxy_user kill "-$1" "$PROXY_PID" 2>/dev/null || true; }

stop_proxy() {
    signal_proxy TERM
    # Leave time to remove the limiter before Docker's own SIGKILL (10 s default).
    ( sleep 7; signal_proxy KILL ) >/dev/null 2>&1 &
    WATCHDOG_PID=$!
}

on_signal() {
    GOT_SIGNAL=1
    if [ "$STOPPING" = 1 ]; then return 0; fi
    STOPPING=1
    echo "[snowflake] stop requested"
    if [ -n "$PROXY_PID" ]; then stop_proxy; fi
}

trap cleanup EXIT
trap on_signal TERM INT HUP QUIT

# --- limiter -------------------------------------------------------------------
as_proxy_user true || die "cannot drop privileges to uid ${SNOWFLAKE_UID} (needs the SETUID and SETGID capabilities)"

# Upgrade path: drop the whole-host tbf that older entrypoints left on the WAN root.
"$SHAPER" heal || true

if [ "$LIMITED" = 1 ]; then
    # Fail closed: a limit was asked for, so do not run without one.
    "$SHAPER" apply || die "could not install the bandwidth limiter; not starting. \
It needs NET_ADMIN in the host network namespace, nftables, and the ifb, cls_fw and act_mirred kernel modules. \
Set SNOWFLAKE_BANDWIDTH=0 to run without a limit."
else
    # Unlimited: install nothing, and clear leftovers from an earlier limited run.
    "$SHAPER" remove || true
fi

# --- proxy arguments -------------------------------------------------------------
# Note: -verbose removed to reduce log noise (SDP offers/answers)
# /internal/metrics: relayed bytes and connection timeouts as counters.
#
# This container runs with network_mode: host, so a `-metrics-address 0.0.0.0`
# bind publishes the Prometheus endpoint straight onto the server's PUBLIC IP
# (bypassing Docker's port layer entirely) -- an unauthenticated, Go-runtime-
# fingerprintable informative responder sitting next to otherwise probe-resistant
# transports. A censor scanning the box gets a free "this is a proxy host" tell.
#
# Prometheus scrapes this over `host.docker.internal:9998`, which Docker maps to
# the host's address on the default bridge (`host-gateway`, normally docker0 /
# 172.17.0.1 -- an RFC1918 address that is NOT routable from the internet). So
# bind the metrics endpoint to THAT address: the in-stack scraper still reaches
# it, but the public IP exposes nothing. Fall back to loopback if the bridge
# address can't be determined (the live-throughput panels go dark, but the box
# stays clean; the log-based cumulative exporter is unaffected). An operator can
# force an address with SNOWFLAKE_METRICS_ADDRESS.
resolve_metrics_address() {
    if [ -n "${SNOWFLAKE_METRICS_ADDRESS:-}" ]; then
        printf '%s' "$SNOWFLAKE_METRICS_ADDRESS"; return
    fi
    # Address of Docker's default bridge in the host netns = what
    # host.docker.internal (host-gateway) resolves to for the scrape.
    for _ifc in "${SNOWFLAKE_BRIDGE_IFACE:-docker0}" docker0; do
        _a=$(ip -4 -o addr show "$_ifc" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1)
        [ -n "${_a:-}" ] && { printf '%s' "$_a"; return; }
    done
    printf '127.0.0.1'
}
METRICS_ARGS=""
if [ "${SNOWFLAKE_METRICS:-true}" = "true" ]; then
    _metrics_addr=$(resolve_metrics_address)
    echo "[snowflake] metrics bound to ${_metrics_addr}:${SNOWFLAKE_METRICS_PORT:-9998} (not the public IP)"
    METRICS_ARGS="-metrics -metrics-address ${_metrics_addr} -metrics-port ${SNOWFLAKE_METRICS_PORT:-9998}"
fi

# Tor-format geoip; without it the proxy errors on start and labels country "".
GEOIP_ARGS=""
if [ -s /usr/share/tor/geoip ] && as_proxy_user test -r /usr/share/tor/geoip; then
    GEOIP_ARGS="-geoipdb /usr/share/tor/geoip"
    [ -s /usr/share/tor/geoip6 ] && GEOIP_ARGS="$GEOIP_ARGS -geoip6db /usr/share/tor/geoip6"
else
    echo "[snowflake] no readable geoip db; the proxy will log a country-metrics warning"
fi

# --- run ---------------------------------------------------------------------------
# Output goes to stdout and the log file (read by the metrics exporter). A FIFO
# instead of a pipeline, so $! is the proxy and signals reach it directly.
if [ "$STOPPING" = 1 ]; then exit 0; fi
rm -f "$FIFO"
mkfifo "$FIFO"
tee -a "$LOG_FILE" < "$FIFO" &
TEE_PID=$!

echo "[snowflake] Starting proxy as uid ${SNOWFLAKE_UID}..."
# su-exec is called directly, not through a function: a backgrounded function
# is a subshell, and $! would be that subshell instead of the proxy.
# shellcheck disable=SC2086  # both ARGS vars are intentionally word-split
su-exec "${SNOWFLAKE_UID}:${SNOWFLAKE_UID}" "$PROXY_BIN" \
    -capacity "${SNOWFLAKE_CAPACITY}" \
    -summary-interval 90s \
    $GEOIP_ARGS $METRICS_ARGS \
    > "$FIFO" 2>&1 &
PROXY_PID=$!
# A stop that arrived before the PID was known has not reached the proxy yet.
if [ "$STOPPING" = 1 ]; then stop_proxy; fi

# A trapped signal interrupts `wait`; go back to waiting until the proxy is gone.
rc=0
while :; do
    GOT_SIGNAL=0
    rc=0
    wait "$PROXY_PID" || rc=$?
    if [ "$GOT_SIGNAL" = 0 ]; then break; fi
done
wait "$TEE_PID" 2>/dev/null || true

cleanup
if [ "$STOPPING" = 1 ]; then
    echo "[snowflake] proxy stopped"
    exit 0
fi
echo "[snowflake] proxy exited on its own (status ${rc})"
exit "$rc"
