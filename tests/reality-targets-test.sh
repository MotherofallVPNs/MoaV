#!/bin/bash
# Unit test for the vetted REALITY SNI pool and reality_target_verify() in
# moav.sh. Sources moav.sh (the source-guard keeps main() from running) and
# asserts pool curation + the verifier's offline behaviour. The TLS1.3+h2+X25519
# handshake itself needs network, so those assertions are opt-in via
# MOAV_NET_TESTS=1 to keep this suite deterministic in CI.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
pass=0; fail=0
ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }

# shellcheck source=/dev/null
source "$ROOT/moav.sh" >/dev/null 2>&1
# moav.sh runs `set -euo pipefail`; a non-zero return from a verifier call under
# -e would abort this test, so restore permissive mode for the assertions.
set +eu

echo "REALITY vetted pool + reality_target_verify"

# --- pool curation --------------------------------------------------------
pool=" ${REALITY_TARGETS_GLOBAL[*]} ${REALITY_TARGETS_IRAN[*]} "
for want in "dl.google.com:443" "www.samsung.com:443" "play.google.com:443" "status.play.google.com:443"; do
    case "$pool" in *" $want "*) ok "pool contains $want";; *) bad "pool missing $want";; esac
done
# The verified-bad target must never be in the pool.
case "$pool" in
    *amazon*) bad "pool must NOT contain origin-www.amazon.com (no h2, HTTP 400)";;
    *)        ok "pool excludes origin-www.amazon.com";;
esac

# --- verifier contract (offline) ------------------------------------------
if declare -F reality_target_verify >/dev/null 2>&1; then
    ok "reality_target_verify is defined"
else
    bad "reality_target_verify is not defined"
fi

reality_target_verify "" >/dev/null 2>&1; rc=$?
[[ $rc -eq 1 ]] && ok "empty host -> 1 (bad)" || bad "empty host -> $rc (expected 1)"

# No openssl on PATH -> inconclusive (2), never a false verdict. Overriding PATH
# in this subshell is deliberate — it is how we hide openssl from the verifier.
# shellcheck disable=SC2123  # intentional: simulate a host without openssl
( PATH="/nonexistent"; reality_target_verify "example.com" >/dev/null 2>&1; exit $? )
rc=$?
[[ $rc -eq 2 ]] && ok "no openssl -> 2 (inconclusive)" || bad "no openssl -> $rc (expected 2)"

# --- live handshake (opt-in) ----------------------------------------------
if [[ "${MOAV_NET_TESTS:-0}" == "1" ]]; then
    reality_target_verify "www.cloudflare.com" 443 >/dev/null 2>&1; rc=$?
    [[ $rc -eq 0 ]] && ok "cloudflare -> 0 (good)" || bad "cloudflare -> $rc (expected 0)"
    reality_target_verify "origin-www.amazon.com" 443 >/dev/null 2>&1; rc=$?
    [[ $rc -eq 1 ]] && ok "amazon -> 1 (bad: no h2)" || bad "amazon -> $rc (expected 1)"
else
    echo "  skip  live handshake assertions (set MOAV_NET_TESTS=1 to run)"
fi

echo ""
if [[ "$fail" -gt 0 ]]; then echo "FAILED ($fail failed, $pass passed)"; exit 1; fi
echo "PASSED ($pass checks)"
