#!/bin/bash
# Regression test: per-install Reality target selection (anti-fingerprinting).
#
# Shipping one shared REALITY_TARGET default (every MoaV box impersonating the
# same site) is a cross-deployment fingerprint: a censor who identifies one
# install's serverName can enumerate the rest ("weak link" research, §6). The
# fix: .env.example ships NO concrete target, and bootstrap picks a per-install
# random vetted target (and aligns the telemt fake-TLS SNI to it) on first run.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
MOAV="$ROOT/moav.sh"
ENVX="$ROOT/.env.example"
pass=0; fail=0
ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }

echo "reality target: per-install randomized selection, no shared default"

# --- .env.example must not ship a concrete shared default --------------------
rt_default=$(grep -E '^REALITY_TARGET=' "$ENVX" | head -1 | cut -d= -f2-)
[ -z "$rt_default" ] \
    && ok ".env.example ships REALITY_TARGET empty (bootstrap auto-selects)" \
    || bad ".env.example pins a shared REALITY_TARGET ('$rt_default') — cross-install fingerprint"
tt_default=$(grep -E '^TELEMT_TLS_DOMAIN=' "$ENVX" | head -1 | cut -d= -f2-)
[ -z "$tt_default" ] \
    && ok ".env.example ships TELEMT_TLS_DOMAIN empty (follows the Reality host)" \
    || bad ".env.example pins a shared TELEMT_TLS_DOMAIN ('$tt_default')"

# --- the selection helpers behave -------------------------------------------
# Pull just the pieces we need out of moav.sh (it runs main "$@" on source).
get_env_val() { local key="$1" file="$2" default="${3:-}"; local val
    val=$(grep "^${key}=" "$file" 2>/dev/null | tail -1 | cut -d'=' -f2- | sed 's/#.*//' | tr -d '"' | tr -d "'" | xargs) || true
    echo "${val:-$default}"; }
eval "$(sed -n '/^REALITY_TARGETS_GLOBAL=(/,/^)/p' "$MOAV")"
eval "$(sed -n '/^reality_target_resolves() {/,/^}/p' "$MOAV")"
eval "$(sed -n '/^pick_reality_target() {/,/^}/p' "$MOAV")"
eval "$(sed -n '/^reality_env_set() {/,/^}/p' "$MOAV")"

[ "${#REALITY_TARGETS_GLOBAL[@]}" -ge 3 ] \
    && ok "vetted global pool has >=3 targets (${#REALITY_TARGETS_GLOBAL[@]})" \
    || bad "vetted global pool too small to randomize over"

# pick returns a member of the pool
p=$(pick_reality_target)
case " ${REALITY_TARGETS_GLOBAL[*]} " in
    *" $p "*) ok "pick_reality_target returns a pool member ($p)" ;;
    *) bad "pick_reality_target returned '$p' — not in the pool" ;;
esac

# reality_env_set replaces an existing empty line without duplicating it
E=$(mktemp)
printf 'REALITY_TARGET=\nTELEMT_TLS_DOMAIN=\nKEEP=me\n' > "$E"
reality_env_set "$E" REALITY_TARGET "www.apple.com:443"
reality_env_set "$E" TELEMT_TLS_DOMAIN "www.apple.com"
[ "$(grep -c '^REALITY_TARGET=' "$E")" = 1 ] && grep -q '^REALITY_TARGET=www.apple.com:443$' "$E" \
    && ok "reality_env_set replaces in place (no duplicate line)" \
    || bad "reality_env_set duplicated or failed to set REALITY_TARGET"
grep -q '^KEEP=me$' "$E" && ok "reality_env_set leaves other keys untouched" || bad "clobbered other keys"
rm -f "$E"

# pick does not collapse to a single fixed value across installs (unless only
# one pool member resolves on this host -- then this is a soft warning).
declare -A seen; for _ in $(seq 1 30); do seen[$(pick_reality_target)]=1; done
if [ "${#seen[@]}" -ge 2 ]; then
    ok "selection varies across installs (${#seen[@]} distinct in 30 draws)"
else
    printf '  warn  only one target resolved on this host; cannot prove variety here\n'
fi

echo ""
echo "  passed: $pass   failed: $fail"
[ "$fail" -eq 0 ] || exit 1
