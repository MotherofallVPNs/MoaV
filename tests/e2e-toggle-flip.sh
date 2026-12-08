#!/usr/bin/env bash
# e2e harness: is a protocol in, or fully out of, the rendered server configs
# and one user's bundle?
# Usage: e2e-toggle-flip.sh flags | table
#        e2e-toggle-flip.sh enabled [env-file]
#        e2e-toggle-flip.sh present|absent <user> <FLAG>...
#   flags    every ENABLE_* name in the table below (without the prefix)
#   table    the rows themselves (read by tests/e2e-toggle-flip-test.sh)
#   enabled  the flags set to true in the env file (default: the checkout's
#            .env), i.e. what this server can flip. An unset flag is left out.
#   present  for each FLAG: its config is in the bundle, the guide shows its
#            section, the subscription carries its link and the rendered
#            sing-box config has its inbound.
#   absent   the reverse, and stricter on files: NOTHING of that protocol is
#            left in the bundle (config, QR code, IPv6 or sing-box variant).
#
# The other flip steps add a NEW user after changing a flag. This one is for an
# EXISTING user across `moav regenerate-users`: a protocol the operator turned
# off must not stay in a bundle, its guide or its subscription, and must be
# gone from the config the proxy runs.
#
# Paths are the checkout's; BUNDLES_DIR and SINGBOX_CONFIG override them.
# Prints file names and tags only, never the content of a config.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BUNDLES_DIR="${BUNDLES_DIR:-$ROOT/outputs/bundles}"
SINGBOX_CONFIG="${SINGBOX_CONFIG:-$ROOT/configs/sing-box/config.json}"

# FLAG | the config a client imports | every file of the protocol | guide
# section | subscription scheme | sing-box inbound tag
#
# Empty scheme: the protocol has no link in subscription.txt, or shares its
# scheme (vless) with another one. Empty inbound: the protocol is its own
# service, and bootstrap leaves the config of a disabled service as it is
# (that includes xray: its config is re-rendered only while XHTTP is on, and
# the XDNS inbound lives in the same file).
# CDN is not here: unset is not false for ENABLE_CDN, and it has its own step.
TABLE='
REALITY|reality.txt|reality*|reality||vless-reality-in
TROJAN|trojan.txt|trojan*|trojan|trojan|trojan-tls-in
ANYTLS|anytls.txt|anytls*|anytls|anytls|anytls-in
HYSTERIA2|hysteria2.txt|hysteria2*|hysteria2|hysteria2|hysteria2-in
SS|shadowsocks.txt|shadowsocks*|shadowsocks|ss|shadowsocks-in
SNELL|snell.txt|snell*|snell||snell-in
XHTTP|xhttp-vless.txt|xhttp*|xhttp||
WIREGUARD|moav-*-wg.conf|moav-*-wg*.conf moav-wg.conf moav-wg6.conf moav-wgws.conf wireguard*|wireguard||
AMNEZIAWG|moav-*-awg.conf|moav-*-awg*.conf moav-awg.conf moav-awg6.conf amneziawg*|amneziawg||
TRUSTTUNNEL|trusttunnel.toml|trusttunnel*|trusttunnel||
TELEMT|telegram-proxy-link.txt|telegram-proxy*|telemt||
DNSTT|dnstt-server.pub|dnstt*|dns-tunnel||
MASTERDNS|masterdns-client_config.toml|masterdns*|masterdns||
XDNS|xdns-config.json|xdns*|xdns||
SLIPSTREAM|slipstream-cert.pem|slipstream*|slipstream||
GOOSERELAY|gooserelay-client_config.json|gooserelay*|gooserelay||
LANTERN|lantern.json|lantern*|lantern||
'
rows()  { printf '%s\n' "$TABLE" | grep -v '^$'; }
flags() { rows | cut -d'|' -f1; }
row()   { rows | grep "^$1|"; }   # <FLAG>

mode="${1:-}"
case "$mode" in
    flags) flags; exit 0 ;;
    table) rows; exit 0 ;;
    enabled)
        env_file="${2:-$ROOT/.env}"
        [ -f "$env_file" ] || { echo "::error::no .env file at $env_file"; exit 1; }
        on=$(
            set +u
            # shellcheck source=../scripts/lib/common.sh
            source "$ROOT/scripts/lib/common.sh" >/dev/null 2>&1   # get_env_val
            declare -F get_env_val >/dev/null || exit 1
            for f in $(flags); do
                if [[ "$(get_env_val "ENABLE_$f" "$env_file" "")" == "true" ]]; then printf '%s ' "$f"; fi
            done
        ) || { echo "::error::could not read the ENABLE_* flags from $env_file"; exit 1; }
        echo "${on% }"
        exit 0 ;;
    present|absent) ;;
    *) echo "usage: $0 flags | table | enabled [env-file] | present|absent <user> <FLAG>..." >&2; exit 2 ;;
esac

user="${2:-}"
if [ -z "$user" ] || [ $# -lt 3 ]; then echo "usage: $0 $mode <user> <FLAG>..." >&2; exit 2; fi
shift 2
for f in "$@"; do
    [ -n "$(row "$f")" ] || { echo "$0: '$f' is not in the table ($(flags | tr '\n' ' '))" >&2; exit 2; }
done

bundle="$BUNDLES_DIR/$user"
# No bundle proves nothing in either direction: "absent" must not pass on a
# user that was never provisioned.
[ -d "$bundle" ] || { echo "::error::$user: no bundle at $bundle"; exit 1; }
guide="$bundle/README.html"
sub=$(base64 -d < "$bundle/subscription.txt" 2>/dev/null || true)

bad=0
err() { echo "::error::$user: $1"; bad=1; }
# Files in the bundle matching any of the globs, space-separated.
matches() {  # <glob>...
    local g
    for g in "$@"; do compgen -G "$bundle/$g"; done | sed 's|.*/||' | sort -u | tr '\n' ' '
}
# 0 if the rendered config has an inbound with that tag, 1 if not, 2 if the
# config cannot be read (which must never read as "the inbound is gone").
has_inbound() {  # <config> <tag>
    [ -r "$1" ] || return 2
    jq -e --arg t "$2" 'any(.inbounds[]?; .tag == $t)' "$1" >/dev/null 2>&1 && return 0
    jq -e '.inbounds | type == "array"' "$1" >/dev/null 2>&1 || return 2
    return 1
}

for f in "$@"; do
    IFS='|' read -r _ primary files section scheme tag <<< "$(row "$f")"
    # shellcheck disable=SC2086  # globs, split on purpose
    left=$(matches $primary $files)
    # shellcheck disable=SC2086
    have=$(matches $primary)
    shown=$(grep -oE "id=\"$section-en\" style=\"[^\"]*\"" "$guide" 2>/dev/null | head -1)
    rc=1
    if [ -n "$tag" ]; then has_inbound "$SINGBOX_CONFIG" "$tag"; rc=$?; fi
    [ "$rc" -ne 2 ] || err "ENABLE_$f: cannot read the inbounds of $SINGBOX_CONFIG, so nothing shows whether '$tag' is rendered"

    if [ "$mode" = "present" ]; then
        [ -n "$have" ] || err "ENABLE_$f is on but the bundle has no $primary"
        [ "$shown" = "id=\"$section-en\" style=\"\"" ] \
            || err "ENABLE_$f is on but the guide hides its section ($section)"
        if [ -n "$scheme" ] && ! printf '%s\n' "$sub" | grep -q "^$scheme://"; then
            err "ENABLE_$f is on but subscription.txt has no $scheme:// link"
        fi
        [ -z "$tag" ] || [ "$rc" -ne 1 ] || err "ENABLE_$f is on but the sing-box config has no '$tag' inbound"
    else
        [ -z "$left" ] || err "ENABLE_$f is off but the bundle still has: $left"
        [ "$shown" = "id=\"$section-en\" style=\"display:none\"" ] \
            || err "ENABLE_$f is off but the guide still shows its section ($section)"
        if [ -n "$scheme" ] && printf '%s\n' "$sub" | grep -q "^$scheme://"; then
            err "ENABLE_$f is off but subscription.txt still advertises $scheme://"
        fi
        [ -z "$tag" ] || [ "$rc" -ne 0 ] || err "ENABLE_$f is off but the sing-box config still has the '$tag' inbound"
    fi
done
[ "$bad" -eq 0 ] || exit 1
echo "toggle flip: $user has $* $mode in the bundle and the sing-box config."
