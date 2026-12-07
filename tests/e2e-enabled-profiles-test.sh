#!/bin/bash
# Regression test: the e2e domainless pass must not save DEFAULT_PROFILES=all.
#
# `moav bootstrap --yes` starts the saved DEFAULT_PROFILES as they are, and `all`
# is a compose profile holding every service: only `moav start all` expands it
# through the ENABLE_* flags. The workflow turned the domain-only protocols off
# and then saved `all`, so bootstrap started trusttunnel and dns-router with
# nothing to serve and the run failed on two crash-looping containers.
# tests/e2e-enabled-profiles.sh saves the ENABLE_*-derived set instead.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HELPER="$ROOT/tests/e2e-enabled-profiles.sh"
WF="$ROOT/.github/workflows/e2e.yml"
pass=0; fail=0
ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }
info() { :; }

echo "e2e domainless pass saves the enabled profile set, not 'all'"

# Real get_env_val from moav.sh, so .env parsing matches production.
eval "$(sed -n '/^get_env_val() {/,/^}/p' "$ROOT/moav.sh")"
# shellcheck disable=SC2034  # read by the sourced lib/service.sh
SCRIPT_DIR="$ROOT"
# shellcheck source=../lib/service.sh
source "$ROOT/lib/service.sh"

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
set_flag() { sed -i.bak "s|^$2=.*|$2=$3|" "$1"; rm -f "$1.bak"; }   # <env> <key> <value>
has() { [[ " $1 " == *" $2 "* ]]; }

# The protocols the workflow turns off without a domain, read from the workflow.
off=$(sed -n 's/^ *for p in \(.*TRUSTTUNNEL.*\); do$/\1/p' "$WF" | sort -u)
if [[ "$(printf '%s\n' "$off" | grep -c .)" -eq 1 ]]; then
    ok "both domainless blocks turn off the same protocols"
else
    bad "the workflow's domainless blocks disagree on (or lost) the protocols to turn off"
fi

# --- domainless: what the workflow writes, then the helper -------------------
dl="$TMP/domainless.env"; cp "$ROOT/.env.example" "$dl"
set_flag "$dl" DOMAIN ""
for p in $off; do set_flag "$dl" "ENABLE_$p" false; done
set_flag "$dl" DEFAULT_PROFILES all
set_flag "$dl" ENABLE_SNELL true
set_flag "$dl" ENABLE_LANTERN true

# The bug: with `all` saved, what bootstrap --yes starts still holds both services.
before=$(filter_disabled_profiles "$(get_env_val DEFAULT_PROFILES "$dl")" "$dl")
[[ "$before" == "all" ]] \
    && ok "DEFAULT_PROFILES=all survives the ENABLE_* filter (the cause)" \
    || bad "filter_disabled_profiles all → '$before' (the premise of this test changed)"

if out=$(bash "$HELPER" "$dl" 2>&1); then ok "helper runs on a domainless .env"; else bad "helper failed: $out"; fi
saved=$(get_env_val DEFAULT_PROFILES "$dl")
[[ "$(grep -c '^DEFAULT_PROFILES=' "$dl")" -eq 1 ]] \
    && ok "exactly one DEFAULT_PROFILES line is left" || bad "DEFAULT_PROFILES duplicated or dropped"
for p in all trusttunnel dnstunnel; do
    has "$saved" "$p" && bad "domainless: '$p' is still saved ($saved)" || ok "domainless: '$p' is not saved"
done
for p in proxy xhttp wireguard amneziawg telegram admin lantern monitoring; do
    has "$saved" "$p" && ok "domainless: '$p' is saved" || bad "domainless: '$p' is missing ($saved)"
done
started=$(filter_disabled_profiles "$saved" "$dl")
[[ "$started" == "$saved" ]] \
    && ok "bootstrap --yes starts exactly the saved set" || bad "bootstrap would start '$started', saved '$saved'"

# --- not a blanket exemption: with the flags on, both profiles are saved ------
dom="$TMP/domain.env"; cp "$ROOT/.env.example" "$dom"
set_flag "$dom" DOMAIN e2e.example.com
for k in TRUSTTUNNEL DNSTT; do set_flag "$dom" "ENABLE_$k" true; done
bash "$HELPER" "$dom" >/dev/null 2>&1
saved=$(get_env_val DEFAULT_PROFILES "$dom")
for p in trusttunnel dnstunnel; do
    has "$saved" "$p" && ok "flags on: '$p' is saved" || bad "flags on: '$p' was dropped ($saved)"
done

# --- monitoring follows ENABLE_MONITORING, and a bad .env fails closed --------
echo "ENABLE_MONITORING=false" >> "$dl"
bash "$HELPER" "$dl" >/dev/null 2>&1
has "$(get_env_val DEFAULT_PROFILES "$dl")" monitoring \
    && bad "ENABLE_MONITORING=false still saves monitoring" || ok "ENABLE_MONITORING=false drops monitoring"
bash "$HELPER" "$TMP/absent.env" >/dev/null 2>&1 \
    && bad "a missing .env does not fail" || ok "a missing .env fails"
none="$TMP/none.env"
for k in REALITY TROJAN ANYTLS HYSTERIA2 SS SNELL XHTTP WIREGUARD AMNEZIAWG DNSTT MASTERDNS XDNS \
         TRUSTTUNNEL TELEMT ADMIN_UI CONDUIT SNOWFLAKE GOOSERELAY LANTERN MONITORING; do
    echo "ENABLE_$k=false"
done > "$none"
bash "$HELPER" "$none" >/dev/null 2>&1 \
    && bad "an .env with every profile off does not fail" || ok "an .env with every profile off fails"

# --- the workflow: each domainless block calls the helper after its last ENABLE_* edit
blocks=$(grep -c 'for p in .*TRUSTTUNNEL.*; do$' "$WF")
late=$(awk '
    /^      - name:/        { if (inblock && call > last) n++; inblock = 0; call = 0; last = 0 }
    /for p in .*TRUSTTUNNEL/ { inblock = 1 }
    /sed -i .*ENABLE_/       { last = NR }
    /bash tests\/e2e-enabled-profiles\.sh \.env/ { call = NR }
    END                     { if (inblock && call > last) n++; print n + 0 }' "$WF")
[[ "$blocks" -ge 2 && "$late" -eq "$blocks" ]] \
    && ok "all $blocks domainless blocks save the enabled set after their last ENABLE_* edit" \
    || bad "$late of $blocks domainless blocks call the helper after their last ENABLE_* edit"

echo ""
echo "  $pass passed, $fail failed"
[[ $fail -eq 0 ]]
