#!/bin/bash
# lib/lantern.sh — provisioning for the Lantern bearer (lantern-box).
#
# lantern-box is a sing-box fork, so this is shaped like lib/sing-box.sh: one
# place that knows how a user gets into the server config and what that user's
# client config looks like. It is shared by
#   - scripts/lantern-entrypoint.sh (baked into the image as /lantern.sh): the
#     server keys and the user roster it renders into the inbounds;
#   - scripts/generate-user.sh (bootstrap, `moav regenerate-users`);
#   - scripts/user-add.sh and scripts/user-revoke.sh (`moav user add|revoke`).
#
# CREDENTIALS ARE DERIVED, NOT STORED. Every per-user secret is
# HMAC-SHA256(LANTERN_MASTER_KEY, "moav-lantern/v1/<protocol>/<username>"), so
# the server side can always be rebuilt from the master key and the list of
# user names, and a user's bundle comes out the same every time it is rendered:
#   shadowsocks  a 16-byte user key (the client sends <server key>:<user key>)
#   hysteria2    a password
#   algeneva     a password of its own: ALGeneva carries it in clear HTTP
#   samizdat     an 8-byte short ID
#   reflex       an Ed25519 client certificate; the server stores its SHA-256
# Revoking a user and adding the same name back therefore restores the same
# credentials (their old bundle works again). Rotating LANTERN_MASTER_KEY in
# keys.env is what invalidates every issued bundle at once.
#
# FILES, all in configs/lantern (LANTERN_CONFIG_DIR), none of them in git:
#   keys.env      server keys, the master key, the hidden bootstrap credential
#   cert.pem/key.pem, reflex-client.pem/.key   server and bootstrap certificates
#   users.json    the roster: user name -> that user's server-side credentials.
#                 A cache of what the master key derives; `moav regenerate-users`
#                 rebuilds it. lantern-box has no reload, so the entrypoint
#                 renders the roster into the inbounds on every start.
#   config.json   the server config as rendered (the entrypoint rewrites it)
# They are root-owned with read (keys) or write (roster, config) for the admin
# group and nothing for anyone else, like the other configs/ trees: the uid-2000
# dashboard provisions users through the same functions.
#
# Reads from the environment: LANTERN_PROTOCOLS, LANTERN_MASQUERADE_HOST,
# REALITY_TARGET, PORT_LANTERN*, LANTERN_ALGENEVA_STRATEGY, SERVER_IP.
# Definitions only; nothing here prints a key or a credential.

LANTERN_CONFIG_DIR="${LANTERN_CONFIG_DIR:-/configs/lantern}"
# Every protocol the server template can serve, in template order.
LANTERN_ALL_PROTOCOLS="shadowsocks samizdat reflex hysteria2 algeneva"
# What an empty LANTERN_PROTOCOLS selects. ALGeneva is left out: it has no TLS,
# so the user name, that user's password and every destination host cross the
# network in clear text. It is served only when LANTERN_PROTOCOLS names it.
LANTERN_DEFAULT_PROTOCOLS="shadowsocks samizdat reflex hysteria2"
# The name of the template's hidden credential. Samizdat and Reflex refuse to
# start with no client at all, so the server always carries one that nobody
# holds. The dot keeps it out of the MoaV user-name alphabet ([A-Za-z0-9_-]).
LANTERN_BOOTSTRAP_USER="moav.bootstrap"
# The header mutation an ALGeneva client applies when LANTERN_ALGENEVA_STRATEGY
# is not set. The server takes any strategy; only clients carry one.
LANTERN_ALGENEVA_DEFAULT_STRATEGY='[HTTP:host:*]-changecase{lower}-|'

_LANTERN_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"
_LANTERN_KEY_NAMES="LANTERN_MASTER_KEY LANTERN_SS_PSK LANTERN_SS_USER_PSK LANTERN_SAMIZDAT_PRIVATE_KEY LANTERN_SAMIZDAT_PUBLIC_KEY LANTERN_SAMIZDAT_SHORT_ID LANTERN_PASSWORD"

_lantern_err() {
    if declare -F log_error >/dev/null 2>&1; then log_error "$*"; else echo "[lantern] ERROR: $*" >&2; fi
}
_lantern_warn() {
    if declare -F log_warn >/dev/null 2>&1; then log_warn "$*"; else echo "[lantern] WARNING: $*" >&2; fi
}

# =============================================================================
# What is served
# =============================================================================

# The port a protocol listens on.
lantern_protocol_port() {
    case "$1" in
        shadowsocks) echo "${PORT_LANTERN:-8446}" ;;
        samizdat)    echo "${PORT_LANTERN_SAMIZDAT:-8447}" ;;
        reflex)      echo "${PORT_LANTERN_REFLEX:-8448}" ;;
        hysteria2)   echo "${PORT_LANTERN_HYSTERIA2:-8449}" ;;
        algeneva)    echo "${PORT_LANTERN_ALGENEVA:-8450}" ;;
        *)           return 1 ;;
    esac
}

# The protocols LANTERN_PROTOCOLS selects (empty = LANTERN_DEFAULT_PROTOCOLS),
# in template order. Returns 1 when it names none the template has.
lantern_protocols() {
    local want=" ${LANTERN_PROTOCOLS:-$LANTERN_DEFAULT_PROTOCOLS} " p out=""
    want="${want//$'\n'/ }"; want="${want//$'\t'/ }"
    # Reject any token the template cannot serve, naming it, so a typo fails
    # here (in `moav check` and at provision time) instead of silently serving
    # fewer protocols than the operator named.
    for p in $want; do
        if [[ " $LANTERN_ALL_PROTOCOLS " != *" $p "* ]]; then
            _lantern_err "unknown protocol '$p' in LANTERN_PROTOCOLS (known: $LANTERN_ALL_PROTOCOLS)"
            return 1
        fi
    done
    for p in $LANTERN_ALL_PROTOCOLS; do
        if [[ "$want" == *" $p "* ]]; then out="${out:+$out }$p"; fi
    done
    [[ -n "$out" ]] || return 1
    echo "$out"
}

# The cover site Samizdat, Reflex and Hysteria2 hand probes to, and the SNI a
# client sends. It follows REALITY_TARGET unless set, so one address answers as
# one site on every port. Returns 1 when it is not a bare host name.
lantern_masquerade_host() {
    local host="${LANTERN_MASQUERADE_HOST:-}" re='^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$'
    if [[ -z "$host" ]]; then
        host="${REALITY_TARGET:-}"
        host="${host%%:*}"
        host="${host:-dl.google.com}"
    fi
    [[ "$host" =~ $re ]] || return 1
    echo "$host"
}

# =============================================================================
# Server keys
# =============================================================================
_lantern_rand_hex() { head -c "$1" /dev/urandom | od -An -tx1 | tr -d ' \n'; }
_lantern_rand_b64() { head -c "$1" /dev/urandom | base64 | tr -d '\n'; }

# <hex> as base64. Shadowsocks keys and sing-box public-key pins are base64.
_lantern_hex_to_b64() {
    local esc
    esc="$(printf '%s' "$1" | sed 's/../\\x&/g')"
    # shellcheck disable=SC2059  # the format string IS the data: \xNN escapes
    printf "$esc" | base64 | tr -d '\n'
}

# Read keys.env into the shell. The file is parsed, not sourced: only the known
# names are taken, and only values that are plain key material. The file is the
# only source: a key left in the environment (another config directory, a stale
# export) is dropped first, so it can neither be served nor skip being minted.
lantern_load_keys() { # [dir]
    local file="${1:-$LANTERN_CONFIG_DIR}/keys.env" line name
    local re='^(LANTERN_[A-Z0-9_]+)=([A-Za-z0-9+/=_-]*)$'
    for name in $_LANTERN_KEY_NAMES; do
        unset "$name"
    done
    [[ -f "$file" ]] || return 0
    [[ -r "$file" ]] || return 1
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ "$line" =~ $re ]]; then
            name="${BASH_REMATCH[1]}"
            if [[ " $_LANTERN_KEY_NAMES " == *" $name "* ]]; then
                printf -v "$name" '%s' "${BASH_REMATCH[2]}"
            fi
        fi
    done < "$file"
    return 0
}

# Set <name> from the shell, or mint it with the command that follows and record
# it in <keys file>. A key that exists is never rotated: clients hold them.
_lantern_ensure_key() { # <keys file> <name> <command...>
    local file="$1" name="$2" value; shift 2
    [[ -n "${!name:-}" ]] && return 0
    value="$("$@")"
    [[ -n "$value" ]] || { _lantern_err "could not generate $name"; return 1; }
    printf '%s=%s\n' "$name" "$value" >> "$file" || { _lantern_err "could not write $file"; return 1; }
    printf -v "$name" '%s' "$value"
}

# An X25519 key pair for Samizdat, as "<private hex> <public hex>".
_lantern_x25519_keypair() {
    local der priv pub
    der="$(mktemp)" || return 1
    if ! openssl genpkey -algorithm X25519 -outform DER -out "$der" 2>/dev/null; then
        rm -f "$der"; return 1
    fi
    priv="$(tail -c 32 "$der" | od -An -tx1 | tr -d ' \n')"
    pub="$(openssl pkey -inform DER -in "$der" -pubout -outform DER 2>/dev/null | tail -c 32 | od -An -tx1 | tr -d ' \n')"
    rm -f "$der"
    [[ ${#priv} -eq 64 && ${#pub} -eq 64 ]] || return 1
    echo "$priv $pub"
}

# A self-signed P-256 certificate, written only when the pair is missing or
# unreadable: clients pin it, so it is never renewed behind their back.
_lantern_ensure_cert() { # <cert> <key> <common name>
    if openssl x509 -in "$1" -noout >/dev/null 2>&1 && [[ -s "$2" ]]; then
        return 0
    fi
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -keyout "$2.tmp" -out "$1.tmp" -days 3650 -subj "/CN=$3" >/dev/null 2>&1 \
        || { rm -f "$1.tmp" "$2.tmp"; _lantern_err "could not generate ${1##*/}"; return 1; }
    mv -f "$2.tmp" "$2" && mv -f "$1.tmp" "$1"
}

# SHA-256 of a certificate's DER encoding, hex: what Reflex admits a client by.
lantern_cert_fingerprint() { # <cert>
    local fp re='^[0-9a-f]{64}$'
    fp="$(openssl x509 -in "$1" -outform DER 2>/dev/null | openssl dgst -sha256 -r 2>/dev/null | cut -d' ' -f1)"
    [[ "$fp" =~ $re ]] || return 1
    echo "$fp"
}

# SHA-256 of a certificate's public key (SubjectPublicKeyInfo), hex: what a
# client pins, so it never has to trust the self-signed certificate by name.
lantern_cert_spki() { # <cert>
    local fp re='^[0-9a-f]{64}$'
    fp="$(openssl x509 -in "$1" -pubkey -noout 2>/dev/null | openssl pkey -pubin -outform DER 2>/dev/null \
        | openssl dgst -sha256 -r 2>/dev/null | cut -d' ' -f1)"
    [[ "$fp" =~ $re ]] || return 1
    echo "$fp"
}

# Ownership and modes of everything in the config directory: root, plus the
# admin group (the dashboard provisions users too), and nobody else.
lantern_secure_files() { # [dir]
    local dir="${1:-$LANTERN_CONFIG_DIR}" gid="${ADMIN_GID:-2000}" f
    for f in keys.env cert.pem key.pem reflex-client.pem reflex-client.key; do
        [[ -f "$dir/$f" ]] || continue
        chown "0:$gid" "$dir/$f" 2>/dev/null || true
        chmod 640 "$dir/$f" 2>/dev/null || true
    done
    for f in users.json config.json; do
        [[ -f "$dir/$f" ]] || continue
        chown "0:$gid" "$dir/$f" 2>/dev/null || true
        chmod 660 "$dir/$f" 2>/dev/null || true
    done
    return 0
}

_lantern_mint_keys() { # <dir> <cover site>
    local dir="$1" host="$2" file="$1/keys.env" pair
    # The key every per-user credential is derived from.
    _lantern_ensure_key "$file" LANTERN_MASTER_KEY _lantern_rand_hex 32 || return 1
    # Shadowsocks-2022 (aes-128): a 16-byte server key and a 16-byte user key.
    _lantern_ensure_key "$file" LANTERN_SS_PSK _lantern_rand_b64 16 || return 1
    _lantern_ensure_key "$file" LANTERN_SS_USER_PSK _lantern_rand_b64 16 || return 1
    if [[ -z "${LANTERN_SAMIZDAT_PRIVATE_KEY:-}" || -z "${LANTERN_SAMIZDAT_PUBLIC_KEY:-}" ]]; then
        pair="$(_lantern_x25519_keypair)" || { _lantern_err "could not generate the Samizdat key pair"; return 1; }
        LANTERN_SAMIZDAT_PRIVATE_KEY="${pair% *}"
        LANTERN_SAMIZDAT_PUBLIC_KEY="${pair#* }"
        # A fresh pair replaces whatever half was there.
        if [[ -f "$file" ]]; then
            grep -vE '^LANTERN_SAMIZDAT_(PRIVATE|PUBLIC)_KEY=' "$file" > "$file.tmp" || true
            cat "$file.tmp" > "$file" && rm -f "$file.tmp"
        fi
        printf 'LANTERN_SAMIZDAT_PRIVATE_KEY=%s\nLANTERN_SAMIZDAT_PUBLIC_KEY=%s\n' \
            "$LANTERN_SAMIZDAT_PRIVATE_KEY" "$LANTERN_SAMIZDAT_PUBLIC_KEY" >> "$file" || return 1
    fi
    # The bootstrap credential: the one client the server always has.
    _lantern_ensure_key "$file" LANTERN_SAMIZDAT_SHORT_ID _lantern_rand_hex 8 || return 1
    _lantern_ensure_key "$file" LANTERN_PASSWORD _lantern_rand_hex 24 || return 1
    _lantern_ensure_cert "$dir/cert.pem" "$dir/key.pem" "$host" || return 1
    # Reflex reverses TLS: the client presents a certificate and the server
    # admits it by its SHA-256 fingerprint. This one is the bootstrap client's.
    _lantern_ensure_cert "$dir/reflex-client.pem" "$dir/reflex-client.key" "$host" || return 1
}

# Load the server keys, minting whatever is missing (keys.env, the server
# certificate, the bootstrap Reflex certificate), and set LANTERN_REFLEX_TOKEN.
# Safe to call from every path and on every start: an existing key is kept.
lantern_ensure_keys() { # [dir] [cover site]
    local dir="${1:-$LANTERN_CONFIG_DIR}" host="${2:-}" old rc=0
    [[ -d "$dir" ]] || { _lantern_err "$dir does not exist (the Lantern config directory)"; return 1; }
    if [[ -z "$host" ]]; then
        host="$(lantern_masquerade_host)" || { _lantern_err "LANTERN_MASQUERADE_HOST must be a bare host name"; return 1; }
    fi
    lantern_load_keys "$dir" || { _lantern_err "cannot read $dir/keys.env (run as root, or as a member of the MoaV admin group)"; return 1; }
    # Everything minted here is a secret.
    old="$(umask)"; umask 077
    _lantern_mint_keys "$dir" "$host" || rc=1
    umask "$old"
    [[ "$rc" -eq 0 ]] || return 1
    LANTERN_REFLEX_TOKEN="$(lantern_cert_fingerprint "$dir/reflex-client.pem")" \
        || { _lantern_err "could not fingerprint $dir/reflex-client.pem"; return 1; }
    [[ -s "$dir/reflex-client.key" ]] || { _lantern_err "$dir/reflex-client.key is missing"; return 1; }
    lantern_secure_files "$dir"
}

# =============================================================================
# Per-user credentials
# =============================================================================

# Derive <username>'s credentials from LANTERN_MASTER_KEY into LANTERN_U_*.
# Needs the server keys loaded (lantern_load_keys / lantern_ensure_keys).
lantern_user_creds() { # <username>
    local user="${1:-}" out ss hy al sm rf cert re='^[a-zA-Z0-9_-]+$'
    [[ "$user" =~ $re ]] || return 1
    [[ -n "${LANTERN_MASTER_KEY:-}" ]] || return 1
    # Derived once per user and master key: every outbound builder asks.
    [[ "${_LANTERN_U_FOR:-}" == "${LANTERN_MASTER_KEY}/${user}" ]] && return 0
    if ! declare -F keys_derive_hex >/dev/null 2>&1; then
        # shellcheck source=scripts/lib/keys.sh
        source "$_LANTERN_LIB_DIR/keys.sh" || return 1
    fi
    out="$(printf '%s' "$LANTERN_MASTER_KEY" | keys_derive_hex \
        "moav-lantern/v1/shadowsocks/$user" "moav-lantern/v1/hysteria2/$user" \
        "moav-lantern/v1/algeneva/$user" "moav-lantern/v1/samizdat/$user" \
        "moav-lantern/v1/reflex/$user")" || return 1
    { read -r ss; read -r hy; read -r al; read -r sm; read -r rf; } <<< "$out"
    [[ ${#ss} -eq 64 && ${#hy} -eq 64 && ${#al} -eq 64 && ${#sm} -eq 64 && ${#rf} -eq 64 ]] || return 1
    cert="$(printf '%s' "$rf" | python3 "$_LANTERN_LIB_DIR/lantern_reflex_cert.py")" || return 1
    LANTERN_U_SS_PSK="$(_lantern_hex_to_b64 "${ss:0:32}")"
    LANTERN_U_HYSTERIA2_PASSWORD="${hy:0:48}"
    LANTERN_U_ALGENEVA_PASSWORD="${al:0:48}"
    LANTERN_U_SAMIZDAT_SHORT_ID="${sm:0:16}"
    LANTERN_U_REFLEX_CERT="$(jq -r '.cert_pem' <<< "$cert")"
    LANTERN_U_REFLEX_KEY="$(jq -r '.key_pem' <<< "$cert")"
    LANTERN_U_REFLEX_TOKEN="$(jq -r '.token' <<< "$cert")"
    [[ ${#LANTERN_U_SS_PSK} -eq 24 && ${#LANTERN_U_REFLEX_TOKEN} -eq 64 \
        && "$LANTERN_U_REFLEX_CERT" == *"BEGIN CERTIFICATE"* && "$LANTERN_U_REFLEX_KEY" == *"BEGIN PRIVATE KEY"* ]] || return 1
    _LANTERN_U_FOR="${LANTERN_MASTER_KEY}/${user}"
}

# =============================================================================
# The roster and the server config
# =============================================================================

# The roster as JSON, or {} when there is none or it is not a JSON object.
_lantern_roster_json() { # <dir>
    local roster="$1/users.json"
    if [[ -s "$roster" ]] && jq -e 'type == "object"' "$roster" >/dev/null 2>&1; then
        cat "$roster"
    else
        echo '{}'
    fi
}

# Replace <file> with stdin. An existing file keeps its inode, owner and mode
# (a root CLI run and the uid-2000 dashboard both write these); a new one is
# created owner-only and then handed to the admin group.
_lantern_write() { # <file> ; content on stdin
    local file="$1" tmp old rc=0
    tmp="$(mktemp)" || return 1
    cat > "$tmp" || { rm -f "$tmp"; return 1; }
    if [[ -s "$tmp" ]]; then
        if [[ -e "$file" ]]; then
            cmp -s "$tmp" "$file" || cat "$tmp" > "$file" || rc=1
        else
            old="$(umask)"; umask 077
            cat "$tmp" > "$file" || rc=1
            umask "$old"
        fi
    else
        rc=1
    fi
    rm -f "$tmp"
    return "$rc"
}

# Make <config>'s credentials the bootstrap credential plus the roster, in
# every inbound it has. This is the one mutation of the server config: the
# entrypoint runs it on the config it has just rendered, `moav user add` and
# `moav user revoke` on the copy on disk. Idempotent; a roster entry that is not
# well-formed is left out (never an empty or malformed credential, which
# lantern-box would either refuse to start on or accept from anyone).
# Needs LANTERN_SAMIZDAT_SHORT_ID and LANTERN_REFLEX_TOKEN (lantern_ensure_keys).
lantern_config_sync() { # <config> [dir]
    local config="$1" dir="${2:-$LANTERN_CONFIG_DIR}" new
    [[ -f "$config" ]] || return 1
    if [[ -s "$dir/users.json" ]] && ! jq -e 'type == "object"' "$dir/users.json" >/dev/null 2>&1; then
        _lantern_err "$dir/users.json is not valid: no Lantern user is served until 'moav regenerate-users' rebuilds it"
    fi
    new="$(_lantern_roster_json "$dir" | LANTERN_J_BOOT="$LANTERN_BOOTSTRAP_USER" \
        LANTERN_J_SID="${LANTERN_SAMIZDAT_SHORT_ID:-}" LANTERN_J_TOKEN="${LANTERN_REFLEX_TOKEN:-}" \
        jq --slurpfile config "$config" '
            def uniq: reduce .[] as $x ([]; if any(.[]; . == $x) then . else . + [$x] end);
            def field($re): type == "string" and test($re);
            def valid:
                (.key | test("^[A-Za-z0-9_-]+$")) and (.value | type == "object")
                and (.value.shadowsocks | field("^[A-Za-z0-9+/]{22}==$"))
                and (.value.hysteria2 | field("^[0-9a-f]{48}$"))
                and (.value.algeneva | field("^[0-9a-f]{48}$"))
                and (.value.samizdat | field("^[0-9a-f]{16}$"))
                and (.value.reflex | field("^[0-9a-f]{64}$"));
            env.LANTERN_J_BOOT as $boot | env.LANTERN_J_SID as $sid | env.LANTERN_J_TOKEN as $token
            | if ($sid | test("^[0-9a-f]{16}$") | not) or ($token | test("^[0-9a-f]{64}$") | not)
              then error("no bootstrap credential") else . end
            | (to_entries | map(select(valid)) | sort_by(.key)) as $u
            | $config[0]
            | .inbounds |= map(
                if .tag == "shadowsocks-in" then
                    .users = ([.users[]? | select(.name == $boot)] + [$u[] | {name: .key, password: .value.shadowsocks}])
                elif .tag == "hysteria2-in" then
                    .users = ([.users[]? | select(.name == $boot)] + [$u[] | {name: .key, password: .value.hysteria2}])
                elif .tag == "algeneva-in" then
                    .users = ([.users[]? | select(.username == $boot)] + [$u[] | {username: .key, password: .value.algeneva}])
                elif .tag == "samizdat-in" then
                    .short_ids = ([$sid] + [$u[] | .value.samizdat] | uniq)
                elif .tag == "reflex-in" then
                    .auth_tokens = ([$token] + [$u[] | .value.reflex] | uniq)
                else . end)
        ' 2>/dev/null)" || return 1
    [[ -n "$new" ]] || return 1
    printf '%s\n' "$new" | _lantern_write "$config"
}

# True when <username> is in the roster.
lantern_user_exists() { # <username> [dir]
    local dir="${2:-$LANTERN_CONFIG_DIR}"
    _lantern_roster_json "$dir" | LANTERN_J_NAME="$1" jq -e 'has(env.LANTERN_J_NAME)' >/dev/null 2>&1
}

# The names in the roster, one per line.
lantern_list_users() { # [dir]
    _lantern_roster_json "${1:-$LANTERN_CONFIG_DIR}" | jq -r 'keys[]' 2>/dev/null
}

# Provision <username>: derive their credentials, record the server-side half in
# the roster and put it into each inbound of the config on disk. Idempotent: the
# same user always gets the same entry and the roster is kept sorted, so this is
# also how `moav regenerate-users` heals a roster that was lost, to the byte. The running lantern-box picks
# the user up when its container restarts (it has no reload).
lantern_add_user() { # <username> [dir]
    local user="${1:-}" dir="${2:-$LANTERN_CONFIG_DIR}" new
    lantern_ensure_keys "$dir" || return 1
    if ! lantern_user_creds "$user"; then
        _lantern_err "could not derive Lantern credentials for '$user'"
        return 1
    fi
    new="$(_lantern_roster_json "$dir" | LANTERN_J_NAME="$user" LANTERN_J_SS="$LANTERN_U_SS_PSK" \
        LANTERN_J_HY2="$LANTERN_U_HYSTERIA2_PASSWORD" LANTERN_J_ALG="$LANTERN_U_ALGENEVA_PASSWORD" \
        LANTERN_J_SID="$LANTERN_U_SAMIZDAT_SHORT_ID" LANTERN_J_TOKEN="$LANTERN_U_REFLEX_TOKEN" \
        jq -S '.[env.LANTERN_J_NAME] = {shadowsocks: env.LANTERN_J_SS, hysteria2: env.LANTERN_J_HY2,
                                     algeneva: env.LANTERN_J_ALG, samizdat: env.LANTERN_J_SID,
                                     reflex: env.LANTERN_J_TOKEN}')" || return 1
    [[ -n "$new" ]] || return 1
    if ! printf '%s\n' "$new" | _lantern_write "$dir/users.json"; then
        _lantern_err "could not write $dir/users.json"
        return 1
    fi
    lantern_secure_files "$dir"
    # Before the first start there is no rendered config yet; the entrypoint
    # renders the roster into it.
    if [[ -f "$dir/config.json" ]]; then
        lantern_config_sync "$dir/config.json" "$dir" || { _lantern_err "could not update $dir/config.json"; return 1; }
    fi
    return 0
}

# Revoke <username>: drop them from the roster and from every inbound of the
# config on disk. Returns 1 when they were not in the roster.
lantern_remove_user() { # <username> [dir]
    local user="${1:-}" dir="${2:-$LANTERN_CONFIG_DIR}" new
    lantern_user_exists "$user" "$dir" || return 1
    new="$(_lantern_roster_json "$dir" | LANTERN_J_NAME="$user" jq -S 'del(.[env.LANTERN_J_NAME])')" || return 1
    [[ -n "$new" ]] || return 1
    printf '%s\n' "$new" | _lantern_write "$dir/users.json" || { _lantern_err "could not write $dir/users.json"; return 1; }
    if [[ -f "$dir/config.json" ]]; then
        lantern_ensure_keys "$dir" || return 1
        lantern_config_sync "$dir/config.json" "$dir" || { _lantern_err "could not update $dir/config.json"; return 1; }
    fi
    return 0
}

# Drop every roster entry whose user is gone from the user store, so rebuilding
# from state (bootstrap, `moav regenerate-users`) also revokes. A store with no
# user at all is taken as unreadable, not as "revoke everyone".
lantern_prune_users() { # <state users dir> [dir]
    local users_dir="$1" dir="${2:-$LANTERN_CONFIG_DIR}" name gone=0 any=0 d
    [[ -d "$users_dir" && -s "$dir/users.json" ]] || return 0
    for d in "$users_dir"/*/; do
        if [[ -f "${d}credentials.env" ]]; then any=1; break; fi
    done
    [[ "$any" -eq 1 ]] || return 0
    for name in $(lantern_list_users "$dir"); do
        if [[ ! -f "$users_dir/$name/credentials.env" ]]; then
            if lantern_remove_user "$name" "$dir"; then gone=$((gone + 1)); fi
        fi
    done
    if [[ "$gone" -gt 0 ]]; then
        if declare -F log_info >/dev/null 2>&1; then log_info "Lantern: revoked $gone user(s) no longer in the user store"; fi
    fi
    return 0
}

# =============================================================================
# Client outbounds — the lantern-box side of each inbound, for one user.
# Each prints one outbound object. <host> is the server address (SERVER_IP by
# default; pass the IPv6 address for the IPv6 config).
# =============================================================================

# Load what every outbound needs: the server keys, the certificate pin, the
# cover site, and the user's own credentials.
_lantern_client_prepare() { # <username>
    local dir="$LANTERN_CONFIG_DIR"
    if [[ "${_LANTERN_C_FOR:-}" != "$dir" ]]; then
        lantern_load_keys "$dir" || return 1
        [[ -n "${LANTERN_SS_PSK:-}" && -n "${LANTERN_SAMIZDAT_PUBLIC_KEY:-}" ]] || return 1
        LANTERN_C_HOST="$(lantern_masquerade_host)" || return 1
        LANTERN_C_SPKI="$(lantern_cert_spki "$dir/cert.pem")" || return 1
        LANTERN_C_SPKI_B64="$(_lantern_hex_to_b64 "$LANTERN_C_SPKI")"
        _LANTERN_C_FOR="$dir"
    fi
    lantern_user_creds "$1"
}

# Shadowsocks-2022 multi-user: the client's key is <server key>:<user key>.
lantern_shadowsocks_outbound() { # <username> [host]
    _lantern_client_prepare "$1" || return 1
    LANTERN_J_SERVER="${2:-${SERVER_IP:-}}" LANTERN_J_PORT="$(lantern_protocol_port shadowsocks)" \
    LANTERN_J_PASSWORD="${LANTERN_SS_PSK}:${LANTERN_U_SS_PSK}" \
    jq -n '{type: "shadowsocks", tag: "shadowsocks", server: env.LANTERN_J_SERVER,
            server_port: (env.LANTERN_J_PORT | tonumber), method: "2022-blake3-aes-128-gcm",
            password: env.LANTERN_J_PASSWORD}'
}

# Samizdat: the server's X25519 public key, the user's short ID, the cover
# site as SNI, and the server certificate pinned by its public key, so a
# connection the server hands to the cover site fails instead of carrying on.
lantern_samizdat_outbound() { # <username> [host]
    _lantern_client_prepare "$1" || return 1
    LANTERN_J_SERVER="${2:-${SERVER_IP:-}}" LANTERN_J_PORT="$(lantern_protocol_port samizdat)" \
    LANTERN_J_PUB="$LANTERN_SAMIZDAT_PUBLIC_KEY" LANTERN_J_SID="$LANTERN_U_SAMIZDAT_SHORT_ID" \
    LANTERN_J_SNI="$LANTERN_C_HOST" LANTERN_J_SPKI="$LANTERN_C_SPKI" \
    jq -n '{type: "samizdat", tag: "samizdat", server: env.LANTERN_J_SERVER,
            server_port: (env.LANTERN_J_PORT | tonumber), public_key: env.LANTERN_J_PUB,
            short_id: env.LANTERN_J_SID, server_name: env.LANTERN_J_SNI,
            cert_spki_sha256: env.LANTERN_J_SPKI}'
}

# Reflex: the user's own certificate and key, inline. The server knows only the
# certificate's fingerprint.
lantern_reflex_outbound() { # <username> [host]
    _lantern_client_prepare "$1" || return 1
    LANTERN_J_SERVER="${2:-${SERVER_IP:-}}" LANTERN_J_PORT="$(lantern_protocol_port reflex)" \
    LANTERN_J_CERT="$LANTERN_U_REFLEX_CERT" LANTERN_J_KEY="$LANTERN_U_REFLEX_KEY" \
    jq -n '{type: "reflex", tag: "reflex", server: env.LANTERN_J_SERVER,
            server_port: (env.LANTERN_J_PORT | tonumber),
            cert_pem: (env.LANTERN_J_CERT + "\n"), key_pem: (env.LANTERN_J_KEY + "\n")}'
}

# Hysteria2X: lantern-box's hysteria2 client with its QUIC evasions, against
# the stock hysteria2 inbound. No salamander obfs (the inbound has none). The
# server certificate is self-signed, so it is pinned by its public key.
lantern_hysteria2_outbound() { # <username> [host]
    _lantern_client_prepare "$1" || return 1
    LANTERN_J_SERVER="${2:-${SERVER_IP:-}}" LANTERN_J_PORT="$(lantern_protocol_port hysteria2)" \
    LANTERN_J_PASSWORD="$LANTERN_U_HYSTERIA2_PASSWORD" LANTERN_J_SNI="$LANTERN_C_HOST" \
    LANTERN_J_SPKI="$LANTERN_C_SPKI_B64" \
    jq -n '{type: "hysteria2x", tag: "hysteria2", server: env.LANTERN_J_SERVER,
            server_port: (env.LANTERN_J_PORT | tonumber), password: env.LANTERN_J_PASSWORD,
            pre_initial_junk: true,
            tls: {enabled: true, server_name: env.LANTERN_J_SNI, alpn: ["h3"],
                  certificate_public_key_sha256: [env.LANTERN_J_SPKI]}}'
}

# ALGeneva: an HTTP proxy whose CONNECT is mutated by the strategy.
lantern_algeneva_outbound() { # <username> [host]
    _lantern_client_prepare "$1" || return 1
    LANTERN_J_SERVER="${2:-${SERVER_IP:-}}" LANTERN_J_PORT="$(lantern_protocol_port algeneva)" \
    LANTERN_J_NAME="$1" LANTERN_J_PASSWORD="$LANTERN_U_ALGENEVA_PASSWORD" \
    LANTERN_J_STRATEGY="${LANTERN_ALGENEVA_STRATEGY:-$LANTERN_ALGENEVA_DEFAULT_STRATEGY}" \
    jq -n '{type: "algeneva", tag: "algeneva", server: env.LANTERN_J_SERVER,
            server_port: (env.LANTERN_J_PORT | tonumber), username: env.LANTERN_J_NAME,
            password: env.LANTERN_J_PASSWORD, strategy: env.LANTERN_J_STRATEGY}'
}

# The all-in-one client config: every served protocol as an outbound, raced by
# a urltest group ("auto": the fastest that works, re-tested every few minutes,
# so a blocked protocol is left behind without the user doing anything) behind
# a selector ("select": set its "default" to one protocol's tag to pin it).
# It opens a local SOCKS5/HTTP proxy on 127.0.0.1:1080 and needs no privilege.
# Only a lantern-box client can load it: sing-box has no samizdat, reflex,
# algeneva or hysteria2x outbound.
lantern_client_config() { # <username> [host]
    local user="$1" host="${2:-${SERVER_IP:-}}" protocols p one outbounds=""
    [[ -n "$host" ]] || { _lantern_err "no server address for the Lantern client config (SERVER_IP)"; return 1; }
    protocols="$(lantern_protocols)" || { _lantern_err "LANTERN_PROTOCOLS names no protocol"; return 1; }
    for p in $protocols; do
        one="$("lantern_${p}_outbound" "$user" "$host")" || return 1
        [[ -n "$one" ]] || return 1
        outbounds+="$one"$'\n'
    done
    printf '%s' "$outbounds" | jq -s '
        . as $proxies | ($proxies | map(.tag)) as $tags
        | {
            log: {level: "warn", timestamp: true},
            dns: {
                servers: [
                    {tag: "dns-remote", type: "tcp", server: "1.1.1.1", detour: "select"},
                    {tag: "dns-local", type: "local"}
                ],
                final: "dns-remote"
            },
            inbounds: [
                {type: "mixed", tag: "mixed-in", listen: "127.0.0.1", listen_port: 1080}
            ],
            outbounds: ([
                {type: "selector", tag: "select", outbounds: (["auto"] + $tags), default: "auto"},
                {type: "urltest", tag: "auto", outbounds: $tags,
                 url: "https://www.gstatic.com/generate_204", interval: "3m", tolerance: 50}
            ] + $proxies + [{type: "direct", tag: "direct"}]),
            route: {
                rules: [
                    {action: "sniff"},
                    {protocol: "dns", action: "hijack-dns"},
                    {ip_is_private: true, outbound: "direct"}
                ],
                final: "select",
                default_domain_resolver: "dns-local"
            }
        }'
}

# Write the user's Lantern files into their bundle: lantern.json, and
# lantern-ipv6.json when the server has an IPv6 address. No QR code: the config
# carries a certificate and a key, well past what a scannable code holds, and a
# lantern-box client takes a file.
lantern_write_client_bundle() { # <output dir> <username>
    local out="$1" user="$2" config
    config="$(lantern_client_config "$user" "${SERVER_IP:-}")" || return 1
    [[ -n "$config" ]] || return 1
    printf '%s\n' "$config" > "$out/lantern.json" || return 1
    if [[ -n "${SERVER_IPV6:-}" ]]; then
        config="$(lantern_client_config "$user" "$SERVER_IPV6")" || return 1
        printf '%s\n' "$config" > "$out/lantern-ipv6.json" || return 1
    else
        rm -f "$out/lantern-ipv6.json"
    fi
    return 0
}
