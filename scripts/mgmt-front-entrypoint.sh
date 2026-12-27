#!/bin/sh
# =============================================================================
# MGMT-FRONT entrypoint — the secret-path management web front.
#
# In MGMT_MODE=secret-path the box's management access is consolidated behind
# one TLS front. This nginx:
#   * serves the ordinary decoy site (reverse-proxied byte-for-byte from the
#     decoy container) on EVERY path — so a scan, a wrong path, or a guessed
#     slug is indistinguishable from a plain decoy install;
#   * reverse-proxies the admin dashboard and Grafana ONLY under a long,
#     per-install random secret path (MGMT_SLUG).
# The standalone admin/Grafana ports stay off the public IP (loopback); this
# front is the only public management entry, and it looks like a website.
# =============================================================================

set -eu
# `set -o pipefail` is a POSIX special builtin: a failed enable exits a
# non-interactive shell outright even with `|| true`. dash has no pipefail.
# Probe in a subshell, then enable only if supported (same pattern as the other
# nginx entrypoints).
# shellcheck disable=SC3040  # probed first, enabled only where the shell has it
if ( set -o pipefail 2>/dev/null ); then set -o pipefail; fi

echo "[mgmt-front] Starting secret-path management web front"

MGMT_FRONT_PORT="${MGMT_FRONT_PORT:-2053}"

# Sanitise the slug: only [A-Za-z0-9_-] may reach the nginx config (defence
# against config injection, and a hard guarantee the location is a single
# path segment). An empty/invalid slug means "no management route" — the front
# then serves ONLY the decoy, which is the safe failure mode.
RAW_SLUG="${MGMT_SLUG:-}"
SLUG=$(printf '%s' "$RAW_SLUG" | tr -cd 'A-Za-z0-9_-')
if [ -z "$SLUG" ]; then
    echo "[mgmt-front] WARNING: MGMT_SLUG unset/invalid — serving decoy only (no management route)"
fi

# --- find certificates (same logic as grafana-proxy) -------------------------
find_certificates() {
    for cert_dir in /certs/live/*/; do
        if [ -d "$cert_dir" ]; then
            key_path="${cert_dir}privkey.pem"
            cert_path="${cert_dir}fullchain.pem"
            if [ -f "$key_path" ] && [ -f "$cert_path" ]; then
                echo "$key_path $cert_path"
                return 0
            fi
        fi
    done
    if [ -f "/certs/selfsigned/privkey.pem" ] && [ -f "/certs/selfsigned/fullchain.pem" ]; then
        echo "/certs/selfsigned/privkey.pem /certs/selfsigned/fullchain.pem"
        return 0
    fi
    return 1
}

waited=0
while [ $waited -lt 30 ]; do
    # `|| true`: var=$(cmd) propagates the non-zero when no cert exists yet;
    # under -e that would kill the front before certbot issues.
    certs=$(find_certificates) || true
    [ -n "${certs:-}" ] && break
    echo "[mgmt-front] Waiting for certificates..."
    sleep 5
    waited=$((waited + 5))
done
certs=$(find_certificates) || true
if [ -z "${certs:-}" ]; then
    echo "[mgmt-front] ERROR: No certificates found, cannot start"
    exit 1
fi
key_file=$(echo "$certs" | cut -d' ' -f1)
cert_file=$(echo "$certs" | cut -d' ' -f2)
echo "[mgmt-front] Using certificates: $cert_file"
echo "[mgmt-front] Listening on :8443 (host port ${MGMT_FRONT_PORT})"
[ -n "$SLUG" ] && echo "[mgmt-front] Management route mounted under a secret path"

# --- render nginx config -----------------------------------------------------
# The default location proxies to the decoy container, so EVERY non-secret
# request returns exactly what a plain decoy install returns (same body, same
# status, same nginx). Only the two secret-path locations reach management.
{
cat << EOF
server {
    listen 8443 ssl;
    http2 on;
    server_name _;

    ssl_certificate $cert_file;
    ssl_certificate_key $key_file;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers HIGH:!aNULL:!MD5;

    # Match a plain decoy install exactly: keep the default "Server: nginx/<ver>"
    # (server_tokens on) so a wrong-path response is byte-for-byte the decoy's,
    # and keep redirects relative so the internal :8443 never leaks to a client.
    absolute_redirect off;
    proxy_intercept_errors off;

    # Resolve upstreams at REQUEST time via Docker's embedded DNS, not at
    # startup. Upstream names are held in variables for the same reason: if the
    # admin or Grafana container is not running (e.g. a transports-only or
    # monitoring-only deploy) nginx must still start and keep serving the decoy,
    # rather than refuse to load ("host not found in upstream"). A missing
    # backend then yields a 502 only on its own secret path, never a dead front.
    resolver 127.0.0.11 ipv6=off valid=30s;

EOF

if [ -n "$SLUG" ]; then
cat << EOF
    # --- admin dashboard (strip the /<slug>/admin prefix; FastAPI serves at
    #     root and is made prefix-aware via X-Forwarded-Prefix) ---
    location = /${SLUG}/admin { return 301 /${SLUG}/admin/; }
    location /${SLUG}/admin/ {
        set \$admin_upstream "admin:8443";
        rewrite ^/${SLUG}/admin/(.*)\$ /\$1 break;
        proxy_pass https://\$admin_upstream;
        proxy_ssl_verify off;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_set_header X-Forwarded-Prefix /${SLUG}/admin;
        proxy_read_timeout 300s;
    }

    # --- Grafana (keep the /<slug>/grafana prefix; Grafana is configured with
    #     serve_from_sub_path so it prefixes its own assets) ---
    location = /${SLUG}/grafana { return 301 /${SLUG}/grafana/; }
    location /${SLUG}/grafana/ {
        set \$grafana_upstream "grafana:3000";
        # Grafana serves TLS on :3000 whenever a cert exists (and this front only
        # runs when one does), so proxy over https; same as the grafana-proxy.
        proxy_pass https://\$grafana_upstream;
        proxy_ssl_verify off;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        # WebSocket for live panels
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 300s;
    }

EOF
fi

cat << EOF
    # --- everything else is the decoy, byte-for-byte ---
    location / {
        set \$decoy_upstream "decoy:80";
        proxy_pass http://\$decoy_upstream;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
    }
}
EOF
} > /etc/nginx/conf.d/default.conf

echo "[mgmt-front] Configuration generated, starting nginx..."
exec nginx -g "daemon off;"
