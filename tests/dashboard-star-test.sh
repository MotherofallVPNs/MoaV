#!/bin/bash
# Regression test: every provisioned dashboard gets starred.
#
# scripts/grafana-entrypoint.sh used to star a hardcoded list of nine uids;
# five dashboards added later (overview, lantern, mahsanet, research,
# dns-tunnels) never made the list, so they shipped unstarred. The entrypoint
# now derives uids from the mounted dashboard JSONs with a sed one-liner
# (the Grafana image has no jq) that matches the top-level "uid" by its
# 2-space indent. This test pins that:
#  - the entrypoint no longer hardcodes a uid list,
#  - the exact sed extraction, run on every provisioned dashboard, yields the
#    same uid a real JSON parser sees at the top level — so a dashboard
#    formatted differently fails here instead of silently going unstarred.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DASH="$ROOT/configs/monitoring/grafana/provisioning/dashboards"
ENTRY="$ROOT/scripts/grafana-entrypoint.sh"
pass=0; fail=0
ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }

echo "dashboards: every provisioned dashboard is starred by the entrypoint"

# The sed expression the entrypoint uses, verbatim. Kept in lockstep below.
SED_EXPR='s/^  "uid"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p'

# 1. The entrypoint no longer carries a hardcoded uid list.
if grep -q 'for uid in moav-' "$ENTRY"; then
    bad "entrypoint still hardcodes a dashboard uid list"
else
    ok "entrypoint has no hardcoded uid list"
fi

# 2. The entrypoint uses exactly the extraction tested here.
if grep -qF "$SED_EXPR" "$ENTRY"; then
    ok "entrypoint uses the sed extraction this test pins"
else
    bad "entrypoint's uid extraction differs from the one this test checks"
fi

# 3. On every provisioned dashboard, the sed extraction matches the real
#    top-level uid, non-empty and unique.
seen=""
for f in "$DASH"/*.json; do
    name="$(basename "$f")"
    sed_uid=$(sed -n "$SED_EXPR" "$f" | head -n 1)
    json_uid=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("uid",""))' "$f")
    if [ -z "$json_uid" ]; then
        bad "$name: no top-level uid in JSON"
        continue
    fi
    if [ "$sed_uid" = "$json_uid" ]; then
        ok "$name: starred as '$sed_uid'"
    else
        bad "$name: sed extracts '$sed_uid' but top-level uid is '$json_uid' — would not be starred"
    fi
    case " $seen " in
        *" $json_uid "*) bad "$name: duplicate uid '$json_uid'";;
        *) seen="$seen $json_uid";;
    esac
done

echo "passed: $pass  failed: $fail"
[ "$fail" -eq 0 ]
