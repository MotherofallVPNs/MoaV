#!/bin/bash
# Regression test: `moav apply` must start an opt-in profile the operator
# enabled in .env after DEFAULT_PROFILES was saved.
#
# apply took filter_disabled_profiles(DEFAULT_PROFILES), which only removes:
# flipping ENABLE_LANTERN=true regenerated every bundle with lantern.json but
# never started the lantern container, so clients got dead configs until a
# manual `moav start lantern`.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pass=0; fail=0
ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }
info() { :; }

echo "apply adds enabled opt-in profiles missing from DEFAULT_PROFILES"

# Real get_env_val from moav.sh, so .env parsing matches production.
eval "$(sed -n '/^get_env_val() {/,/^}/p' "$ROOT/moav.sh")"
# shellcheck disable=SC2034  # read by the sourced lib/service.sh
SCRIPT_DIR="$ROOT"
# shellcheck source=../lib/service.sh
source "$ROOT/lib/service.sh"

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT

saved="proxy wireguard admin"

run_case() {  # <label> <want> <env-content...>
    local label="$1" want="$2"
    local env="$TMP/$label.env"
    printf '%s\n' "${@:3}" > "$env"
    local got
    got=$(add_enabled_optin_profiles "$saved" "$env")
    if [[ "$got" == "$want" ]]; then
        ok "$label → '$got'"
    else
        bad "$label → '$got' (want '$want')"
    fi
}

run_case lantern-on   "$saved lantern"            "ENABLE_LANTERN=true"
run_case lantern-off  "$saved"                    "ENABLE_LANTERN=false"
run_case both-on      "$saved gooserelay lantern" "ENABLE_GOOSERELAY=true" "ENABLE_LANTERN=true"
run_case sparse-env   "$saved"                    ""

# Already listed stays listed once, never duplicated.
: > "$TMP/dup.env"; echo "ENABLE_LANTERN=true" > "$TMP/dup.env"
got=$(add_enabled_optin_profiles "proxy lantern" "$TMP/dup.env")
[[ "$got" == "proxy lantern" ]] \
    && ok "profile already in the list is not duplicated" \
    || bad "duplicate handling → '$got' (want 'proxy lantern')"

# An empty saved list must not gain a leading space (apply treats "" as an error).
: > "$TMP/none.env"
got=$(add_enabled_optin_profiles "" "$TMP/none.env")
[[ "$got" == "" ]] \
    && ok "empty profile list stays empty with nothing enabled" \
    || bad "empty list → '$got' (want '')"

# apply's profile line must go through the helper, or the bug returns.
grep -q 'add_enabled_optin_profiles "$(filter_disabled_profiles' "$ROOT/lib/apply.sh" \
    && ok "lib/apply.sh derives its profiles through add_enabled_optin_profiles" \
    || bad "lib/apply.sh no longer calls add_enabled_optin_profiles"

echo ""
echo "  $pass ok, $fail failed"
exit $((fail > 0))
