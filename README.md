# chart branch

Generated only. `star-history.svg` is the chart embedded in the main README;
`star-history.json` is the accumulated star history it renders from.
`clone-history.svg` and `clone-history.json` are the same arrangement for clone
traffic, and `view-history.svg` / `view-history.json` for repo views. Extra
repos get a suffixed chart next to the primary one (e.g.
`clone-history-moav-client.svg`).

Both are written by `.github/workflows/charts.yml` on `main`, which
force-pushes a single commit here whenever the numbers move. **Do not edit this
branch or open PRs against it** — the next run overwrites it.

The JSON is the state: each run reads it back and appends to it. Deleting it
loses every point that predates GitHub's restriction on reading star timestamps,
and CI cannot rebuild those — re-seeding needs a maintainer credential:

```bash
python3 scripts/gen-star-history.py --seed
```

`clone-history.json` and `view-history.json` are less recoverable still, and
there is no `--seed` for them: GitHub's traffic API serves a **14-day window
and nothing older**, so every day that has scrolled out of it exists only in
these files. Deleting one permanently truncates its chart to the last
fortnight. The daily run overlaps that
window thirteen times over, so missed runs cost nothing — only losing the file
does.

Two notes on reading those charts: the counter says *since* its first recorded
day, not all-time, because the history starts when the file did; and the unique
figure is GitHub's own deduplicated count for its current window, never a sum of
daily uniques, which would double-count anyone who cloned or visited on more
than one day.

Sources: `scripts/gen-star-history.py` and `scripts/gen-clone-history.py` on
`main`.
