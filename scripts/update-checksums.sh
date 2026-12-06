#!/bin/bash
# Pin every artifact the Dockerfiles download, for the versions in .env.example:
# sha256 for release assets, commit for git tags. See docs/devdocs/CHECKSUMS.md.
#
#   update-checksums.sh            add the pins that are missing (downloads them)
#   update-checksums.sh --check    offline: fail if a current version has no pin
#   update-checksums.sh --verify   re-download everything and compare to the pins
#   ... --env FILE                 read the versions from FILE (e.g. a server's .env;
#                                  a version FILE does not set is skipped)
#
# A new GitHub release asset is also compared with the sha256 GitHub recorded at
# upload (the release API's "digest"), when the release has one.
set -euo pipefail

ROOT="${CHECKSUMS_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
DIR="$ROOT/dockerfiles/checksums"
ENV_EXAMPLE="$ROOT/.env.example"
ENV_FILE="$ENV_EXAMPLE"
MODE="add"
while [ $# -gt 0 ]; do
    case "$1" in
        --check|--verify) MODE="$1" ;;
        --env) [ $# -ge 2 ] || { echo "usage: $0 [--check | --verify] [--env FILE]" >&2; exit 2; }
               ENV_FILE="$2"; shift ;;
        *) echo "usage: $0 [--check | --verify] [--env FILE]" >&2; exit 2 ;;
    esac
    shift
done
[ -f "$ENV_FILE" ] || { echo "update-checksums: no such file: $ENV_FILE" >&2; exit 2; }
# shellcheck source=scripts/lib/common.sh
source "$ROOT/scripts/lib/common.sh"   # get_env_val

GH="https://github.com"
# kind component VERSION_VAR url [tag]. {v} is the version without a leading "v".
manifest() {
    cat <<EOF
file sing-box SINGBOX_VERSION $GH/SagerNet/sing-box/releases/download/v{v}/sing-box-{v}-linux-amd64.tar.gz
file sing-box SINGBOX_VERSION $GH/SagerNet/sing-box/releases/download/v{v}/sing-box-{v}-linux-arm64.tar.gz
file sing-box SINGBOX_VERSION $GH/SagerNet/sing-box/releases/download/v{v}/sing-box-{v}-linux-armv7.tar.gz
file sing-box SINGBOX_VERSION $GH/SagerNet/sing-box/releases/download/v{v}/sing-box-{v}-linux-amd64-musl.tar.gz
file sing-box SINGBOX_VERSION $GH/SagerNet/sing-box/releases/download/v{v}/sing-box-{v}-linux-arm64-musl.tar.gz
file sing-box SINGBOX_VERSION $GH/SagerNet/sing-box/releases/download/v{v}/sing-box-{v}-darwin-amd64.tar.gz
file sing-box SINGBOX_VERSION $GH/SagerNet/sing-box/releases/download/v{v}/sing-box-{v}-darwin-arm64.tar.gz
file wstunnel WSTUNNEL_VERSION $GH/erebe/wstunnel/releases/download/v{v}/wstunnel_{v}_linux_amd64.tar.gz
file wstunnel WSTUNNEL_VERSION $GH/erebe/wstunnel/releases/download/v{v}/wstunnel_{v}_linux_arm64.tar.gz
file conduit CONDUIT_VERSION $GH/Psiphon-Inc/conduit/releases/download/release-cli-{v}/conduit-linux-amd64
file conduit CONDUIT_VERSION $GH/Psiphon-Inc/conduit/releases/download/release-cli-{v}/conduit-linux-arm64
file trusttunnel TRUSTTUNNEL_VERSION $GH/TrustTunnel/TrustTunnel/releases/download/v{v}/trusttunnel-v{v}-linux-x86_64.tar.gz
file trusttunnel TRUSTTUNNEL_VERSION $GH/TrustTunnel/TrustTunnel/releases/download/v{v}/trusttunnel-v{v}-linux-aarch64.tar.gz
file trusttunnel-client TRUSTTUNNEL_CLIENT_VERSION $GH/TrustTunnel/TrustTunnelClient/releases/download/v{v}/trusttunnel_client-v{v}-linux-x86_64.tar.gz
file trusttunnel-client TRUSTTUNNEL_CLIENT_VERSION $GH/TrustTunnel/TrustTunnelClient/releases/download/v{v}/trusttunnel_client-v{v}-linux-aarch64.tar.gz
file amneziawg-tools AWGTOOLS_VERSION $GH/amnezia-vpn/amneziawg-tools/releases/download/v{v}/alpine-3.19-amneziawg-tools.zip
file telemt TELEMT_VERSION $GH/telemt/telemt/releases/download/{v}/telemt-x86_64-linux-musl.tar.gz
file telemt TELEMT_VERSION $GH/telemt/telemt/releases/download/{v}/telemt-aarch64-linux-musl.tar.gz
file xray XRAY_VERSION $GH/XTLS/Xray-core/releases/download/v{v}/Xray-linux-64.zip
file xray XRAY_VERSION $GH/XTLS/Xray-core/releases/download/v{v}/Xray-linux-arm64-v8a.zip
file prometheus PROMETHEUS_VERSION $GH/prometheus/prometheus/releases/download/v{v}/prometheus-{v}.linux-amd64.tar.gz
file prometheus PROMETHEUS_VERSION $GH/prometheus/prometheus/releases/download/v{v}/prometheus-{v}.linux-arm64.tar.gz
file node-exporter NODE_EXPORTER_VERSION $GH/prometheus/node_exporter/releases/download/v{v}/node_exporter-{v}.linux-amd64.tar.gz
file node-exporter NODE_EXPORTER_VERSION $GH/prometheus/node_exporter/releases/download/v{v}/node_exporter-{v}.linux-arm64.tar.gz
file grafana GRAFANA_VERSION https://dl.grafana.com/oss/release/grafana-{v}.linux-amd64.tar.gz
file grafana GRAFANA_VERSION https://dl.grafana.com/oss/release/grafana-{v}.linux-arm64.tar.gz
file cadvisor CADVISOR_VERSION $GH/google/cadvisor/releases/download/v{v}/cadvisor-v{v}-linux-amd64
file cadvisor CADVISOR_VERSION $GH/google/cadvisor/releases/download/v{v}/cadvisor-v{v}-linux-arm64
file masterdns MASTERDNS_VERSION $GH/masterking32/MasterDnsVPN/releases/download/v{v}/MasterDnsVPN_Server_Linux_AMD64.tar.gz
file masterdns MASTERDNS_VERSION $GH/masterking32/MasterDnsVPN/releases/download/v{v}/MasterDnsVPN_Server_Linux_ARM64.tar.gz
file lantern-box LANTERN_VERSION $GH/getlantern/lantern-box/releases/download/v{v}/lantern-box_{v}_linux_amd64.tar.gz
file lantern-box LANTERN_VERSION $GH/getlantern/lantern-box/releases/download/v{v}/lantern-box_{v}_linux_arm64.tar.gz
file lantern-box LANTERN_VERSION $GH/getlantern/lantern-box/releases/download/v{v}/lantern-box_{v}_darwin_amd64.tar.gz
file lantern-box LANTERN_VERSION $GH/getlantern/lantern-box/releases/download/v{v}/lantern-box_{v}_darwin_arm64.tar.gz
git amneziawg-go AMNEZIAWG_GO_VERSION $GH/amnezia-vpn/amneziawg-go.git v{v}
git amneziawg-tools AWGTOOLS_VERSION $GH/amnezia-vpn/amneziawg-tools.git v{v}
git dnstt DNSTT_VERSION https://www.bamsoftware.com/git/dnstt.git v{v}
git gooserelay GOOSERELAY_VERSION $GH/kianmhz/GooseRelayVPN.git v{v}
git xray XRAY_VERSION $GH/XTLS/Xray-core.git v{v}
EOF
}

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
    else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

lookup() { [ -f "$1" ] && awk -v k="$2" '$2 == k { print $1; exit }' "$1"; }

# The sha256 GitHub recorded for a release asset, or nothing (older releases,
# no jq, API unreachable or rate-limited). GITHUB_TOKEN raises the rate limit.
github_digest() { # <release-asset-url>
    local rest owner repo tag asset
    case "$1" in "$GH"/*/releases/download/*) ;; *) return 0 ;; esac
    command -v jq >/dev/null 2>&1 || return 0
    rest="${1#"$GH"/}"; owner="${rest%%/*}"; rest="${rest#*/}"; repo="${rest%%/*}"
    rest="${rest#*/releases/download/}"; tag="${rest%/*}"; asset="${rest##*/}"
    curl -fsSL --retry 2 ${GITHUB_TOKEN:+-H "Authorization: Bearer $GITHUB_TOKEN"} \
        "https://api.github.com/repos/$owner/$repo/releases/tags/$tag" 2>/dev/null \
        | jq -r --arg a "$asset" '.assets[]? | select(.name == $a) | .digest // empty' 2>/dev/null \
        | sed -n 's/^sha256://p' | head -n1 || true
}

# The commit a tag points at (peeled when the tag is annotated).
tag_commit() {
    git ls-remote "$1" "refs/tags/$2" "refs/tags/$2^{}" | sort -k2 | tail -n1 | cut -f1
}

work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
mkdir -p "$DIR"
missing=0; mismatched=0; added=0

while read -r kind comp var url tag; do
    ver="$(get_env_val "$var" "$ENV_FILE")"
    if [ -z "$ver" ]; then
        # A server's .env may leave a version out: the Compose default applies.
        [ "$ENV_FILE" = "$ENV_EXAMPLE" ] || continue
        echo "update-checksums: $var is not set in .env.example" >&2; exit 1
    fi
    v="${ver#v}"
    url="${url//\{v\}/$v}"
    if [ "$kind" = file ]; then
        file="$DIR/$comp.sha256"; key="$v/${url##*/}"
    else
        file="$DIR/$comp.commit"; key="${tag//\{v\}/$v}"
    fi
    have="$(lookup "$file" "$key" || true)"

    if [ "$MODE" = "--check" ]; then
        if ! [[ "$have" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]]; then
            echo "  missing  ${file##*/}: $key"; missing=$((missing+1))
        fi
        continue
    fi
    [ "$MODE" = add ] && [ -n "$have" ] && continue

    if [ "$kind" = file ]; then
        curl -fsSL --retry 3 --retry-delay 2 -o "$work/asset" "$url" \
            || { echo "update-checksums: download failed: $url" >&2; exit 1; }
        got="$(sha256_of "$work/asset")"; rm -f "$work/asset"
        if [ "$MODE" = add ]; then
            gh_sum="$(github_digest "$url")"
            if [ -n "$gh_sum" ] && [ "$gh_sum" != "$got" ]; then
                echo "update-checksums: $key: downloaded $got, GitHub recorded $gh_sum. Not pinned." >&2
                exit 1
            fi
            [ -n "$gh_sum" ] && echo "  github   $key: matches the digest GitHub recorded"
        fi
    else
        got="$(tag_commit "$url" "$key")"
        [ -n "$got" ] || { echo "update-checksums: no tag $key in $url" >&2; exit 1; }
    fi

    if [ "$MODE" = "--verify" ]; then
        if [ "$got" = "$have" ]; then echo "  ok       $key"
        else echo "  MISMATCH $key: pinned ${have:-none}, upstream $got"; mismatched=$((mismatched+1)); fi
        continue
    fi

    if [ ! -f "$file" ]; then
        if [ "$kind" = file ]; then echo "# $comp release assets: <sha256>  <version>/<asset>" > "$file"
        else echo "# $comp tags ($url): <commit>  <tag>" > "$file"; fi
        echo "# Checked by dockerfiles/fetch-verified.sh; see docs/devdocs/CHECKSUMS.md" >> "$file"
    fi
    echo "$got  $key" >> "$file"
    echo "  added    ${file##*/}: $key"; added=$((added+1))
done < <(manifest)

case "$MODE" in
    --check)
        [ "$missing" -eq 0 ] || { echo "FAILED: $missing pin(s) missing. Run scripts/update-checksums.sh"; exit 1; }
        echo "PASSED: every version in ${ENV_FILE##*/} is pinned" ;;
    --verify)
        [ "$mismatched" -eq 0 ] || { echo "FAILED: $mismatched pin(s) differ from upstream"; exit 1; }
        echo "PASSED: every pin matches upstream" ;;
    *)  echo "$added pin(s) added" ;;
esac
