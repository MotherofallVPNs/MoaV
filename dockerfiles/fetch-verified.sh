#!/bin/sh
# Download a build artifact, or check a git checkout, against the pins in
# dockerfiles/checksums/. How to add a pin: docs/devdocs/CHECKSUMS.md
#
#   fetch-verified.sh fetch  <sums-file> <version> <url> <dest>
#   fetch-verified.sh commit <pins-file> <tag> <git-dir>
#
# Exit: 0 verified, 1 no pin or mismatch, 4 download failed (nothing installed).
set -eu

lookup() { awk -v k="$2" '$2 == k { print $1; exit }' "$1"; }

no_pin() {
    echo "No pinned $1 for $2 in ${3##*/}." >&2
    echo "Set the version back to the .env.example default, or add the pin:" >&2
    echo "scripts/update-checksums.sh (see docs/devdocs/CHECKSUMS.md)." >&2
    exit 1
}

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | cut -d' ' -f1
    else
        shasum -a 256 "$1" | cut -d' ' -f1
    fi
}

download() {
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --retry 3 --retry-delay 2 -o "$2" "$1"
    else
        wget -qO "$2" "$1"
    fi
}

cmd="${1:-}"
case "$cmd" in
    fetch)
        [ $# -eq 5 ] || { echo "usage: $0 fetch <sums-file> <version> <url> <dest>" >&2; exit 1; }
        sums="$2"; url="$4"; dest="$5"
        key="$3/${url##*/}"
        expected="$(lookup "$sums" "$key")"
        [ -n "$expected" ] || no_pin SHA256 "$key" "$sums"
        if ! download "$url" "$dest"; then
            rm -f "$dest"
            echo "Download failed: $url" >&2
            exit 4
        fi
        actual="$(sha256_of "$dest")"
        if [ "$expected" != "$actual" ]; then
            rm -f "$dest"
            echo "SHA256 mismatch for ${key}: expected ${expected}, got ${actual}" >&2
            exit 1
        fi
        echo "SHA256 OK (${actual}) ${key}"
        ;;
    commit)
        [ $# -eq 4 ] || { echo "usage: $0 commit <pins-file> <tag> <git-dir>" >&2; exit 1; }
        pins="$2"; tag="$3"; dir="$4"
        expected="$(lookup "$pins" "$tag")"
        [ -n "$expected" ] || no_pin commit "$tag" "$pins"
        actual="$(git -C "$dir" rev-parse HEAD)"
        if [ "$expected" != "$actual" ]; then
            echo "Commit mismatch for ${tag}: expected ${expected}, got ${actual}" >&2
            exit 1
        fi
        echo "Commit OK (${actual}) ${tag}"
        ;;
    *)
        echo "usage: $0 fetch|commit ..." >&2
        exit 1
        ;;
esac
