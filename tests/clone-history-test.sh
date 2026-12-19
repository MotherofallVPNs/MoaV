#!/bin/bash
# Regression test: the clone chart must accumulate, must never sum uniques, and
# must not fail the workflow when the traffic endpoint is unreadable.
#
# Three things make this chart different from the star one and each has a way to
# go quietly wrong:
#
#   - Traffic is a 14-DAY WINDOW. Days that leave it are gone from the API, so
#     the JSON is the only record. A run that overwrites instead of folding
#     silently truncates history to a fortnight.
#   - UNIQUES ARE DEDUPED PER WINDOW. Adding daily uniques double-counts anyone
#     who cloned on two days; for MoaV that turned 365 into 464. Clones sum,
#     uniques do not.
#   - The endpoint needs PUSH ACCESS, which the default GITHUB_TOKEN cannot be
#     granted (`administration` is not a workflow permission). A 403 is the
#     normal state for a repo without the secret and must not go red.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/gen-clone-history.py"
pass=0; fail=0
ok()  { printf '  ok    %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL  %s\n' "$1"; fail=$((fail+1)); }

echo "clone history: accumulation, unique semantics, and soft failure"

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/out"

# A `gh` that returns a two-day window, or a 403, depending on MODE.
cat > "$TMP/bin/gh" <<'STUB'
#!/bin/bash
case "${MODE:-ok}" in
  403)
    echo "gh: Resource not accessible by integration (HTTP 403)" >&2
    exit 1
    ;;
  *)
    cat <<'JSON'
{"count":30,"uniques":9,"clones":[
 {"timestamp":"2026-02-02T00:00:00Z","count":10,"uniques":4},
 {"timestamp":"2026-02-03T00:00:00Z","count":20,"uniques":7}]}
JSON
    ;;
esac
STUB
chmod +x "$TMP/bin/gh"

# shellcheck disable=SC2120  # callers pass no args today; the pass-through stays
run() { PATH="$TMP/bin:$PATH" CLONE_REPOS="o/r" \
        CLONE_DATA="$TMP/out/clone-history.json" \
        CLONE_OUT="$TMP/out/clone-history.svg" \
        python3 "$SCRIPT" "$@" 2>"$TMP/err"; }

# --- the renderer stands alone, offline -------------------------------------
if python3 "$SCRIPT" --check >/dev/null 2>&1; then
    ok "--check renders without network"
else
    bad "--check failed"
fi

# --- a normal run writes both the state and the chart ------------------------
# shellcheck disable=SC2119
if run && [ -s "$TMP/out/clone-history.json" ] && [ -s "$TMP/out/clone-history.svg" ]; then
    ok "writes history and chart"
else
    bad "first run produced no history or no chart"
fi

# --- history ACCUMULATES past the API window ---------------------------------
# Plant a day the stub never returns; it must survive the next fold.
python3 - "$TMP/out/clone-history.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["o/r"]["days"]["2025-01-01"] = {"count": 5, "uniques": 2}
json.dump(d, open(p, "w"))
PY
# shellcheck disable=SC2119
run
if python3 -c "
import json,sys
d=json.load(open('$TMP/out/clone-history.json'))
sys.exit(0 if '2025-01-01' in d['o/r']['days'] else 1)"; then
    ok "a day outside the API window is retained"
else
    bad "folding dropped history older than the 14-day window"
fi

# --- clones accumulate; uniques are NOT summed -------------------------------
# Planted 5 + stubbed 10 + 20 = 35 clones. Uniques must read the window's own 9,
# never 2+4+7=13.
if grep -q "35 clones since 2025-01-01" "$TMP/out/clone-history.svg"; then
    ok "clone total accumulates across windows"
else
    bad "clone total wrong: $(grep -o '[0-9,]* clones since [0-9-]*' "$TMP/out/clone-history.svg" | head -1)"
fi
if grep -q "9 unique cloners" "$TMP/out/clone-history.svg" \
   && ! grep -q "13 unique" "$TMP/out/clone-history.svg"; then
    ok "uniques come from GitHub's window, not a sum of days"
else
    bad "uniques were summed instead of taken from the window"
fi

# --- a 403 keeps the chart and exits 0 ---------------------------------------
before=$(cat "$TMP/out/clone-history.svg")
# shellcheck disable=SC2119
if MODE=403 run; then
    if [ "$(cat "$TMP/out/clone-history.svg")" = "$before" ] \
       && grep -q "push access" "$TMP/err"; then
        ok "403 re-renders from stored history and names the cause"
    else
        bad "403 exited 0 but mangled the chart or hid the reason"
    fi
else
    bad "403 failed the run; a missing traffic token must not go red"
fi

printf '\n  %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
