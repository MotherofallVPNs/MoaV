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

echo "traffic history: accumulation, unique semantics, and soft failure"

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/out"

# A `gh` that returns a two-day window (keyed per endpoint), or a 403,
# depending on MODE. The last argument is the API path.
cat > "$TMP/bin/gh" <<'STUB'
#!/bin/bash
case "${MODE:-ok}" in
  403)
    echo "gh: Resource not accessible by integration (HTTP 403)" >&2
    exit 1
    ;;
  *)
    for arg in "$@"; do path="$arg"; done
    if [[ "$path" == */traffic/views ]]; then
      cat <<'JSON'
{"count":300,"uniques":90,"views":[
 {"timestamp":"2026-02-02T00:00:00Z","count":100,"uniques":40},
 {"timestamp":"2026-02-03T00:00:00Z","count":200,"uniques":70}]}
JSON
    else
      cat <<'JSON'
{"count":30,"uniques":9,"clones":[
 {"timestamp":"2026-02-02T00:00:00Z","count":10,"uniques":4},
 {"timestamp":"2026-02-03T00:00:00Z","count":20,"uniques":7}]}
JSON
    fi
    ;;
esac
STUB
chmod +x "$TMP/bin/gh"

# shellcheck disable=SC2120  # callers pass no args today; the pass-through stays
run() { PATH="$TMP/bin:$PATH" CLONE_REPOS="${REPOS_OVERRIDE:-o/r}" \
        CLONE_DATA="$TMP/out/clone-history.json" \
        CLONE_OUT="$TMP/out/clone-history.svg" \
        VIEW_DATA="$TMP/out/view-history.json" \
        VIEW_OUT="$TMP/out/view-history.svg" \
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

# --- the "last 14 days" counter ignores older history -------------------------
# The planted 2025-01-01 day is far outside 14 days of the newest stored day, so
# the recent counter must read the window's own 10+20=30, not 35.
if grep -q "last 14 days: 30 clones" "$TMP/out/clone-history.svg"; then
    ok "recent counter sums only the trailing 14 days"
else
    bad "recent counter wrong: $(grep -o 'last 14 days: [0-9,]* clones' "$TMP/out/clone-history.svg" | head -1)"
fi

# --- views: same machinery, own endpoint, own JSON ----------------------------
# shellcheck disable=SC2119
if run --metric views && [ -s "$TMP/out/view-history.json" ] \
   && [ -s "$TMP/out/view-history.svg" ]; then
    ok "views run writes its own history and chart"
else
    bad "views run produced no history or no chart"
fi
# Plant an out-of-window day; it must survive the next fold, same as clones.
python3 - "$TMP/out/view-history.json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["o/r"]["days"]["2025-01-01"] = {"count": 50, "uniques": 20}
json.dump(d, open(p, "w"))
PY
run --metric views
if python3 -c "
import json,sys
d=json.load(open('$TMP/out/view-history.json'))
sys.exit(0 if '2025-01-01' in d['o/r']['days'] else 1)"; then
    ok "views: a day outside the API window is retained"
else
    bad "views folding dropped history older than the 14-day window"
fi
# Planted 50 + stubbed 100 + 200 = 350 views; uniques must read the window's own
# 90, never 40+70=110. Recent counter excludes the planted day: 300.
if grep -q "350 views since 2025-01-01" "$TMP/out/view-history.svg" \
   && grep -q "last 14 days: 300 views" "$TMP/out/view-history.svg" \
   && grep -q "90 unique visitors" "$TMP/out/view-history.svg" \
   && ! grep -q "110 unique" "$TMP/out/view-history.svg"; then
    ok "views accumulate; visitor uniques come from the window"
else
    bad "views totals wrong: $(grep -o '[0-9,]* views since [0-9-]*' "$TMP/out/view-history.svg" | head -1)"
fi
# The views JSON must never leak into the clone one or vice versa.
if ! grep -q "views" "$TMP/out/clone-history.svg" \
   && ! grep -q "350 views" "$TMP/out/clone-history.svg"; then
    ok "clone and view histories stay separate"
else
    bad "views leaked into the clone chart"
fi

# --- multi-repo: every repo gets a chart, the primary keeps its filename ------
rm -f "$TMP/out"/*.json "$TMP/out"/*.svg
# shellcheck disable=SC2119
if REPOS_OVERRIDE="o/r,o/second-repo" run \
   && [ -s "$TMP/out/clone-history.svg" ] \
   && [ -s "$TMP/out/clone-history-second-repo.svg" ] \
   && grep -q "o/second-repo" "$TMP/out/clone-history-second-repo.svg"; then
    ok "a second repo renders to a suffixed chart"
else
    bad "multi-repo run did not produce a chart per repo"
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
