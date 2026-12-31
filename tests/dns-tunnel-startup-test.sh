#!/bin/bash
# Regression test: the dnstunnel profile (dns-router + backends) must start for
# any routed DNS tunnel, and only for those.
#
# lib/service.sh gated the profile on ENABLE_DNSTT || ENABLE_SLIPSTREAM, so a
# MasterDNS-only or XDNS-only server never started dns-router and nothing
# answered on port 53. Slipstream has since been removed entirely (2.6.0); a
# leftover ENABLE_SLIPSTREAM in a pre-upgrade .env must be ignored and must
# never start a router with no routes (which exits and crash-loops under
# restart: unless-stopped).
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pass=0; fail=0
ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }
info() { :; }

echo "dnstunnel profile starts for dnstt / MasterDNS / XDNS only"

# Real get_env_val from moav.sh, so .env parsing matches production.
eval "$(sed -n '/^get_env_val() {/,/^}/p' "$ROOT/moav.sh")"
# shellcheck disable=SC2034  # read by the sourced lib/service.sh
SCRIPT_DIR="$ROOT"
# shellcheck source=../lib/service.sh
source "$ROOT/lib/service.sh"

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

case_env() {  # <label> <want> <dnstt> <masterdns> <xdns> <slipstream-leftover>
    local label="$1" want="$2" env="$TMP/$1.env"
    # ENABLE_SLIPSTREAM is written only to prove a leftover flag is ignored.
    printf 'ENABLE_DNSTT=%s\nENABLE_MASTERDNS=%s\nENABLE_XDNS=%s\nENABLE_SLIPSTREAM=%s\n' \
        "$3" "$4" "$5" "$6" > "$env"
    local got derived in_derived=false
    got=$(profile_enabled dnstunnel "$env")
    derived=$(derive_enabled_profiles "$env")
    [[ " $derived " == *" dnstunnel "* ]] && in_derived=true
    if [[ "$got" == "$want" && "$in_derived" == "$want" ]]; then
        ok "$label → dnstunnel=$want"
    else
        bad "$label → profile_enabled=$got, in derived profiles=$in_derived (want $want)"
    fi
}

case_env masterdns-only        true  false true  false false
case_env xdns-only             true  false false true  false
case_env dnstt-only            true  true  false false false
case_env all-routed            true  true  true  true  false
case_env none                  false false false false false
# A leftover ENABLE_SLIPSTREAM=true with every routed tunnel off must NOT start
# the profile — the flag is dead and must not resurrect dns-router.
case_env slipstream-leftover   false false false false true

# Absent keys fall back to the compose defaults (dnstt/MasterDNS/XDNS on).
: > "$TMP/empty.env"
[[ "$(dns_tunnel_enabled "$TMP/empty.env")" == "true" ]] \
    && ok "sparse .env uses the on-by-default fallbacks" \
    || bad "sparse .env no longer starts the DNS tunnels"

# Every decision site must go through the one helper, or they drift again.
n=$(grep -c 'dns_tunnel_enabled "\$' "$ROOT/lib/service.sh")
[[ "$n" -ge 5 ]] \
    && ok "status, profile list, default selection, profile_enabled and port-53 check share the helper ($n uses)" \
    || bad "only $n call sites use dns_tunnel_enabled; a site went back to its own flag list"
grep -qiE 'enable_dnstt.*!=.*&&.*enable_slipstream' "$ROOT/lib/service.sh" \
    && bad "a dnstt||slipstream-only gate is back in lib/service.sh" \
    || ok "no dnstt||slipstream-only gate left"

# The helper must agree with the router's own "nothing to route" check.
grep -q 'ENABLE_DNSTT" != "true" && "$ENABLE_MASTERDNS" != "true" && "$ENABLE_XDNS" != "true"' \
    "$ROOT/scripts/dns-router-entrypoint.sh" \
    && ok "dns-router entrypoint gates on the same three flags" \
    || bad "dns-router entrypoint and dns_tunnel_enabled disagree on which flags count"

# compose_up_enabled must name exactly the enabled members of the dnstunnel
# profile, and must never emit a slipstream service (it no longer exists).
DOCKER_LOG="$TMP/docker.log"
docker() {
    echo "$*" >> "$DOCKER_LOG"
    if [[ "$*" == *"config --services"* ]]; then
        printf '%s\n' certbot decoy dns-router dnstt masterdns xray sing-box
    fi
}
up_case() {  # <label> <env-lines> <must-start> <must-not-start>
    local label="$1" env="$TMP/up-$1.env" upline s okc=true
    printf '%b' "$2" > "$env"
    : > "$DOCKER_LOG"
    compose_up_enabled "--profile proxy --profile dnstunnel " "$env" >/dev/null 2>&1
    upline=$(grep ' up -d' "$DOCKER_LOG" | tail -1)
    # No service list = every service of the profiles starts.
    if [[ "$upline" != *"--remove-orphans" ]]; then
        for s in $3; do [[ " $upline " == *" $s "* ]] || okc=false; done
    fi
    for s in $4; do [[ " $upline " == *" $s "* ]] && okc=false; done
    $okc && ok "start: $label" || bad "start: $label → '$upline'"
}
up_case "dnstt + masterdns start" "ENABLE_DNSTT=true\nENABLE_MASTERDNS=true\n" \
    "dnstt masterdns dns-router sing-box" "slipstream"
up_case "masterdns off" "ENABLE_MASTERDNS=false\n" "dnstt dns-router" "masterdns slipstream"
# A leftover ENABLE_SLIPSTREAM must never reintroduce a slipstream service.
up_case "leftover ENABLE_SLIPSTREAM is ignored" "ENABLE_SLIPSTREAM=true\nENABLE_DNSTT=true\n" \
    "dnstt dns-router" "slipstream"
unset -f docker

# The old code special-cased removing a leftover slipstream container on start;
# that is gone now — orphan removal is handled by compose --remove-orphans and
# the one-time cleanup_removed_slipstream in the update/apply path.
grep -q 'rm -sf slipstream' "$ROOT/lib/service.sh" \
    && bad "lib/service.sh still special-cases a leftover slipstream container" \
    || ok "no slipstream-specific orphan removal left in lib/service.sh"

# Every start path goes through the helper (start, first-run bootstrap, menu, switch-dns).
n=$(grep -c 'compose_up_enabled "\$' "$ROOT/lib/service.sh" "$ROOT/lib/bootstrap.sh" "$ROOT/lib/dns.sh" | awk -F: '{s+=$2} END{print s}')
m=$(grep -c "compose_up_enabled '\$profiles'" "$ROOT/lib/service.sh")
[[ "$n" -ge 3 && "$m" -ge 1 ]] \
    && ok "cmd_start, bootstrap, start_services and switch-dns use compose_up_enabled" \
    || bad "a start path bypasses compose_up_enabled ($n + $m call sites)"

echo ""
echo "  $pass passed, $fail failed"
[[ $fail -eq 0 ]]
