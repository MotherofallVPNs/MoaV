#!/bin/bash
# Integration test for Hysteria2 port-hopping DNAT (lib/porthop.sh mechanism).
#
# Proves the core claim: a UDP packet sent to ANY port in the hop RANGE is
# redirected by the PREROUTING REDIRECT rule to the single port the Hysteria2
# server listens on, and arrives there. Uses two containers on a private bridge
# (the "server" runs the REDIRECT + a UDP listener; the "client" sends to a
# range port). This is the same rule lib/porthop.sh installs on the host.
#
# Needs Docker + image/package pulls (network). Self-skips (exit 0) when Docker
# is unavailable so the CI bash suite stays green on docker-less runners; force
# it off with MOAV_DOCKER_TESTS=0.
set -uo pipefail

if [[ "${MOAV_DOCKER_TESTS:-1}" == "0" ]] || ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    echo "  skip  porthop-dnat (Docker unavailable or MOAV_DOCKER_TESTS=0)"
    exit 0
fi

NET="moav-porthop-test-$$"
SRV="moav-porthop-srv-$$"
CLI="moav-porthop-cli-$$"
IMG="alpine:3.25"
LO=20000; HI=20050; HITPORT=20025; HYPORT=4443
MARKER="HOP-OK-$$"

cleanup() {
    docker rm -f "$SRV" "$CLI" >/dev/null 2>&1 || true
    docker network rm "$NET" >/dev/null 2>&1 || true
}
trap cleanup EXIT

fail() { echo "  FAIL  $1"; exit 1; }

echo "porthop DNAT: udp ${LO}-${HI} -> ${HYPORT} delivers to the listener"

docker network create "$NET" >/dev/null 2>&1 || fail "could not create docker network"

# Server: install iptables+socat, add the SAME REDIRECT lib/porthop.sh installs,
# then listen on the hy2 port and append whatever arrives to /tmp/got.
docker run -d --name "$SRV" --network "$NET" --cap-add=NET_ADMIN "$IMG" \
    sh -c "apk add --no-cache iptables socat >/dev/null 2>&1 &&
           iptables -t nat -A PREROUTING -p udp --dport ${LO}:${HI} -j REDIRECT --to-ports ${HYPORT} &&
           socat -u UDP-RECV:${HYPORT},reuseaddr OPEN:/tmp/got,creat,append" >/dev/null 2>&1 \
    || fail "server container did not start"

# Wait for apk+iptables+socat to be ready (listener bound).
ready=false
for _ in $(seq 1 30); do
    if docker exec "$SRV" sh -c 'iptables -t nat -S PREROUTING 2>/dev/null | grep -q REDIRECT && pgrep socat >/dev/null'; then
        ready=true; break
    fi
    sleep 1
done
[[ "$ready" == "true" ]] || fail "server DNAT/listener not ready in time"

# Client: send one datagram to a port INSIDE the range (not the hy2 port).
docker run --rm --name "$CLI" --network "$NET" "$IMG" \
    sh -c "apk add --no-cache socat >/dev/null 2>&1 &&
           printf '%s' '${MARKER}' | socat -u - UDP:${SRV}:${HITPORT}" >/dev/null 2>&1 \
    || fail "client could not send datagram"

# The listener on ${HYPORT} must have received the datagram sent to ${HITPORT}.
got=false
for _ in $(seq 1 10); do
    if docker exec "$SRV" sh -c "grep -q '${MARKER}' /tmp/got 2>/dev/null"; then got=true; break; fi
    sleep 1
done

if $got; then
    echo "  ok    datagram to :${HITPORT} (in range) arrived at the listener on :${HYPORT}"
    echo "PASSED"
    exit 0
fi
fail "datagram sent to range port :${HITPORT} did NOT reach the listener on :${HYPORT}"
