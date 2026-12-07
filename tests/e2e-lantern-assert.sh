#!/usr/bin/env bash
# e2e harness: what a `moav test --json` result must say about Lantern.
# Usage: e2e-lantern-assert.sh pass|refused <results.json>
#   pass     each of the five Lantern protocols, and the urltest group that
#            races them, passed live. A skip or a missing entry fails: that is
#            lost coverage (no lantern.json, no lantern-box in the client
#            image), not a pass.
#   refused  what the bundle of a revoked user must get: every protocol was
#            tried and failed, the group with them, and nothing passed.
# Prints statuses only, never a detail.
set -uo pipefail

mode="${1:-}"; results="${2:-}"
case "$mode" in
    pass)    want="pass" ;;
    refused) want="fail" ;;
    *)       echo "usage: $0 pass|refused <results.json>" >&2; exit 2 ;;
esac
if [ ! -s "$results" ] || ! jq -e '.tests | type == "object"' "$results" >/dev/null 2>&1; then
    echo "::error::no test results in ${results:-<no file given>} (the Lantern test did not run)"
    exit 1
fi

bad=0
for name in lantern-shadowsocks lantern-samizdat lantern-reflex lantern-hysteria2 lantern-algeneva lantern; do
    status=$(jq -r --arg name "$name" '.tests[$name].status // "absent"' "$results")
    if [ "$status" = "$want" ]; then
        echo "  $name: $status"
    elif [ "$mode" = "pass" ]; then
        echo "::error::Lantern: '$name' did not pass live (status: $status)"; bad=1
    elif [ "$status" = "pass" ]; then
        echo "::error::Lantern: '$name' still passes traffic for a revoked user"; bad=1
    else
        echo "::error::Lantern: '$name' was not tried against the server (status: $status), so nothing shows the revoke"; bad=1
    fi
done
[ "$bad" -eq 0 ] || exit 1
if [ "$mode" = "pass" ]; then
    echo "Lantern: all five protocols and the urltest group pass live."
else
    echo "Lantern: the revoked user is refused on all five protocols."
fi
