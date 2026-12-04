#!/bin/bash
# Every artifact a Dockerfile downloads is checked against a pinned sha256 (or a
# pinned commit for a git tag), and the pins cover the versions in .env.example.
# A mismatch blocks one image; a version with no pin warns and still builds.
# Static + offline: the helper is exercised on file:// URLs and a scratch repo.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HELPER="$ROOT/dockerfiles/fetch-verified.sh"
SUMS="$ROOT/dockerfiles/checksums"
pass=0; fail=0
ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }

echo "pinned checksums for downloaded build artifacts"

# --- 1. every version in .env.example has its pins ----------------------------
if out="$(bash "$ROOT/scripts/update-checksums.sh" --check 2>&1)"; then
    ok "every version in .env.example is pinned"
else
    bad "pins are missing (run scripts/update-checksums.sh):"
    sed 's/^/        /' <<<"$out"
fi

# --- 2. pin files are well-formed ---------------------------------------------
malformed="$(grep -HnvE '^(#.*|[0-9a-f]{64}  [^ ]+)$' "$SUMS"/*.sha256; grep -HnvE '^(#.*|[0-9a-f]{40}  [^ ]+)$' "$SUMS"/*.commit)"
[ -z "$malformed" ] && ok "pin files are well-formed" || { bad "malformed pin lines:"; sed 's/^/        /' <<<"$malformed"; }

# --- 3. no Dockerfile downloads around the helper -----------------------------
# Slipstream (server, and its client stage's SHA256SUMS) carries its own inline
# check; the client HEALTHCHECK curl is a probe, not a download.
raw="$(grep -nE '(curl|wget) +["-]|^ADD +https?:' "$ROOT"/dockerfiles/Dockerfile.* \
        | grep -vE 'Dockerfile\.slipstream:|slipstream|Dockerfile\.client:.*/SHA256SUMS"|CMD curl' || true)"
[ -z "$raw" ] && ok "no unverified curl/wget/ADD download in dockerfiles/" \
    || { bad "downloads that skip fetch-verified.sh:"; sed 's/^/        /' <<<"$raw"; }

unchecked=""
for f in "$ROOT"/dockerfiles/Dockerfile.*; do
    clones="$(grep -vE '^[[:space:]]*#' "$f" | grep -c 'git clone')"
    checks="$(grep -c 'fetch-verified.sh commit' "$f")"
    [ "$clones" -eq "$checks" ] || unchecked="$unchecked ${f##*/}($clones clone/$checks check)"
done
[ -z "$unchecked" ] && ok "every git clone in dockerfiles/ is followed by a commit check" \
    || bad "git clones without a commit check:$unchecked"

# Each pin file a Dockerfile mounts must exist.
missing=""
for p in $(grep -hoE 'dockerfiles/checksums/[a-z0-9-]+\.(sha256|commit)' "$ROOT"/dockerfiles/Dockerfile.* | sort -u); do
    [ -f "$ROOT/$p" ] || missing="$missing $p"
done
[ -z "$missing" ] && ok "every pin file a Dockerfile mounts exists" || bad "missing pin files:$missing"

# --- 4. the helper: verified, mismatch, no pin, download failure --------------
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
printf 'artifact\n' > "$work/tool.tar.gz"
if command -v sha256sum >/dev/null 2>&1; then good="$(sha256sum "$work/tool.tar.gz" | cut -d' ' -f1)"
else good="$(shasum -a 256 "$work/tool.tar.gz" | cut -d' ' -f1)"; fi
wrong="$(printf '%064d' 0)"
printf '# comment\n%s  1.0/tool.tar.gz\n%s  2.0/tool.tar.gz\n' "$good" "$wrong" > "$work/sums"
url="file://$work/tool.tar.gz"

run() { sh "$HELPER" "$@" >"$work/out" 2>&1; echo $?; }

rc="$(run fetch "$work/sums" 1.0 "$url" "$work/dest")"
[ "$rc" = 0 ] && cmp -s "$work/dest" "$work/tool.tar.gz" && grep -q "SHA256 OK ($good)" "$work/out" \
    && ok "matching sha256: exit 0, file kept" || bad "matching sha256: exit $rc ($(tr '\n' ' ' < "$work/out"))"

rm -f "$work/dest"
rm -f "$work/dest"
rc="$(run fetch "$work/sums" 2.0 "$url" "$work/dest")"
[ "$rc" = 1 ] && [ ! -e "$work/dest" ] \
    && grep -q "^MOAV-CHECKSUM-MISMATCH artifact=tool.tar.gz version=2.0 pins=sums expected=$wrong actual=$good$" "$work/out" \
    && grep -q 'fix:' "$work/out" && grep -q 'downloading once more' "$work/out" \
    && ok "sha256 mismatch: retried once, exit 1, file removed, greppable line with the fix" \
    || bad "sha256 mismatch: exit $rc, dest $([ -e "$work/dest" ] && echo kept || echo removed) ($(tr '\n' ' ' < "$work/out"))"

rc="$(run fetch "$work/sums" 3.0 "$url" "$work/dest")"
[ "$rc" = 0 ] && cmp -s "$work/dest" "$work/tool.tar.gz" \
    && grep -q "^MOAV-CHECKSUM-UNPINNED artifact=tool.tar.gz version=3.0 pins=sums actual=$good$" "$work/out" \
    && grep -q 'build continues' "$work/out" \
    && ok "version without a pin: warns loudly, exit 0, file kept (never fails a build)" \
    || bad "version without a pin: exit $rc ($(tr '\n' ' ' < "$work/out"))"

rm -f "$work/dest"
rc="$(run fetch "$work/sums" 1.0 "file://$work/absent/tool.tar.gz" "$work/dest")"
[ "$rc" = 4 ] && [ ! -e "$work/dest" ] \
    && ok "download failure: exit 4 (distinct from a failed check)" || bad "download failure: exit $rc"

# --- 5. the helper: git tag -> pinned commit -----------------------------------
repo="$work/repo"
git init -q "$repo" && git -C "$repo" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m one
head="$(git -C "$repo" rev-parse HEAD)"
printf '%s  v1\n%s  v2\n' "$head" "$(printf '%040d' 0)" > "$work/commits"

rc="$(run commit "$work/commits" v1 "$repo")"
[ "$rc" = 0 ] && ok "tag at the pinned commit: exit 0" || bad "tag at the pinned commit: exit $rc"
rc="$(run commit "$work/commits" v2 "$repo")"
[ "$rc" = 1 ] && grep -q '^MOAV-CHECKSUM-MISMATCH .*expected=0\{40\} actual='"$head" "$work/out" \
    && ok "tag moved off the pinned commit: exit 1" || bad "moved tag: exit $rc"
rc="$(run commit "$work/commits" v3 "$repo")"
[ "$rc" = 0 ] && grep -q "^MOAV-CHECKSUM-UNPINNED .*actual=$head" "$work/out" \
    && ok "tag without a pin: warns, exit 0" || bad "tag without a pin: exit $rc"

echo ""
if [ "$fail" -gt 0 ]; then echo "FAILED ($fail failed, $pass passed)"; exit 1; fi
echo "PASSED ($pass checks)"
