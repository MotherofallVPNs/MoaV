#!/bin/bash
# Regression test: the e2e toggle-flip harness covers every protocol flag, and
# its "absent" check cannot pass while anything of a disabled protocol is left.
#
# The e2e flip steps only ever added a NEW user after changing a flag, and only
# for some protocols. Nothing turned a protocol off under an EXISTING user, ran
# `moav regenerate-users` and looked at what was left. tests/e2e-toggle-flip.sh
# is the assert for that, and e2e.yml drives it on the self-hosted runner.
#
# This is the part that needs no server: the table is checked against the code
# it describes (a flag, file, guide section or inbound tag that nothing produces
# makes "absent" pass for ever), and the helper is run on bundles rendered by
# the real guide renderer, one leftover at a time.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HELPER="$ROOT/tests/e2e-toggle-flip.sh"
WF="$ROOT/.github/workflows/e2e.yml"
pass=0; fail=0
ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }

echo "e2e toggle flip: every protocol flag is covered, and a leftover fails"

command -v jq >/dev/null && command -v python3 >/dev/null || { echo "  jq and python3 required"; exit 1; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
has() { [[ " $1 " == *" $2 "* ]]; }

# --- the table covers every ENABLE_* flag -------------------------------------
# No per-user config and no inbound to render (a service, or site analytics),
# or flipped by its own step (CDN: an unset ENABLE_CDN is not "false").
exempt="CDN ADMIN_UI CONDUIT SNOWFLAKE MONITORING SITE_ANALYTICS SITE_ANALYTICS_RESEARCH"
known=$(bash "$HELPER" flags | tr '\n' ' ')
shipped=$(sed -nE 's/^#?ENABLE_([A-Z0-9_]+)=.*/\1/p' "$ROOT/.env.example" | sort -u | tr '\n' ' ')
[[ -n "$known" && -n "$shipped" ]] || bad "could not read the table or .env.example (this test is stale)"
for f in $shipped; do
    if has "$known" "$f"; then ok "ENABLE_$f is in the flip table"
    elif has "$exempt" "$f"; then ok "ENABLE_$f is exempt (no bundle artifact, or its own step)"
    else bad "ENABLE_$f is in .env.example but not in the flip table — a new protocol with no flip coverage"; fi
done
for f in $known $exempt; do
    has "$shipped" "$f" || bad "ENABLE_$f is in the table or the exempt list but not in .env.example (stale)"
done

# --- every row describes something the code really produces -------------------
while IFS='|' read -r flag primary _ section scheme inbound; do
    grep -q "id=\"$section-en\" style=\"{{" "$ROOT/templates/client-guide-template.html" \
        && ok "$flag: the guide has a '$section' section" \
        || bad "$flag: no '$section-en' section in the guide template — 'absent' would never see it hidden"
    case "$primary" in
        moav-\*-*) sfx="${primary#moav-\*-}"; needle="moav_wg_basename ${sfx%.conf})" ;;
        *)         needle="/$primary" ;;
    esac
    grep -rqF -- "$needle" "$ROOT/scripts" \
        && ok "$flag: provisioning writes $primary" \
        || bad "$flag: nothing in scripts/ writes $primary — a phantom file name is absent in every bundle"
    if [[ -n "$inbound" ]]; then
        # In the template, and removed by bootstrap when the flag is off.
        grep -q "\"tag\": \"$inbound\"" "$ROOT/configs/sing-box/config.json.template" \
            && grep -A2 "ENABLE_$flag:-[a-z]*}\" != \"true\"" "$ROOT/scripts/bootstrap.sh" | grep -q "select(.tag == \"$inbound\")" \
            && ok "$flag: sing-box renders '$inbound', and bootstrap drops it with the flag" \
            || bad "$flag: '$inbound' is not an inbound bootstrap renders and removes on ENABLE_$flag"
    fi
    if [[ -n "$scheme" ]]; then
        grep -q "^SUB_RE = .*[(|]${scheme}[|)]" "$ROOT/scripts/lib/bundle_readme.py" \
            && ok "$flag: subscription.txt carries $scheme:// links" \
            || bad "$flag: the subscription writer does not know $scheme:// — the check would be vacuous"
    fi
done < <(bash "$HELPER" table)

# --- behaviour, on a bundle rendered by the real guide renderer ---------------
export BUNDLES_DIR="$TMP/bundles" SINGBOX_CONFIG="$TMP/sing-box.json"
B="$BUNDLES_DIR/u1"
render() {
    RB_USERNAME=u1 RB_OUTPUT_DIR="$B" RB_TEMPLATE="$ROOT/templates/client-guide-template.html" \
    RB_OUTPUT_HTML="$B/README.html" RB_CONTEXT=container RB_SERVER_IP=192.0.2.1 RB_DOMAIN=example.com \
    python3 "$ROOT/scripts/lib/bundle_readme.py" >/dev/null 2>&1
}
inbounds() { jq -n --arg t "$*" '{inbounds: ($t | split(" ") | map({tag: .}))}' > "$SINGBOX_CONFIG"; }   # <tag>...
# A user with Reality, Trojan, WireGuard and XDNS, as `moav user add` leaves it,
# and the sing-box config bootstrap renders for that server.
seed() {
    rm -rf "$B"; mkdir -p "$B"
    echo 'vless://id@192.0.2.1:443#u1' > "$B/reality.txt"
    echo 'trojan://pw@192.0.2.1:8443#u1' > "$B/trojan.txt"
    echo '{}' > "$B/trojan-singbox.json"; printf 'x' > "$B/trojan-qr.png"
    printf '[Interface]\nPrivateKey = x\n' > "$B/moav-e2e-wg.conf"
    echo '{"outbounds":[]}' > "$B/xdns-config.json"; echo '{"outbounds":[]}' > "$B/xdns-direct-config.json"
    render
    inbounds vless-reality-in trojan-tls-in
}
run() { out=$(bash "$HELPER" "$@" 2>&1); }   # sets $out, returns the helper's exit code

seed
[[ -s "$B/README.html" ]] && ok "the real renderer produced the guide" || { bad "renderer failed"; echo "  $pass passed, $fail failed"; exit 1; }
run present u1 REALITY TROJAN WIREGUARD XDNS \
    && ok "present: an enabled protocol's config, section, link and inbound are found" \
    || bad "present fails on a complete bundle: $out"
run absent u1 ANYTLS HYSTERIA2 AMNEZIAWG LANTERN \
    && ok "absent: protocols that were never provisioned pass" || bad "absent fails on a bundle without them: $out"
run present u1 ANYTLS && bad "present passes for a protocol that is not in the bundle" \
    || ok "present: a missing protocol fails"
run absent u1 TROJAN && bad "absent passes with the protocol fully provisioned" \
    || ok "absent: a provisioned protocol fails"

# What `regenerate-users` must leave after the protocol is turned off: no file,
# a re-rendered guide and subscription, no inbound. Everything else untouched.
rm -f "$B"/trojan*; render; inbounds vless-reality-in
run absent u1 TROJAN && ok "absent: a protocol removed everywhere passes" || bad "absent fails on a clean removal: $out"
run present u1 REALITY WIREGUARD XDNS \
    && ok "present: the protocols left on are untouched by the removal" || bad "control protocols lost: $out"

# One leftover at a time. Each is a way a disabled protocol stays reachable or
# advertised, and each must fail by name.
leftover() {  # <label> <expected in the output> <FLAG>
    if run absent u1 "$3"; then bad "absent passes with $1"
    elif [[ "$out" == *"$2"* ]]; then ok "absent: $1 fails, and says so"
    else bad "absent fails with $1, but without naming it: $out"; fi
}
seed; rm -f "$B/trojan.txt" "$B/trojan-singbox.json"; render; inbounds vless-reality-in
leftover "only a QR code left in the bundle" "trojan-qr.png" TROJAN
# The regenerate that skips a disabled protocol but deletes nothing: the files
# stay, so the re-rendered guide and subscription still carry it.
seed; inbounds vless-reality-in
leftover "the protocol's files left in the bundle" "trojan.txt" TROJAN
leftover "a subscription that still advertises it" "trojan://" TROJAN
leftover "a guide that still shows its section" "(trojan)" TROJAN
seed; rm -f "$B"/trojan*; render
leftover "the inbound still in the sing-box config" "trojan-tls-in" TROJAN
seed; rm -f "$B/xdns-config.json"; render
leftover "one of two XDNS configs left" "xdns-direct-config.json" XDNS
seed; rm -f "$B"/moav-*-wg.conf; render; printf 'x' > "$B/wireguard-qr.png"
leftover "a WireGuard QR code without its config" "wireguard-qr.png" WIREGUARD
# AmneziaWG's files must not read as WireGuard leftovers (moav-<label>-awg.conf).
seed; rm -f "$B"/moav-*-wg.conf; printf '[Interface]\n' > "$B/moav-e2e-awg.conf"; render
run absent u1 WIREGUARD && ok "absent: an AmneziaWG config is not a WireGuard leftover" \
    || bad "the WireGuard globs match AmneziaWG's files: $out"

# Nothing to look at is not a pass.
seed; rm -f "$B"/trojan*; render; rm -f "$SINGBOX_CONFIG"
run absent u1 TROJAN && bad "absent passes when the sing-box config cannot be read" \
    || ok "absent: an unreadable sing-box config fails"
run absent nobody TROJAN && bad "absent passes for a user with no bundle" || ok "absent: a user with no bundle fails"
run absent u1 TORJAN; [[ $? -eq 2 ]] && ok "an unknown flag is a usage error, not a pass" || bad "an unknown flag did not exit 2: $out"
run absent u1;        [[ $? -eq 2 ]] && ok "no flag is a usage error, not a pass"        || bad "an empty flag list did not exit 2: $out"

# --- `enabled`: what this server can flip -------------------------------------
dom="$TMP/domain.env"; cp "$ROOT/.env.example" "$dom"
set_flag() { sed -i.bak "s|^$2=.*|$2=$3|" "$1"; rm -f "$1.bak"; }   # <env> <key> <value>
set_flag "$dom" ENABLE_ANYTLS true
on=$(bash "$HELPER" enabled "$dom")
want=$(sed -nE 's/^ENABLE_([A-Z0-9_]+)=true.*/\1/p' "$dom" | tr '\n' ' ')
miss=""; for f in $on; do has "$want" "$f" || miss="$miss $f"; done
[[ -n "$on" && -z "$miss" ]] && ok "enabled lists only flags that are true" || bad "enabled lists flags that are not true:$miss"
for f in REALITY ANYTLS XHTTP WIREGUARD; do
    has "$on" "$f" && ok "enabled: $f (on) is listed" || bad "enabled: $f is on but not listed ($on)"
done
for f in SLIPSTREAM GOOSERELAY LANTERN; do
    has "$on" "$f" && bad "enabled: $f is off in .env.example but listed" || ok "enabled: $f (off) is not listed"
done
# The workflow's domainless edit, read from the workflow as e2e-enabled-profiles-test does.
off=$(sed -n 's/^ *for p in \(.*TRUSTTUNNEL.*\); do$/\1/p' "$WF" | sort -u | head -1)
dl="$TMP/domainless.env"; cp "$ROOT/.env.example" "$dl"
for p in $off; do set_flag "$dl" "ENABLE_$p" false; done
on=$(bash "$HELPER" enabled "$dl")
lost=""; for p in $off; do has "$on" "$p" && lost="$lost $p"; done
[[ -n "$off" && -z "$lost" ]] && ok "a domainless .env does not flip the domain-only protocols" \
    || bad "domainless: still listed (or the workflow's list was not found):$lost"
has "$on" REALITY && ok "a domainless .env still flips the IP-only protocols" || bad "domainless: nothing left to flip ($on)"
bash "$HELPER" enabled "$TMP/absent.env" >/dev/null 2>&1 && bad "a missing .env does not fail" || ok "a missing .env fails"

# --- the workflow drives it: off, regenerate, absent; then back on ------------
step=$(awk '/^      - name: Toggle flip — regenerate after disable/ {p=1; next} /^      - name:/ {p=0} p' "$WF")
if [[ -z "$step" ]]; then
    bad "e2e.yml has no 'Toggle flip — regenerate after disable' step"
else
    order=$(printf '%s\n' "$step" | awk '
        /setflag "\$p" false/         { if (!off) off = NR }
        /^ *rerender /                { if (off && !regen) regen = NR }
        /^ *check absent /            { if (off && !gone) gone = NR }
        /^ *check present .*\$ALL/    { back = NR }
        END { print (off && regen > off && gone > regen && back > gone) ? "ok" : "no" }')
    [[ "$order" == "ok" ]] && ok "the step turns flags off, regenerates, asserts absent, then asserts everything back" \
        || bad "the step does not run off -> regenerate -> absent -> present in that order"
    printf '%s\n' "$step" | grep -q 'regenerate-users' && printf '%s\n' "$step" | grep -q 'profile setup run --rm bootstrap' \
        && ok "a re-render is a re-bootstrap plus regenerate-users" \
        || bad "the step no longer re-bootstraps and runs regenerate-users"
    printf '%s\n' "$step" | grep -q 'e2e-toggle-flip.sh enabled' \
        && ok "the flipped set is derived from .env, not hardcoded" || bad "the step hardcodes what it flips"
    printf '%s\n' "$step" | grep -q "trap 'cp .* \.env" \
        && ok "the step restores .env on any exit" || bad "the step can leave the flipped .env behind"
fi

echo ""
echo "  $pass passed, $fail failed"
[[ $fail -eq 0 ]]
