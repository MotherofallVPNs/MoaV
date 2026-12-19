#!/bin/bash
# Lantern per-user provisioning and the client bundle (scripts/lib/lantern.sh).
#
# What must stay true, each one a way this could quietly go wrong:
#   - a user's credentials are DERIVED from the master key and the user name,
#     never stored: the same name always yields the same five credentials, so
#     `moav regenerate-users` can rebuild the server from nothing but the names;
#   - adding a user puts a credential into all five inbounds (Shadowsocks,
#     Samizdat, Reflex, Hysteria2, ALGeneva), revoking takes it out of all five,
#     and the hidden bootstrap credential stays on the server and out of every
#     bundle;
#   - a damaged roster never becomes an empty or open credential;
#   - the bundle's lantern.json races every served protocol behind a urltest
#     group, and the real lantern-box binary accepts it;
#   - it works: a provisioned user passes traffic over each of the five
#     protocols against a real lantern-box server, and a revoked one does not;
#   - the entrypoint renders the roster into the config it starts lantern-box on;
#   - `moav test` (tests/client-test.sh) proves all of that from the outside: it
#     drives the user's lantern.json with a lantern-box client and reports each
#     of the five protocols and the urltest group, pass for a provisioned user
#     and fail for a revoked one. The e2e workflow gates on those results;
#   - no key or credential is ever printed.
#
# No Docker. The lantern-box binary is downloaded once (pinned sha256, cached,
# shared with lantern-infra-test.sh); without network the parts that need it
# SKIP, except in CI where they must run.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIB="$ROOT/scripts/lib/lantern.sh"
ENTRY="$ROOT/scripts/lantern-entrypoint.sh"
TEMPLATE="$ROOT/configs/lantern/server.template.json"
SUMS="$ROOT/dockerfiles/checksums/lantern-box.sha256"
PROTOCOLS="shadowsocks samizdat reflex hysteria2 algeneva"
pass=0; fail=0
ok()   { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }
skip() { printf '  SKIP  %s\n' "$1"; }
check() { if "${@:2}" >/dev/null 2>&1; then ok "$1"; else bad "$1"; fi; }

echo "lantern per-user provisioning + client bundle"
for tool in jq openssl python3 curl; do
    command -v "$tool" >/dev/null || { echo "  $tool required"; exit 1; }
done
TMP="$(mktemp -d)"
PIDS=""
cleanup() {
    local pid
    for pid in $PIDS; do kill "$pid" 2>/dev/null; done
    wait 2>/dev/null
    rm -rf "$TMP"
}
trap cleanup EXIT
# shellcheck source=scripts/lib/common.sh
source "$ROOT/scripts/lib/common.sh"
# shellcheck source=scripts/lib/keys.sh
source "$ROOT/scripts/lib/keys.sh"
# shellcheck source=scripts/lib/lantern.sh
source "$LIB"

mode_of() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }

# --- 1. wiring: every lifecycle path reaches the library ------------------------------
check "the library parses" bash -n "$LIB"
check "the Reflex certificate helper compiles" python3 -c "import ast,sys; ast.parse(open(sys.argv[1]).read())" "$ROOT/scripts/lib/lantern_reflex_cert.py"
grep -nE 'mapfile|readarray|\$\{[A-Za-z_]+(\^\^|,,)\}|declare -A' "$LIB" >/dev/null \
    && bad "the library uses a bash 4 feature (macOS ships bash 3.2)" || ok "the library is bash 3.2 clean"
check "generate-user.sh provisions the user and writes the bundle, when enabled" \
    sh -c "grep -A8 -F 'if [[ \"\${ENABLE_LANTERN:-false}\" == \"true\" ]]; then' '$ROOT/scripts/generate-user.sh' | grep -qF 'lantern_add_user \"\$USER_ID\"' \
        && grep -qF 'lantern_write_client_bundle \"\$OUTPUT_DIR\" \"\$USER_ID\"' '$ROOT/scripts/generate-user.sh'"
check "moav user add provisions Lantern through the generic add path" \
    sh -c "grep -qF 'lantern_add_user \"\$USERNAME\"' '$ROOT/scripts/user-add.sh' && grep -qF 'lantern_write_client_bundle' '$ROOT/scripts/user-add.sh'"
[ ! -e "$ROOT/scripts/lantern-user-add.sh" ] && ok "there is no Lantern-only add script" || bad "a lantern-user-add.sh exists: the generic path must provision Lantern"
check "moav user revoke removes the user from Lantern" grep -qF 'lantern_remove_user "$USERNAME"' "$ROOT/scripts/user-revoke.sh"
check "revoke does not depend on ENABLE_LANTERN (a disabled bearer still forgets the user)" \
    sh -c "! grep -B3 -F 'lantern_user_exists \"\$USERNAME\"' '$ROOT/scripts/user-revoke.sh' | grep -q 'ENABLE_LANTERN'"
check "rebuilding from state revokes users that are gone (revoke-by-regen)" \
    grep -qF 'lantern_prune_users "$users_dir"' "$ROOT/scripts/lib/provision.sh"
check "bootstrap mints the Lantern keys when enabled" \
    sh -c "grep -B4 -F 'lantern_ensure_keys' '$ROOT/scripts/bootstrap.sh' | grep -q 'ENABLE_LANTERN'"
check "moav regenerate-users hands the Lantern settings to the container" \
    sh -c "grep -qF '/app/lib/lantern.sh' '$ROOT/lib/users.sh' && grep -q 'LANTERN_PROTOCOLS' '$ROOT/lib/users.sh' && grep -q 'PORT_LANTERN_ALGENEVA' '$ROOT/lib/users.sh'"
check "a batch revoke and a regenerate restart lantern-box (it has no reload)" \
    sh -c "[ \"\$(grep -c 'lantern_restart_if_serving' '$ROOT/lib/users.sh')\" -ge 4 ]"
bootstrap_env="$(awk '$0 == "  bootstrap:" {b = 1; next} b && /^  [a-zA-Z0-9_-]+:$/ {exit} b' "$ROOT/docker-compose.yml")"
missing=""
for name in ENABLE_LANTERN LANTERN_PROTOCOLS LANTERN_MASQUERADE_HOST LANTERN_ALGENEVA_STRATEGY \
            PORT_LANTERN PORT_LANTERN_SAMIZDAT PORT_LANTERN_REFLEX PORT_LANTERN_HYSTERIA2 PORT_LANTERN_ALGENEVA; do
    grep -qE "^ +(- )?${name}[=:]" <<<"$bootstrap_env" || missing="$missing $name"
done
[ -z "$missing" ] && ok "the bootstrap container gets every Lantern setting the bundle depends on" \
    || bad "docker-compose.yml does not pass to bootstrap:$missing"
check "donate mode never donates Lantern" \
    sh -c "sed -n '/^apply_donate_mode() {/,/^}/p' '$ROOT/scripts/lib/common.sh' | grep -q 'ENABLE_LANTERN=false'"
for f in users.json config.json keys.env; do
    git -C "$ROOT" check-ignore -q "configs/lantern/$f" && ok "configs/lantern/$f is not tracked by git" \
        || bad "configs/lantern/$f is not gitignored (it holds credentials)"
done
check "uninstall --wipe removes the roster" sh -c "grep 'for _lantern_file in' '$ROOT/lib/install.sh' | grep -qw users.json"
check ".env.example documents LANTERN_ALGENEVA_STRATEGY" grep -qE '^#? ?LANTERN_ALGENEVA_STRATEGY=' "$ROOT/.env.example"
# The e2e gate. `moav test` runs in the client image, so that image carries the
# same pinned lantern-box as the server; e2e.yml turns the bearer on, requires
# all five protocols live and then a revoke; none of it changes the default.
CLIENT_TEST="$ROOT/tests/client-test.sh"
CLIENT_DOCKERFILE="$ROOT/dockerfiles/Dockerfile.client"
E2E="$ROOT/.github/workflows/e2e.yml"
RESULT_NAMES="lantern lantern-shadowsocks lantern-samizdat lantern-reflex lantern-hysteria2 lantern-algeneva"
check "moav test runs the Lantern test" \
    sh -c "grep -q '^test_lantern() {' '$CLIENT_TEST' && grep -qx '    test_lantern' '$CLIENT_TEST'"
[ "$(grep -c "for protocol in .* $RESULT_NAMES readme; do" "$CLIENT_TEST")" = 2 ] \
    && ok "moav test reports the group and the five protocols, as JSON and as text" \
    || bad "client-test.sh's output loops do not list: $RESULT_NAMES"
check "moav test tells the Lantern test whether the bearer is enabled" \
    sh -c "sed -n '/^cmd_test() {/,/^}/p' '$ROOT/lib/menu.sh' | grep -qF -- '-e \"ENABLE_LANTERN=\${enable_lantern:-false}\"'"
check "the client image fetches lantern-box through fetch-verified.sh with lantern-box.sha256" \
    sh -c "grep -q 'source=dockerfiles/checksums/lantern-box.sha256' '$CLIENT_DOCKERFILE' \
        && grep -q 'fetch-verified.sh fetch /pins/lantern-box.sha256' '$CLIENT_DOCKERFILE' \
        && grep -qF 'lantern-box/releases/download/v\${LANTERN_VERSION}/lantern-box_\${LANTERN_VERSION}_linux_\${ARCH}.tar.gz' '$CLIENT_DOCKERFILE'"
grep -qxF "ARG LANTERN_VERSION=$(get_env_val LANTERN_VERSION "$ROOT/.env.example")" "$CLIENT_DOCKERFILE" \
    && ok "the client image defaults to the lantern-box version .env.example pins" \
    || bad "Dockerfile.client's ARG LANTERN_VERSION differs from .env.example"
awk '$0 == "  client:" {c = 1; next} c && /^  [a-zA-Z0-9_-]+:$/ {exit} c' "$ROOT/docker-compose.yml" \
    | grep -qF 'LANTERN_VERSION: ${LANTERN_VERSION:-' \
    && ok "compose builds the client image with LANTERN_VERSION" || bad "docker-compose.yml does not pass LANTERN_VERSION to the client build"
[ "$(grep -cF 'sed -i "s|^ENABLE_LANTERN=.*|ENABLE_LANTERN=true|" .env' "$E2E")" = 2 ] \
    && ok "e2e.yml enables Lantern in the main .env and in the domainless pass" \
    || bad "e2e.yml does not set ENABLE_LANTERN=true in both of its .env preparations"
# e2e.yml writes the value quoted, so a multi-protocol .env survives `source` (#400).
[ "$(grep -cF 'sed -i "s|^LANTERN_PROTOCOLS=.*|LANTERN_PROTOCOLS=\"'"$PROTOCOLS"'\"|" .env' "$E2E")" = 2 ] \
    && [ "$(grep -cF "grep -qx 'LANTERN_PROTOCOLS=\"$PROTOCOLS\"' .env" "$E2E")" = 2 ] \
    && ok "e2e.yml names all five protocols in LANTERN_PROTOCOLS, in both .env preparations (algeneva is not in the default set)" \
    || bad "e2e.yml does not set LANTERN_PROTOCOLS to all five in both of its .env preparations: the gate would lose algeneva"
grep -qxF 'LANTERN_PROTOCOLS=' "$ROOT/.env.example" \
    && ok ".env.example ships LANTERN_PROTOCOLS empty (the default set) on a line e2e.yml can rewrite" \
    || bad ".env.example has no empty LANTERN_PROTOCOLS= line"
check "e2e.yml requires all five protocols live, in the main pass and the domainless pass" \
    sh -c "grep -qF 'e2e-lantern-assert.sh pass e2e-results.json' '$E2E' && grep -qF 'e2e-lantern-assert.sh pass e2e-domainless.json' '$E2E'"
check "e2e.yml revokes a working user and requires all five to refuse them, with an unrevoked user as control" \
    sh -c "grep -qF 'e2e-lantern-assert.sh pass e2e-lantern-before.json' '$E2E' \
        && grep -qF 'e2e-lantern-assert.sh refused e2e-lantern-revoked.json' '$E2E' \
        && grep -qF 'e2e-lantern-assert.sh pass e2e-lantern-control.json' '$E2E'"
check "the e2e runner keeps access to configs/lantern across lantern-box restarts (ACL, owner stays root)" \
    sh -c "grep -q '^root_read=(.*configs/lantern' '$ROOT/tests/e2e-runner-access.sh' && grep -qF '! -path configs/lantern' '$ROOT/tests/e2e-runner-access.sh'"
check "Lantern stays off by default (.env.example)" grep -qx 'ENABLE_LANTERN=false' "$ROOT/.env.example"
# Nothing in the library, or in the scripts that call it, may print a secret.
leaks="$(grep -nE '^[[:space:]]*(echo|printf|log_[a-z]+|_lantern_(err|warn)) .*\$\{?(LANTERN_U_|LANTERN_MASTER_KEY|LANTERN_SS_PSK|LANTERN_SS_USER_PSK|LANTERN_SAMIZDAT_PRIVATE_KEY|LANTERN_SAMIZDAT_SHORT_ID|LANTERN_PASSWORD|LANTERN_REFLEX_TOKEN)' \
    "$LIB" "$ROOT/scripts/generate-user.sh" "$ROOT/scripts/user-add.sh" "$ROOT/scripts/user-revoke.sh" "$ROOT/scripts/bootstrap.sh" \
    | grep -vE "printf '%s' \"\\\$LANTERN_MASTER_KEY\" \| keys_derive_hex|>> \"\\\$file\"" || true)"
[ -z "$leaks" ] && ok "no script prints a Lantern key or credential" || { bad "a secret is printed:"; sed 's/^/        /' <<<"$leaks"; }
grep -nE -- '--arg(json)? +[a-z_]+ +"\$\{?(LANTERN_U_|LANTERN_MASTER_KEY|LANTERN_SS_|LANTERN_PASSWORD|LANTERN_SAMIZDAT_|LANTERN_REFLEX_TOKEN)' "$LIB" >/dev/null \
    && bad "a credential is passed to jq on its command line (visible in ps)" || ok "credentials reach jq through the environment, never argv"

# --- 2. derivation ---------------------------------------------------------------------
# RFC 4231 test case 1: HMAC-SHA256(0x0b * 20, "Hi There").
got="$(printf '%s' '0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b0b' | keys_derive_hex 'Hi There')"
[ "$got" = 'b0344c61d8db38535ca8afceaf0bf12b881dc200c9833da726e9376c2e32cff7' ] \
    && ok "keys_derive_hex is HMAC-SHA256 (RFC 4231 case 1)" || bad "keys_derive_hex: '$got'"
printf 'not-hex' | keys_derive_hex x >/dev/null 2>&1 && bad "keys_derive_hex accepts a key that is not hex" || ok "keys_derive_hex refuses a key that is not hex"
[ "$(printf '%s' '000102030405060708090a0b0c0d0e0f' | keys_derive_hex a b c | sort -u | wc -l | tr -d ' ')" = 3 ] \
    && ok "keys_derive_hex: one line per label, each label its own value" || bad "keys_derive_hex does not print one distinct line per label"
printf 'aabb' | keys_derive_hex x >/dev/null 2>&1 && bad "keys_derive_hex accepts a 2-byte key" || ok "keys_derive_hex refuses a key shorter than 128 bits"

# The Reflex client certificate: Ed25519 from a seed, RFC 8032 test vector 1.
seed='9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60'
cert_json="$(printf '%s' "$seed" | python3 "$ROOT/scripts/lib/lantern_reflex_cert.py")"
jq -r '.cert_pem' <<<"$cert_json" > "$TMP/rc.pem"
jq -r '.key_pem' <<<"$cert_json" > "$TMP/rc.key"
python3 - "$TMP/rc.pem" "$(jq -r '.token' <<<"$cert_json")" <<'PY' && ok "Reflex certificate: the RFC 8032 public key, and the token is SHA-256 of its DER" \
                                                                || bad "the Reflex certificate or its token is wrong"
import base64, hashlib, sys
body = "".join(l for l in open(sys.argv[1]).read().splitlines() if l and not l.startswith("-----"))
der = base64.b64decode(body)
pub = bytes.fromhex("d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a")
sys.exit(0 if hashlib.sha256(der).hexdigest() == sys.argv[2] and pub in der else 1)
PY
[ "$(printf '%s' "$seed" | python3 "$ROOT/scripts/lib/lantern_reflex_cert.py")" = "$cert_json" ] \
    && ok "the same seed gives the same certificate, byte for byte" || bad "the Reflex certificate is not deterministic"
printf 'short' | python3 "$ROOT/scripts/lib/lantern_reflex_cert.py" >/dev/null 2>&1 \
    && bad "the certificate helper accepts a malformed seed" || ok "the certificate helper refuses a malformed seed"
# Where this openssl knows Ed25519 (LibreSSL before 3.7 does not), it must agree.
if openssl x509 -in "$TMP/rc.pem" -noout -pubkey > "$TMP/rc.pub" 2>/dev/null; then
    [ "$(openssl pkey -in "$TMP/rc.key" -pubout 2>/dev/null)" = "$(cat "$TMP/rc.pub")" ] \
        && openssl verify -CAfile "$TMP/rc.pem" "$TMP/rc.pem" >/dev/null 2>&1 \
        && ok "openssl: the key matches the certificate and the self-signature verifies" \
        || bad "openssl rejects the Reflex certificate or its key"
else
    skip "openssl cross-check of the Ed25519 certificate (this openssl has no Ed25519)"
fi

# --- 3. the roster and the server config -------------------------------------------------
# A config directory as the entrypoint leaves it: keys minted, template rendered.
fn() { sed -n "/^$1() {/,/^}\$/p" "$ENTRY"; }
eval "$(fn render_config)"
render_server() {   # <dir> : render the template into <dir>/config.json and sync the roster
    local dir="$1"
    lantern_ensure_keys "$dir" dl.google.com || return 1
    (
        export LANTERN_LOG_LEVEL=warn LANTERN_MASQUERADE_HOST=dl.google.com \
               PORT_LANTERN PORT_LANTERN_SAMIZDAT PORT_LANTERN_REFLEX PORT_LANTERN_HYSTERIA2 PORT_LANTERN_ALGENEVA \
               LANTERN_SS_PSK LANTERN_SS_USER_PSK LANTERN_SAMIZDAT_PRIVATE_KEY LANTERN_SAMIZDAT_SHORT_ID \
               LANTERN_REFLEX_TOKEN LANTERN_PASSWORD
        export LANTERN_CERT_FILE="$dir/cert.pem" LANTERN_KEY_FILE="$dir/key.pem"
        render_config "$TEMPLATE" "$PROTOCOLS" > "$dir/config.json.new"
    ) || return 1
    cat "$dir/config.json.new" > "$dir/config.json" && rm -f "$dir/config.json.new"
    lantern_config_sync "$dir/config.json" "$dir"
}
# The credential of <user> in each inbound of <config>, as "ss hy2 alg sid token"
# membership flags (1 = present).
served() {   # <config> <user>
    lantern_user_creds "$2" || { echo "underivable"; return; }
    LJ_NAME="$2" LJ_SS="$LANTERN_U_SS_PSK" LJ_HY="$LANTERN_U_HYSTERIA2_PASSWORD" LJ_AL="$LANTERN_U_ALGENEVA_PASSWORD" \
    LJ_SID="$LANTERN_U_SAMIZDAT_SHORT_ID" LJ_TOK="$LANTERN_U_REFLEX_TOKEN" jq -r '
        def flag: if . then "1" else "0" end;
        [ (.inbounds[] | select(.tag == "shadowsocks-in") | any(.users[]; .name == env.LJ_NAME and .password == env.LJ_SS) | flag),
          (.inbounds[] | select(.tag == "hysteria2-in")   | any(.users[]; .name == env.LJ_NAME and .password == env.LJ_HY) | flag),
          (.inbounds[] | select(.tag == "algeneva-in")    | any(.users[]; .username == env.LJ_NAME and .password == env.LJ_AL) | flag),
          (.inbounds[] | select(.tag == "samizdat-in")    | any(.short_ids[]; . == env.LJ_SID) | flag),
          (.inbounds[] | select(.tag == "reflex-in")      | any(.auth_tokens[]; . == env.LJ_TOK) | flag)
        ] | join(" ")' "$1"
}
# How many credentials each inbound holds, in template order.
counts() { jq -c '[.inbounds[] | (.users // .short_ids // .auth_tokens) | length]' "$1"; }

D="$TMP/cfg"; mkdir -p "$D"
export LANTERN_CONFIG_DIR="$D" SERVER_IP=203.0.113.9
unset LANTERN_MASQUERADE_HOST LANTERN_ALGENEVA_STRATEGY SERVER_IPV6 REALITY_TARGET
# All five, by name: ALGeneva is not in the default set (asserted in section 4
# and at the end of section 7), and this suite covers every protocol the
# bearer can serve.
export LANTERN_PROTOCOLS="$PROTOCOLS"
PORT_LANTERN=8446 PORT_LANTERN_SAMIZDAT=8447 PORT_LANTERN_REFLEX=8448 PORT_LANTERN_HYSTERIA2=8449 PORT_LANTERN_ALGENEVA=8450
export LANTERN_MASQUERADE_HOST=dl.google.com

render_server "$D" && ok "a fresh config directory: keys minted, template rendered" || bad "could not render the server config"
[[ "$(grep -c '^LANTERN_MASTER_KEY=[0-9a-f]\{64\}$' "$D/keys.env")" = 1 ]] \
    && ok "a 256-bit master key is minted into keys.env" || bad "keys.env has no master key"
[ "$(counts "$D/config.json")" = '[1,1,1,1,1]' ] \
    && [ "$(jq -c '[.inbounds[] | select(.users) | .users[0] | (.name // .username)] | unique' "$D/config.json")" = '["moav.bootstrap"]' ] \
    && ok "zero users: every inbound carries the bootstrap credential and nothing else" \
    || bad "zero-user config: $(counts "$D/config.json")"
[[ "$LANTERN_BOOTSTRAP_USER" =~ ^[a-zA-Z0-9_-]+$ ]] && bad "the bootstrap name is a valid MoaV user name: a user could take it" \
    || ok "the bootstrap name is outside the MoaV user-name alphabet"

add_out="$( { lantern_add_user alice && lantern_add_user bob; } 2>&1 )" && ok "lantern_add_user: two users added" || bad "lantern_add_user failed: $add_out"
[ "$(lantern_list_users | tr '\n' ' ')" = "alice bob " ] && ok "both are in the roster" || bad "roster: $(lantern_list_users | tr '\n' ' ')"
[ "$(served "$D/config.json" alice)" = "1 1 1 1 1" ] && ok "add: alice's credential is in all five inbounds" \
    || bad "alice in [shadowsocks hysteria2 algeneva samizdat reflex] = $(served "$D/config.json" alice)"
[ "$(served "$D/config.json" bob)" = "1 1 1 1 1" ] && ok "add: bob's credential is in all five inbounds" \
    || bad "bob in [shadowsocks hysteria2 algeneva samizdat reflex] = $(served "$D/config.json" bob)"
[ "$(counts "$D/config.json")" = '[3,3,3,3,3]' ] && ok "the bootstrap credential stays beside the users" || bad "after two adds: $(counts "$D/config.json")"

lantern_user_creds alice
a_all="$LANTERN_U_SS_PSK $LANTERN_U_HYSTERIA2_PASSWORD $LANTERN_U_ALGENEVA_PASSWORD $LANTERN_U_SAMIZDAT_SHORT_ID $LANTERN_U_REFLEX_TOKEN"
[[ "$LANTERN_U_SS_PSK" =~ ^[A-Za-z0-9+/]{22}==$ && "$LANTERN_U_HYSTERIA2_PASSWORD" =~ ^[0-9a-f]{48}$ \
    && "$LANTERN_U_ALGENEVA_PASSWORD" =~ ^[0-9a-f]{48}$ && "$LANTERN_U_SAMIZDAT_SHORT_ID" =~ ^[0-9a-f]{16}$ \
    && "$LANTERN_U_REFLEX_TOKEN" =~ ^[0-9a-f]{64}$ ]] \
    && ok "credential shapes: 16-byte SS key, 24-byte passwords, 8-byte short ID, SHA-256 token" || bad "a derived credential has the wrong shape"
[ "$LANTERN_U_HYSTERIA2_PASSWORD" != "$LANTERN_U_ALGENEVA_PASSWORD" ] \
    && ok "ALGeneva has a password of its own (it travels in clear HTTP)" || bad "ALGeneva reuses the Hysteria2 password"
lantern_user_creds bob
b_all="$LANTERN_U_SS_PSK $LANTERN_U_HYSTERIA2_PASSWORD $LANTERN_U_ALGENEVA_PASSWORD $LANTERN_U_SAMIZDAT_SHORT_ID $LANTERN_U_REFLEX_TOKEN"
distinct=1
for i in 1 2 3 4 5; do [ "$(cut -d' ' -f$i <<<"$a_all")" != "$(cut -d' ' -f$i <<<"$b_all")" ] || distinct=0; done
[ "$distinct" = 1 ] && ok "two users share no credential" || bad "alice and bob share a credential"

# Deterministic: same master key + same name = same credentials, in a new
# process, after the roster is lost, and whatever order users were added in.
fresh="$(LANTERN_CONFIG_DIR="$D" bash -c 'source "$1/scripts/lib/keys.sh"; source "$1/scripts/lib/lantern.sh"; lantern_load_keys && lantern_user_creds alice \
    && echo "$LANTERN_U_SS_PSK $LANTERN_U_HYSTERIA2_PASSWORD $LANTERN_U_ALGENEVA_PASSWORD $LANTERN_U_SAMIZDAT_SHORT_ID $LANTERN_U_REFLEX_TOKEN"' _ "$ROOT")"
[ "$fresh" = "$a_all" ] && ok "regen: a new process derives the same five credentials" || bad "credentials differ between processes"
cp "$D/users.json" "$TMP/roster.before"; cp "$D/config.json" "$TMP/config.before"
lantern_add_user alice >/dev/null 2>&1
cmp -s "$D/users.json" "$TMP/roster.before" && cmp -s "$D/config.json" "$TMP/config.before" \
    && ok "adding a user twice changes nothing (idempotent)" || bad "a second add changed the roster or the config"
echo '{}' > "$D/users.json"
lantern_add_user bob >/dev/null 2>&1; lantern_add_user alice >/dev/null 2>&1
cmp -s "$D/users.json" "$TMP/roster.before" && cmp -s "$D/config.json" "$TMP/config.before" \
    && ok "regen: a lost roster is rebuilt identically from the names alone, in any order" || bad "the rebuilt roster or config differs"
jq -e 'all(.[]; keys == ["algeneva","hysteria2","reflex","samizdat","shadowsocks"])' "$D/users.json" >/dev/null \
    && ! grep -q 'PRIVATE KEY' "$D/users.json" \
    && ok "the roster holds the server-side half only (no client key)" || bad "the roster holds more than the server-side credentials"
other="$( mkdir -p "$TMP/other"; LANTERN_CONFIG_DIR="$TMP/other"; lantern_ensure_keys "$TMP/other" dl.google.com >/dev/null 2>&1
          lantern_user_creds alice && echo "$LANTERN_U_SS_PSK $LANTERN_U_REFLEX_TOKEN" )"
[ -n "$other" ] && [ "$other" != "$(cut -d' ' -f1,5 <<<"$a_all")" ] \
    && ok "another server (another master key) gives the same name different credentials" || bad "credentials do not depend on the master key"
lantern_load_keys "$D"; lantern_ensure_keys "$D" >/dev/null 2>&1

# Names that are not MoaV user names are refused, and nothing is written.
refused=1
for name in "" "moav.bootstrap" "a b" 'x";y' '../etc' 'é'; do
    lantern_add_user "$name" >/dev/null 2>&1 && refused=0
done
[ "$refused" = 1 ] && cmp -s "$D/users.json" "$TMP/roster.before" \
    && ok "a name outside [A-Za-z0-9_-] is refused and the roster is untouched" || bad "an invalid user name was provisioned"

# Nothing a provisioning call prints may be a secret.
master="$(sed -n 's/^LANTERN_MASTER_KEY=//p' "$D/keys.env")"
noisy="$( { lantern_add_user carol; lantern_remove_user carol; lantern_client_config alice >/dev/null; lantern_add_user 'bad name'; } 2>&1 )"
leak=0
for secret in $a_all "$master" "$LANTERN_PASSWORD" "$LANTERN_SAMIZDAT_SHORT_ID" "$LANTERN_SAMIZDAT_PRIVATE_KEY"; do
    grep -qF -- "$secret" <<<"$noisy" && leak=1
done
[ "$leak" = 0 ] && ok "add, revoke and render print no key or credential" || bad "a provisioning call printed a secret"

# Files: nothing for 'other'; the roster and config writable by the admin group.
[ "$(mode_of "$D/users.json")" = 660 ] && [ "$(mode_of "$D/config.json")" = 660 ] && [ "$(mode_of "$D/keys.env")" = 640 ] \
    && [ "$(mode_of "$D/key.pem")" = 640 ] \
    && ok "modes: keys 640, roster and config 660, nothing for others" \
    || bad "modes: users.json $(mode_of "$D/users.json") config.json $(mode_of "$D/config.json") keys.env $(mode_of "$D/keys.env") key.pem $(mode_of "$D/key.pem")"

# Revoke.
lantern_remove_user alice >/dev/null 2>&1 && ok "lantern_remove_user: alice revoked" || bad "lantern_remove_user failed"
[ "$(served "$D/config.json" alice)" = "0 0 0 0 0" ] && ok "revoke: alice's credential is gone from all five inbounds" \
    || bad "alice still in [shadowsocks hysteria2 algeneva samizdat reflex] = $(served "$D/config.json" alice)"
[ "$(served "$D/config.json" bob)" = "1 1 1 1 1" ] && [ "$(counts "$D/config.json")" = '[2,2,2,2,2]' ] \
    && ok "revoke: bob and the bootstrap credential are untouched" || bad "revoking alice disturbed another credential: $(counts "$D/config.json")"
lantern_user_exists alice && bad "alice is still in the roster" || ok "revoke: alice is out of the roster"
lantern_remove_user alice >/dev/null 2>&1 && bad "revoking a user who is not there reports success" || ok "revoking an unknown user returns non-zero"
lantern_remove_user bob >/dev/null 2>&1
[ "$(counts "$D/config.json")" = '[1,1,1,1,1]' ] && ok "revoking the last user leaves the bootstrap credential (never an empty inbound)" \
    || bad "after the last revoke: $(counts "$D/config.json")"

# Revoke-by-regen: a rebuild from the user store drops whoever is gone from it.
lantern_add_user alice >/dev/null 2>&1; lantern_add_user bob >/dev/null 2>&1
mkdir -p "$TMP/state/users/bob" "$TMP/empty-store"; : > "$TMP/state/users/bob/credentials.env"
lantern_prune_users "$TMP/empty-store" >/dev/null 2>&1
[ "$(lantern_list_users | tr '\n' ' ')" = "alice bob " ] && ok "prune: an empty user store is not read as 'revoke everyone'" || bad "an empty store wiped the roster"
lantern_prune_users "$TMP/state/users" >/dev/null 2>&1
[ "$(lantern_list_users | tr '\n' ' ')" = "bob " ] && [ "$(served "$D/config.json" alice)" = "0 0 0 0 0" ] \
    && ok "prune: a user gone from the store is revoked from all five inbounds" || bad "prune kept a user that is not in the store"

# A damaged roster never becomes an empty or open credential.
lantern_user_creds bob
LJ_SS="$LANTERN_U_SS_PSK" jq '. + {
    "empty": {shadowsocks: "", hysteria2: "", algeneva: "", samizdat: "", reflex: ""},
    "short": {shadowsocks: env.LJ_SS, hysteria2: "abc", algeneva: "abc", samizdat: "12", reflex: "34"},
    "notobj": "x",
    "bad name": {shadowsocks: env.LJ_SS, hysteria2: ("a" * 48), algeneva: ("b" * 48), samizdat: ("c" * 16), reflex: ("d" * 64)}
}' "$D/users.json" > "$TMP/damaged.json"
cat "$TMP/damaged.json" > "$D/users.json"
lantern_config_sync "$D/config.json" "$D" 2>/dev/null
[ "$(counts "$D/config.json")" = '[2,2,2,2,2]' ] && [ "$(served "$D/config.json" bob)" = "1 1 1 1 1" ] \
    && jq -e '[.inbounds[] | ((.users // [])[] | .password), (.short_ids // [])[], (.auth_tokens // [])[]] | all(length >= 16)' "$D/config.json" >/dev/null \
    && ok "malformed roster entries are left out; the good one is still served" || bad "a malformed roster entry reached the config: $(counts "$D/config.json")"
printf 'not json' > "$D/users.json"
sync_err="$(lantern_config_sync "$D/config.json" "$D" 2>&1)"
[ "$(counts "$D/config.json")" = '[1,1,1,1,1]' ] && grep -q 'regenerate-users' <<<"$sync_err" \
    && ok "an unreadable roster serves the bootstrap credential only, and says how to rebuild" || bad "an unreadable roster: $(counts "$D/config.json") / $sync_err"
( LANTERN_SAMIZDAT_SHORT_ID=""; lantern_config_sync "$D/config.json" "$D" 2>/dev/null ) \
    && bad "the config is rewritten without a bootstrap credential" || ok "no bootstrap credential loaded: the config is not touched"
echo '{}' > "$D/users.json"
lantern_add_user alice >/dev/null 2>&1; lantern_add_user bob >/dev/null 2>&1

# --- 4. the client config ----------------------------------------------------------------
lantern_client_config alice > "$TMP/alice.json" 2>"$TMP/client.err" && jq -e . "$TMP/alice.json" >/dev/null \
    && ok "lantern_client_config renders valid JSON" || bad "lantern_client_config failed: $(cat "$TMP/client.err")"
C="$TMP/alice.json"
[ "$(jq -c '[.outbounds[] | [.type, .tag]]' "$C")" = '[["selector","select"],["urltest","auto"],["shadowsocks","shadowsocks"],["samizdat","samizdat"],["reflex","reflex"],["hysteria2x","hysteria2"],["algeneva","algeneva"],["direct","direct"]]' ] \
    && ok "outbounds: selector, urltest, the five protocols (Hysteria2 as hysteria2x), direct" || bad "outbounds: $(jq -c '[.outbounds[] | [.type, .tag]]' "$C")"
[ "$(jq -r '.outbounds[] | select(.type == "urltest") | .outbounds | join(" ")' "$C")" = "$PROTOCOLS" ] \
    && ok "the urltest group races all five protocols" || bad "urltest outbounds: $(jq -c '.outbounds[] | select(.type == "urltest") | .outbounds' "$C")"
jq -e '.outbounds[] | select(.type == "urltest") | (.url | startswith("https://")) and (.interval | length > 0)' "$C" >/dev/null \
    && ok "the urltest group re-tests on an interval (a blocked protocol is left behind)" || bad "urltest has no url/interval"
[ "$(jq -r '.outbounds[] | select(.type == "selector") | .default + " / " + (.outbounds | join(" "))' "$C")" = "auto / auto $PROTOCOLS" ] \
    && ok "the selector defaults to auto and can pin any one protocol" || bad "selector: $(jq -c '.outbounds[] | select(.type == "selector")' "$C")"
[ "$(jq -r '.route.final' "$C")" = select ] && jq -e '.dns.servers[] | select(.tag == "dns-remote") | .detour == "select"' "$C" >/dev/null \
    && ok "traffic and DNS both leave through the group" || bad "route.final or the DNS detour bypasses the group"
[ "$(jq -c '[.inbounds[] | [.type, .listen, .listen_port]]' "$C")" = '[["mixed","127.0.0.1",1080]]' ] \
    && ok "one local SOCKS5/HTTP proxy, on loopback only" || bad "client inbounds: $(jq -c '.inbounds' "$C")"
jq -e 'has("experimental") | not' "$C" >/dev/null && ok "no control API is opened on the client" || bad "the client config opens an experimental API"
[ "$(jq -c '[.outbounds[] | select(.server) | [.tag, .server, .server_port]]' "$C")" \
    = '[["shadowsocks","203.0.113.9",8446],["samizdat","203.0.113.9",8447],["reflex","203.0.113.9",8448],["hysteria2","203.0.113.9",8449],["algeneva","203.0.113.9",8450]]' ] \
    && ok "every outbound points at the server address and its own port" || bad "servers: $(jq -c '[.outbounds[] | select(.server) | [.tag, .server, .server_port]]' "$C")"

# It carries alice's credentials, which the server serves...
lantern_user_creds alice
ss_pass="$(jq -r '.outbounds[] | select(.tag == "shadowsocks") | .password' "$C")"
[ "$ss_pass" = "$(sed -n 's/^LANTERN_SS_PSK=//p' "$D/keys.env"):$LANTERN_U_SS_PSK" ] \
    && [ "$(jq -r '.outbounds[] | select(.tag == "hysteria2") | .password' "$C")" = "$LANTERN_U_HYSTERIA2_PASSWORD" ] \
    && [ "$(jq -r '.outbounds[] | select(.tag == "algeneva") | .username + ":" + .password' "$C")" = "alice:$LANTERN_U_ALGENEVA_PASSWORD" ] \
    && [ "$(jq -r '.outbounds[] | select(.tag == "samizdat") | .short_id' "$C")" = "$LANTERN_U_SAMIZDAT_SHORT_ID" ] \
    && ok "the client's Shadowsocks, Hysteria2, ALGeneva and Samizdat credentials are the ones the server holds" \
    || bad "a client credential differs from the derived one"
jq -r '.outbounds[] | select(.tag == "reflex") | .cert_pem' "$C" > "$TMP/alice-reflex.pem"
python3 - "$TMP/alice-reflex.pem" "$LANTERN_U_REFLEX_TOKEN" <<'PY' && ok "the client's Reflex certificate hashes to the token the server holds" \
                                                                  || bad "the Reflex certificate in the bundle does not match the server's token"
import base64, hashlib, sys
body = "".join(l for l in open(sys.argv[1]).read().splitlines() if l and not l.startswith("-----"))
sys.exit(0 if hashlib.sha256(base64.b64decode(body)).hexdigest() == sys.argv[2] else 1)
PY
[ "$(jq -r '.outbounds[] | select(.tag == "samizdat") | .public_key' "$C")" = "$(sed -n 's/^LANTERN_SAMIZDAT_PUBLIC_KEY=//p' "$D/keys.env")" ] \
    && [ "$(jq -r '.outbounds[] | select(.tag == "samizdat") | .cert_spki_sha256' "$C")" = "$(lantern_cert_spki "$D/cert.pem")" ] \
    && [ "$(jq -r '.outbounds[] | select(.tag == "hysteria2") | .tls.certificate_public_key_sha256[0]' "$C")" = "$(_lantern_hex_to_b64 "$(lantern_cert_spki "$D/cert.pem")")" ] \
    && jq -e '[.outbounds[] | .. | objects | select(has("insecure"))] | length == 0' "$C" >/dev/null \
    && ok "the self-signed server certificate is pinned by its public key (no 'insecure')" || bad "the server certificate is not pinned"
# ...and nothing that is not hers.
foreign=0
lantern_user_creds bob
for secret in "$master" "$LANTERN_PASSWORD" "$LANTERN_SAMIZDAT_SHORT_ID" "$LANTERN_SAMIZDAT_PRIVATE_KEY" "$LANTERN_SS_USER_PSK" "$LANTERN_REFLEX_TOKEN" \
              "$LANTERN_U_SS_PSK" "$LANTERN_U_HYSTERIA2_PASSWORD" "$LANTERN_U_ALGENEVA_PASSWORD" "$LANTERN_U_SAMIZDAT_SHORT_ID" "moav.bootstrap"; do
    grep -qF -- "$secret" "$C" && foreign=1
done
grep -qF "$(sed -n 2p "$D/reflex-client.pem")" "$C" && foreign=1
[ "$foreign" = 0 ] && ok "the bundle holds no bootstrap credential, no server private key, nobody else's credential" \
    || bad "the client config contains a secret that is not this user's"

lantern_client_config alice > "$TMP/alice2.json" 2>/dev/null
cmp -s "$C" "$TMP/alice2.json" && ok "regen: the client config renders byte-identical every time" || bad "two renders of the client config differ"
[ "$(LANTERN_PROTOCOLS="samizdat hysteria2" lantern_client_config alice 2>/dev/null | jq -c '[.outbounds[] | select(.type == "urltest" or .type == "selector") | .outbounds]')" \
    = '[["auto","samizdat","hysteria2"],["samizdat","hysteria2"]]' ] \
    && ok "LANTERN_PROTOCOLS: the client races exactly the protocols the server serves" || bad "the client config ignores LANTERN_PROTOCOLS"
# The default set. ALGeneva has no TLS: the user name, that user's password and
# every destination host cross the network in clear text, and the urltest group
# probes each member on start and on every interval. So an empty
# LANTERN_PROTOCOLS must give exactly the other four, with no ALGeneva
# outbound and no ALGeneva credential in the bundle.
DEFAULT_PROTOCOLS="shadowsocks samizdat reflex hysteria2"
for how in unset empty; do
    (
        if [ "$how" = unset ]; then unset LANTERN_PROTOCOLS; else export LANTERN_PROTOCOLS=""; fi
        lantern_user_creds alice
        [ "$(lantern_protocols)" = "$DEFAULT_PROTOCOLS" ] || exit 1
        lantern_client_config alice > "$TMP/default-$how.json" 2>/dev/null || exit 1
        [ "$(jq -r '.outbounds[] | select(.type == "urltest") | .outbounds | join(" ")' "$TMP/default-$how.json")" = "$DEFAULT_PROTOCOLS" ] || exit 1
        [ "$(jq -r '.outbounds[] | select(.type == "selector") | .outbounds | join(" ")' "$TMP/default-$how.json")" = "auto $DEFAULT_PROTOCOLS" ] || exit 1
        [ "$(jq -c '[.outbounds[] | [.type, .tag]]' "$TMP/default-$how.json")" \
            = '[["selector","select"],["urltest","auto"],["shadowsocks","shadowsocks"],["samizdat","samizdat"],["reflex","reflex"],["hysteria2x","hysteria2"],["direct","direct"]]' ] || exit 1
        ! grep -qi 'algeneva' "$TMP/default-$how.json" || exit 1
        ! grep -qF -- "$LANTERN_U_ALGENEVA_PASSWORD" "$TMP/default-$how.json" || exit 1
    ) && ok "default set (LANTERN_PROTOCOLS $how): the client races exactly '$DEFAULT_PROTOCOLS', no algeneva outbound or credential" \
      || bad "default set (LANTERN_PROTOCOLS $how): the client config is not exactly '$DEFAULT_PROTOCOLS': $(jq -c '[.outbounds[].tag]' "$TMP/default-$how.json" 2>/dev/null)"
done
[ "$(LANTERN_PROTOCOLS="$DEFAULT_PROTOCOLS algeneva" lantern_client_config alice 2>/dev/null | jq -r '.outbounds[] | select(.type == "urltest") | .outbounds | join(" ")')" = "$PROTOCOLS" ] \
    && ok "opt-in: naming algeneva in LANTERN_PROTOCOLS puts it back in the client config" || bad "algeneva cannot be opted into"
[ "$(PORT_LANTERN_REFLEX=9001 lantern_client_config alice 2>/dev/null | jq -r '.outbounds[] | select(.tag == "reflex") | .server_port')" = 9001 ] \
    && ok "PORT_LANTERN_*: the client follows a moved port" || bad "the client config ignores PORT_LANTERN_REFLEX"
[ "$(LANTERN_ALGENEVA_STRATEGY='[HTTP:method:*]-insert{%20:start:value:2}-|' lantern_client_config alice 2>/dev/null | jq -r '.outbounds[] | select(.tag == "algeneva") | .strategy')" \
    = '[HTTP:method:*]-insert{%20:start:value:2}-|' ] \
    && ok "LANTERN_ALGENEVA_STRATEGY overrides the default strategy" || bad "the ALGeneva strategy is not configurable"
( unset SERVER_IP; lantern_client_config alice >/dev/null 2>&1 ) && bad "a client config is rendered with no server address" \
    || ok "no server address: no client config"

# The bundle files.
B="$TMP/bundle"; mkdir -p "$B"
lantern_write_client_bundle "$B" alice && cmp -s "$B/lantern.json" "$C" && [ ! -e "$B/lantern-ipv6.json" ] \
    && ok "bundle: lantern.json, and no IPv6 file on an IPv4-only server" || bad "lantern_write_client_bundle did not write lantern.json"
SERVER_IPV6=2001:db8::9 lantern_write_client_bundle "$B" alice
[ "$(jq -r '[.outbounds[] | select(.server) | .server] | unique | join(",")' "$B/lantern-ipv6.json" 2>/dev/null)" = "2001:db8::9" ] \
    && cmp -s "$B/lantern.json" "$C" && ok "bundle: lantern-ipv6.json points every outbound at the IPv6 address" || bad "the IPv6 client config is wrong"
lantern_write_client_bundle "$B" alice
[ ! -e "$B/lantern-ipv6.json" ] && ok "bundle: a stale IPv6 file is removed once the server has no IPv6" || bad "a stale lantern-ipv6.json is left in the bundle"
[ -z "$(find "$B" -name '*.png' -o -name '*qr*')" ] && ok "bundle: no QR code is written (the config is a file, too large to scan)" || bad "a QR file was written for Lantern"

# The guide tells the user, in English and in Persian, that this needs lantern-box.
guide="$ROOT/templates/client-guide-template.html"
for lang in en fa; do
    section="$(sed -n "/id=\"lantern-$lang\"/,/<!-- Telegram MTProxy -->/p" "$guide")"
    grep -q '{{LANTERN_DISPLAY}}' <<<"$section" && grep -q '{{CONFIG_LANTERN}}' <<<"$section" \
        && grep -q 'lantern-box run --config lantern.json' <<<"$section" && grep -q 'sing-box' <<<"$section" \
        && grep -q 'github.com/getlantern/lantern-box/releases' <<<"$section" && grep -q 'QR' <<<"$section" \
        && ok "guide ($lang): needs a lantern-box client, how to run it, why there is no QR" \
        || bad "the $lang guide section for Lantern is missing or incomplete"
done
grep -q 'فقط با کلاینت lantern-box کار می‌کنه' "$guide" && ok "guide (fa): the lantern-box requirement is stated in Persian" \
    || bad "the Persian section does not state the lantern-box requirement"
# The command a user copies must not phone home. lantern-box fetches GeoIP
# databases from a Lantern-run host on every start unless both URLs are empty,
# and the bundle has no use for them: lantern.json has no geo rule, and no
# database is shipped. So every copy of the run command carries both flags.
geo_cmd='lantern-box run --config lantern.json --geo-city-url "" --geo-isp-url ""'
for doc in "$guide" "$ROOT/README.md"; do
    all="$(grep -oF 'lantern-box run --config lantern.json' "$doc" | wc -l | tr -d ' ')"
    with="$(grep -oF -- "$geo_cmd" "$doc" | wc -l | tr -d ' ')"
    [ "$all" -ge 1 ] && [ "$all" = "$with" ] \
        && ok "${doc##*/}: every lantern-box run command carries --geo-city-url \"\" --geo-isp-url \"\" ($with of $all)" \
        || bad "${doc##*/}: $with of $all lantern-box run commands carry the GeoIP flags"
done
for lang in en fa; do
    section="$(sed -n "/id=\"lantern-$lang\"/,/<!-- Telegram MTProxy -->/p" "$guide")"
    grep -qF -- "$geo_cmd" <<<"$section" && grep -q 'GeoIP' <<<"$section" \
        && ok "guide ($lang): the run command has the GeoIP flags and a note on why" \
        || bad "the $lang guide section does not carry or explain the GeoIP flags"
done
grep -qF -- '--geo-city-url ""' "$ROOT/tests/client-test.sh" && grep -qF -- '--geo-isp-url ""' "$ROOT/tests/client-test.sh" \
    && ok "moav test starts its lantern-box client with the same GeoIP flags" || bad "client-test.sh runs lantern-box without the GeoIP flags"
! grep -qiE 'geoip|geosite|rule_set' "$C" \
    && ok "the client config has no geo rule (nothing is lost by not downloading the databases)" \
    || bad "lantern.json has a geo rule: the documented run command would break it"
[ -z "$(find "$B" -iname '*.mmdb*' -o -iname '*geoip*' -o -iname '*geolite*')" ] \
    && ok "bundle: no GeoIP database is shipped" || bad "a GeoIP database was written into the bundle"

# --- 5. the real lantern-box binary ------------------------------------------------------
ver="$(get_env_val LANTERN_VERSION "$ROOT/.env.example")"
os="$(uname -s | tr '[:upper:]' '[:lower:]')"; arch="$(uname -m)"
case "$arch" in x86_64|amd64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) arch="" ;; esac
case "$os" in linux|darwin) : ;; *) os="" ;; esac
bin=""
if [ -z "$os" ] || [ -z "$arch" ]; then
    skip "lantern-box checks (no release binary for $(uname -s)/$(uname -m))"
else
    asset="lantern-box_${ver}_${os}_${arch}.tar.gz"
    url="https://github.com/getlantern/lantern-box/releases/download/v${ver}/${asset}"
    cache="${LANTERN_BIN_CACHE:-/tmp/lantern-box-bin-cache}"; mkdir -p "$cache"
    bin="$cache/lantern-box-${ver}-${os}-${arch}"
    if [ ! -x "$bin" ]; then
        # Same pinned-sha256 download the Dockerfile uses; 4 = download failed.
        dl="$(mktemp -d)"; rc=4
        for _ in 1 2 3; do
            sh "$ROOT/dockerfiles/fetch-verified.sh" fetch "$SUMS" "$ver" "$url" "$dl/lantern-box.tar.gz" >"$dl/fetch.log" 2>&1; rc=$?
            [ "$rc" -eq 4 ] || break
            sleep 2
        done
        if [ "$rc" -eq 0 ] && grep -q 'MOAV-CHECKSUM-UNPINNED' "$dl/fetch.log"; then
            bad "no sha256 pin for $asset: the test binary would run unverified"; bin=""
        elif [ "$rc" -eq 0 ]; then
            tar -xzf "$dl/lantern-box.tar.gz" -C "$dl" lantern-box && cp "$dl/lantern-box" "$bin" && chmod +x "$bin"
        elif [ "$rc" -eq 4 ] && [ -z "${CI:-}" ]; then
            skip "lantern-box checks (no network to fetch $asset; everything above still ran)"; bin=""
        elif [ "$rc" -eq 4 ]; then
            bad "could not download $url"; bin=""
        else
            bad "lantern-box $ver tarball failed its pinned sha256 check"; bin=""
        fi
        rm -rf "$dl"
    fi
fi

if [ -n "$bin" ] && [ -x "$bin" ]; then
    # lantern-box keeps a crash.log beside the config: give every run its own directory.
    lb_check() {   # <config> ; output in $TMP/check.err
        local dir; dir="$(mktemp -d "$TMP/check.XXXXXX")"
        cp "$1" "$dir/config.json"
        ( cd "$dir" && "$bin" check --config "$dir/config.json" ) >"$TMP/check.err" 2>&1
    }
    lb_check_server() {   # `check` binds listeners: use ephemeral loopback ports
        jq '.inbounds |= map(.listen = "127.0.0.1" | .listen_port = 0)' "$1" > "$TMP/server-check.json"
        lb_check "$TMP/server-check.json"
    }
    lb_check "$C" && ok "lantern-box $ver check accepts the all-in-one client config (urltest + selector + five outbounds)" \
        || { bad "lantern-box check rejects the client config:"; sed 's/^/        /' "$TMP/check.err"; }
    SERVER_IPV6=2001:db8::9 lantern_write_client_bundle "$B" alice
    lb_check "$B/lantern-ipv6.json" && ok "lantern-box check accepts the IPv6 client config" \
        || { bad "lantern-box check rejects the IPv6 client config:"; sed 's/^/        /' "$TMP/check.err"; }
    for p in $PROTOCOLS; do
        LANTERN_PROTOCOLS="$p" lantern_client_config alice > "$TMP/one.json" 2>/dev/null && lb_check "$TMP/one.json" \
            && ok "lantern-box check accepts a client config with $p alone" \
            || { bad "lantern-box check rejects the $p-only client config:"; sed 's/^/        /' "$TMP/check.err"; }
    done
    # The gate must be able to fail.
    jq '(.outbounds[] | select(.tag == "samizdat") | .public_key) = "not-a-key"' "$C" > "$TMP/badclient.json"
    lb_check "$TMP/badclient.json" && bad "lantern-box check accepts a malformed Samizdat public key" \
        || ok "lantern-box check rejects a client config with a malformed key"
    jq '(.outbounds[] | select(.tag == "reflex") | .bogus_field) = true' "$C" > "$TMP/badfield.json"
    lb_check "$TMP/badfield.json" && bad "lantern-box check accepts an unknown outbound field" \
        || ok "lantern-box check rejects a client config with an unknown field"
    lb_check_server "$D/config.json" && ok "lantern-box check accepts the server config with users provisioned" \
        || { bad "lantern-box check rejects the server config with users:"; sed 's/^/        /' "$TMP/check.err"; }

    # --- 6. it works: real traffic, per protocol, per user --------------------------------
    # A lantern-box server on loopback with the provisioned config, a lantern-box
    # client per user, and a local web server as the destination.
    free_ports() {   # <n>
        python3 -c '
import socket, sys
socks = [socket.socket() for _ in range(int(sys.argv[1]))]
for s in socks: s.bind(("127.0.0.1", 0))
print(" ".join(str(s.getsockname()[1]) for s in socks))' "$1"
    }
    read -r P_SS P_SAM P_REF P_HY2 P_ALG P_WWW P_C1 P_C2 P_C3 P_C4 P_C5 P_C6 <<<"$(free_ports 12)"
    L="$TMP/live"; mkdir -p "$L/www" "$L/server" "$L/client"
    echo "moav-lantern-ok" > "$L/www/index.html"
    ( cd "$L/www" && exec python3 -m http.server "$P_WWW" --bind 127.0.0.1 >/dev/null 2>&1 ) &
    PIDS="$PIDS $!"
    target="http://127.0.0.1:$P_WWW/index.html"

    SERVER_PID=""
    start_server() {   # serve $D/config.json on the test ports
        [ -n "$SERVER_PID" ] && { kill "$SERVER_PID" 2>/dev/null; wait "$SERVER_PID" 2>/dev/null; }
        jq --argjson ss "$P_SS" --argjson sam "$P_SAM" --argjson ref "$P_REF" --argjson hy "$P_HY2" --argjson alg "$P_ALG" '
            {"shadowsocks-in": $ss, "samizdat-in": $sam, "reflex-in": $ref, "hysteria2-in": $hy, "algeneva-in": $alg} as $ports
            | .inbounds |= map(.listen = "127.0.0.1" | .listen_port = $ports[.tag])' "$D/config.json" > "$L/server/config.json"
        ( cd "$L/server" && exec "$bin" run --config "$L/server/config.json" --geo-city-url "" --geo-isp-url "" >"$L/server.log" 2>&1 ) &
        SERVER_PID=$!; PIDS="$PIDS $SERVER_PID"
        local i
        for i in $(seq 1 50); do
            (exec 3<>"/dev/tcp/127.0.0.1/$P_ALG") 2>/dev/null && (exec 3<>"/dev/tcp/127.0.0.1/$P_REF") 2>/dev/null && return 0
            kill -0 "$SERVER_PID" 2>/dev/null || return 1
            sleep 0.2
        done
        return 1
    }
    # A user's client: the bundle's own outbounds, each behind a local proxy of
    # its own, so every protocol is exercised (the group would use just one).
    # The destination is on loopback, so the bundle's "private addresses go
    # direct" rule is dropped for the test.
    CLIENT_PID=""
    start_client() {   # <bundle config>
        [ -n "$CLIENT_PID" ] && { kill "$CLIENT_PID" 2>/dev/null; wait "$CLIENT_PID" 2>/dev/null; }
        jq --argjson c1 "$P_C1" --argjson c2 "$P_C2" --argjson c3 "$P_C3" --argjson c4 "$P_C4" --argjson c5 "$P_C5" --argjson c6 "$P_C6" \
           --argjson ss "$P_SS" --argjson sam "$P_SAM" --argjson ref "$P_REF" --argjson hy "$P_HY2" --argjson alg "$P_ALG" '
            {shadowsocks: $c1, samizdat: $c2, reflex: $c3, hysteria2: $c4, algeneva: $c5} as $local
            | {shadowsocks: $ss, samizdat: $sam, reflex: $ref, hysteria2: $hy, algeneva: $alg} as $remote
            | .outbounds |= map(if .server then .server = "127.0.0.1" | .server_port = $remote[.tag] else . end)
            | .inbounds = ([{type: "mixed", tag: "group-in", listen: "127.0.0.1", listen_port: $c6}]
                           + [$local | to_entries[] | {type: "mixed", tag: (.key + "-in"), listen: "127.0.0.1", listen_port: .value}])
            | .route.rules = ([.route.rules[] | select(has("ip_is_private") | not)]
                              + [$local | keys[] | {inbound: [. + "-in"], outbound: .}])' "$1" > "$L/client/config.json"
        ( cd "$L/client" && exec "$bin" run --config "$L/client/config.json" --geo-city-url "" --geo-isp-url "" >"$L/client.log" 2>&1 ) &
        CLIENT_PID=$!; PIDS="$PIDS $CLIENT_PID"
        local i
        for i in $(seq 1 50); do
            (exec 3<>"/dev/tcp/127.0.0.1/$P_C6") 2>/dev/null && return 0
            kill -0 "$CLIENT_PID" 2>/dev/null || return 1
            sleep 0.2
        done
        return 1
    }
    local_port() { case "$1" in shadowsocks) echo "$P_C1" ;; samizdat) echo "$P_C2" ;; reflex) echo "$P_C3" ;; hysteria2) echo "$P_C4" ;; algeneva) echo "$P_C5" ;; group) echo "$P_C6" ;; esac; }
    fetch() {   # <protocol|group> [timeout] : the page, through that local proxy
        curl -s --max-time "${2:-10}" -x "socks5h://127.0.0.1:$(local_port "$1")" "$target" 2>/dev/null || true
    }
    passes() {   # <protocol|group> : retried, a first dial can race the listener
        local i
        for i in 1 2 3; do
            [ "$(fetch "$1")" = "moav-lantern-ok" ] && return 0
            sleep 1
        done
        return 1
    }

    lantern_client_config alice > "$L/alice.json"; lantern_client_config bob > "$L/bob.json"
    if start_server; then
        ok "live: a lantern-box server starts on the provisioned config"
        if start_client "$L/alice.json"; then
            for p in $PROTOCOLS; do
                passes "$p" && ok "live: alice passes traffic over $p" || bad "live: alice cannot pass traffic over $p"
            done
            passes group && ok "live: alice passes traffic through the selector/urltest group" || bad "live: the group passes no traffic"
        else
            bad "live: the client does not start on alice's bundle: $(tail -3 "$L/client.log")"
        fi

        # Revoke alice the way `moav user revoke` does, restart the server.
        lantern_remove_user alice >/dev/null 2>&1
        if start_server; then
            if start_client "$L/alice.json"; then
                # All five at once: a refused protocol answers nothing until curl gives up.
                fetchers=""
                for p in $PROTOCOLS; do
                    fetch "$p" 6 > "$L/revoked-$p.out" &
                    fetchers="$fetchers $!"
                done
                # shellcheck disable=SC2086  # a list of PIDs
                wait $fetchers 2>/dev/null
                for p in $PROTOCOLS; do
                    [ "$(cat "$L/revoked-$p.out")" = "moav-lantern-ok" ] && bad "live: revoked alice still passes traffic over $p" \
                        || ok "live: revoked alice is refused on $p"
                done
            else
                bad "live: the client does not start on the revoked bundle: $(tail -3 "$L/client.log")"
            fi
            if start_client "$L/bob.json"; then
                for p in $PROTOCOLS; do
                    passes "$p" && ok "live: bob still passes traffic over $p after alice's revoke" || bad "live: bob lost $p when alice was revoked"
                done
            else
                bad "live: the client does not start on bob's bundle: $(tail -3 "$L/client.log")"
            fi
        else
            bad "live: the server does not restart after a revoke: $(tail -3 "$L/server.log")"
        fi
        # Add the same name back: the same credentials, so the old bundle works again.
        lantern_add_user alice >/dev/null 2>&1
        if start_server && start_client "$L/alice.json"; then
            passes samizdat && passes reflex && ok "live: re-adding alice restores her old bundle (same derived credentials)" \
                || bad "live: alice's old bundle does not work after she is added back"
        else
            bad "live: could not restart for the re-add check"
        fi
    else
        bad "live: the lantern-box server does not start: $(tail -3 "$L/server.log")"
    fi
    kill $CLIENT_PID $SERVER_PID 2>/dev/null; wait $CLIENT_PID $SERVER_PID 2>/dev/null
    grep -qF -e "$master" -e "$LANTERN_PASSWORD" "$L/server.log" "$L/client.log" 2>/dev/null \
        && bad "live: lantern-box logged a key" || ok "live: no key in the lantern-box logs"

    # --- 7. the entrypoint renders the roster into what it starts ----------------------------
    # The real entrypoint, start to exec, on a config directory that already has
    # a roster. Only what a container provides is stubbed: the privilege drop
    # (which would exec lantern-box), chown to the moav user, iptables, and the
    # path of the egress library.
    E="$TMP/entry"; mkdir -p "$E/bin" "$E/config" "$E/run"
    ln -s "$bin" "$E/bin/lantern-box"
    printf '#!/bin/sh\necho "$@" > "%s/exec.args"\n' "$E" > "$E/bin/setpriv"
    for stub in chown iptables ip6tables; do printf '#!/bin/sh\nexit 0\n' > "$E/bin/$stub"; done
    chmod +x "$E/bin/setpriv" "$E/bin/chown" "$E/bin/iptables" "$E/bin/ip6tables"
    sed "s|^\\. /egress-isolation\\.sh\$|. \"$ROOT/scripts/lib/egress-isolation.sh\"|" "$ENTRY" > "$E/entrypoint.sh"
    read -r E1 E2 E3 E4 E5 <<<"$(free_ports 5)"
    run_entry() {
        env PATH="$E/bin:$PATH" ENABLE_LANTERN=true EGRESS_ISOLATION=on LANTERN_LIB="$LIB" LANTERN_TEMPLATE="$TEMPLATE" \
            LANTERN_CONFIG_DIR="$E/config" LANTERN_RUNTIME_DIR="$E/run" LANTERN_MASQUERADE_HOST=dl.google.com \
            PORT_LANTERN="$E1" PORT_LANTERN_SAMIZDAT="$E2" PORT_LANTERN_REFLEX="$E3" PORT_LANTERN_HYSTERIA2="$E4" PORT_LANTERN_ALGENEVA="$E5" \
            bash "$E/entrypoint.sh" > "$E/log" 2>&1
    }
    # Users provisioned before the bearer ever started (bootstrap does this).
    ( LANTERN_CONFIG_DIR="$E/config"; lantern_add_user alice && lantern_add_user bob ) >/dev/null 2>&1
    [ ! -e "$E/config/config.json" ] && [ "$(jq -r 'keys | join(" ")' "$E/config/users.json" 2>/dev/null)" = "alice bob" ] \
        && ok "entrypoint: users can be provisioned before the first start (roster only, no config yet)" \
        || bad "provisioning before the first start did not leave a roster"
    rm -f "$E/exec.args"
    if run_entry && [ -s "$E/exec.args" ]; then
        ok "entrypoint: starts on a directory with a roster, validates and reaches exec"
    else
        bad "entrypoint failed with a roster present:"; sed 's/^/        /' "$E/log"
    fi
    in_config() {   # <config> <user> : membership flags, with that directory's keys
        ( LANTERN_CONFIG_DIR="$E/config"; lantern_load_keys "$E/config" && served "$1" "$2" )
    }
    [ "$(in_config "$E/config/config.json" alice)" = "1 1 1 1 1" ] && [ "$(in_config "$E/run/config.json" bob)" = "1 1 1 1 1" ] \
        && [ "$(counts "$E/run/config.json")" = '[3,3,3,3,3]' ] \
        && ok "entrypoint: the roster is in all five inbounds of the config lantern-box runs" \
        || bad "entrypoint: the running config does not carry the roster: $(counts "$E/run/config.json" 2>/dev/null)"
    grep -q '^\[lantern\] Users provisioned: 2$' "$E/log" && ok "entrypoint: logs how many users it serves" || bad "entrypoint does not report the user count"
    e_master="$(sed -n 's/^LANTERN_MASTER_KEY=//p' "$E/config/keys.env")"
    e_leak=0
    for secret in "$e_master" $(jq -r '.[] | .[]' "$E/config/users.json") $(sed -n 's/^LANTERN_[A-Z_]*=//p' "$E/config/keys.env"); do
        grep -qF -- "$secret" "$E/log" && e_leak=1
    done
    [ "$e_leak" = 0 ] && ok "entrypoint: no key and no user credential in its log" || bad "the entrypoint logged a secret"
    # A revoke while it runs is applied by the next start.
    ( LANTERN_CONFIG_DIR="$E/config"; lantern_remove_user alice ) >/dev/null 2>&1
    rm -f "$E/exec.args"
    run_entry && [ -s "$E/exec.args" ] && [ "$(in_config "$E/run/config.json" alice)" = "0 0 0 0 0" ] \
        && [ "$(in_config "$E/run/config.json" bob)" = "1 1 1 1 1" ] && grep -q 'Users provisioned: 1$' "$E/log" \
        && ok "entrypoint: a restart after a revoke serves the remaining user only" || bad "entrypoint: the revoke is not applied on restart"
    [ "$(sed -n 's/^LANTERN_MASTER_KEY=//p' "$E/config/keys.env")" = "$e_master" ] && [ "$(grep -c '^LANTERN_MASTER_KEY=' "$E/config/keys.env")" = 1 ] \
        && ok "entrypoint: a restart never rotates the master key" || bad "the master key changed across a restart"
    # A roster that is not JSON must not stop the bearer or open it.
    printf 'garbage' > "$E/config/users.json"
    rm -f "$E/exec.args"
    run_entry && [ -s "$E/exec.args" ] && [ "$(counts "$E/run/config.json")" = '[1,1,1,1,1]' ] \
        && ok "entrypoint: a corrupt roster still starts, on the bootstrap credential only" || bad "entrypoint: a corrupt roster stops or opens the bearer"
    # The default set, end to end: with LANTERN_PROTOCOLS empty the entrypoint
    # renders, validates and would run exactly the four protocols. There is no
    # ALGeneva inbound to accept a clear-text credential.
    echo '{}' > "$E/config/users.json"
    ( LANTERN_CONFIG_DIR="$E/config"; lantern_add_user carol ) >/dev/null 2>&1
    rm -f "$E/exec.args"
    ( export LANTERN_PROTOCOLS=""; run_entry ) && [ -s "$E/exec.args" ] \
        && [ "$(jq -c '[.inbounds[].tag]' "$E/run/config.json")" = '["shadowsocks-in","samizdat-in","reflex-in","hysteria2-in"]' ] \
        && [ "$(jq -c '[.inbounds[].tag]' "$E/config/config.json")" = '["shadowsocks-in","samizdat-in","reflex-in","hysteria2-in"]' ] \
        && [ "$(counts "$E/run/config.json")" = '[2,2,2,2]' ] \
        && ! grep -qi 'algeneva' "$E/run/config.json" "$E/log" \
        && ok "entrypoint: an empty LANTERN_PROTOCOLS serves exactly shadowsocks samizdat reflex hysteria2 (no algeneva inbound)" \
        || { bad "entrypoint: the default set is not the four protocols: $(jq -c '[.inbounds[].tag]' "$E/run/config.json" 2>/dev/null)"; sed 's/^/        /' "$E/log"; }
    rm -f "$E/exec.args"
    ( export LANTERN_PROTOCOLS="$DEFAULT_PROTOCOLS algeneva"; run_entry ) && [ -s "$E/exec.args" ] \
        && [ "$(jq -c '[.inbounds[].tag]' "$E/run/config.json")" = '["shadowsocks-in","samizdat-in","reflex-in","hysteria2-in","algeneva-in"]' ] \
        && [ "$(in_config "$E/run/config.json" carol)" = "1 1 1 1 1" ] \
        && ok "entrypoint: naming algeneva in LANTERN_PROTOCOLS serves all five again (opt-in)" \
        || bad "entrypoint: algeneva is not served when LANTERN_PROTOCOLS names it"

    # --- 8. `moav test` drives the bundle (tests/client-test.sh) -------------------------------
    # What the e2e workflow gates on, here against the loopback server: the
    # Lantern test of `moav test` on a bundle written the way `moav user add`
    # writes it, and tests/e2e-lantern-assert.sh on its result. client-test.sh
    # keeps its results in associative arrays, so it needs bash 4.
    bash4=""
    for cand in "${BASH:-}" bash /opt/homebrew/bin/bash /usr/local/bin/bash; do
        [ -n "$cand" ] || continue
        if "$cand" -c '[ "${BASH_VERSINFO[0]}" -ge 4 ]' 2>/dev/null; then bash4="$cand"; break; fi
    done
    if [ -z "$bash4" ] && [ -z "${CI:-}" ]; then
        skip "moav test against the loopback server (client-test.sh needs bash 4; this is $BASH_VERSION)"
    elif [ -z "$bash4" ]; then
        bad "no bash 4 to run tests/client-test.sh"
    else
        M="$TMP/moav-test"; mkdir -p "$M"
        ASSERT="$ROOT/tests/e2e-lantern-assert.sh"
        # lantern.json as `moav user add` writes it, for the loopback server. The
        # group tests its members against a public URL: point it at the local
        # page, so the failover check needs no Internet.
        moav_bundle() {   # <user> <dir>
            mkdir -p "$2"
            ( SERVER_IP=127.0.0.1; PORT_LANTERN="$P_SS"; PORT_LANTERN_SAMIZDAT="$P_SAM"; PORT_LANTERN_REFLEX="$P_REF"
              PORT_LANTERN_HYSTERIA2="$P_HY2"; PORT_LANTERN_ALGENEVA="$P_ALG"
              lantern_write_client_bundle "$2" "$1" ) || return 1
            jq --arg url "$target" '(.outbounds[] | select(.type == "urltest") | .url) = $url' "$2/lantern.json" > "$2/lantern.json.new" \
                && mv -f "$2/lantern.json.new" "$2/lantern.json"
        }
        # Run client-test.sh on a bundle directory, verbose; the result document
        # goes to <name>.json and everything it printed to <name>.out.
        moav_test() {   # <bundle dir> <name> [VAR=value ...]
            local dir="$1" name="$2"; shift 2
            env CONFIG_DIR="$dir" JSON_OUTPUT=true VERBOSE=true TEST_URL="$target" TEST_TIMEOUT=4 LANTERN_BOX_BIN="$bin" "$@" \
                "$bash4" "$CLIENT_TEST" > "$M/$name.stdout" 2> "$M/$name.stderr"
            awk '/^{/{p=1} p{print}' "$M/$name.stdout" > "$M/$name.json"
            cat "$M/$name.stdout" "$M/$name.stderr" > "$M/$name.out"
        }
        statuses() {   # <name> : the group's status, then the five protocols'
            local n out=""
            for n in $RESULT_NAMES; do
                out="${out:+$out }$(jq -r --arg n "$n" '.tests[$n].status // "absent"' "$M/$1.json" 2>/dev/null || echo unreadable)"
            done
            echo "$out"
        }
        moav_bundle alice "$M/alice" && moav_bundle bob "$M/bob" \
            && ok "moav test: a bundle is written for the loopback server" || bad "moav test: could not write the test bundles"

        if start_server; then
            moav_test "$M/alice" alice
            [ "$(statuses alice)" = "pass pass pass pass pass pass" ] \
                && ok "moav test: a provisioned user passes on all five protocols and through the group" \
                || bad "moav test: alice [group shadowsocks samizdat reflex hysteria2 algeneva] = $(statuses alice)"
            jq -r '.tests.lantern.detail' "$M/alice.json" 2>/dev/null | grep -q 'fails over to .* with the other 4 protocol(s) down' \
                && ok "moav test: the group fails over to one protocol with the other four unreachable" \
                || bad "moav test: the group result does not show a failover: $(jq -r '.tests.lantern.status' "$M/alice.json" 2>/dev/null)"
            bash "$ASSERT" pass "$M/alice.json" >/dev/null 2>&1 \
                && ok "e2e gate: e2e-lantern-assert.sh pass accepts that result" || bad "e2e-lantern-assert.sh pass rejects a run where everything passed"
            bash "$ASSERT" refused "$M/alice.json" >/dev/null 2>&1 \
                && bad "e2e-lantern-assert.sh refused accepts a user who passes traffic" || ok "e2e gate: e2e-lantern-assert.sh refused rejects a user who still passes"
            # The gate must be able to fail: one protocol down is not a pass.
            jq '.tests["lantern-reflex"].status = "skip"' "$M/alice.json" > "$M/one-skipped.json"
            jq 'del(.tests["lantern-algeneva"])' "$M/alice.json" > "$M/one-absent.json"
            bash "$ASSERT" pass "$M/one-skipped.json" >/dev/null 2>&1 || bash "$ASSERT" pass "$M/one-absent.json" >/dev/null 2>&1 \
                && bad "e2e-lantern-assert.sh pass accepts a skipped or missing protocol" \
                || ok "e2e gate: a skipped or missing protocol fails the pass assertion"

            # Nothing from the bundle may reach the output, even with -v.
            leaked=0
            for secret in $(jq -r '.outbounds[] | [.password, .short_id, .key_pem] | map(select(type == "string")) | .[]
                                   | split("\n")[] | split(":")[] | select(length >= 8 and (startswith("-----") | not))' "$M/alice/lantern.json"); do
                grep -qF -- "$secret" "$M/alice.out" && leaked=1
            done
            [ "$leaked" = 0 ] && ok "moav test -v prints no credential and no key from the bundle" || bad "moav test printed a secret from lantern.json"

            # Revoke alice the way `moav user revoke` does and restart the server:
            # the bundle she still holds must fail on all five.
            lantern_remove_user alice >/dev/null 2>&1
            if start_server; then
                moav_test "$M/alice" revoked
                [ "$(statuses revoked)" = "fail fail fail fail fail fail" ] \
                    && ok "moav test: a revoked user fails on all five protocols and through the group" \
                    || bad "moav test: revoked alice [group shadowsocks samizdat reflex hysteria2 algeneva] = $(statuses revoked)"
                bash "$ASSERT" refused "$M/revoked.json" >/dev/null 2>&1 \
                    && ok "e2e gate: e2e-lantern-assert.sh refused accepts that result" || bad "e2e-lantern-assert.sh refused rejects a refused user"
                bash "$ASSERT" pass "$M/revoked.json" >/dev/null 2>&1 \
                    && bad "e2e-lantern-assert.sh pass accepts a refused user" || ok "e2e gate: e2e-lantern-assert.sh pass rejects a refused user"
                leaked=0
                for secret in $(jq -r '.outbounds[] | [.password, .short_id, .key_pem] | map(select(type == "string")) | .[]
                                       | split("\n")[] | split(":")[] | select(length >= 8 and (startswith("-----") | not))' "$M/alice/lantern.json"); do
                    grep -qF -- "$secret" "$M/revoked.out" && leaked=1
                done
                [ "$leaked" = 0 ] && ok "moav test -v prints no credential when every protocol fails" || bad "a failing moav test printed a secret from lantern.json"
                # The control the workflow uses: the server is up, it is the revoke that refuses.
                moav_test "$M/bob" control
                [ "$(statuses control)" = "pass pass pass pass pass pass" ] \
                    && ok "moav test: a user who was not revoked still passes on all five" \
                    || bad "moav test: bob after alice's revoke [group shadowsocks samizdat reflex hysteria2 algeneva] = $(statuses control)"
            else
                bad "moav test: the server does not restart after the revoke: $(tail -3 "$L/server.log")"
            fi
            lantern_add_user alice >/dev/null 2>&1
            # A refused user and a skipped test are different things to the gate.
            echo '{"tests": {"lantern": {"status": "skip", "detail": ""}}}' > "$M/skipped.json"
            bash "$ASSERT" refused "$M/skipped.json" >/dev/null 2>&1 || bash "$ASSERT" refused "$M/missing.json" >/dev/null 2>&1 \
                && bad "e2e-lantern-assert.sh refused accepts a test that never ran" \
                || ok "e2e gate: a test that never ran is not taken for a refusal"
        else
            bad "moav test: the lantern-box server does not start: $(tail -3 "$L/server.log")"
        fi
        [ -n "$SERVER_PID" ] && { kill "$SERVER_PID" 2>/dev/null; wait "$SERVER_PID" 2>/dev/null; }

        # When there is nothing to test, it says so and reports no protocol.
        mkdir -p "$M/empty"
        moav_test "$M/empty" nobundle
        moav_test "$M/alice" disabled ENABLE_LANTERN=false
        moav_test "$M/alice" nobinary LANTERN_BOX_BIN="$M/no-such-lantern-box"
        skipped=1
        for name in nobundle disabled nobinary; do
            [ "$(statuses "$name")" = "skip absent absent absent absent absent" ] || skipped=0
        done
        [ "$skipped" = 1 ] && ok "moav test: no lantern.json, a disabled bearer, or no lantern-box client is a skip, not a failure" \
            || bad "moav test: nobundle=[$(statuses nobundle)] disabled=[$(statuses disabled)] nobinary=[$(statuses nobinary)]"
    fi
fi

echo ""
if [ "$fail" -eq 0 ]; then echo "PASSED ($pass checks)"; else echo "FAILED ($fail failed, $pass passed)"; exit 1; fi
