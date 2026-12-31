#!/bin/bash
# Anti-fingerprinting surface gate (static; no docker required).
#
# A probe-resistant box must expose, on its PUBLIC IP, only the circumvention
# transports -- never a management/metrics/informative responder that a cheap
# censor can fingerprint to blocklist the whole IP (the "weak link"). This test
# is the regression gate: it parses docker-compose.yml and fails if a change
# adds a publicly-published port that isn't a known transport, or puts a
# management service back on the public IP. New service publishing a port? You
# must either bind it to MGMT_BIND (loopback) or add it to the transport
# allowlist here -- a deliberate, reviewed step.
#
# Companion gates: tests/snowflake-metrics-test.sh (no 0.0.0.0 metrics),
# tests/reality-target-selection-test.sh (no shared Reality default),
# tests/network-isolation-test.sh (docker API plane isolation).
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
C="$ROOT/docker-compose.yml"
ENVX="$ROOT/.env.example"
pass=0; fail=0
ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }

echo "anti-fingerprint surface: public ports are transports only, mgmt is hidden"

# Host-port token (var name or literal) that is legitimately published on the
# public IP. These are the circumvention transports + the decoy site. A NEW
# entry here is a conscious decision to add public attack surface.
TRANSPORT_ALLOW="
PORT_HTTPS PORT_TROJAN PORT_ANYTLS PORT_HYSTERIA PORT_CDN PORT_SS PORT_SNELL
PORT_WIREGUARD PORT_AMNEZIAWG PORT_WSTUNNEL PORT_DNS PORT_XDNS PORT_XHTTP
PORT_TELEMT PORT_GOOSE PORT_TRUSTTUNNEL
PORT_LANTERN PORT_LANTERN_SAMIZDAT PORT_LANTERN_REFLEX PORT_LANTERN_HYSTERIA2 PORT_LANTERN_ALGENEVA
CLIENT_SOCKS_PORT CLIENT_HTTP_PORT
MGMT_FRONT_PORT
80 8080
"
# Services whose ports MUST be bound to MGMT_BIND (never the raw public IP).
MGMT_PORT_VARS="PORT_ADMIN PORT_GRAFANA PORT_GRAFANA_PROXY"
# The web front (MGMT_FRONT_PORT) is the ONE non-transport that may publish
# publicly: it presents the decoy on every path and reverse-proxies the
# dashboards only under a secret path, so a scan sees a website, not management.
# Its byte-for-byte-decoy + secret-gate behaviour is asserted separately below.

# Collapse the lists to single-space-separated so word matching works.
TRANSPORT_ALLOW=$(echo $TRANSPORT_ALLOW)

in_list() { case " $2 " in *" $1 "*) return 0;; *) return 1;; esac; }

# Extract every "<svc>  <ports-entry>" from compose's ports: blocks.
entries=$(awk '
  /^  [a-z0-9_-]+:$/ { svc=$1; sub(/:$/,"",svc) }
  /^    ports:/ {inp=1; next}
  inp && /^      - / { line=$0; sub(/^      - /,"",line); sub(/[ \t]*#.*/,"",line); print svc"\t"line; next }
  inp && /^    [a-z]/ {inp=0}
' "$C")

public_tokens=""
mgmt_public=0
while IFS=$'\t' read -r svc entry; do
    [ -n "$entry" ] || continue
    e="${entry%\"}"; e="${e#\"}"          # strip surrounding quotes
    # Host-bind prefix: loopback or MGMT_BIND => hidden, not public.
    case "$e" in
        '${MGMT_BIND'*|127.0.0.1:*|'[::1]:'*|localhost:*)
            # A management var bound to MGMT_BIND is correct.
            continue
            ;;
    esac
    # Public publish. The host-port token is everything before the first ':'
    # that is NOT part of a ${...:-default}. Pull the leading ${VAR...} name or
    # leading literal number.
    tok=""
    case "$e" in
        '${'*) tok=$(printf '%s' "$e" | sed -E 's/^\$\{([A-Za-z0-9_]+).*/\1/') ;;
        *)     tok=$(printf '%s' "$e" | sed -E 's/^([0-9]+):.*/\1/') ;;
    esac
    # A management port var must never reach this (public) branch.
    if in_list "$tok" "$MGMT_PORT_VARS"; then
        bad "$svc publishes management var \$$tok on the PUBLIC IP (must be \${MGMT_BIND}:...)"
        mgmt_public=1
        continue
    fi
    public_tokens="$public_tokens $tok"
    if ! in_list "$tok" "$TRANSPORT_ALLOW"; then
        bad "$svc publishes '$tok' on the public IP but it is NOT in the transport allowlist"
        echo "        -> if it is a transport, add it to TRANSPORT_ALLOW; if it is management/metrics, bind it to \${MGMT_BIND}."
    fi
done <<EOF
$entries
EOF
[ "$mgmt_public" -eq 0 ] && ok "no management port (admin/Grafana/grafana-proxy) is published on the public IP"
[ -n "$public_tokens" ] && ok "all public ports are known transports [$(echo $public_tokens | tr ' ' '\n' | sort -u | tr '\n' ' ')]"

# --- management access model defaults ----------------------------------------
mgmt_mode_default=$(grep -E '^MGMT_MODE=' "$ENVX" | head -1 | cut -d= -f2-)
[ "$mgmt_mode_default" = "secret-path" ] \
    && ok ".env.example ships MGMT_MODE=secret-path (management consolidated behind the web front)" \
    || bad ".env.example MGMT_MODE default is '$mgmt_mode_default' — must be secret-path"
mgmt_default=$(grep -E '^MGMT_BIND=' "$ENVX" | head -1 | cut -d= -f2-)
[ "$mgmt_default" = "127.0.0.1" ] \
    && ok ".env.example ships MGMT_BIND=127.0.0.1 (management off the public IP by default)" \
    || bad ".env.example MGMT_BIND default is '$mgmt_default' — must be 127.0.0.1"
# The secret path must never ship as a constant — every install generates its own.
slug_default=$(grep -E '^MGMT_SLUG=' "$ENVX" | head -1 | cut -d= -f2-)
[ -z "$slug_default" ] \
    && ok ".env.example ships MGMT_SLUG empty (per-install random, never a shared constant)" \
    || bad ".env.example MGMT_SLUG is non-empty ('$slug_default') — it would be a cross-install constant"
# Every MGMT_BIND use in compose must carry the loopback fallback.
if grep -oE '\$\{MGMT_BIND[^}]*\}' "$C" | grep -qv ':-127.0.0.1}'; then
    bad "a \${MGMT_BIND} use in compose lacks the :-127.0.0.1 loopback default"
else
    ok "every \${MGMT_BIND} in compose defaults to 127.0.0.1"
fi
# All three management services must actually use MGMT_BIND.
for v in $MGMT_PORT_VARS; do
    grep -qE "\\\$\\{MGMT_BIND[^}]*\\}:\\\$\\{$v" "$C" \
        && ok "$v is bound via MGMT_BIND" \
        || bad "$v is not MGMT_BIND-bound — its dashboard would answer on the public IP"
done

# --- the secret-path web front must be indistinguishable from a decoy --------
# The one publicly-published non-transport (MGMT_FRONT_PORT) is only acceptable
# because it serves the decoy on every path and gates management behind a secret
# path. Assert that contract statically so a change can't turn it into a
# fingerprintable responder.
FRONT="$ROOT/scripts/mgmt-front-entrypoint.sh"
if [ -f "$FRONT" ]; then
    # Default location proxies to the decoy → wrong paths are byte-for-byte decoy.
    # (Upstream is held in a variable + resolver so the front survives a missing
    # backend; the decoy host:port must still be the default target.)
    grep -qE 'location / \{' "$FRONT" && grep -q 'decoy:80' "$FRONT" \
        && grep -qE 'proxy_pass .*decoy_upstream' "$FRONT" \
        && ok "web front serves the decoy (proxy_pass to decoy:80) on the default path" \
        || bad "web front does not proxy '/' to the decoy — wrong paths would not match a plain decoy"
    # Management routes are gated on the per-install slug, not a fixed path.
    grep -q 'MGMT_SLUG' "$FRONT" && grep -q '\${SLUG}' "$FRONT" \
        && ok "web front mounts management only under the per-install secret slug" \
        || bad "web front does not gate management behind MGMT_SLUG"
    # The slug must never be hard-coded in the entrypoint.
    if grep -qE 'location /[a-z0-9]{12,}/' "$FRONT"; then
        bad "web front contains a hard-coded slug-like path (must come from MGMT_SLUG)"
    else
        ok "web front has no hard-coded secret path"
    fi
    # No brand/transport string may leak from the front itself.
    if grep -riqE 'moav|reality|wireguard|vless' "$FRONT"; then
        bad "mgmt-front-entrypoint.sh leaks a brand/transport string into the public front"
    else
        ok "mgmt-front-entrypoint.sh leaks no brand/transport string"
    fi
else
    bad "scripts/mgmt-front-entrypoint.sh missing — the secret-path web front is not implemented"
fi
# The web front must only run in secret-path mode (gated off in loopback/public).
grep -q 'resolve_mgmt_mode' "$ROOT/lib/service.sh" \
    && grep -q 'mgmt-front' "$ROOT/lib/service.sh" \
    && ok "lib/service.sh gates the web front to secret-path mode" \
    || bad "lib/service.sh does not gate mgmt-front by MGMT_MODE — it could publish in loopback/public mode"

# --- decoy randomization is present (cohort camouflage) ----------------------
RND="$ROOT/configs/decoy/40-randomize.sh"
WEB="$ROOT/web"
if [ -f "$RND" ]; then
    # Multiple ARCHETYPES so installs don't all look like the same kind of site.
    narch=$(ls "$WEB"/index.html.template "$WEB"/decoy-*.html.template 2>/dev/null | wc -l | tr -d ' ')
    [ "${narch:-0}" -ge 2 ] \
        && ok "decoy ships >=2 site archetypes ($narch) — installs aren't one cohort" \
        || bad "only $narch decoy archetype(s) — every install looks like the same site"
    # The randomizer must actually select among them, randomize the theme, and
    # inject per-deploy entropy.
    grep -q 'decoy-\*.html.template' "$RND" \
        && ok "randomizer selects among the archetype templates" \
        || bad "randomizer does not enumerate the archetype templates"
    ntheme=$(grep -cE '^\s+[0-9]+\) BG_COLOR=' "$RND")
    [ "${ntheme:-0}" -ge 3 ] && ok "decoy randomizes the color theme across >=3 options ($ntheme)" \
        || bad "decoy theme pool too small ($ntheme)"
    grep -q 'RANDOM_COMMENT' "$RND" \
        && ok "decoy injects a per-deploy random marker (changes the page hash)" \
        || bad "decoy has no per-deploy entropy — the body hash is a constant"
    # No archetype may leak a transport/brand string that unmasks the decoy.
    if grep -riqE 'moav|wireguard|reality|xray|vless|v2ray' "$WEB"/*.html.template; then
        bad "a decoy template contains a transport/brand string"
    else
        ok "no decoy template leaks a transport/brand string"
    fi
else
    bad "configs/decoy/40-randomize.sh missing — the decoy is a static cross-install constant"
fi

echo ""
echo "  passed: $pass   failed: $fail"
[ "$fail" -eq 0 ] || exit 1
