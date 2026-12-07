#!/usr/bin/env bash
# e2e harness: save the ENABLE_*-derived profile set as DEFAULT_PROFILES.
# Usage: e2e-enabled-profiles.sh [env-file]     (default: the checkout's .env)
#
# `moav bootstrap --yes` builds and starts the saved DEFAULT_PROFILES as they
# are. `all` is a compose profile holding every service, and only `moav start
# all` expands it through the ENABLE_* flags. So a domainless .env that saved
# `all` had bootstrap start trusttunnel (no vpn.toml without a certificate) and
# dns-router (no backend left to route); both crash-looped, and the later
# `moav start all` does not take a running container down.
#
# `moav domainless` and the installer never save `all` with protocols off: they
# save this derived set, computed by the same derive_enabled_profiles. Monitoring
# has no ENABLE_* default, so it is kept unless ENABLE_MONITORING=false, as the
# `all` profile kept it.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
env_file="${1:-$ROOT/.env}"
[ -f "$env_file" ] || { echo "::error::no .env file at $env_file"; exit 1; }

profiles=$(
    set +u
    # shellcheck disable=SC2034  # read by the sourced lib/service.sh
    SCRIPT_DIR="$ROOT"
    info() { :; }
    # shellcheck source=../scripts/lib/common.sh
    source "$ROOT/scripts/lib/common.sh"   # get_env_val
    # shellcheck source=../lib/service.sh
    source "$ROOT/lib/service.sh"          # derive_enabled_profiles
    p=$(derive_enabled_profiles "$env_file")
    [[ "$(profile_enabled monitoring "$env_file")" == "true" ]] && p="$p monitoring"
    printf '%s' "$p"
) || { echo "::error::could not derive the enabled profiles from $env_file"; exit 1; }
profiles="${profiles# }"
[ -n "$profiles" ] || { echo "::error::no profile is enabled in $env_file"; exit 1; }

if grep -q '^DEFAULT_PROFILES=' "$env_file"; then
    sed -i.bak "s|^DEFAULT_PROFILES=.*|DEFAULT_PROFILES=\"${profiles}\"|" "$env_file"
    rm -f "$env_file.bak"
else
    echo "DEFAULT_PROFILES=\"${profiles}\"" >> "$env_file"
fi
echo "DEFAULT_PROFILES=\"${profiles}\""
