#!/usr/bin/env python3
"""Render clone-history.svg / view-history.svg from this repo's own traffic.

Why this needs stored state, unlike gen-charts.py: GitHub's traffic API returns
a FOURTEEN DAY window and nothing older. There is no lifetime total to read --
/repos/{owner}/{repo}/traffic/clones and /traffic/views answer with at most 14
daily rows, so a day that drops out of that window is gone from the API forever.
The history therefore lives in clone-history.json / view-history.json on the
chart branch, exactly like star-history.json, and each run folds the current
window into it.

That overlap is the durability: running daily against a 14-day window means up to
thirteen consecutive runs can fail without losing a single day. The newest window
is treated as authoritative for the days it covers, because GitHub revises recent
counts for a while after the fact.

    python3 scripts/gen-clone-history.py                  # clones: fold, render
    python3 scripts/gen-clone-history.py --metric views   # views: same, own JSON
    python3 scripts/gen-clone-history.py --check          # offline: renderer only

Both metrics share this one script because the endpoints are twins: same auth,
same window, same response shape (the daily list is keyed `clones` or `views`,
uniques mean cloners or visitors). Views live in their own JSON so the already
accumulating clone-history.json keeps its exact shape and nothing breaks.

CREDENTIAL, and it is not the same story as the star chart. Traffic is NOT
public: the endpoint needs push access to the repo. A fine-grained PAT does
satisfy it with Administration:read -- which is the opposite of /stargazers,
where no fine-grained permission works at all. The workflow's default
GITHUB_TOKEN does NOT: `administration` is not among the permissions a workflow
can grant it, so it 403s no matter what the permissions block says. Point
CLONE_TOKEN at a token that has it. Without one this still exits 0 and re-renders
from the accumulated JSON, so a missing secret degrades to a stale chart rather
than a red workflow.

The counter reads "since <first date>", never "total", because the accumulated
sum starts the day the JSON did and GitHub cannot backfill what preceded it.
Calling that an all-time total would be a lie by rounding.

UNIQUES DO NOT SUM. GitHub dedupes unique cloners/visitors within the window it
reports, so adding up daily uniques double-counts anyone who came on two days --
for this repo that inflated 365 into 464. Counts are additive and are
accumulated; uniques are reported only as GitHub's own figure for its current
window, stored per run as `window_uniques`. There is no sound way to build a
lifetime unique count out of daily rows, so the chart does not pretend to have
one.
"""
import argparse
import json
import os
import re
import subprocess
import sys
from datetime import datetime, timedelta, timezone

# Everything that differs between the two traffic endpoints, in one place.
# noun/unique_noun are user-facing counter words; rows_key is the response key.
METRICS = {
    "clones": {
        "endpoint": "clones", "rows_key": "clones",
        "noun": "clones", "unique_noun": "unique cloners",
        "title": "Clones", "legend": "clones/day", "line_legend": "total",
        "data_env": "CLONE_DATA", "data_default": "assets/clone-history.json",
        "out_env": "CLONE_OUT", "out_default": "assets/clone-history.svg",
        "merge_env": "CLONE_DATA_MERGE",
        "aria": "Clone traffic",
    },
    "views": {
        "endpoint": "views", "rows_key": "views",
        "noun": "views", "unique_noun": "unique visitors",
        "title": "Views", "legend": "views/day", "line_legend": "total",
        "data_env": "VIEW_DATA", "data_default": "assets/view-history.json",
        "out_env": "VIEW_OUT", "out_default": "assets/view-history.svg",
        "merge_env": "VIEW_DATA_MERGE",
        "aria": "View traffic",
    },
}

REPOS = [r.strip() for r in os.environ.get(
    "CLONE_REPOS", "MotherofallVPNs/MoaV").split(",") if r.strip()]
# Pinned for the same reason gen-star-history.py pins it: an unversioned call to
# a restricted endpoint fails in ways that look like a permissions problem.
API_VERSION = os.environ.get("CLONE_API_VERSION", "2026-03-10")
# Plot at most this many trailing days, so the chart stays legible as the history
# grows. The JSON keeps everything regardless.
WINDOW_DAYS = int(os.environ.get("CLONE_WINDOW_DAYS", "90"))
# The counter's "last 14 days" span: GitHub's own window size, so the number on
# the chart matches what the repo's Insights > Traffic page shows.
RECENT_DAYS = 14

SKIPPED = []    # repos we could not read, reported once at the end

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from chartkit import (  # noqa: E402
    INK, MUTED, CYAN, GREEN, esc, text, frame, hgrid,
)


def fetch_window(repo, metric):
    """The API's 14-day window as {date: {"count": n, "uniques": m}}.

    None when the repo cannot be read. That is not an error: see the module
    docstring -- no token means render from what we already have.
    """
    cmd = ["gh", "api", "-H", f"X-GitHub-Api-Version: {API_VERSION}",
           f"repos/{repo}/traffic/{metric['endpoint']}"]
    env = dict(os.environ)
    token = os.environ.get("CLONE_TOKEN", "")
    if token:
        env["GH_TOKEN"] = token
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, env=env, timeout=60)
    except (OSError, subprocess.SubprocessError) as exc:
        SKIPPED.append(f"{repo}: {exc}")
        return None
    if out.returncode != 0:
        detail = (out.stderr or "").strip().splitlines()
        hint = detail[-1][:120] if detail else f"exit {out.returncode}"
        # 403 here means "this token lacks push access", which is the expected
        # state for a default GITHUB_TOKEN -- say so rather than just the code.
        if "403" in hint or "Resource not accessible" in hint:
            hint += "  (traffic needs push access: see CLONE_TOKEN)"
        SKIPPED.append(f"{repo}: {hint}")
        return None
    try:
        payload = json.loads(out.stdout)
    except ValueError as exc:
        SKIPPED.append(f"{repo}: unparseable response ({exc})")
        return None
    rows = payload.get(metric["rows_key"])
    if not isinstance(rows, list):
        SKIPPED.append(f"{repo}: response carried no '{metric['rows_key']}' list")
        return None
    window = {}
    for row in rows:
        stamp = row.get("timestamp")
        if not stamp:
            continue
        day = stamp[:10]
        window[day] = {"count": int(row.get("count") or 0),
                       "uniques": int(row.get("uniques") or 0)}
    # Deduped across the whole window by GitHub; kept separately because it
    # cannot be reconstructed from the daily rows above.
    return window, int(payload.get("uniques") or 0)


def load(path):
    if not path or not os.path.exists(path):
        return {}
    try:
        with open(path, encoding="utf-8") as fh:
            data = json.load(fh)
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def fold(history, repo, window, window_uniques):
    """Merge one window into the history. The window wins for days it covers."""
    entry = history.setdefault(repo, {})
    days = entry.setdefault("days", {})
    added = 0
    for day, row in sorted(window.items()):
        if day not in days:
            added += 1
        days[day] = row
    entry["window_uniques"] = window_uniques
    entry["window_days"] = len(window)
    entry["updated"] = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    return added


def series(entry, window_days):
    """[(date, count, uniques), ...] oldest first, trimmed to the plot window."""
    days = entry.get("days") or {}
    rows = sorted((d, v.get("count", 0), v.get("uniques", 0)) for d, v in days.items())
    if window_days > 0 and rows:
        cutoff = (datetime.strptime(rows[-1][0], "%Y-%m-%d")
                  - timedelta(days=window_days - 1)).strftime("%Y-%m-%d")
        rows = [r for r in rows if r[0] >= cutoff]
    return rows


def recent_total(entry, span=RECENT_DAYS):
    """Sum of daily counts over the trailing `span` days of stored history."""
    days = entry.get("days") or {}
    if not days:
        return 0
    last = max(days)
    cutoff = (datetime.strptime(last, "%Y-%m-%d")
              - timedelta(days=span - 1)).strftime("%Y-%m-%d")
    return sum(v.get("count", 0) for d, v in days.items() if d >= cutoff)


def out_path(base, repo, primary):
    """clone-history.svg for the primary repo, clone-history-<name>.svg after."""
    if repo == primary:
        return base
    slug = re.sub(r"[^a-z0-9]+", "-", repo.split("/")[-1].lower()).strip("-")
    root, ext = os.path.splitext(base)
    return f"{root}-{slug}{ext}"


def render(repo, rows, total, entry, first_day, metric):
    """Daily counts as bars, the running total as a line on its own axis."""
    W, H, L, R, T, B = 660, 250, 46, 50, 64, 34
    if len(rows) < 2:
        return None                     # caller skips: too thin to be a chart

    window_uniques = entry.get("window_uniques", 0)
    noun, unique_noun = metric["noun"], metric["unique_noun"]

    ymax = max(max(c for _, c, _ in rows), 1)
    ymax = max(10, ((ymax // 10) + 1) * 10)

    span = max(len(rows) - 1, 1)
    # A short stretch on the left is reserved for the cumulative line's run-up,
    # so the chart can show that recording STARTED somewhere rather than the
    # line materializing mid-air at the frame edge.
    lead = 26.0
    def x(i):
        return L + lead + (W - L - R - lead) * (i / span)

    def y(v):
        return H - B - (H - T - B) * (v / ymax)

    peak = max(c for _, c, _ in rows)
    out = [text(L, 20, f"{metric['title']} · {esc(repo)}", 12, INK, "start", 600)]
    # The counter. "since" is load-bearing, and the unique figure is scoped to
    # GitHub's own window rather than summed: see the module docstring.
    out.append(text(L, 36, f"{total:,} {noun} since {first_day} · peak {peak:,}/day",
                    10, MUTED, "start"))
    recent = f"last {RECENT_DAYS} days: {recent_total(entry):,} {noun}"
    if window_uniques:
        recent += f" · {window_uniques:,} {unique_noun}"
    out.append(text(L, 50, recent, 10, MUTED, "start"))
    out.append(hgrid(W, H, ymax, L, R, T, B))

    # Bars: daily count. Width derived from the slot so a 90-day chart and
    # a 14-day one both look deliberate.
    slot = (W - L - R - lead) / max(len(rows), 1)
    bw = max(1.5, min(slot * 0.72, 14.0))
    for i, (_, count, _) in enumerate(rows):
        bx = x(i) - bw / 2
        by = y(count)
        out.append(f'<rect x="{bx:.1f}" y="{by:.1f}" width="{bw:.1f}" '
                   f'height="{(H - B) - by:.1f}" rx="1.5" fill="{CYAN}" '
                   f'fill-opacity="0.55"/>')

    # The running total as a line. It dwarfs any single day, so it gets its own
    # scale with labels on the RIGHT edge (in the line's color, so the two axes
    # cannot be misread for each other). Days trimmed out of the plot window are
    # not lost: the line starts from their sum, so it always ends at `total`.
    baseline = max(total - sum(c for _, c, _ in rows), 0)
    cum, run = [], baseline
    for _, c, _ in rows:
        run += c
        cum.append(run)
    ymax2 = max(cum[-1], 1)
    step2 = 10 ** max(len(str(ymax2)) - 2, 1)
    ymax2 = ((ymax2 // step2) + 1) * step2

    def y2(v):
        return H - B - (H - T - B) * (v / ymax2)

    for i in range(5):
        gy = H - B - (H - T - B) * (i / 4)
        out.append(text(W - R + 4, gy + 4, f"{int(ymax2 * i / 4):,}", 9,
                        GREEN, "start"))
    # Where the record begins, say so: a faded dotted run-up at the starting
    # value (zero on a fresh history; the trimmed days' sum once the plot
    # window slides) ending in an open dot on the first recorded day. The
    # solid line then rises from that dot, so "we started counting here" is
    # visible instead of the line seeming to claim the past was flat.
    y0 = y2(baseline)
    out.append(f'<line x1="{L:.1f}" y1="{y0:.1f}" x2="{x(0) - 3:.1f}" '
               f'y2="{y0:.1f}" stroke="{GREEN}" stroke-width="2" '
               f'stroke-opacity="0.4" stroke-dasharray="2.5 3.5"/>')
    out.append(f'<circle cx="{x(0):.1f}" cy="{y0:.1f}" r="3" fill="none" '
               f'stroke="{GREEN}" stroke-width="1.5"/>')
    pts = " ".join([f"M{x(0):.1f},{y0:.1f}"] +
                   [f"L{x(i):.1f},{y2(v):.1f}" for i, v in enumerate(cum)])
    out.append(f'<path d="{pts}" fill="none" stroke="{GREEN}" stroke-width="2" '
               f'stroke-linejoin="round" stroke-linecap="round"/>')

    # X labels: first, middle, last. More than three crowds a 90-day axis.
    for i in {0, len(rows) // 2, len(rows) - 1}:
        anchor = "start" if i == 0 else ("end" if i == len(rows) - 1 else "middle")
        out.append(text(x(i), H - 13, rows[i][0][5:], 9, MUTED, anchor))

    # Legend.
    out.append(f'<rect x="{W - R - 128:.1f}" y="18" width="9" height="9" rx="1.5" '
               f'fill="{CYAN}" fill-opacity="0.55"/>')
    out.append(text(W - R - 114, 26, metric["legend"], 9, MUTED, "start"))
    out.append(f'<line x1="{W - R - 62:.1f}" y1="23" x2="{W - R - 48:.1f}" y2="23" '
               f'stroke="{GREEN}" stroke-width="2"/>')
    out.append(text(W - R - 44, 26, metric["line_legend"], 9, MUTED, "start"))

    return frame("".join(out), W, H, label=f"{metric['aria']} for {repo}")


def check(metric):
    rows = [((datetime(2026, 1, 1) + timedelta(days=i)).strftime("%Y-%m-%d"),
             10 + i, 5 + i // 2) for i in range(20)]
    entry = {"days": {d: {"count": c, "uniques": u} for d, c, u in rows},
             "window_uniques": 7, "window_days": 14}
    svg = render("owner/repo", rows, sum(r[1] for r in rows), entry, rows[0][0],
                 metric)
    if not svg or "<svg" not in svg:
        raise SystemExit("gen-clone-history --check: renderer produced no SVG")
    if "since 2026-01-01" not in svg:
        raise SystemExit("gen-clone-history --check: counter lost its 'since' date")
    # Guards the one arithmetic mistake this chart invites.
    if f"{sum(r[2] for r in rows):,} unique" in svg:
        raise SystemExit("gen-clone-history --check: uniques were summed; "
                         "GitHub dedupes them per window")
    if f"last {RECENT_DAYS} days:" not in svg:
        raise SystemExit("gen-clone-history --check: recent counter missing")
    if ">total<" not in svg:
        raise SystemExit("gen-clone-history --check: cumulative-line legend missing")
    if "stroke-dasharray" not in svg or "<circle" not in svg:
        raise SystemExit("gen-clone-history --check: dotted recording-start "
                         "run-up missing")
    print(f"gen-clone-history --check: {metric['noun']} renderer ok")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--metric", choices=sorted(METRICS),
                    default=os.environ.get("TRAFFIC_METRIC", "clones"),
                    help="which traffic endpoint to accumulate and chart")
    ap.add_argument("--check", action="store_true",
                    help="offline: exercise the renderer, touch no network")
    args = ap.parse_args()
    metric = METRICS[args.metric]

    if args.check:
        for m in METRICS.values():
            check(m)
        return 0

    data = os.environ.get(metric["data_env"], metric["data_default"])
    out_base = os.environ.get(metric["out_env"], metric["out_default"])
    # Folded in before appending, for the same reason the star chart needs it:
    # the chart branch is rebuilt from the default branch each run, so points
    # gathered while this sat unmerged would otherwise be dropped.
    merge = os.environ.get(metric["merge_env"], "")

    history = load(data)
    for repo, entry in load(merge).items():
        if not isinstance(entry, dict):
            continue
        merged = history.setdefault(repo, {}).setdefault("days", {})
        for day, row in (entry.get("days") or {}).items():
            merged.setdefault(day, row)

    for repo in REPOS:
        fetched = fetch_window(repo, metric)
        if fetched is None:
            continue
        window, window_uniques = fetched
        added = fold(history, repo, window, window_uniques)
        print(f"gen-clone-history: {repo} folded {len(window)} {metric['noun']} "
              f"day(s), {added} new")

    if not history:
        for note in SKIPPED:
            print(f"gen-clone-history: skipped {note}", file=sys.stderr)
        print(f"gen-clone-history: no {metric['noun']} history yet and nothing "
              "readable — nothing to render", file=sys.stderr)
        return 0

    os.makedirs(os.path.dirname(data) or ".", exist_ok=True)
    with open(data, "w", encoding="utf-8") as fh:
        json.dump(history, fh, indent=1, sort_keys=True)
        fh.write("\n")

    # One chart per repo: the primary keeps the canonical filename the READMEs
    # embed; the rest get a -<name> suffix next to it on the chart branch.
    primary = REPOS[0] if REPOS and REPOS[0] in history else next(iter(history))
    ordered = [r for r in REPOS if r in history] or [primary]
    for repo in ordered:
        entry = history[repo]
        rows = series(entry, WINDOW_DAYS)
        all_days = sorted((entry.get("days") or {}).items())
        total = sum(v.get("count", 0) for _, v in all_days)
        first_day = all_days[0][0] if all_days else "?"

        svg = render(repo, rows, total, entry, first_day, metric)
        if svg is None:
            print(f"gen-clone-history: only {len(rows)} day(s) for {repo} — "
                  "history written, chart needs two", file=sys.stderr)
            continue
        out = out_path(out_base, repo, primary)
        os.makedirs(os.path.dirname(out) or ".", exist_ok=True)
        with open(out, "w", encoding="utf-8") as fh:
            fh.write(svg)
        print(f"gen-clone-history: {out} ({total:,} {metric['noun']} "
              f"since {first_day})")

    for note in SKIPPED:
        print(f"gen-clone-history: skipped {note}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
