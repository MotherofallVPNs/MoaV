#!/bin/sh
# Download a build artifact, or check a git checkout, against the pins in
# dockerfiles/checksums/. How to add a pin: docs/devdocs/CHECKSUMS.md
#
#   fetch-verified.sh fetch  <sums-file> <version> <url> <dest>
#   fetch-verified.sh commit <pins-file> <tag> <git-dir>
#
# Exit: 0 verified, or no pin for this version (warned, used as is);
#       1 mismatch with the pin (nothing installed); 2 usage;
#       4 download failed (nothing installed).
# Every warning and mismatch starts with a MOAV-CHECKSUM-* tag: `moav build`
# greps for it to block only the image that hit it.
set -eu

lookup() { awk -v k="$2" '$2 == k { print $1; exit }' "$1"; }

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

# An old or not-yet-pinned version still builds: nothing to compare against.
unpinned() { # <what> <key> <pins-file> <actual>
    echo "MOAV-CHECKSUM-UNPINNED artifact=${2#*/} version=${2%%/*} pins=${3##*/} actual=$4" >&2
    echo "WARNING: no pinned $1 for $2, so it was NOT verified. The build continues." >&2
    echo "WARNING: to verify it, set the version back to the .env.example default or pin it" >&2
    echo "WARNING: with scripts/update-checksums.sh (docs/devdocs/CHECKSUMS.md)." >&2
}

mismatch() { # <what> <key> <pins-file> <expected> <actual>
    echo "MOAV-CHECKSUM-MISMATCH artifact=${2#*/} version=${2%%/*} pins=${3##*/} expected=$4 actual=$5" >&2
    echo "ERROR: $1 mismatch for $2: expected $4, got $5." >&2
    echo "ERROR: nothing was installed from it. Unless it is optional, this image is NOT built;" >&2
    echo "ERROR: the rest of the stack is unaffected." >&2
    echo "ERROR: fix: check the upstream release page. Only if upstream re-published the asset, update" >&2
    echo "ERROR: its line in dockerfiles/checksums/${3##*/}; otherwise report it to MoaV, do not re-pin." >&2
}

cmd="${1:-}"
case "$cmd" in
    fetch)
        [ $# -eq 5 ] || { echo "usage: $0 fetch <sums-file> <version> <url> <dest>" >&2; exit 2; }
        sums="$2"; url="$4"; dest="$5"
        key="$3/${url##*/}"
        expected="$(lookup "$sums" "$key")"
        tries=0
        while :; do
            if ! download "$url" "$dest"; then
                rm -f "$dest"
                echo "Download failed: $url" >&2
                exit 4
            fi
            actual="$(sha256_of "$dest")"
            if [ -z "$expected" ]; then
                unpinned SHA256 "$key" "$sums" "$actual"
                exit 0
            fi
            [ "$expected" = "$actual" ] && break
            # One fresh download first: a truncated or proxied body is not tampering.
            tries=$((tries + 1))
            if [ "$tries" -ge 2 ]; then
                rm -f "$dest"
                mismatch SHA256 "$key" "$sums" "$expected" "$actual"
                exit 1
            fi
            echo "SHA256 differs for ${key} (got ${actual}), downloading once more..." >&2
        done
        echo "SHA256 OK (${actual}) ${key}"
        ;;
    commit)
        [ $# -eq 4 ] || { echo "usage: $0 commit <pins-file> <tag> <git-dir>" >&2; exit 2; }
        pins="$2"; tag="$3"; dir="$4"
        expected="$(lookup "$pins" "$tag")"
        actual="$(git -C "$dir" rev-parse HEAD)"
        if [ -z "$expected" ]; then
            unpinned commit "$tag" "$pins" "$actual"
            exit 0
        fi
        if [ "$expected" != "$actual" ]; then
            mismatch Commit "$tag" "$pins" "$expected" "$actual"
            exit 1
        fi
        echo "Commit OK (${actual}) ${tag}"
        ;;
    *)
        echo "usage: $0 fetch|commit ..." >&2
        exit 2
        ;;
esac
