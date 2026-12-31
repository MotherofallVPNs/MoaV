# Changelog

All notable changes to MoaV will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Removed
- **Slipstream (the DNS tunnel built on Mygod/slipstream-rust) is gone.** The upstream project is archived and no longer maintained, so the transport has been removed end to end: the compose service and its image build (`Dockerfile.slipstream`), the entrypoint and provisioning lib, the `ENABLE_SLIPSTREAM` / `SLIPSTREAM_VERSION` / `SLIPSTREAM_SUBDOMAIN` variables, the CLI/menu/completion/doctor/admin surfaces, the bundle and README generation, the Grafana panels, and the dns-router's handling of the flag. The slot it occupied in the DNS-tunnel routing is left reserved; dnstt, MasterDNS and XDNS are unchanged and still share port 53 exactly as before.

### Action required for operators
- **Existing installs upgrade cleanly — no manual steps.** A leftover `ENABLE_SLIPSTREAM` / `SLIPSTREAM_*` in your `.env` is now simply ignored and left in place (you may delete those lines). On the next `moav update` (or `moav apply`), MoaV retires the old `moav-slipstream` container and image if present — touching nothing else, in particular not the shared `moav_state` volume — and prints a one-time notice. If you relied on Slipstream, enable **MasterDNS** (`ENABLE_MASTERDNS=true`) or **dnstt** (`ENABLE_DNSTT=true`) for DNS tunnelling, then run `moav regenerate-users`. Regenerated bundles omit Slipstream material; nothing else in a bundle changes.

## [2.6.0-rc.3] - 2026-12-20

Third Lantern pre-release. It carries everything in 2.6.0-rc.2 and is mostly monitoring and operations. The MahsaNet exporter stops miscounting MahsaServer's new API shape — every config was being filed as `other`, the top-50 table was suppressed by a cardinality cap the account had outgrown, and a short page was read as millions of hand-outs — and gains gauges for how far behind MahsaServer's own checker is. Grafana stars every provisioned dashboard rather than a list frozen in August; Tor's geoip database refreshes on every full apply instead of ageing forever; and `moav apply` starts the opt-in profiles (lantern, gooserelay) an operator enabled after the first bootstrap, instead of handing out configs for a service that is not listening. `moav update` also says what to do next once instead of in seven lines. No breaking config changes; keys, users, and certificates are untouched. `moav update`, then `moav apply`.

### Action required for operators
- **`moav apply` after updating.** The MahsaNet and Grafana fixes ship inside images and the Tor geoip refresh runs as an apply setup job, so they take effect only once `moav apply` rebuilds the images, recreates the containers and re-runs the setup jobs. `moav update`, then `moav apply`. The opt-in-profile fix is host-side and applies the same way: a profile toggled on in `.env` is both provisioned into bundles and started.
- **Nothing to add to `.env`.** No new variables are required. `CLONE_TOKEN` is for the repository's own traffic charts in CI, not for a server.

### Added
- **`moav_mahsanet_checker_last_run_seconds`, the one live field MahsaServer still sends per config.** Its `status` object carries a `last_run` — when MahsaServer's own checker last ran — and nothing exported it, so the only signal in that object was being discarded along with the rest of it. Published as a gauge in unix seconds, with a HELP string and a panel description that both say what it is not: one timestamp for MahsaServer's whole checker, identical on every config in the list, never a per-config value and never a statement about this server. A "MahsaServer checker last run" tile reads its age, and reads `n/a` rather than "56 years" when MahsaServer sends nothing parseable (the exporter publishes 0, and the query guards on `> 0`).
- **`moav_mahsanet_configs_by_check_age`, how far behind MahsaServer's checker is.** `last_xray_run` is still a real per-config timestamp, and on 2026-12-19 almost every config carried `2026-10-29` or `2026-10-30` against a handful checked that day: MahsaServer has largely stopped re-checking the list. Bucketed by age (`1d`, `7d`, `30d`, `older`, `never`) rather than published per config, which would be 631 series carrying one field. The buckets are disjoint and sum to `moav_mahsanet_configs_fetched`, so a panel can be read as a breakdown without double-counting. `moav_mahsanet_oldest_check_timestamp_seconds` joins the existing newest-check gauge.
- **A clone-traffic chart on the `chart` branch, alongside the star chart.** `scripts/gen-clone-history.py` folds `/traffic/clones` into `clone-history.json` each day and renders `clone-history.svg`: daily clones as bars, unique cloners per day as a line, and a counter reading total clones since the first recorded day. The accumulation is the point — GitHub's traffic API serves a 14-day window and nothing older, so a day that scrolls out of it exists only in that file. Running daily against a fortnight-wide window means thirteen consecutive runs can fail without losing a day. Two things the chart deliberately does not claim: the counter says "since \<date\>", not all-time, because the history begins when the file did and GitHub cannot backfill it; and the unique figure is GitHub's own deduplicated count for its current window, never a sum of daily uniques, which double-counts anyone who cloned on more than one day (for this repo that would turn 365 into 464).
- **`CLONE_TOKEN`, optional.** Traffic is not public: the endpoint needs push access. A fine-grained PAT with `Administration: read` satisfies it — the opposite of `/stargazers`, where no fine-grained permission works at any level. The workflow's default `GITHUB_TOKEN` never does, because `administration` is not among the permissions a workflow can grant it, so it answers 403 regardless of the `permissions:` block. Falls back to `STAR_TOKEN`, and with neither the step re-renders from the stored history and exits 0 — a missing secret yields a stale chart, not a red workflow.
- **A repo-views chart, and both traffic charts extended to every repo in `CLONE_REPOS`.** `/traffic/views` now folds into `view-history.json` the same way clones fold into `clone-history.json` — idempotent on date, the 14-day window authoritative for the days it covers — so views older than GitHub's fortnight survive only in that file. `gen-clone-history.py` is parametrized by `--metric` instead of being duplicated, `CLONE_REPOS` gains `moav-client`, and every repo in the history renders its own chart with the primary repo keeping the canonical filename. Both charts grow a "last 14 days" counter (count plus GitHub's own window-deduped uniques) and a cumulative-total line over the daily bars. A missing token still means re-render from the stored history and exit 0.

### Fixed
- **Grafana now stars every provisioned dashboard, not the nine it knew about in August.** The entrypoint starred a hardcoded uid list, so each dashboard added since — Overview, Lantern, MahsaNet, Research, DNS Tunnels — shipped unstarred and sat below the fold of the starred-dashboards home panel. The uids are now read from the dashboard JSONs mounted into the container (a sed one-liner on the top-level `uid`; the Grafana image carries no jq), so the next dashboard is starred by existing. `tests/dashboard-star-test.sh` pins the extraction against a real JSON parse of every provisioned dashboard and fails if the entrypoint grows a hardcoded list again.
- **`moav apply` now starts the opt-in profiles an operator enabled after the first bootstrap, instead of handing out dead configs.** `filter_disabled_profiles` only ever removed services from the saved `DEFAULT_PROFILES` list, so flipping `ENABLE_LANTERN=true` (or `ENABLE_GOOSERELAY=true`) and running `moav apply` regenerated every bundle with `lantern.json` while no lantern container was listening: clients received configs that pointed at nothing until a manual `moav start lantern`, and `moav apply` reported success while `moav doctor` flagged the gap. `add_enabled_optin_profiles` now appends the opt-in profiles (those whose `ENABLE_*` defaults to false) that `.env` enables and the saved list lacks, so a toggle plus `moav apply` both provisions and starts them. An on-by-default profile the operator deliberately left out of `DEFAULT_PROFILES` stays out. Covered by `tests/apply-optin-profiles-test.sh`.
- **`tests/singbox-user-traffic-test.sh` and `tests/exporter-lifetime-test.sh` run in CI.** Neither was registered as a workflow step, so the suites pinning the sing-box log-to-Clash byte attribution (the series the MahsaNet dashboard's donated-traffic panels join on) and the restart-survival of the lifetime counters only ran by hand. The traffic suite also failed outside the container: the exporter persists lifetime state at import, the default `/var/lib/moav-exporter-state` is not writable there, and the warning it printed was flagged as unexpected output. The test now points `EXPORTER_STATE_DIR` at a temp dir; the compose services still use the mounted volume, which `exporter-lifetime-test.sh` asserts. 81 checks, now gated on every push.
- **Every MahsaNet config was being filed under status `other`, so the status panel carried nothing.** MahsaServer stopped sending `status` as a scalar and now sends its checker's own summary object — a `last_run` identical across the whole list plus `last_isp_reports_count` and `max_isp_reports_count`, both empty on all 500 configs sampled on 2026-12-19. `_status()` ended in `return "other"` for anything that was not a scalar, so all **631** configs landed in one bucket that read as "an unknown status value" when the truth is that MahsaServer no longer reports a per-config status at all. That shape is now labelled **`unreported`**, which says what happened; `other` is kept for a value the exporter genuinely could not reduce to a label, so the next change upstream surfaces as `other` instead of hiding among 631 configs. The recogniser matches on the object's keys, not on "is a dict", and a scalar `status` is still labelled exactly as before, so the panel keeps working if the API reverts.
- **The MahsaNet per-config series were permanently suppressed, so the top-50 table was permanently blank.** `MAHSANET_MAX_CONFIG_SERIES` defaulted to **500** while MahsaServer listed **631** configs for the donation key (571 the day before — the account grows). Every poll tripped the cardinality guard, dropped all per-config series, and set `moav_mahsanet_config_detail_omitted 1`. The default is now **1000**: it clears today's list with headroom, and at five series per config the ceiling is about 5k, which Prometheus and the table both carry. The guard itself is unchanged and still fires above the cap, still dropping the rows and still raising `moav_mahsanet_config_detail_omitted`. The panel description quoting the cap is now checked against the exporter's real default, because that is exactly the number that goes stale unnoticed.
- **The MahsaNet "times served" panels counted a paging artefact as millions of hand-outs.** `moav_mahsanet_consumed` is a gauge summed over the configs MahsaServer actually returned, and its paging frequently comes back short. The sum then collapses for one poll and is restored on the next; the `>= 0` filter discarded the collapse and counted the rebound — the missing configs' lifetime totals — as fresh traffic. One observed step jumped 9,495,891 beside real steps of about 800, which flattened every genuine bar to nothing, and "Served (selected range)" read **52,623,632 over six hours** when the all-time total across every protocol was 53,269,089. Both panels now count a step only when MahsaServer returned its full list at both ends of it (`configs_fetched == configs_reported`); the same six hours now reads 106,744. Steps around a short page are skipped, so these two slightly undercount rather than overcounting by orders of magnitude.
- **Tor's geoip database was installed once and then never refreshed.** `moav update` only ever scheduled `tor-geoip-updater` when `/geoip/geoip` was missing or empty, so after the first install the database aged indefinitely: a running node was found still carrying the copy it was set up with on **13 August**, four months old. Nothing is broken by that on the day it happens, which is why it went unnoticed — the proxy keeps loading the file and keeps reporting countries — but every month moves more client IPs outside the ranges it knows, so Snowflake's share of connections labelled `??` grows quietly and the per-country panels drift from the truth. A full `moav apply` now re-runs the updater every time. It is nearly free: the job is two `curl -z` conditional GETs, so an unchanged upstream answers 304, transfers none of the 25 MB and leaves the existing files in place. It stays out of `moav update` on purpose — `POST_UPDATE_SETUP_JOBS` feeds that command's "nothing left to apply" test, so scheduling it there unconditionally would make every no-op update announce itself as pending and ask for a `moav apply` with nothing to do. A targeted `moav apply <service>` leaves the database alone.
- **A refreshed Tor geoip file is now explicitly world-readable.** The Snowflake proxy reads it as an unprivileged uid and silently stops geolocating if it cannot, which previously only worked because `curl` happens to write `0644`; the job now `chmod 0644`s both files so a base-image umask change cannot take per-country data away.

### Changed
- **The MahsaNet health panels say why they are blank.** MahsaServer now sends `health_status_percent` as an empty object on every config, so `moav_mahsanet_health_reported_configs` is 0 and there is no mean to take. The queries were always correct; "Mean health (now)" reads `not reported` instead of `n/a`, and both panels' descriptions name the upstream cause so the blank is not read as a broken dashboard.
- **"Donated configs (now, 50 most served)" is renamed "Configs on MahsaServer, top 50 by times served (now)".** The old title claimed two things that are not true: the donation API key is shared between servers, so the table lists the whole MahsaServer account rather than this server's donations, and `Served` is a lifetime count that the time picker does not scope. Its description now also records the `MAHSANET_MAX_CONFIG_SERIES` cap (1000) above which the table empties — with 631 configs listed it no longer does.
- **"Configs by MahsaServer status" now describes what the exporter publishes.** Instead of saying every config falls into `other` until the exporter reads the new shape, it explains the `unreported` bucket, what MahsaServer's checker-summary object contains, that the whole list reading `unreported` is MahsaServer no longer sending a per-config status rather than a fault on this server, and that `other` is reserved for a shape the exporter could not reduce at all.
- **`tests/mahsanet-exporter-test.sh` runs in CI.** It was never registered as a step, so the suite that pins the API key never reaching the container environment, a log line or a label — and that a share link is reduced to a protocol token — only ran when someone ran it by hand. 102 checks, now gated on every push.
- **`moav update` says what to do next once, instead of seven lines that name `moav apply` four times.** When an update left something to apply, the summary printed a warning, the one-command answer, the `--apply` hint, then a numbered by-hand list, a note about `moav build`, and the one-command answer again. Operators read the numbered list as the required procedure and `moav apply` as a footnote. The default is now the warning and `moav apply`, plus the `--apply` hint; under `MOAV_NONINTERACTIVE=1` (how a script or MoaV Deploy calls it) it is a single line. The by-hand steps have not gone: `MOAV_UPDATE_SHOW_STEPS=1 moav update` prints them, with the changed config templates and the two gotchas they exist for (`moav build` does not recreate containers; a template change needs a re-bootstrap). `moav update --apply` now prints one line and lets `moav apply` report its own numbered progress.
- **`moav update --help` states the rule plainly.** An update only pulls code and **never** rebuilds or restarts anything on its own: that happens only with `--apply`, or when the operator runs `moav apply` afterwards. Running services keep their current images until then. `MOAV_UPDATE_SHOW_STEPS` is documented under a new Environment section.

## [2.6.0-rc.2] - 2026-12-19

Second Lantern pre-release. It carries everything in 2.6.0-rc.1 and adds the Xray log scrub (the last stream that still wrote a user's destinations to disk), lifetime exporter counters that survive a restart, a sing-box log fix that had per-user panels running behind on a quiet server, a non-root sing-box entrypoint for DappNode, and the component bumps from the 2026-12-19 dependency audit. No breaking config changes; keys, users, and certificates are untouched. `moav update`, then `moav apply`.

### Action required for operators
- **`moav apply` after updating.** The Xray log scrub, the lifetime counters and the sing-box log fix all ship inside images, so they take effect only once those images are rebuilt and the containers recreated. `moav update`, then `moav apply`. By hand: `moav build sing-box xray xray-exporter singbox-exporter`, then `moav restart sing-box xray xray-exporter singbox-exporter`. The `xray` image gains Python and the GeoIP database mount; `xray-exporter` no longer needs the database. Recreating the Xray container also drops the console log Docker kept for the old one, which still holds unscrubbed destinations.
- **Per-user and per-inbound Xray byte series change meaning, not shape.** `xray_user_*_bytes` and `xray_inbound_*_bytes` were the value Xray's stats API reported since its last restart; they are now the lifetime sum, which is what their names and `counter` type always claimed. Same series, same labels, same units. A dashboard that worked around the old reset behaviour can drop the workaround.
- **Nothing to add to `.env`.** No new variables are required. `EXPORTER_STATE_SAVE_INTERVAL` (default 30s) is optional.

### Fixed
- **sing-box's log, and the per-user counters read from it, ran several connections behind on a quiet server.** The log scrubber is `awk` reading a FIFO, `awk` in the sing-box image is `mawk`, and `mawk` waits for a full 4 KB block from a pipe before it handles a line. A connection logs a few hundred bytes, so `moav logs sing-box` and the per-user Grafana panels showed nothing until enough connections had passed, and whatever sat in the block when the container stopped was lost. The scrubber and the console mirror now start `mawk` with `-W interactive`, which reads line by line. Nothing changes under `gawk` or busybox `awk`. Takes effect once the `sing-box` image is rebuilt and the container restarted: `moav build sing-box`, then `moav restart sing-box`.
- **`moav regenerate-users` removes a disabled protocol from existing bundles.** `generate-user.sh` skipped a protocol whose `ENABLE_*` flag was off but deleted nothing, so a user who already had it kept the config files, the section in the guide and the link in `subscription.txt` after the operator turned it off. A regenerated bundle now holds only the enabled protocols: on a forced regenerate each protocol that is off has its files removed (the same names that are written while it is on), the guide and the subscription are rendered without it, and `moav-bundle.txt` goes once nothing it carries is enabled. Every deletion is logged as `removing <path> (protocol <name> disabled)`. Turning the protocol back on and regenerating restores it. Runs without `force` (bootstrap, `moav user add`) remove nothing.
- **The Xray dashboard's "User Details" table said its counters reset when Xray restarts.** They no longer do, as of the lifetime counters below, so the description was telling operators to distrust numbers that are now correct across a restart. It reads "Lifetime totals, kept across Xray and exporter restarts". The WireGuard and AmneziaWG per-peer tables keep their "since the interface last came up" wording, which is still true: those counters come from `wg show`, not from an exporter that persists them.

### Security
- **Xray wrote every user's destinations to disk, next to their client address; it no longer does.** Its access log (`xray-access.log` on the `moav_xray_metrics` volume) put the destination on one line with the user and the client address, for every connection, and its own log, the one `moav logs xray` shows and Docker keeps, repeated the destination a few microseconds apart. sing-box's log has been scrubbed since [#297](https://github.com/MotherofallVPNs/MoaV/issues/297); Xray's was not. Both streams now pass through a FIFO on tmpfs, and only the scrubbed text is written. An access line keeps its time, inbound, outbound and user and reads `from - accepted -` where the client and the destination were; a connection's lines on the console read `received request for -`, `dialing TCP to -`, `lookup - on -: no such host`. Startup lines, rejected clients' reasons and failure reasons are unchanged. The access log from before the upgrade is cleared on the first start. If the scrubber, or the counter in front of it, cannot start, Xray logs nothing instead of logging raw.
  - **The numbers are taken first, then the linkage is dropped.** Each access line is counted in the Xray container while it still names the user, the client and the destination, and only then scrubbed: connections per user, connections per client country (the same GeoIP database and lookup the sing-box exporter uses) and, with `ENABLE_SITE_ANALYTICS=true`, connections per destination site (`sitestats.py`, the same k-anonymous sampling as sing-box: a site is named only once `SITE_ANALYTICS_MIN_CLIENTS` distinct clients reached it, the rest count as `other`). The counts are published as a snapshot on the metrics volume, the way the stats snapshots are, and `xray-exporter` renders it. The raw line exists only in memory between Xray and the scrubber. What is on disk links a user to neither an address nor a destination, and the snapshot holds totals only: no address, no user-to-country pair, no destination below the threshold.
  - **Metrics are unchanged.** Same series, same labels, same values as before, and the same shapes as sing-box's (`xray_user_connections`, `xray_connections_by_country`, `xray_active_users_by_country`, `moav_site_*`). Per-inbound and per-user bytes still come from Xray's stats API and never touched a log. The one difference: `moav_site_*` now exists for Xray too (off by default, as for sing-box); Xray's log has no byte counts, so it carries connections and clients only.
  - **Applying it.** `moav update`, then `moav apply`. By hand: `moav build xray xray-exporter`, then `moav restart xray xray-exporter`. The `xray` image gains Python and the GeoIP database mount; `xray-exporter` no longer needs the database, or sees an address. Recreating the container also drops the console log Docker kept for the old one.

### Changed
- **The sing-box and Xray exporters keep lifetime counters; a restart no longer zeroes them.** Per-user connections, per-country connections and every byte total (per protocol and per user for sing-box; per user and per inbound for Xray) lived in the exporter's memory, so each restart of the exporter or its container read as a reset on the dashboards. They are now saved to `singbox.json` and `xray.json` on the `moav_exporter_state` volume (`/var/lib/moav-exporter-state`, where Snowflake and the site analytics already keep theirs), at most every 30 seconds (`EXPORTER_STATE_SAVE_INTERVAL`) and on `docker stop`. The Clash API's and Xray's byte counters still start again when sing-box or Xray restarts; they are added reset-aware (a value that went down is all new), so a series never goes down. Bytes of connections that stay open across an exporter restart are not counted twice. Gauges (active users, open connections) stay live. A missing or corrupt state file is logged once and the counters start from zero. Series, labels and units are unchanged. A series that Xray's stats API reported as a raw value (`xray_user_*_bytes`, `xray_inbound_*_bytes`) is now the lifetime sum, which is what its name and `counter` type always said. To reset, stop the exporter and delete its file ([docs/MONITORING.md](docs/MONITORING.md#lifetime-counters)). Applying it: `moav update`, then `moav apply`; by hand `moav build singbox-exporter xray-exporter`, then `moav restart singbox-exporter xray-exporter`.
- **The sing-box entrypoint starts without a privilege drop when it is already non-root.** On a platform that runs the container as uid 2000 with every capability dropped (DappNode), there is nothing to drop or raise and `setpriv --init-groups` fails, so such packages had to ship a fake `setpriv`. The entrypoint now logs `already running as uid N` and execs `sing-box run` directly. As root nothing changes: it still drops to `moav` through `setpriv`. Covered by `tests/entrypoint-strict-test.sh`.
- **Component version bumps** (dependency audit 2026-12-19):
  - **sing-box 1.14.6 → [1.14.10](https://github.com/SagerNet/sing-box/releases/tag/v1.14.10)** — patch train. MoaV reads sing-box's log text and the Clash API's `/connections` JSON to build its per-user metrics, so the 98-commit upstream compare was checked against both before the bump landed: no change under `log/`, none in `experimental/clashapi/trafficontrol`, and no changed line touches the `inbound connection` / `inbound packet connection` shapes the scrubber and exporter parse. One new log line (`dns: exchange failed for <question>`) is already covered by the scrubber's generic `dns:` branch, so no query name reaches disk. Checksums re-pinned.
  - **Snowflake proxy 2.15.4 → [2.15.5](https://gitlab.torproject.org/tpo/anti-censorship/pluggable-transports/snowflake/-/releases/v2.15.5)**.
  - **Grafana 13.3.2 → [13.4.0](https://github.com/grafana/grafana/releases/tag/v13.4.0)** and **Prometheus 3.16.0 → [3.17.0](https://github.com/prometheus/prometheus/releases/tag/v3.17.0)** — all 14 bundled dashboards were provisioned against the exact pinned digests and compared with 13.3.2 as the baseline: every dashboard loads, no provisioning errors, no missing panel plugins, and zero panel error states or failed `/api/ds/query` calls on either version. `promtool 3.17` re-validated `prometheus.yml` and both rule files (`cert_expiry`, `conduit_lifetime`).
  - **Base images: alpine 3.24 → 3.25** across every Dockerfile and the `alpine:` helper containers the user and bootstrap scripts run, and the MahsaNet exporter's **python 3.11-alpine → 3.15-alpine** (the exporter is standard-library only; it imports clean under `-W error` and serves `/metrics` on 3.15).
  - **Runtime images: certbot v5.10.0 → v5.12.1, nginx 1.31.10-alpine → 1.31.11-alpine, curl 8.23.0 → 8.24.0** — each pinned by digest, verified against the registry.

### Testing
- **e2e: toggle flip with `regenerate-users` under an existing user.** The flip steps so far added a new user after changing a flag, and only for XHTTP, WireGuard, MasterDNS, CDN and two of Trojan/Hysteria2/Shadowsocks. A new step keeps one user and turns off every protocol the `.env` enables (all but Reality, then Reality alone), re-renders the configs, runs `moav regenerate-users`, and requires the protocol to be gone from the sing-box config and from that user's bundle, guide and `subscription.txt`, then back once it is on again. `tests/e2e-toggle-flip.sh` is the assert, with one row per protocol; `tests/e2e-toggle-flip-test.sh` runs per PR and fails when an `ENABLE_*` protocol in `.env.example` has no row, when a row names a file, guide section or inbound nothing produces, or when the assert passes with a leftover. It also runs the real `generate-user.sh` the way `regenerate-users` does and fails if a disabled protocol in the table is left in the bundle or removed without a log line.
- **CI was red on `dev` since 2026-12-07.** `tests/lantern-provision-test.sh` asserted on the unquoted `LANTERN_PROTOCOLS=` line that `e2e.yml` used to write, but #400 began quoting it so a multi-protocol value survives `source`. The test was checking the workflow, not the product, so it failed on every branch opened after that and made the `shellcheck + bash -n` job red on eight of the nine dependency PRs. The two matchers now expect the quoted form; the bare value still feeds the protocol assertions.

## [2.6.0-rc.1] - 2026-12-07

This is the Lantern pre-release. It carries everything in 2.5.2 and adds the native lantern-box bearer (experimental, off by default), MahsaNet donation monitoring, per-user sing-box traffic, and pinned-SHA256 checksums for every downloaded build artifact. It is cut from `dev` so Lantern can be discussed and tested without waiting on the 2.5.x line. `moav update`, then `moav apply`.

### Action required for operators
- **Ran Lantern from `dev` before this release? `moav apply`.** Lantern is new in this release and off by default, so a server that never enabled it has nothing to do. On a server that ran an earlier `dev` build of it, `moav apply` rebuilds the `lantern` image, regenerates the bundles and, with the monitoring profile, builds the new `lantern-exporter` and recreates Prometheus for the new `lantern` scrape job. By hand: `moav build lantern lantern-exporter`, `moav regenerate-users`, `moav restart lantern prometheus`, `moav start`. Two things change there. ALGeneva is no longer served unless `LANTERN_PROTOCOLS` names it (see Added): a bundle issued earlier still lists it and keeps trying it, so hand out the regenerated bundles. And if you ran the first cut, the lantern-server-manager sidecar: it is gone with its admin API, `server.json` and `sing-box-config.json` in `configs/lantern/` are no longer read and can be deleted, and `PORT_LANTERN_API` (9445) can be removed from `.env`. Nothing to add to `.env`. On a server without Lantern the new exporter is idle (`lantern_enabled 0`) and polls nothing.
- **Monitoring profile: one new exporter, one rebuilt.** `moav apply` builds the new `mahsanet-exporter`, rebuilds `singbox-exporter` (per-user traffic) and recreates Prometheus for the new `mahsanet` scrape job. By hand: `moav build mahsanet-exporter singbox-exporter`, `moav restart prometheus`, `moav start`. Nothing to add to `.env`: the exporter is idle until `MAHSANET_API_KEY` is set, and a server that does not donate never contacts MahsaServer.

### Security
- **Every downloaded build artifact is checked against a pinned SHA256.** Until now only Slipstream and MasterDNS verified what they downloaded, and MasterDNS only against a checksum file from the same release. The image builds for sing-box, the bootstrap and client images, Xray, wstunnel, TrustTunnel and its client, Psiphon Conduit, telemt, MasterDNS, the AmneziaWG tools and the locally built monitoring stack (Prometheus, Grafana, node_exporter, cAdvisor) now check each release asset against a hash kept in `dockerfiles/checksums/`. The source builds (AmneziaWG, dnstt, GooseRelay and the Xray fallback) check that the release tag still points at the pinned commit. **A checksum problem never fails an install, `moav build`, `moav start` or `moav apply`:** a file that does not match its pin is downloaded once more, and if it still differs only that one image is held back, with a `MOAV-CHECKSUM-MISMATCH artifact=... version=... expected=... actual=...` line and the fix in the build log. Everything else builds and starts; a container already running keeps its previous image. `moav doctor checksums` (new), `moav doctor services`, `moav status` (`checksum_blocked` in `--json`) and `moav apply` (`[moav-apply] blocked=...`, `blocked` in `--status --json`) name the held-back service. A version with no pin (an older one kept in `.env`) builds with a warning, listed before the build and by `moav doctor checksums`. In the client image an optional tool (Xray, wstunnel, TrustTunnel client, awg-tools) that fails its check is left out with a warning. The one exception is the bootstrap image, which makes the keys: a mismatch there stops `moav bootstrap`.

### Added
- **Lantern (experimental, off by default): a native lantern-box bearer, with per-user credentials, an auto-failover client bundle, monitoring, `moav test` and `moav doctor lantern`.** `ENABLE_LANTERN=true` starts a `lantern` service that runs the upstream [lantern-box](https://github.com/getlantern/lantern-box) release binary (v0.0.256) directly, the way MoaV runs sing-box: lantern-box is sing-box plus Lantern's evasion protocols, MoaV authors its config and owns all state. There is no manager and no admin API, and it needs no domain and no Let's Encrypt certificate (it is IP-only).
  - **Protocols.** Five, each on its own port: Shadowsocks-2022 (`PORT_LANTERN`, 8446/tcp+udp), Samizdat (8447/tcp), Reflex (8448/tcp), Hysteria2 for Hysteria2X clients (8449/udp) and ALGeneva (8450/tcp). The first four are the default set. `LANTERN_PROTOCOLS` selects which are served, and bundles carry exactly those. `LANTERN_MASQUERADE_HOST` is the cover site Samizdat, Reflex and Hysteria2 hand probes to (default: the Reality target's host).
  - **ALGeneva is opt-in, not in the default set: it sends the MoaV user name, that user's password and every destination host in clear text.** It has no TLS (it is a plain-HTTP proxy with mutated headers), so anyone on the path can read all three, and because each client's urltest group probes every protocol in its bundle on start and about every 3 minutes, serving it exposes them even for users who never pick it. It also answers an active probe as a proxy. An empty `LANTERN_PROTOCOLS` therefore serves the other four (`shadowsocks samizdat reflex hysteria2`). To serve ALGeneva anyway, name it: `LANTERN_PROTOCOLS="shadowsocks samizdat reflex hysteria2 algeneva"`, then `moav apply`. Its password is separate from every other credential of that user, and `LANTERN_ALGENEVA_STRATEGY` (optional) sets the header mutation clients use.
  - **Users.** `moav user add`, bootstrap and `moav regenerate-users` provision Lantern like any other protocol, `moav user revoke` removes it, and the admin dashboard does the same. Each user gets their own credential on every protocol: a Shadowsocks-2022 user key, a Hysteria2 password, an ALGeneva password, a Samizdat short ID, and an Ed25519 client certificate for Reflex, of which the server keeps only the SHA-256. None of these is stored: each is HMAC-SHA256 of a master key (`LANTERN_MASTER_KEY` in `configs/lantern/keys.env`, minted once) and the user name, so `moav regenerate-users` rebuilds the server side from the user list alone and a bundle renders the same every time. Two consequences: revoking a user and adding the same name back restores their old bundle, and rotating the master key (remove its line from `configs/lantern/keys.env`, then `moav regenerate-users`) is what invalidates every issued bundle at once. The credential the server needs to start with zero users is named `moav.bootstrap` and is in no bundle. Lantern is never donated in donate mode.
  - **Client bundle.** The bundle gains `lantern.json` (plus `lantern-ipv6.json` on a server with IPv6): a lantern-box config with the served protocols as outbounds behind a `urltest` group that keeps testing them and uses the fastest one that works, a `selector` to pin one, and a local SOCKS5/HTTP proxy on `127.0.0.1:1080`. The self-signed server certificate is pinned in the client by its public key. **It needs a lantern-box client**; sing-box-based apps cannot parse Samizdat or Reflex. The command to run it, in the README and in the bundle guide, is `lantern-box run --config lantern.json --geo-city-url "" --geo-isp-url ""`: without the two flags the client fetches GeoIP databases from a Lantern-run host on every start, which shows that host and the network that lantern-box is in use. The bundle does no geo-routing, so switching the download off loses nothing, and no GeoIP database is shipped in the bundle. There is no QR code or share link: the file carries a certificate and a key, more than a scannable code holds. The bundle guide (README.html) has a Lantern section in English and Persian.
  - **Server.** On first start the entrypoint mints the server keys, a self-signed certificate and the bootstrap credential into `configs/lantern/`, renders the config from `configs/lantern/server.template.json` with the user roster (`configs/lantern/users.json`), has `lantern-box check` validate it and stops if it is rejected. Everything in `configs/lantern/` is owned by root and readable by the admin group, which is how the dashboard provisions users (keys and certificates `640`, the roster and the rendered config `660`), closed to everyone else, never logged and not in git. lantern-box runs as PID 1 under an unprivileged user; the release tarball is checked against a pinned SHA256 like every other download and Renovate follows lantern-box releases. Egress isolation applies as it does to sing-box, the log level defaults to `warn` so no per-connection destination is logged, and lantern-box's GeoIP download from a Lantern-run host is switched off and null-routed so a self-hosted server does not announce itself.
  - **Monitoring.** With the monitoring profile, `lantern-exporter` (Prometheus job `lantern`, port 9107) polls lantern-box's Clash API, which reports every open connection with its inbound tag, byte counters and source address. The API listens on the Docker network only: compose publishes no port for it, and it answers nothing without a secret the entrypoint mints on every start. The secret reaches the exporter in a state file on a volume only those two containers mount, so it is not in `.env`, not in either container's environment and not in `configs/lantern`. The exporter never exports a client address or a destination, refuses redirects, and labels a connection with one of the five protocol names or `other`. Without the monitoring volume the API is not opened at all. The **MoaV - Lantern** Grafana dashboard shows traffic, connections, open connections and connected clients by protocol, a table with one row per protocol so an unused one reads zero instead of missing, connections by client country, and totals for the bearer. The upload and download tiles are lantern-box's own totals and are exact; the per-protocol figures come from the connections a poll finds open (every 5 seconds), so a shorter connection is not attributed, and "Traffic by Protocol" shows those bytes as their own "Not attributed" series, with which the chart adds up to the tiles. On the admin dashboard a user whose bundle has `lantern.json` gets a "Lantern" tag in the user table, the users summary counts them, and the `lantern` service has a status card.
  - **`moav test` and `moav doctor lantern`.** For a user with a `lantern.json`, `moav test <user>` starts a lantern-box client on that file and reports each protocol in it on its own (`lantern-shadowsocks`, `lantern-samizdat`, `lantern-reflex`, `lantern-hysteria2`, and `lantern-algeneva` where it is served), then the urltest group as shipped and its failover with all but one protocol unreachable (`lantern`). The test client image carries lantern-box (the server's pinned release, checksum-verified, with its own glibc since the image is Alpine); it is an optional tool, so a failed download leaves the Lantern test at `skip`. With `ENABLE_LANTERN=false` the test is a skip even if an old `lantern.json` is still in the bundle. `moav doctor lantern` (new) checks the container's health, the lantern-box version and checksum, that lantern-box accepts the config it runs, and that only the VPN ports are published. The e2e workflow enables the bearer with all five protocols and gates on each passing live and on a revoked user being refused (see Testing).
  - **Limits.** lantern-box has no reload, so adding or revoking a user restarts the `lantern` container (a few seconds; other protocols are untouched). Metrics are per protocol, not per user: lantern-box's API has no user field and its log names the user for only three of the five protocols, so there is no per-user traffic, and "connected clients" counts distinct client addresses, not users. The client is a command-line program with upstream builds for Linux and macOS only. lantern-box is pre-1.0: its config format can change between releases, so MoaV pins one version and validates the config against it on every start.
  - **Not served yet.** WATER (it needs a pinned, hosted WASM transport) and the client-side protocols, the Outline smart dialer and AmneziaWG.
- **MahsaNet dashboard** (`MoaV - MahsaNet`). Two halves. The top is what MahsaServer reports for the configs this server donated: active and inactive counts, health, how often each was handed out (`num_consumed`) and ratings, per protocol and per config, over time. MahsaServer's API has no traffic, quota or usage figures, so none are shown. The bottom is this server's own sing-box and Xray per-user metrics, filtered to donated users: connections and traffic by user, traffic rate, traffic by protocol, and the donation's share of everything sing-box and Xray carried.
- **MahsaNet exporter** (`mahsanet-exporter`, monitoring profile, Prometheus job `mahsanet`). It polls MahsaServer every 5 minutes with `MAHSANET_API_KEY` and publishes the donations ledger (`outputs/mahsanet-donations.json`) as `moav_mahsanet_donated_user{user}`. That series is how a panel is scoped to donated users: nothing in sing-box or Xray marks a user as donated and the `mahsa` name prefix is only a default, so the dashboards join on the ledger instead of matching names. The key is read from `.env` at poll time and is not in the container's environment (`docker inspect` does not show it); it is sent to the configured API host only, redirects are refused, and a config's share link is never logged or used as a label. Without a key the exporter serves the ledger series and stays idle. `moav donate setup` restarts a running exporter after saving the key; after editing `.env` by hand, `moav restart mahsanet-exporter` (the dashboard's status tile says so).
- **sing-box has per-user traffic.** `singbox_user_bytes_up` and `singbox_user_bytes_down`, by user and protocol. The Clash API has the bytes and no user, the log has the user and no bytes; both carry the client's source address and port, and the exporter joins them on it. Checked against sing-box 1.14.6 for VLESS, Hysteria2 and multiplexed VLESS, where per-user totals equalled the per-protocol totals. Like the per-protocol counters it counts connections that are open at a 15-second poll. After an exporter restart it replays the end of the sing-box log to relearn who owns the connections that are still open, without counting them again; before that, a connection open across the restart was credited to no user for as long as it lived. No destination and no client address is attached to a user.
- **Research dashboard: a MahsaNet line in the donation section.** Active configs, times served, donated traffic and its share of sing-box and Xray. Donated traffic is already inside "Your VPN users" (a donated config is an ordinary user), and the tile says so.

### Fixed
- **`moav build --local` on an arm64 host installed amd64 Prometheus, Grafana and node_exporter binaries.** Their Dockerfiles declared `ARG TARGETARCH=amd64`, which overrides the value BuildKit sets, so the amd64 tarball was downloaded on every host. They take BuildKit's value now (with a `uname -m` fallback), like the cAdvisor Dockerfile already did.

### Changed
- **`moav update` offers the monitoring versions too** (`PROMETHEUS_VERSION`, `GRAFANA_VERSION`, `NODE_EXPORTER_VERSION`, `CADVISOR_VERSION`), like the protocol components. They only matter for images built with `moav build --local`, so a rebuild is queued only for one that `.env` points at a local image (`IMAGE_PROMETHEUS=moav-prometheus:local` and so on).

### Internal
- `scripts/update-checksums.sh` adds the pins for the versions in `.env.example` (`--check` runs offline in CI, `--verify` re-downloads and compares, `--env FILE` reads another `.env`). A new GitHub release asset is also compared with the digest GitHub recorded at upload. See `docs/devdocs/CHECKSUMS.md`.
- **Renovate bumps get their pins automatically.** `.github/workflows/renovate-checksums.yml` runs the script on a Renovate PR and pushes the new lines to its branch. It needs a `CHECKSUMS_PUSH_TOKEN` secret (contents: write); without it, or when the push is refused, it comments the commands to run on the PR.

### Testing
- **The e2e workflow gates on Lantern.** `e2e.yml` sets `ENABLE_LANTERN=true` in every pass (it is IP-only, so `domainless_only` runs it without a certificate) and names all five protocols in `LANTERN_PROTOCOLS`, since ALGeneva is not in the default set. It requires all five Lantern protocols and the urltest group to pass live against the `lantern` container, and has a new step that revokes a working user and requires the bundle they still hold to fail on all five, with an unrevoked user as the control (`tests/e2e-lantern-assert.sh`). The runner now keeps access to `configs/lantern` through an ACL (`tests/e2e-runner-access.sh`): the entrypoint returns the files to `root:2000` on every restart, so a `chown` to the runner lasted one `user add`. `tests/lantern-provision-test.sh` runs the same `moav test` code, the assert script and the revoke sequence per PR against a loopback lantern-box server, and checks that nothing from the bundle is printed. It also checks that an empty `LANTERN_PROTOCOLS` renders exactly `shadowsocks samizdat reflex hysteria2`, in the server config and in the bundle, with no ALGeneva inbound, outbound or credential. `.env.example` keeps `ENABLE_LANTERN=false` and `LANTERN_PROTOCOLS` empty.
- **`tests/lantern-monitoring-test.sh`** runs the pinned lantern-box on loopback, passes a download over each of the five protocols and checks that the exporter counts each under its own protocol, that nothing lands in `other`, and that the per-protocol bytes plus the unattributed remainder equal lantern-box's total. It also checks the exporter against a mock Clash API (baselines, a bearer restart, a redirect, an oversized or malformed answer, 300 unknown inbound tags), that the secret never reaches an environment variable, a command line or a log, and the compose, Prometheus and dashboard wiring. `lantern.json` is enrolled in the shared dashboard suites (stacked charts, time range, units, and the promtool run, which now checks that the per-protocol chart reconciles with the total tiles).
- `tests/mahsanet-exporter-test.sh`: the MahsaNet exporter against a mock MahsaServer on loopback (paging, a rejected key, a rate limit, a refused redirect, stale data withdrawn), that no key or share link reaches a metric or a log line, and the compose wiring (no key in the environment, read-only mounts, no added capability).
- `tests/singbox-user-traffic-test.sh`: sing-box per-user traffic, from log lines to the real poller against a mock Clash API (a reused source port, a connection attributed late, streams sharing one QUIC source).
- `tests/dashboard-promql-test.sh` runs the MahsaNet panels on the real PromQL engine: only donated users are counted, and with no ledger series the donated half is empty instead of showing the whole server.
- `tests/checksums-test.sh`: every version in `.env.example` is pinned, no Dockerfile downloads or clones around the check, and the helper retries once then fails on a mismatch, warns and continues on a missing pin, and fails on a moved tag. The sing-box binary used by `tests/singbox-check-test.sh` and the client used by `tests/trusttunnel-interop-test.sh` go through the same pins.
- **`tests/checksum-softfail-test.sh`**: a mismatch holds back only its image (exit 0, recorded, left out of `moav start` with its dependents unless an earlier image exists, shown by doctor and status), a real failure still fails, unpinned versions warn, the client skips an optional tool, the monitoring Dockerfiles take BuildKit's architecture, MasterDNS is repo-pinned, and `moav update` syncs the monitoring versions. `tests/apply-test.sh` covers a held-back image through a whole `moav apply`.

## [2.5.3] - 2026-12-30

Dependency-maintenance and security patch. It refreshes the protocol and monitoring components to the same targets being prepared for the 2.6.0 line, carrying upstream DPI-hardening and security fixes, with no change to any config template, key, user or certificate. Existing users keep connecting on their current bundles and links. Xray is deliberately held at v26.11.9 (see below). `moav update`, then `moav apply`.

### Action required for operators
- **`moav apply` after updating.** The bumps ship inside images, so they take effect only once `moav apply` rebuilds the images and recreates the containers. `moav update`, then `moav apply`. By hand: `moav build sing-box bootstrap client amneziawg slipstream telemt`, then `moav restart sing-box amneziawg slipstream telemt`. Monitoring profile, only if you build it locally (`moav build --local`): `moav build grafana cadvisor`, then `moav restart grafana cadvisor`; otherwise the pinned `grafana/grafana:13.4.1` and `ghcr.io/google/cadvisor:v0.62.0` images are pulled by digest.
- **Nothing to add or change in `.env`.** No new variables, and no change to any config template, key, user or certificate.
- **Xray stays on v26.11.9 this release.** Xray v26.12.22 removes the VLESS outbound `settings.vnext` form that MoaV's XDNS client bundles emit (`scripts/lib/xray.sh`, `scripts/client-connect.sh`), so moving to it would break XDNS clients and already-distributed XDNS links. Holding Xray keeps XDNS working unchanged; migrating the XDNS config to Xray's flat outbound form is tracked for a later release.

### Security
- **telemt 3.5.17 → 3.5.18 fixes a SOCKS5 credential leak in its DEBUG logs and adds `no-store` cache headers on the API responses that carry secrets and connection links.** It also randomises the inner content-type byte in its emulated TLS records (DPI hardening); the change is invisible to Telegram clients, so existing users are unaffected.
- **Grafana 13.3.2 → 13.4.1 carries upstream security fixes** (13.4.1 is a security patch release). MoaV runs Grafana OSS with provisioned dashboards and a provisioned Prometheus datasource; all 12 bundled dashboards still provision and the datasource still serves, verified on 13.4.1. No dashboard, datasource or `grafana.ini` change is needed.
- **The Slipstream rebuild picks up dependency-vulnerability patches** (OpenSSL, tokio, serde_json, and the yanked `pin-project-lite`) and lowers the binaries' glibc floor. The wire protocol is unchanged — upstream is archived at its final commit and the build maintainer confirms the new build interoperates with the old one in both directions — so existing Slipstream clients and links keep working. Slipstream remains deprecated and off by default.

### Changed
- **Component version bumps** (dependency refresh, matching the 2.6.0 line):
  - **sing-box 1.14.6 → [1.14.12](https://github.com/SagerNet/sing-box/releases/tag/v1.14.12)** — upstream patch train. MoaV reads sing-box's log text and the Clash API's `/connections` JSON to build its per-user metrics; across these releases upstream documents only client/desktop-side removals (the CCM/OCM services and 32-bit desktop builds in 1.14.10, an iOS-only `tun.loopback_address` rejection in 1.14.9) and no change to a server inbound, a log line or the Clash API. Verified against the real binary: `sing-box check`/`format` pass on the rendered config with no deprecation warnings, and a live VLESS+Reality client connection confirmed the `inbound connection from` / `inbound connection to` log lines the scrubber and exporter parse are unchanged.
  - **AmneziaWG (amneziawg-go) v3.1.20261116 → [v3.1.20261221](https://github.com/amnezia-vpn/amneziawg-go/releases/tag/v3.1.20261221)** — adds an opt-in per-peer relay path (new `relay_key` / `relay_path` UAPI keys, used only when set). The AWG3 obfuscation parameters, the handshake and the wire format are unchanged, so existing peers are unaffected; `tests/amneziawg-v3-test.sh` passes.
  - **Slipstream 2026.04.22.1 → [2026.12.24.1](https://github.com/net2share/slipstream-rust-build/releases/tag/v2026.12.24.1)** — see Security. The Dockerfiles' pinned default-version SHA256 digests are refreshed to the new build (server and client, amd64 and arm64).
  - **telemt 3.5.17 → [3.5.18](https://github.com/telemt/telemt/releases/tag/3.5.18)** — see Security. The one new config option (`client_mss_prefix`) defaults to the existing wire behaviour; MoaV's config and entrypoint are unchanged.
  - **Grafana 13.3.2 → [13.4.1](https://github.com/grafana/grafana/releases/tag/v13.4.1)** and **cAdvisor 0.61.1 → [0.62.0](https://github.com/google/cadvisor/releases/tag/v0.62.0)** (monitoring profile). cAdvisor renames no metric and changes no flag, so the dashboards' `container_*` queries and the Prometheus scrape job are unchanged; verified by scraping cAdvisor 0.62.0 from Prometheus with the 12 provisioned dashboards loading on Grafana 13.4.1.
  - **Xray held at v26.11.9** (see Action required for operators).

## [2.5.2] - 2026-11-30

Performance and monitoring release. The headline is a server-wide speed cap, found and fixed: on a server that runs Snowflake, `SNOWFLAKE_BANDWIDTH` (default 5 Mbit/s) limited the upload of every protocol on the box, not only Snowflake's, and the cap stayed in place until the next reboot. The limit is now scoped to Snowflake's own traffic and removed when Snowflake stops, and an existing server drops the old cap on its first start after the update; proxy speeds on our own production server rose about 3x. With the same change the Snowflake proxy no longer runs as root on the host network: it runs as an unprivileged user (UID 60999) with no capabilities. sing-box moves to 1.14.6. The Grafana dashboards and their exporters get an accuracy overhaul, so the same bytes read the same on every dashboard and panels follow the time picker or are labelled when they do not, with new byte counters for TrustTunnel and Telegram MTProxy. Nothing to edit in `.env` and no keys, users or certificates change: `moav update`, then `moav apply`.

### Action required for operators
- **Monitoring profile: rebuild the exporters and re-render TrustTunnel's config.** `moav apply` does all of it: it rebuilds the Snowflake, Xray, sing-box, WireGuard, AmneziaWG and Telegram exporters, re-renders `configs/trusttunnel/vpn.toml` (new `[metrics]` section), restarts TrustTunnel and recreates Prometheus for its new scrape job. By hand: `moav build snowflake-exporter xray-exporter singbox-exporter wireguard-exporter amneziawg-exporter telemt-exporter`, `moav bootstrap`, `moav restart trusttunnel prometheus`, `moav start`. On its first start the new Snowflake exporter rescales its saved lifetime byte totals from 1024 to 1000 bytes per log KB, so the "(all time)" download and upload tiles step down once by about 2.3%. Connection counts are untouched. Anyone graphing `increase()` over `moav_snowflake_relayed_bytes_total` themselves will see that step as a one-off spike; no shipped panel does.
- **Running Snowflake? Update and apply to lift a server-wide speed cap.** Until this release `SNOWFLAKE_BANDWIDTH` limited every protocol on the server, not just Snowflake (see Fixed). `moav update`, then `moav apply`, rebuilds the Snowflake image; on its first start the new container removes the old cap by itself. Nothing to edit in `.env`.
- **`SNOWFLAKE_BANDWIDTH` now means what it says: a cap on Snowflake's own traffic.** `0` or an empty value means unlimited. A value that is not a number stops Snowflake from starting, with the reason in `moav logs snowflake`.

### Security
- **The Snowflake proxy no longer runs as root with `NET_ADMIN` on the host network.** The proxy is the part that talks to the Internet. It now runs as a dedicated unprivileged user (UID 60999) with no capabilities. A short root supervisor in the same container keeps `NET_ADMIN` (plus `SETUID` and `SETGID`, used once to drop privileges) to install and remove the bandwidth limit. `NET_ADMIN` on the host network can still change the host's firewall and routes; it now sits on a small shell script that reads validated settings, not on the process that parses traffic from strangers.

### Added
- **TrustTunnel has a byte counter.** The endpoint's own Prometheus listener is switched on (`[metrics]` in `vpn.toml`, port 1987, exposed to the compose network only and never published) and Prometheus scrapes it as job `trusttunnel`. It reports sessions and payload bytes per client protocol and nothing per user (`per_client_metrics = false`). Upstream's metric names carry no prefix, so the scrape job renames them (`inbound_traffic_bytes` becomes `trusttunnel_inbound_traffic_bytes`).
- **Telegram MTProxy has a byte counter.** The Telegram exporter adds `telemt_api_octets_total`: bytes relayed for MTProxy clients, both directions in one figure, because telemt's API reports one number per user with no direction. It advances by per-user deltas, so it keeps climbing across a telemt restart, and no username is exported. The Telegram dashboard gains a "Relayed (range)" tile.
- **Research dashboard: TrustTunnel and Telegram MTProxy are in the totals.** "Total protocol traffic", "Your VPN users", the per-protocol table, the rate chart and the engine pie include both; the Overview traffic panels do too. MasterDNS needed no counter: like dnstt and Slipstream it exits through sing-box's `mixed` inbound and was already counted there, so a second counter would have counted it twice. GooseRelay still has none and stays in the container table.
- **Research dashboard: "Port coverage" tile**, the share of sing-box's bytes in the selected range that carry a destination port.

### Fixed
- **WireGuard and AmneziaWG dashboards: "Peers by Country" was almost all `XX`.** The panels counted every provisioned peer, and a peer that has never connected has no endpoint, so no address to look up. On a live server with 73 peers and 2 in use, 71 read `XX` (97%). The geoip lookup itself was working. The panels are now "Connected Peers by Country (selected range)" and count peers that had a live handshake in the range.
- **WireGuard and AmneziaWG exporters: every IPv6 peer read `XX`.** `wg show` prints an IPv6 endpoint in brackets (`[2001:db8::1]:51820`), and the exporter passed the brackets on to the geoip lookup, which rejected them.
- **Research dashboard: the port panels described about 40% of sing-box's traffic.** The exporter kept port counters for named sites only and dropped them for everything folded into `other` (38% covered over 24 hours on a live server, 4.57 of 12.16 GB). Those bytes are now kept under site `other`. Outside a named site a port is named only once `SITE_ANALYTICS_MIN_CLIENTS` distinct clients have used it in the bucket, and is port `other` until then, so the rule that protects sites protects ports too. Hours recorded before the update stay partial; the new "Port coverage" tile says how much of the selected range is attributed.
- **Conduit dashboard: "D/L", "U/L" and "Total Bandwidth Over Time" ignored the time picker.** They read Conduit's session counters raw, which count from the last Conduit restart and fall to zero on the next one (54.9 GB on every range on a live server, next to a 30-minute default range). The tiles are "D/L (range)" and "U/L (range)" and equal Conduit's slice on the Research dashboard; the chart is "Bandwidth Volume (per interval)". "Traffic by Region" used a fixed one-hour window under a description that said cumulative; it follows the picker. "Session High" always covered 24 hours and is titled "24h High".
- **`moav update` did not queue an exporter rebuild for a change under `exporters/lib/`.** The shared modules are copied into the sing-box, Xray, WireGuard and AmneziaWG exporter images, but the path mapped to a `lib-exporter` service that does not exist, so a fix there never reached a running container.
- **Snowflake byte figures read 2.4% high.** Upstream reports traffic in units of 1000 bytes (`formatTraffic` divides by 1000), in its log and in its `tor_snowflake_proxy_traffic_*` counters. The dashboard and the exporter both multiplied by 1024. Both use 1000 now, and the Snowflake panels show decimal units, so a tile and the proxy's own log agree.
- **Research dashboard: Snowflake's traffic was 1000x too low.** "Traffic by protocol" read the same counters as bytes with no scaling at all, so a proxy that relayed 1.7 GB in a day showed as 1.7 MB and its slice vanished.
- **Xray dashboard: Upload, Download and Cumulative totals were inflated on any range that included an Xray restart.** `xray_upload_bytes_total` and `xray_download_bytes_total` were sums of per-user counters; after a restart the sum dips each time a user reconnects, and `increase()` counted every dip as a full counter reset. A live server read 569 GB over 7 days where the per-inbound counters say 57 GB. The dashboards now sum `increase()` per inbound, and the exporter advances the two totals by per-user deltas so they no longer dip.
- **Overview dashboard: "Active Users (all protocols)" and "Traffic Rate (all)" showed No data.** They added series from different jobs without aggregating, so no labels matched. A protocol that is switched off now counts as zero instead of blanking the tile. "Network by Container" had two targets with the same refId.
- **System dashboard: "Network I/O" showed the node-exporter container's own traffic** (a few MB a day), because node-exporter is not on the host network. It reads the host's interfaces from cAdvisor now.
- **Containers and Overview dashboards counted the whole server's traffic as Snowflake's.** Snowflake uses the host network, so cAdvisor reports every host interface for it. It is left out of the container network panels. Range totals also dropped all but one incarnation of a container recreated inside the range (`max by (name)`); they add the incarnations up now.
- **sing-box, WireGuard and AmneziaWG dashboards: "Total" tiles ignored the time picker.** They read counters raw, so they counted from the last exporter or interface restart and fell to zero on the next one. They are range-scoped now, titled "(range)", and equal that engine's slice on the Research dashboard. sing-box "Cumulative Traffic" is "Traffic Volume (per interval)".
- **Xray dashboard: "Users by Country" listed connection counts**, and "Connections by Country" and "Total Connections" were lifetime counters. They follow the time picker now, as on the sing-box dashboard.
- **Research dashboard: Snowflake country panels missed every country's first connection** (`increase()` alone). "Snowflake reach by country", the completed count and "Source countries" use the Snowflake dashboard's range query.
- **Research dashboard: port and direction charts took a short-window rate of the site counters**, which advance once per analytics bucket, so they read zero between steps and spiked on them.
- **Snowflake dashboard: the country panels, Countries Reached and the success rate now follow the time picker.** They read `max_over_time()` of the proxy's connection counter, which is its total since the proxy started, so a live proxy showed 1,625 connections from 94 countries on every range from 1 hour to 7 days (the last hour really had 13 from 6). They now count what completed inside the selected range, include a country's first connection, and sum across a proxy restart instead of keeping only the larger run.
- **Snowflake dashboard: "Connections Served" was the lifetime counter drawn as a flat line and labelled connections/hour.** It is now "Connections per Hour", with completed and failed attempts on one chart ("Failed Connections (per hour)" is folded into it).
- **Snowflake dashboard: lifetime tiles said they covered the selected range.** "People Served", "Downloaded" and "Uploaded" are lifetime totals from the persistent log; they are now titled "(all time)" and described as such. "People Served" counted connections, not people, and turned red above 1,000; it is "Connections Served (all time)" in a fixed colour.
- **Snowflake dashboard: Relay Throughput ignored its Download/Upload colours** because the legends were named "to client"/"from client". Download is blue and Upload green on every panel now.
- **`SNOWFLAKE_BANDWIDTH` throttled the whole server.** The Snowflake container uses the host network, and its entrypoint replaced the root queueing discipline of the server's main interface with a token-bucket filter at `SNOWFLAKE_BANDWIDTH`. With the shipped default of 5, every protocol (sing-box, Xray, WireGuard, Conduit, even SSH) shared 5 Mbit/s of upload, and the cap stayed until the next reboot because nothing ever removed it. The limit is now scoped: one nftables rule marks packets sent by the Snowflake user, and one filter on the interface's `clsact` hook sends only those through a dedicated `moav-sf0` device that carries the shaper (CAKE; `htb` with `fq_codel`, then `tbf`, on kernels without `sch_cake`). The interface's own queueing discipline is never touched. The number is Snowflake's total upload on the wire, IPv4 and IPv6, both relay directions together.
- **The limit is removed when Snowflake stops.** The supervisor deletes its nftables table, its filter and the `moav-sf0` device on `moav stop`, on a restart and when the proxy crashes. After a hard kill the leftovers only match Snowflake's own user, and the next start replaces them.
- **Existing servers recover on their own.** On start the container deletes the old server-wide filter when it matches exactly what the old entrypoint installed (`tbf`, burst 4Kb, latency 400ms, on the root of a default-route interface), which puts the kernel default back. Any other root queueing discipline, including a `tbf` an operator set up with different values, is left alone.
- **Snowflake does not start without its limit.** If a limit is set and cannot be installed (no `NET_ADMIN`, rootless Docker, missing `ifb`, `cls_fw` or `act_mirred` kernel module), the container exits with the reason instead of running unlimited, as it used to. `SNOWFLAKE_BANDWIDTH=0` is the way to run without one.
- **One default for `SNOWFLAKE_BANDWIDTH`: 5.** `docker-compose.yml` and the entrypoint fell back to 50 while `.env.example` and `moav donate` said 5.

### Changed
- **Research dashboard: new "All traffic" section.** Total protocol traffic, the VPN-users and bridges split, the server's wire traffic, a per-protocol table (every sing-box and Xray inbound, WireGuard, AmneziaWG, Conduit, Snowflake) and a stacked rate chart. The tiles, the table and the pie read the same counters over the selected range, so they add up to each other and to the per-protocol dashboards. A container table shows wire bytes per container, the only measure for GooseRelay, and a note explains payload versus wire. Panels that do not follow the time picker are titled "(now)" or "(all time)".
- **All dashboards: traffic is shown in decimal units** (kB, MB, GB; kB/s). Some panels used binary units (KiB, MiB, GiB), so the same bytes read 7% apart per GB between dashboards and even between two panels of one dashboard. Memory and disk panels keep binary units (MiB, GiB), as `free`, `docker stats` and most tools report them: seven memory panels and the System dashboard's "Disk I/O".
- **Snowflake dashboard: the country pie is Top 10 plus Other.** Other adds up every remaining country, so nothing is dropped and the slices still sum to the Connections tile; Unknown keeps its own slice. The timeline beside it still lists every country.
- **Snowflake dashboard: "Rendezvous Success Rate" is now "Connection Success Rate".** The formula was right (completed / (completed + failed)), the name was not: every attempt it counts had already passed rendezvous. A low figure is normal and mostly reflects the client's NAT or censorship.
- **Snowflake dashboard: the country timeline is per-interval stacked bars** ("Connections by Country over Time") instead of a running total, with the same colours as the pie, a legend sorted by total, and countries with nothing in the range hidden. The geoip-miss bucket `??` is shown as "Unknown" and no longer counts as a country in Countries Reached.
- **sing-box and Xray dashboards: the breakdown charts use the Snowflake per-interval format.** Stacked bars of what happened in each interval, a table legend on the right sorted by total, and anything with nothing in the range hidden. Charts by user or country draw the 10 busiest of the selected range plus one "Other" that adds up everyone else, so the bars still sum to everything (a live server has 64 users and over 80 countries). On sing-box: "Connections by User" and "Traffic by Protocol" (bytes per inbound, with the same inbound colours as the pie beside it). On Xray: "Connections by User", "Traffic by User" and "Traffic by Protocol". The two connection charts drew each user's running total before, which only climbs and is the same on every time range.
- **Xray dashboard: "Traffic by User" and "Traffic Rate by User" are one panel.** Drawn per interval they are the same chart: bytes in an interval are the average rate times the interval. The merged "Traffic by User" shows bytes per interval (upload and download together) and its legend totals the selected range, which is what the old running-total chart was read for. "Connections by User" stays separate, since it counts connections and not bytes. "Connection Rate" and "User Details" are half width each and the two per-user charts sit side by side below them.
- **sing-box and Xray dashboards: new "Connections by Country over Time"**, the same chart as on the Snowflake dashboard with the same country colours, under the pie in "Geographic Distribution". There is no traffic-by-country chart: neither exporter counts bytes per client country.
- **Conduit dashboard: fits one screen.** The region panels were three: a Top 5 line chart, a second Top 15 line chart with one override per region, and two tables that listed every region ever seen (178 on a live server, mostly zeros) in panels 62 and 37 grid rows tall. Now "Top Regions" is one stacked chart (Top 10 plus Other, following the Client State selector) at half width beside "Client Connections", whose line it adds up to. The two tables sit side by side under the bandwidth charts: "Traffic by Region" (Download, Upload, Total) and "Clients by Region" (Now, Average, Peak), each listing the 20 busiest regions, scrolling, and leaving out regions with nothing in the selected range. The clients table follows the Client State selector, and its Average and Peak match the chart's legend.
- **Snowflake dashboard: new "Connections (selected range)" tile**, orange at 0 so a proxy that is up but serving nobody stands out. "Bandwidth Donated (per hour)" is split by direction.
- **`moav donate` shows "unlimited" for `SNOWFLAKE_BANDWIDTH=0`**, says the limit covers Snowflake only, and refuses a value that is not a number.
- **sing-box 1.14.4 -> [1.14.6](https://github.com/SagerNet/sing-box/releases/tag/v1.14.6)** (all nine pins: `.env.example`, the three Compose build args, the sing-box, bootstrap and client Dockerfiles, and the two CLI fallbacks). Upstream patch train, [1.14.5](https://github.com/SagerNet/sing-box/releases/tag/v1.14.5) plus 1.14.6. Fixes that touch what MoaV runs: VLESS mux servers with concurrent streams, WebSocket frames split by concurrent control frames, WebSocket upgrade handshakes now bounded by a timeout, Hysteria2 Salamander obfuscation performance and an obfuscated connection close corrupted on retransmit, sniffed buffers leaking on routing errors, and a cache-file writer lock held after a panic. The `mixed` and HTTP inbounds now cap HTTP request headers at 1 MiB (answering 431 above that); the DNS tunnels reach the `mixed` inbound over SOCKS5 and are not affected. `sing-box check` now also rejects a route rule that names a missing outbound or a DNS rule that names a missing server; the MoaV template passes. No config change and no re-bootstrap: `moav update`, then `moav apply` rebuilds the sing-box image. The real-binary `sing-box check` / `format` CI gate re-validated against 1.14.6, no deprecation warnings.

### Testing
- **`tests/dashboard-promql-test.sh`** runs the dashboards' own queries through the pinned `promtool`. Snowflake per-country: a synthetic proxy with a restart, a first-seen country, a single connection, a failed scrape at the edge of the range and enough countries to fill Other; both earlier formulas (`increase()` alone, `max_over_time()` over the range) fail it. Traffic totals: every engine restarts once inside the range, and the Research total, split, pie and table must equal each other and each engine dashboard's tiles (Conduit's included), with Snowflake scaled exactly once and TrustTunnel and Telegram counted. Peers by country: peers in use, one that stopped before the range and five that never connected.
- **`tests/dashboard-units-test.sh`** is the static gate for the same class of bug on every dashboard: binary units on a traffic panel, Snowflake's counters unscaled or scaled by 1024, Xray's dipping totals, a host-network container in a container network panel, node-exporter interface counters, a protocol byte counter read raw, a short-window rate on the site counters, duplicate panel ids or refIds, and Research no longer reading the counters the engine dashboards show. It also checks that the Xray and Telegram exporters' totals keep climbing across a restart, that the WireGuard and AmneziaWG exporters geolocate IPv6 endpoints, that no panel counts never-connected peers by country, and that no Conduit tile reads a session counter raw or uses a fixed window.
- **`tests/dashboard-stacked-test.sh`** is the static gate for the breakdown charts: stacked bars, sorted table legend, zeros hidden, Top 10 plus Other wherever a chart is by user, country or region, no chart with one series per user, the pies' country colours, and on the Conduit dashboard no panel over 12 grid rows, capped tables without all-zero rows, and the split top row. `tests/dashboard-promql-test.sh` gains a scenario for these charts: thirteen users with an exporter restart, a 16-minute scrape gap across an interval boundary and a user first seen inside the range; the bars must add up to every connection, with the newcomer folded into Other and no spike after the gap.
- **`tests/trusttunnel-interop-test.sh`** scrapes the pinned endpoint's metrics from a neighbour container with egress isolation on, and requires the byte counters to move after traffic through the tunnel, with no username on the endpoint.
- **`tests/sitestats-test.sh`** requires the port counters to add up to the site counters, and a port that fewer than the threshold of clients used to stay unnamed.
- **`tests/snowflake-metrics-test.sh`** covers the unit base (1 KB = 1000 bytes) and the one-time rescale of a state file written by the old exporter.
- **`tests/snowflake-shaper-test.sh`.** With `tc`, `nft` and `ip` stubbed it checks the settings (0, empty, not a number), that the root queueing discipline is never added, replaced or deleted, the order of installation, removal on exit and on SIGTERM, fail-closed, the fallbacks and the self-heal signature. With `--live` it builds the image and measures real traffic with iperf3 in a throwaway network namespace: the Snowflake user is held to the limit while another user runs at full speed.

## [2.5.1] - 2026-11-25

Patch release. An update run from a session with a restrictive umask (the MoaV Deploy app) no longer crash-loops the containers that do not run as root, `moav apply` makes an update live in one unattended command, and Grafana moves to 13.3.2, an upstream security release. No breaking changes and no re-bootstrap: keys, users and certificates are untouched.

### Action required for operators
- **Upgrade:** `moav update`, then `moav apply`. `moav update --apply` does both in one go, but only from this release on: the 2.5.0 `moav update` does not know the flag.
- **admin, Prometheus or dns-router restarting in a loop after an update through the MoaV Deploy app?** That is the umask bug fixed here. Update, then run `moav apply`. To check or repair by hand: `moav doctor perms`, `moav doctor perms --fix`.
- **Monitoring profile: recreate Grafana for the 13.3.2 security fixes.** `moav apply` (or `moav start`) pulls the new image and recreates the container. If you build Grafana locally (`IMAGE_GRAFANA=moav-grafana:local`), set `GRAFANA_VERSION=13.3.2` in `.env` first, then run `moav build --local grafana && moav start`.

### Security
- **Grafana 13.3.1 -> [13.3.2](https://github.com/grafana/grafana/releases/tag/v13.3.2)** (the default image, pinned by digest, and the `moav build --local` pin). Upstream security release that fixes **CVE-2026-107561** and **CVE-2026-88960**. As of 2026-11-25 Grafana has published the two IDs only, with no description, severity or advisory page yet; they should appear under [Grafana security advisories](https://grafana.com/security/security-advisories/). Only the monitoring profile runs Grafana.

### Added
- **`moav apply`: one command to make an update live.** It runs what `moav update` prints: `moav build` for the saved default profiles, `moav bootstrap --yes` when the update changed config templates, `moav regenerate-users`, `moav start` (recreates containers whose image or config changed), any setup job or config recreate the update called for, and the dangling-image cleanup. It never prompts and is safe to re-run: unchanged images are cache hits and unchanged containers keep running. `moav apply xray` (any service or profile) applies just that, and `moav update --apply` chains into it when the update left something to apply. Made for unattended and detached use (the MoaV Deploy app): every step prints `[moav-apply] step N/6: NAME`, the last line is always `[moav-apply] exit=CODE result=...`, the exit code says which step failed (2 preflight, 3 already running, 10 build, 11 bootstrap, 12 regenerate-users, 13 start), a second apply is refused while one runs, and `moav apply --status [--json]` reports the running or last run. A failed build restarts nothing. `moav update` now ends with a pointer to it.
- **`moav doctor perms`.** Fails when files in the checkout are not readable by the containers that mount them, or when a locally built image has an entrypoint its own non-root user cannot read or run, and prints the fix for each. `moav doctor perms --fix` repairs the checkout.

### Changed
- **`moav apply` is now the recommended way to finish an update, in the CLI and the docs.** `moav update` leads its closing message with `moav apply` (and `moav update --apply` for next time); the numbered build, bootstrap, regenerate-users and start steps are still printed below it for doing it by hand. A later `moav update` that finds nothing new reminds you when an earlier update is still unapplied. `moav --help`, `moav update --help`, `moav apply --help`, the update hint in `moav doctor` and the admin dashboard's update banner say the same. `README.md`, `README-fa.md`, `AGENTS.md`, `llms.txt` and `docs/V2-MIGRATION.md` recommend `moav update`, then `moav apply` (or `moav update --apply`), note that both are available from 2.5.1, and point crash-loop and permission problems after an update at `moav doctor perms`, `moav doctor perms --fix` and `moav apply`.
- **`moav regenerate-users` exits 1 when the provisioning run fails.** It printed "provisioning run failed" and exited 0, so a caller could not tell.

### Deprecated
- **The manual update sequence in the docs** (`moav update`, then `moav build`, `moav bootstrap`, `moav regenerate-users` and `moav start` by hand). It is kept for servers that stay on 2.5.0 or older, marked "Legacy (pre-2.5.1)", and will be removed from the docs in a future release. Each place carries a `LEGACY-PRE-2.5.1` marker (`git grep LEGACY-PRE-2.5.1`), and the release checklist asks for the check. The commands themselves are not going away, and `moav update` keeps printing the steps.

### Fixed
- **Updating from a session with a restrictive umask no longer crash-loops the non-root containers.** `moav update` and `moav apply` run from the MoaV Deploy app inherit its SSH session's `umask 077`. git then wrote the checkout owner-only (`0600` files, `0700` directories) and `docker build` copied those modes into the images, so every container that does not run as root failed with a permission error and restarted forever: admin on `/project/VERSION`, Prometheus on `prometheus.yml`, dns-router on `/app/entrypoint.sh`. The same update from a login shell (umask 022) was fine. Now `moav`, `install.sh`, `moav update`, `moav build` and `moav apply` set `umask 022` themselves; update, build, apply, start and restart first re-open any tracked file an earlier run left owner-only (only tracked files: `.env`, `state/` and `outputs/` keep their modes); and every Dockerfile gives the files it copies from the checkout an explicit mode instead of `chmod +x`. `moav export` still writes its archive owner-only. **Already affected?** Update, then run `moav apply`. To check or repair by hand: `moav doctor perms`, `moav doctor perms --fix`.
- **`moav build` knows every profile in `docker-compose.yml`.** It kept its own profile list, which was missing `xhttp`, `telegram`, `gooserelay`, `client` and `setup`. `moav build xhttp` and `moav build setup` failed with "no such service"; `telegram` and `gooserelay` only worked because a service or alias happens to share the name. `build`, `start`, `stop`, `restart`, `logs` and the help text now all read the profiles from the compose file, so `moav stop` and `moav restart` also accept `xhttp`, `gooserelay`, `client` and `setup` as profiles. A name that is neither a profile nor a service is rejected up front with the valid names, instead of reaching compose.

## [2.5.0] - 2026-11-23

Security and stability release. Tunneled client traffic is now kept away from private and infrastructure networks by default (egress isolation), every Go service is closed off from the MPTCP remote-root exploit for CVE-2026-98432, TrustTunnel moves to 1.3.1 with HTTP/2 and HTTP/3 tested separately, Slipstream starts its removal in favour of MasterDNS and dnstt, and `moav regenerate-users` no longer rotates the AmneziaWG server key. Base images move off end-of-life Alpine and Go releases, every runtime image is pinned by digest, and Renovate now tracks dependencies. Keys, users and certificates are untouched, but some operators have to act: read the section below before updating.

### Breaking / action required for operators
- **Slipstream clients stop connecting after this update.** `dns-router` no longer routes the Slipstream subdomain, `ENABLE_SLIPSTREAM` defaults to `false`, and a leftover `ENABLE_SLIPSTREAM=true` is ignored with a warning. Move those users to MasterDNS and/or dnstt: keep `ENABLE_MASTERDNS=true` / `ENABLE_DNSTT=true` with their NS records (`moav doctor dns`), run `moav switch-dns dnstt+masterdns+xdns`, then `moav regenerate-users` and hand out the new bundles. Details under Deprecated.
- **TrustTunnel: rebuild its image.** The endpoint moves to 1.3.1, and its egress filter now follows `EGRESS_ISOLATION` and blocks DappNode's `172.33.0.0/16` and `10.20.0.0/24` too. The filter needs `iptables`, which only the new image has; with isolation on, the container refuses to start if it cannot install the filter. Run `moav build && moav start` (at least `moav build trusttunnel`). Note that `172.33.0.0/16` is public address space outside DappNode and is now unreachable through TrustTunnel on every server.
- **cAdvisor moved registries** (monitoring profile). The default image is now `ghcr.io/google/cadvisor:v0.61.1`, pinned by digest; `gcr.io/cadvisor/cadvisor` stopped publishing at v0.55.1. If `.env` sets `IMAGE_CADVISOR` to the old `gcr.io` path, update or remove it, and allow `ghcr.io` if your host pulls through a registry allowlist or mirror.
- **CVE-2026-98432 (Linux MPTCP, CVSS 9.8): recreate the containers and patch the kernel.** Xray v26.11.9 no longer opens an MPTCP listener on the XHTTP inbound, and every Go service now runs with `GODEBUG=multipathtcp=0`. Both only take effect once the containers are rebuilt and recreated (`moav update && moav build && moav start`). This removes the known exploit path; the root fix is a patched host kernel.
- **Egress isolation is on by default.** Client traffic can no longer reach RFC1918, CGNAT, link-local, loopback, IPv6 ULA/link-local or DappNode ranges through any protocol, and WireGuard/AmneziaWG peers can no longer reach each other through the tunnel. For a trusted LAN relay that needs the old behaviour, set `EGRESS_ISOLATION=off` in `.env` and run `moav restart`; `moav restart` now applies `.env` changes, in either direction.
- Also: rebuild the admin dashboard for its dependency refresh (`moav build admin && moav start admin`). Self-hosted Actions runners used for the e2e workflow need v2.327.1 or newer (the pinned actions run on Node 24).

**Upgrade:** `moav update && moav build && moav start`. No re-bootstrap is needed.

### Security
- **Admin dashboard Python dependencies refreshed.** `admin/requirements.txt` still carried the January 2024 pins, which collect about 20 known advisories (none reachable through the routes the dashboard ships, but several were high severity). fastapi 0.109.0 -> 0.165.0 (Starlette 0.35.1 -> 1.10.0), uvicorn 0.27.0 -> 0.54.0, httpx 0.26.0 -> 0.28.1, jinja2 3.1.3 -> 3.1.6, and `python-multipart` is dropped because nothing imports it. Rebuild the admin image to pick it up: `moav build admin && moav start admin`.
- **MPTCP listener hardening (CVE-2026-98432, CVSS 9.8).** Go 1.24+ enables MPTCP on TCP listeners by default, and the public exploit for this Linux kernel bug needs an MPTCP listener to reach remote root.
  - **Xray-core v26.10.21 -> [v26.11.9](https://github.com/XTLS/Xray-core/releases/tag/v26.11.9)** on the server image and the `moav test` client image. v26.10.31 is the upstream emergency release that turns MPTCP off in Xray's listener; the XHTTP inbound (`PORT_XHTTP`) was an MPTCP listener before it. Also brings the Chrome 155 uTLS fingerprint as the default `chrome` fingerprint.
  - **`GODEBUG=multipathtcp=0` on every Go service** in `docker-compose.yml` (xray, grafana, gooserelay, prometheus, node-exporter, cadvisor, psiphon-conduit, snowflake, dns-router, dnstt, masterdns, amneziawg). sing-box needs no change: its official builds already link with `multipathtcp=0`. Takes effect when the containers are recreated.
  - This removes the known exploit path only. **Update the host kernel** for the root fix.
- **Grafana 13.3.0 -> [13.3.1](https://github.com/grafana/grafana/releases/tag/v13.3.1)** (`moav build --local` pin): six CVEs, including CVE-2026-102589 and CVE-2026-111024 (both high).
- **Snowflake proxy 2.15.2 -> [2.15.4](https://gitlab.torproject.org/tpo/anti-censorship/pluggable-transports/snowflake/-/releases/v2.15.4)**: dependency updates with security fixes, plus the 2.15.3 fix for a deadlock in fixed-capacity proxies (MoaV always passes `-capacity`).
- **Default-on egress isolation: tunneled client traffic can no longer reach private or infrastructure networks.** A MoaV exit forwarded whatever destination a client asked for, so any user could reach other containers on the Docker network (the sing-box Clash API, Prometheus, Grafana), services on the host and its LAN, and the cloud metadata endpoint. Blocked destinations: RFC1918 (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`), CGNAT (`100.64.0.0/10`), link-local (`169.254.0.0/16`), loopback (`127.0.0.0/8`, plus its `0.0.0.0/8` alias), IPv6 ULA/link-local/loopback (`fc00::/7`, `fe80::/10`, `::1`, `::`), and DappNode's core networks (`172.33.0.0/16`, `10.20.0.0/24`). Enforced in every layer that can originate client traffic: **sing-box** (a `reject` route rule after a `resolve`, so a name that points at a private IP is caught too, plus a UDP-only `OUTPUT` filter in the container, because sing-box routes a UDP session once and later packets may name any destination), **Xray** (a routing rule to a blackhole outbound, plus freedom `finalRules`, which check the address actually dialed and every UDP packet), and **WireGuard / AmneziaWG** (a `MOAV-EGRESS` chain hooked at the top of `FORWARD`, IPv4 and IPv6, installed before the interface comes up). dnstt, Slipstream, MasterDNS and GooseRelay egress through sing-box and are covered by it; wstunnel can only reach the WireGuard endpoint. The rules are applied at container start from one list (`scripts/lib/egress-isolation.sh`), so existing installs get them from `moav update && moav build && moav start` with no re-bootstrap. New `.env` toggle `EGRESS_ISOLATION` (default `on`); set it to `off` only for a trusted LAN relay, then `moav restart` to apply it (either direction). **Behavior changes:** WireGuard/AmneziaWG peers can no longer reach each other through the tunnel (their addresses are RFC1918), and on dual-stack servers sing-box now resolves client-requested names with its public resolvers instead of Docker's DNS, as IPv4-only servers already did. Trojan's fallback to the decoy keeps working, and works again on IPv4-only servers, where the `prefer_ipv4` resolve rule had been sending the name `decoy` to public DNS.
- **Slipstream binaries are SHA256-verified at build.** `Dockerfile.slipstream` (server) and `Dockerfile.client` (`moav test` client) downloaded the net2share/slipstream-rust-build assets unchecked. The default version's digests are now pinned in-tree, and any other `SLIPSTREAM_VERSION` is checked against that release's `SHA256SUMS`; a mismatch fails the build.
- **TrustTunnel egress filtering follows `EGRESS_ISOLATION` and covers DappNode's networks.** TrustTunnel relied only on its own `allow_private_network_connections = false` check. That check ignored the `EGRESS_ISOLATION` toggle, and it treats `172.33.0.0/16` (DappNode's dncore network) as public, so a client could reach it over HTTP/2 and HTTP/3. The entrypoint now applies the toggle to the runtime `vpn.toml` (no re-bootstrap). With isolation on, the default, the endpoint's own check stays on and a `MOAV-EGRESS-OUT` filter on the container's `OUTPUT` drops the shared block list: RFC1918, CGNAT, link-local, loopback, IPv6 ULA/link-local, plus `172.33.0.0/16` and `10.20.0.0/24`. Replies to clients and the container's DNS still pass. With isolation off, both are lifted, as in the other layers. If the filter cannot be installed while isolation is on, the container refuses to start. On a normal VPS the toggle-on behavior is unchanged, except that `172.33.0.0/16` (public space outside DappNode) is now unreachable through TrustTunnel, per the shared block list. The image gains `iptables`, so rebuild to pick it up (`moav build && moav start`).

### Added
- **Cert-expiry monitoring** (monitoring profile only): `moav_cert_expiry_seconds`, `moav_cert_expiry_days`, `moav_cert_check_timestamp_seconds`, `moav_cert_renew_failed` and `moav_cert_managed`, served by node-exporter's textfile collector from `configs/monitoring/textfile/moav_cert.prom` (written atomically by the renewal job and by `moav start`). Alert rules in `configs/monitoring/cert_expiry.rules.yml`: warning under 14 days, critical under 5, renew-failed, metric stale (no write for 48h) or absent, expiry unreadable. A "TLS cert: days left" tile on the System dashboard.
- `CERT_RENEW_WARN_DAYS` in `.env` (default 21): the "renewal is overdue" threshold shared by the renewal job, doctor and the start line.

### Changed
- **`moav update` cleans up dangling images.** With nothing left to apply and no container unhealthy, starting or restarting, it runs `docker image prune -f`: only untagged images no container references go, so tagged images, build bases and the test-client images stay. `moav update` does not recreate containers itself, so images an update supersedes are reclaimed by the next `moav update` after `moav build && moav start`. A failed prune never fails the update.
- **`moav test` uses TrustTunnel client 1.3.0** (was 1.0.49), so the e2e and the CI interop job exercise the client release that ships in moav-client v1.5.0 against endpoint 1.3.1 over HTTP/2 and HTTP/3. The test image now runs `trusttunnel_client --version` at build time, so a broken asset no longer passes as installed. `TRUSTTUNNEL_CLIENT_VERSION` in `.env` only affects the test client image: `moav build client` picks it up.
- **Floating images pinned.** Every default runtime image in `docker-compose.yml` is now an explicit tag plus a multi-arch digest (`image:tag@sha256:...`) instead of `:latest` / `nginx:alpine`. Each digest is the one `:latest` pointed at on 2026-11-23, so nothing changes at runtime, apart from cAdvisor below. Overriding through `IMAGE_*` in `.env` works as before.
  - certbot `v5.10.0`, nginx `1.31.9-alpine` (decoy + grafana-proxy), Prometheus `v3.16.0`, Grafana `13.3.1`, node_exporter `v1.13.1`, curl `8.23.0` (both GeoIP updaters).
  - **cAdvisor moves to `ghcr.io/google/cadvisor:v0.61.1`.** The old `gcr.io/cadvisor/cadvisor:latest` stopped at v0.55.1 and upstream only publishes to ghcr.io now. This also matches `CADVISOR_VERSION` for `moav build --local`.
  - The one-shot `docker run ... alpine` helpers in `lib/` and `scripts/` (state reads, migrate export/import, doctor checks) use `alpine:3.24`, the same base as the built images, instead of an implicit `alpine:latest`. The two probes that run under a short deadline (bootstrap state detection, the `user add` volume sync) pull the image first, so a first-time pull can't time out and make bootstrap misread an existing install as fresh.
  - `anthropics/claude-code-action` is SHA-pinned like every other action.
  - `moav uninstall --remove-images` removes external images by ID, because digest-pinned pulls are listed as `repo:<none>`. The match list now also covers the ghcr.io cAdvisor image, the pinned nginx tag and curl.
- **Renovate** ([`.github/renovate.json`](.github/renovate.json)) watches the component versions (`.env.example`, the compose build-arg defaults and the Dockerfile `ARG` defaults move together in one PR), the Docker base and runtime images, and the GitHub Actions SHA pins. Updates arrive as a few grouped PRs against `dev` (protocol components, monitoring stack, runtime images, base images, actions, a monthly digest refresh). Majors always get their own PR. Weekly schedule, at most 4 open at a time, no automerge, no Dependency Dashboard issue.
- **amneziawg-go v3.1.20260828 -> [v3.1.20261116](https://github.com/amnezia-vpn/amneziawg-go/releases/tag/v3.1.20261116)**: hardening of the AWG 3.1 obfuscation parameters (`Jmin > Jmax` rejected instead of underflowing the junk packet size, negative lengths in `<r>/<rc>/<rd>/<dz>` tags rejected, I1-I5 and S4 safe to change at runtime, a timer race fixed). Same wire format; existing client configs keep working.
- **MasterDNS v2026.06.13 -> [v2026.11.18](https://github.com/masterking32/MasterDnsVPN/releases/tag/v2026.11.18.210322-7198b45)**: NXDOMAIN for non-tunnel DNS queries, fallback handling for non-DNS UDP, a server data-race fix on duplicate `SESSION_INIT`, and `golang.org/x/crypto` 0.49.0 -> 0.52.0. Release SHA256SUMS still verified at build. Clients on v2026.06.13 keep working against the new server.
- **Routine component bumps** from the 2026-11 dependency audit:
  - **telemt 3.5.14 -> [3.5.17](https://github.com/telemt/telemt/releases/tag/3.5.17)**: stalled ME relay fix, buffered relay writes flushed when the source stalls, SOCKS BND family validation, IPv4 metrics allowlists on dual-stack listeners. The 3.5.17 management-API rework leaves every endpoint the MoaV exporter reads unchanged.
  - **Prometheus 3.15.1 -> [3.16.0](https://github.com/prometheus/prometheus/releases/tag/v3.16.0)**, **node_exporter 1.12.1 -> [1.13.1](https://github.com/prometheus/node_exporter/releases/tag/v1.13.1)**, **cAdvisor 0.60.6 -> [0.61.1](https://github.com/google/cadvisor/releases/tag/v0.61.1)** (`moav build --local` pins; default installs pull the upstream images).
- **Base images off end-of-life releases.** No component version changes; rebuild to pick it up (`moav build && moav start`).
  - **Alpine 3.21 -> 3.24** as the runtime base of 13 images (amneziawg, cadvisor, dns-router, dnstt, gooserelay, grafana, nginx, node-exporter, prometheus, snowflake, telemt, wireguard, xray). Alpine 3.21 stopped receiving fixes on 2026-11-01, which froze every `apk add` package in those images (openssl, busybox, iptables, wireguard-tools, nginx). 3.24 is supported until 2028-06.
  - **Go builders -> 1.27** for dns-router, gooserelay and the client's dnstt stage (were 1.22, EOL since 2025-02), dnstt (1.24) and amneziawg (1.25), plus the CI `go test` job. `dns-router/go.mod` stays at `go 1.22` on purpose: that line is the language baseline, and keeping it preserves the Go 1.22 runtime defaults in the binary.
  - The `moav test` client image (`Dockerfile.client`) moves to Alpine 3.24 too, and drops the sgerrand `alpine-pkg-glibc` 2.35 shim. sing-box was the only binary that needed it: the image now downloads the upstream `sing-box-<ver>-linux-<arch>-musl` asset (same version and build tags, `with_musl` instead of `with_purego`), which runs natively on musl. Xray, wstunnel, dnstt and trusttunnel_client are static, awg-tools is a musl build, and slipstream keeps its own bundled glibc loader, so nothing else changes. The shim was x86_64-only and was the reason the image could not move to 3.24 on arm64; it was also installed with `--allow-untrusted`. The client's connectivity probes (`moav test`, `moav client`, the image HEALTHCHECK) now pass `curl -4`: curl 8.23 on 3.24 sends the SOCKS proxy an IPv6 address for `--socks5` URLs where 8.14 sent IPv4, and a server without IPv6 egress then failed every protocol test.
- **docker-socket-proxy v0.5.0 -> `3.4@sha256:027f9fa5...`** (upstream [v0.6.0](https://github.com/Tecnativa/docker-socket-proxy/releases/tag/v0.6.0)). Upstream retired the `:vX.Y.Z` tags, so `v0.5.0` is never rebuilt and its HAProxy and Alpine layers have aged since July. The `3.4` tag is rebuilt weekly; it is pinned by digest so the container that fronts the Docker socket stays reproducible. Same filter config and entrypoint, HAProxy 3.4.2 -> 3.4.7. Picked up on the next `moav start` (the image is pulled).
- **CI actions moved to current majors, pinned by commit SHA:** `actions/checkout` v4 -> v7.0.1, `actions/setup-go` v5 -> v7.1.0, `actions/upload-artifact` v4 -> v7.0.2. These run on Node 24, so a self-hosted e2e runner must be at Actions Runner 2.327.1 or newer.
- **TrustTunnel endpoint 1.1.0 -> [1.3.1](https://github.com/TrustTunnel/TrustTunnel/releases/tag/v1.3.1)**: `Content-Length: 0` on HTTP/1.1, HTTP/2 and HTTP/3 error responses, plus the optional subscription URL and key-derived `client_random` auth (neither is enabled by MoaV). Same wire protocol: the pinned test client (1.0.49) and upstream's matching client 1.3.0 both connect over HTTP/2 and HTTP/3. The release tarball no longer ships a separate `setup_wizard` binary, which the image build expected, so `Dockerfile.trusttunnel` stops naming it. No config changes; rebuild to pick it up (`moav build && moav start`).
- **`moav test` checks TrustTunnel over HTTP/2 and HTTP/3 separately.** Each transport gets its own pass with the other one firewalled off, because the client quietly switches transport when its preferred one is down. A single run used to prove only whichever came up first.
- **Shell lint now blocks at warning level.** CI ran `shellcheck --severity=error` only, so warnings never failed a PR. `scripts/lint-shell.sh` fails on any warning that is not in `tests/shellcheck-baseline.txt` (the 386 that predate the gate), on a pinned shellcheck 0.11.0. The parse check also covers the `#!/bin/sh` entrypoints it used to skip.

### Fixed
- **`moav doctor` no longer suggests `docker system prune -a --volumes`** on a nearly full disk; `--volumes` deletes the Grafana and Prometheus data and the user bundles. It now points to `docker image prune -f` (dangling images only) and `journalctl --vacuum-size=200M`.
- **TrustTunnel no longer crash-loops after `moav user add` from a non-root operator.** When the CLI user could not write a config dir, `user add` reset it to `2770`, which took away the traverse bit that TrustTunnel's endpoint (uid 999, outside the admin group) needs. Its next restart, which `user add` itself triggers, panicked on `credentials.toml: Permission denied` and the endpoint stayed down until the next `moav start`. `configs/sing-box`, `xray`, `trusttunnel` and `telemt` now get `2775`, matching bootstrap, the admin container and `moav start`. Present since v2.0.0. Found in the v2.5.0 release e2e.
- **`moav build --help` prints the build usage instead of building.** `--help` and `-h` were taken as service names, so the command ran a full `docker compose build` and reported "Build complete!". Both now print the services, profiles and options and exit 0 without building.
- **`moav user add` from a non-root operator outside group 2000 now stops before changing anything, and says how to fix it.** MoaV's server configs are `root:2000` (the admin group) with group write and no world write. An operator account outside that group got through sing-box and then failed on `configs/trusttunnel/credentials.toml: Permission denied`, leaving a half-added user. `user add` now checks every config it will write first and, if any is out of reach, names them and prints the fix: run it as root, or add the account to group 2000 once (`sudo usermod -aG`) and log in again. No permissions were widened.
- **WireGuard and AmneziaWG no longer restart-loop on dual-stack servers.** When the server has a public IPv6, bootstrap writes a dual-stack server `Address` (`10.67.67.1/24, fd00:cafe:dead::1/64`). Both entrypoints handed the whole string to `ip addr add`, which rejects it ("any valid prefix is expected"), so the container exited and restart-looped. Each prefix is now added on its own. A failed IPv4 add is still fatal; a failed IPv6 add only warns, so a container with IPv6 disabled still brings the tunnel up on IPv4. Seen on a live AmneziaWG server on v2.3.0. Covered by `tests/entrypoint-strict-test.sh`.
- **AmneziaWG keeps its key and peers when the interface is recreated.** The entrypoint's monitor loop recreates `awg0` when the interface disappears, but that path still used a variable that was removed when startup moved to `awg setconf`. The recreated interface came back with no private key, no obfuscation params and no peers: up, but dead. The loop now re-applies the same config that startup loads.
- **`moav start` no longer launches disabled DNS-tunnel containers.** The `dnstunnel` profile groups dnstt, MasterDNS and Slipstream, so starting it started all three regardless of their `ENABLE_*` flags. On a fresh install Slipstream (off by default and unrouted) had no certificate, exited, and restart-looped under `restart: unless-stopped`. `moav start`, `start all`, the first-run start after bootstrap, the interactive menu and `moav switch-dns` now leave out `slipstream` unless `ENABLE_SLIPSTREAM=true`, and `dnstt` / `masterdns` when their flag is off. An upgraded install's leftover Slipstream container is removed on the next start. `--force` and the "start once" prompt answer still start everything asked for.
- **e2e: the MasterDNS check runs again.** `moav test` looked for `masterdns-instructions.txt`, which bundles stopped shipping, so MasterDNS was always `skip`. It now reads `masterdns-client_config.toml`, validates the domain, key and method, and checks the tunnel domain's NS delegation in public DNS (`pass`, or `warn` when it is missing). It still carries no traffic (no standalone client). The GooseRelay check had the same stale filename and now reads `gooserelay-client_config.json`.
- **WireGuard/AmneziaWG now say "permission denied" when they cannot read their config**, instead of "Config file not found ... run bootstrap first". These containers run without DAC capabilities, so a `configs/wireguard` or `configs/amneziawg` dir not owned by root makes the config unreadable, and re-running bootstrap was the wrong fix. The message now points at `moav start`, which repairs ownership.
- **e2e: WireGuard and AmneziaWG no longer crash-loop mid-run.** The workflow chowned `configs/` to the runner user after start, so every later WG/AWG restart (`regenerate-users`, `user add`) failed and looped until teardown, unnoticed. The runner now gets access through an ACL and those two dirs stay owned by root. The health check also runs after the connectivity tests and fails the job if any service crashed mid-run.
- **`moav bootstrap` could silently generate no configs on an existing install.** Its "already bootstrapped?" check piped `docker volume ls` into `grep -q`; under `pipefail` the early exit could SIGPIPE docker and read as "fresh install", so the stale `.bootstrapped` flag was never cleared and the bootstrap container exited early ("Already bootstrapped") while the CLI reported success. A separate cause from the image-pull timeout fixed in `525e284`. The same pattern in `moav update`'s tor-geoip check is fixed too.
- **`moav restart` now applies `.env` changes.** It ran `docker compose restart`, which keeps a container's old environment and image, so an edited `.env` value (for example `EGRESS_ISOLATION`, a port, a log level) silently did not apply, although the docs said it would. `moav restart` now runs `docker compose up -d --no-deps` on the services that already have a container, which recreates exactly the ones whose config or image changed, and then restarts the rest as before. It still never brings up a service that was not there; `moav start` is unchanged.
- **`moav regenerate-users` silently rotated the AmneziaWG server key and obfuscation params.** Its provisioning run never set `STATE_DIR`, so `generate_amneziawg_config` looked for `/keys/awg-server.key`, found nothing, and wrote a throwaway key plus fresh H1-H4/S1-S4 into `awg0.conf`. Existing AWG clients stopped connecting after the restart, and the next `moav update` or bootstrap put the real key back, breaking the regenerated bundles instead. The run now uses `/state`, as bootstrap does.
- **`moav update` now tracks the AmneziaWG pins.** `AMNEZIAWG_GO_VERSION` and `AWGTOOLS_VERSION` were missing from the component-version check, so an existing `.env` never picked up a new amneziawg-go build.
- **Dashboard page on Starlette 1.x.** The refresh crosses the Starlette 1.0 line, which removed the legacy `TemplateResponse(name, context)` signature; `GET /` would have answered 500 while `/api/health` stayed green. The call now passes the request first, and `tests/admin-dashboard-render-test.py` renders the dashboard against the pinned dependencies in CI.
- **Silent TLS-certificate expiry** (the yorkschool outage: an expired Let's Encrypt cert took every TLS protocol, and the MahsaNet-donated configs with it, down). Three gaps, three layers:
  - `scripts/cert-renew.sh` could not tell "not due yet" from "renewal failed": it compared the cert's mtime before/after `certbot renew --quiet` and exited 0 either way, so the daily timer never recorded a failure. It now captures certbot's exit code, reads the live cert's expiry through the certbot container, and exits non-zero (the systemd timer / cron job records a FAILURE) when certbot fails, when the cert is unreadable, or when it is still within `CERT_RENEW_WARN_DAYS` (default 21) of expiry after the attempt. One outcome per run: RENEWED, HEALTHY, FAILED, NEAR-EXPIRY, UNKNOWN. The renewed-then-restart-consumers path is unchanged.
  - Nothing checked expiry. New `moav doctor cert` (also part of the full `moav doctor` run): days left (OK above 21, warn 7 to 21, fail under 7 or expired) plus whether the daily renewal is really scheduled for this checkout. `moav start` and `moav cert status` print the same one-liner.
  - Upgraded boxes could carry a renewal unit that was disabled or pointed at a previous install directory, and `moav start` took the unit file's existence as "installed". It now reinstalls the timer whenever it is missing, inactive, or points elsewhere (idempotent; nothing changes when it is healthy).
  - Regression tests: `tests/cert-renew-test.sh` (fake certbot: every outcome and exit code) and `tests/cert-test.sh` (reinstall on stale/inactive unit, start line, metric). The e2e run asserts doctor, the scraped metric, the loaded rules and a real `moav cert renew`.
- **Prometheus crash-looped on every e2e run, unnoticed.** `conduit_lifetime.rules.yml` is gitignored and copied from its template at monitoring start; when the copy failed (root-owned `configs/monitoring/` after a container wrote it) nothing said so, Docker then created a root-owned *directory* in the file's place, and Prometheus exited 2 on "is a directory" forever. The e2e "every service is RUNNING" check never caught it because `docker ps --format` has no `.ExitCode` field: the template errored, the loop inspected zero containers and passed. `ensure_conduit_lifetime_rules` (lib/service.sh) now replaces a directory stand-in, retries the copy as root, and reports failure loudly; the e2e step parses the exit code from `.Status` and fails if it inspected no containers. The cert textfile directory is also forced to 755 so node-exporter (`nobody`) can read it regardless of umask. Regression test: `tests/conduit-rules-materialize-test.sh`.
- **Slipstream client guide used flags the Rust client does not have.** The bundle guide (EN + FA) and the `slipstream-client.conf` comment told users to run `--dns-server` / `--socks-listen`; the real flags are `--resolver` and `--tcp-listen-host` / `--tcp-listen-port` (as `scripts/client-connect.sh` already used). The guide also claimed binaries "for your OS"; the upstream build ships Linux amd64/arm64 only.
- **MasterDNS-only and XDNS-only servers now start the DNS tunnel.** `lib/service.sh` decided whether to start the `dnstunnel` profile (`dns-router` + backends) from `ENABLE_DNSTT || ENABLE_SLIPSTREAM` alone, so with dnstt off the "all" profile pick, `moav status` and `moav profiles` left out `dns-router` and nothing answered on port 53. Every decision site now uses one helper that checks dnstt, MasterDNS and XDNS, the same three flags `dns-router` routes. Slipstream no longer counts: a Slipstream-only `.env` skips the profile instead of starting a router with no routes, which exited and restart-looped. Covered by `tests/dns-tunnel-startup-test.sh`.
- **`moav test` no longer passes TrustTunnel when the client was refused.** Any early client exit (a rejected login, an unreachable endpoint) was read as "no TUN device here" and reported as a pass on plain port reachability. The check matched the word `tun`, which is in the client's name on every log line. It now matches the client's actual TUN error.

### Deprecated
- **Slipstream (phase 1 of removal).** Upstream slipstream-rust is archived and points users to MasterDNS; MasterDNS and dnstt already cover the DNS-tunnel use case.
  - `ENABLE_SLIPSTREAM` now defaults to `false` (`.env.example`, compose and script fallbacks). An explicit value already in your `.env` is left alone, and `moav update` still pins the running state for sparse `.env` files.
  - `dns-router` no longer routes the Slipstream subdomain (`s.`). A leftover `ENABLE_SLIPSTREAM=true` is ignored with a warning (router, `moav doctor`, `moav switch-dns`), so **existing Slipstream clients stop connecting after this update**. A commented placeholder in `buildRoutes()` marks where a future DNS-tunnel backend can plug in.
  - `data/protocols.json` keeps the entry as a tombstone (`status: "removed"`, `removed_on: "2026-11-23"`, migration note). The service, image and code are removed in a later release.
  - **Migrate:** keep `ENABLE_MASTERDNS=true` and/or `ENABLE_DNSTT=true` with their NS records (`moav doctor dns`), run `moav switch-dns dnstt+masterdns+xdns` (or set `ENABLE_SLIPSTREAM=false`), then `moav regenerate-users` and hand out the new bundles.

### Known limitations
- **AmneziaWG in the test client does not run on ARM64.** `moav test` and `moav client` install `awg` from the upstream amneziawg-tools release zip (`alpine-3.19-amneziawg-tools.zip`), which contains an x86_64 binary only, so on ARM64 hosts the AmneziaWG check fails while the other protocols test normally. The AmneziaWG server builds `awg` from source and is not affected, and neither is the moav-client AmneziaWG sidecar. Revisit when an arm64 `awg` build is available: [amneziawg-tools releases](https://github.com/amnezia-vpn/amneziawg-tools/releases).

### Documentation
- **Security policy** ([SECURITY.md](SECURITY.md)): supported versions, private reporting through GitHub Private Vulnerability Reporting with an email fallback, response targets, scope, safe harbor and reporter credit. Linked from the README and the issue chooser.
- Fixed the XDNS anchor in the protocol docs links (`xdns-vlesmkcpdns` -> `xdns-vlessmkcpdns`).

## [2.4.0] - 2026-10-29

Minor release: `moav update` can now run unattended (`--yes` / `MOAV_NONINTERACTIVE=1`), which is what the MoaV Deploy mobile app needs to update a server over SSH. No breaking changes; keys, users, and certificates are untouched.

> [!TIP]
> ### MoaV Deploy is now in public beta
> **Mother of all VPNs, in your pocket.** Install, run and manage your own MoaV server from your phone over SSH. No command line needed.
>
> - Android (Google Play): https://play.google.com/store/apps/details?id=org.motherofallvpns.moavdeploy
> - iOS (TestFlight): https://testflight.apple.com/join/7S972Bwk
> - Source: https://github.com/MotherofallVPNs/moav-deploy-app
> - Docs: https://moav.sh/docs/deploy/

Component refresh on top of the 2.3.1 audit: sing-box 1.14.3 -> 1.14.4 and Grafana 13.2.4 -> 13.3.0. Everything else stays at its 2.3.1 version (Xray-core v26.10.21, wstunnel 11.1.0, Psiphon Conduit CLI 2.1.0, Snowflake 2.15.2, telemt 3.5.14, Prometheus 3.15.1, cAdvisor 0.60.6, docker-socket-proxy v0.5.0) plus the XDNS server-side mKCP MTU fix. The 2.3.1 security details (Xray-core and Prometheus CA-root purge, Grafana CVE fixes) are in the [2.3.1] notes below.

### Changed
- **Component bumps:** sing-box 1.14.3 -> 1.14.4 and Grafana 13.2.4 -> 13.3.0.
  Validated by the e2e suite on the test server.

### Added
- **Non-interactive `moav update`** (`--yes` / `-y`, or `MOAV_NONINTERACTIVE=1`
  in the environment, the same switch `install.sh`, `bootstrap --yes` and the
  `--json` commands honour). `update` used bare `read` prompts for the
  "Stash / Discard / Abort" menu on local changes and the two `[Y/n]` `.env`
  questions, so an unattended caller with no TTY (the MoaV Deploy app runs it
  over SSH) hung on the first prompt or limped through on empty-read defaults.
  Unattended it now takes the interactive defaults and says so: local changes
  are **stashed** (never discarded), `.env` version pins are updated to the
  release's, new `.env.example` variables are appended, and nothing reads
  stdin or `/dev/tty`. `--yes` is exported so the `_post-update` re-exec after a
  pull stays silent too. Interactive behaviour is unchanged, and `update` still
  never restarts services. Follow with `moav build && moav start` as before.
  Bash completion offers the flag. Regression test:
  `tests/update-noninteractive-test.sh`.

## [2.3.1] - 2026-10-22

Security-focused patch release. Xray-core and Prometheus drop the compromised eMudhra/emSign CA roots (Go 1.27.3), Grafana picks up ten CVE fixes, and every bundled component moves to its latest stable. Also ships community Conduit monitoring from @jSFBay. No breaking config changes; keys, users, and certificates are untouched.

> **Upgrade note (XDNS operators):** Xray v26.9.30+ changed the XDNS finalmask schema. After `moav update`, run `moav bootstrap` (idempotent, keeps your keys and user UUIDs) to re-render the server inbound, then `moav regenerate-users`; XDNS clients must run a core at or above v26.9.30 and re-download their bundle.

### Added
- **Conduit monitoring, contributed by @jSFBay** (#317, consolidating #305 + #314). An expanded Grafana dashboard for Psiphon Conduit stations (new Announcing / Uptime / Window Max / Session High / Top-5-Regions panels, templated client-state variables, no extra exporter required), plus two opt-in `contrib/` ops scripts: `conduit-monitor` (health-checks and restarts a native Conduit CLI station) and `rotate-log` (weekly rotation for an append-only log). `contrib/` is opt-in and not wired into the core stack; see `contrib/README.md`.

### Changed
- **Component version bumps** (audit 2026-10-21):
  - **sing-box 1.14.0 → [1.14.3](https://github.com/SagerNet/sing-box/releases/tag/v1.14.3)** — patch train: `tls_fragment` no longer treats an empty write as the first packet, early handshake now sent through outbound groups, gRPC/HTTP-2 half-close and stream-error fixes, read loops no longer spin on persistent errors, DNS resolver-discovery queries rejected, Go 1.26.8. Config unchanged; the real-binary `sing-box check` / `format` CI gate re-validated against 1.14.3.
  - **Xray-core v26.9.9 → [v26.10.21](https://github.com/XTLS/Xray-core/releases/tag/v26.10.21)** — upstream **security** release: the built-in RootCAs drop three roots after the compromised eMudhra/emSign intermediate keys, and the binary is built with Go 1.27.3 (fixes in `net/http`, `crypto/tls`, `x/net` HTTP/2). Also brings Finalmask `filter` (source-IP allow/block per inbound), XDNS DoH resolvers, the MASQUE (RFC 9484) and XDRIVE transports, and Reality lib 20261014. **XDNS config migration included:** v26.9.30+ changed the finalmask XDNS schema (XTLS/Xray-core#6718, #7090) from `"resolvers":["domain+udp://ip:53"]` / `"domains":["x.example.com"]` to `{"domains":[{"names":[…],"types":[16]}],"resolvers":[{"addrs":["ip:53"]}]}`; bootstrap (server inbound) and the per-user `xdns-config.json` / `xdns-direct-config.json` bundles now emit the new form, verified against the real v26.9.9 and v26.10.21 binaries (old form fails on new core and vice versa). **XDNS users must run a client core ≥ v26.9.30 and re-download their bundle** (`moav regenerate-users`). **Server-side XDNS mKCP MTU lowered 900 → 200** (TXT; 110 for AAAA/CNAME, 35 for A): v26.9.30+ no longer splits a server packet across DNS records, so every reply must fit one 512-byte DNS message (~215 bytes of TXT payload at edns0=0) and anything larger is dropped with `xdns: err size` — the old 900 config-checked fine on v26.10.21 but passed **zero** traffic (found on loopback with the real binaries: v26.9.9 moved 100 KB in 3 s on 900, v26.10.21 moved nothing until the MTU was lowered). Re-rendered by `moav bootstrap`. Source-build fallback moved to `golang:1.27-alpine` (upstream `go.mod` requires 1.27).
  - **wstunnel 10.7.1 → [11.1.0](https://github.com/erebe/wstunnel/releases/tag/v11.1.0)** — upstream states the v11 major is wire-compatible both ways (old clients ↔ new server). WebTransport stable, TCP_NODELAY on the TCP listener, reverse-tunnel burst/idle fixes, unauthenticated HTTP-proxy CONNECT now answered with 407. Our `server --restrict-to / --restrict-http-upgrade-path-prefix / --tls-*` flags verified present in the 11.1.0 binary.
  - **Psiphon Conduit CLI 2.0.0 → [2.1.0](https://github.com/Psiphon-Inc/conduit/releases/tag/release-cli-2.1.0)** — new Psiphon tunnel-core (96f782c6f6), multi-platform images. `start -d/-b/-m/--metrics-addr/-v` verified unchanged.
  - **Snowflake proxy 2.14.1 → [2.15.2](https://gitlab.torproject.org/tpo/anti-censorship/pluggable-transports/snowflake/-/releases/v2.15.2)** — outbound-address filter applied to srflx candidates, only the first datachannel accepted, broker IP rate-limiting / `X-Forwarded-For` hardening, SDP-munging revert for compatibility. Source-build fallback moved to `golang:1.26-alpine` (upstream now requires Go ≥ 1.26.10).
  - **telemt 3.5.7 → [3.5.14](https://github.com/telemt/telemt/releases/tag/3.5.14)** — 3.5.8 hardening (descriptor-anchored filesystem ops rejecting symlink/hard-link substitution, bounded rate-limiter CAS, generation-fenced hardswap/user admission), configurable bridge-carrier HTTP methods, autonomous ME pool convergence, conntrack recovery fixes. Validated by running MoaV's rendered `config.toml` in the read-only container on the real 3.5.14 binary: starts clean, `healthcheck --mode liveness` passes, all 8 exporter REST endpoints + `/metrics` answer 200.
  - **Grafana 13.2.1 → [13.2.4](https://github.com/grafana/grafana/releases/tag/v13.2.4)** — upstream **security** fixes across 13.2.2/.3/.4 (CVE-2026-15815, -76154, -79656, -13719, -13720, -81841, -15577, -33374, -93294, -95502).
  - **Prometheus 3.14.0 → [3.15.1](https://github.com/prometheus/prometheus/releases/tag/v3.15.1)** — 3.15.1 is a **security** release (CA bundle distrusts the compromised emSign/Comodo AAA roots, Go 1.27.3, x/net HTTP/2 fixes GO-2026-6603/6610/6611/6612/6617). 3.15.0 deprecates `--log.level` (we don't pass it).
  - **cAdvisor 0.60.5 → [0.60.6](https://github.com/google/cadvisor/releases/tag/v0.60.6)** — ZFS stats fallback, nil-check fixes.
  - **docker-socket-proxy v0.4.2 → [v0.5.0](https://github.com/Tecnativa/docker-socket-proxy/releases/tag/v0.5.0)** — HAProxy base update; smoke-tested with our `read_only` + tmpfs + `cap_drop: ALL` hardening (allowed `/containers/json` → 200, denied `/volumes` → 403).
  - **Held:** TrustTunnelClient stays at 1.0.49 (latest 1.1.11 is on the ngtcp2 QUIC stack while the server is still 1.1.0 — needs a live compat test); TrustTunnel server 1.1.0 is still the latest stable (1.3.0 is beta); node_exporter 1.12.1, dnstt v1.20260501.0, MasterDNS v2026.06.13, slipstream v2026.04.22.1, GooseRelay v1.7.1, AmneziaWG go v3.1.20260828 / tools 3.1.20260812 are already current.
- `moav status` header fallbacks (used only when a `.env` lacks a `*_VERSION`) now match the current pins instead of 1.13.19/10.6.1/1.2.0.

## [2.3.0] - 2026-10-21

sing-box 1.14, the new **Snell** protocol (on by default), opt-in Hysteria2 gecko obfuscation, component version bumps (incl. a Grafana security patch), a CDN flag fix so an upgrade no longer silently turns off a configured CDN, and a fix so `moav update` cleanly discards staged local changes. No breaking changes; keys, users, and certificates are untouched.

> **Upgrade note (XDNS operators):** 2.3.0 adds VLESS encryption to XDNS. `moav update` does not re-render server configs, so after updating run `moav bootstrap` (idempotent, keeps your keys and user UUIDs) to generate the XDNS encryption keypair and re-render the server inbound, then re-issue bundles with `moav regenerate-users`. XDNS stays mis-keyed until you bootstrap.

### Added
- **Snell protocol (new sing-box inbound), on by default.** A lightweight TCP
  proxy with HTTP obfuscation, no TLS/domain required (`ENABLE_SNELL=true`,
  `PORT_SNELL=8389`, `SNELL_OBFS`). **Shared-key** (one PSK for all users, like the
  DNS tunnels) — sing-box's multi-user snell has no client-compatible auth, so
  revoking a user needs a key rotation + re-issue. Needs a Snell v5 client
  (Surge 5 / Stash / Clash Mi / Mihomo / Clash Meta for Android / FlClash — **not**
  v2rayNG or Hiddify). Validated end-to-end against a real Mihomo client and the
  real sing-box 1.14 binary.
- **sing-box updated to 1.14.0.** Our config is already on 1.14's modern surface,
  so no config change is required; validated by running the real 1.14 `sing-box
  check` against the live config (clean, no deprecation warnings). New CI gates
  render the config and run both a static compatibility check and the real
  `sing-box check` / `format`.
- **Opt-in Hysteria2 gecko obfuscation.** `HYSTERIA2_OBFS_TYPE` (default
  `salamander`) can select the new **gecko** obfuscator, which fragments the QUIC
  handshake and resists Iran/CN/RU DPI better. Opt-in because gecko needs a client
  core of sing-box >= 1.14 or hysteria >= 2.9.2 — re-issue bundles and confirm your
  users' apps before enabling it.
- **`--json` output for automation** (`moav status`, `moav doctor [check]`,
  `moav user list`, `moav user add`, `moav user remove|revoke`; `moav test --json`
  unchanged in shape). One document on stdout, progress/logs on stderr, and
  **secret-free by construction**: no keys, passwords, share-links or server
  addresses — `status` only emits the dashboard URLs when they are domain-based,
  `doctor` details are colour-stripped and redacted (IPv4/IPv6, links, key-shaped
  tokens), `user list` carries names + service membership only. `user remove
  --json` reports a per-user result and exits non-zero on an unknown user (the
  text path still exits 0). Requested by the MoaV deploy app
  (moav-deploy-app#8).
- **Non-interactive `install.sh`**: `MOAV_NONINTERACTIVE=1` (or
  `--non-interactive`) with `MOAV_DOMAIN`, `MOAV_EMAIL`, `MOAV_ADMIN_PASSWORD`,
  `MOAV_DOMAINLESS=1` and `ENABLE_*` toggles from the environment, or
  `--answers FILE` read from a regular file that must be mode `0600` and owned
  by the caller. Fails closed on any missing/invalid answer (weak or
  non-round-trippable passwords included), never accepts the password on the
  command line, never prints it, writes `.env` at `0600` without `sed`, only
  fills empty/placeholder values on an existing `.env`, derives
  `DEFAULT_PROFILES` from the toggles, and skips the swap / kernel-tuning host
  changes. `MOAV_BOOTSTRAP=1` opts into running `moav bootstrap --yes` at the end.

### Changed
- **Component version bumps** (audit 2026-09-11):
  - **Grafana 13.2.0 → [13.2.1](https://github.com/grafana/grafana/releases/tag/v13.2.1)** — upstream **security** fixes (CVE-2026-12704, CVE-2026-14199).
  - **telemt 3.5.5 → [3.5.7](https://github.com/telemt/telemt/releases/tag/3.5.7)** — install-probe fix, websocket-lane recovery, macOS status-schema fixes.
  - **Xray-core v26.7.28 → [v26.9.9](https://github.com/XTLS/Xray-core/releases/tag/v26.9.9)**.
  - **slipstream 2026.02.22.1 → [v2026.04.22.1](https://github.com/net2share/slipstream-rust-build/releases/tag/v2026.04.22.1)** (server + client builds).
  - **MasterDNS 2026.05.10 → [v2026.06.13](https://github.com/masterking32/MasterDnsVPN/releases/tag/v2026.06.13.234407-7de2476)** (release SHA256SUMS still verified at build).
  - **TrustTunnelClient held at 1.0.49.** v1.1.5 swaps the QUIC stack (quiche → ngtcp2) while the server side stays 1.1.0, so it needs a live client/server compatibility test before bumping.
- **Client test tool:** migrated the WireGuard path from the removed sing-box
  `wireguard` *outbound* to the 1.14 *endpoint* form.
- **Protocol count is now 18+** across the README, agent guide, and docs (Snell
  brought the transports to 18; the roster is 21 counting the 3 donation
  integrations).
- **Claude issue-triage** `--max-turns` raised 6 → 15: the triage finished its
  work in ~8 turns, but the action failed a run that exceeded the cap. It no
  longer fails after completing.
- **`moav bootstrap --yes` honours the saved `DEFAULT_PROFILES`** instead of
  entering the interactive service selection (which, without a TTY, fell
  through to "select later" and left a fresh install with nothing built or
  started).
- **`moav test --json` keeps stdout clean**: the progress lines and the client
  image build now go to stderr, so the JSON no longer has to be scraped out of
  `docker build` output.
- `confirm()` (CLI and installer) returns its default without opening `/dev/tty`
  when `MOAV_NONINTERACTIVE=1`.

### Fixed
- **A configured CDN no longer needs a second toggle, and an upgrade no longer
  turns it off.** `ENABLE_CDN` now ships **unset** (commented) in `.env.example`
  instead of `=false`, so `cdn_enabled()`'s rule governs everywhere: CDN is on
  exactly when `CDN_SUBDOMAIN` is set and proxied through Cloudflare, and off
  otherwise. Because the flag is unset, `moav update` no longer appends
  `ENABLE_CDN=false` onto an upgrading server — the append that could silently
  drop a working CDN at the next bootstrap. The compact `moav://` bundle builder
  now gates on `cdn_enabled` as well, matching every other CDN path (it was the
  lone reader of the raw flag). An explicit `ENABLE_CDN=true`/`false` still wins.
- **`moav update` "Discard changes" now fully resets.** The Discard option used
  `git checkout -- .`, which only clears *unstaged* edits; staged changes (git
  status `MM` / `A`, e.g. a hand-edited `docker-compose.yml` or added exporter
  files) survived and the pull still aborted with "local changes would be
  overwritten by merge" even after Discard reported success. It now uses
  `git reset --hard`, which clears the index too.
- **`moav update -b <ref>` now accepts a tag, not only a branch.** Switching an
  install to a release candidate (`moav update -b v2.3.0-rc.1`) failed with
  "Branch '…' does not exist" because the target was validated against branch
  refs only. It now resolves tags too (fetching them first) and checks out a tag
  in detached HEAD without attempting a pull.
- **`.env` no longer carries inline comments on variable lines.** `moav update`
  copied new options from `.env.example` verbatim, so a line like
  `PORT_SNELL=8389 # Snell` reached the live `.env`; a consumer reading the value
  with a raw `grep|cut` then folded the comment into it (the AmneziaWG port once
  became `<ip>:51821 # AmneziaWG …`, so clients connected but relayed nothing).
  Every note now sits on its own line in `.env.example`, the update path strips a
  trailing inline comment defensively, and a CI gate keeps it that way.
- **XDNS now carries VLESS Encryption (Xray >= 26.9 compatible).** This release's
  Xray bump (v26.9.9) began rejecting a VLESS outbound with no TLS/encryption that
  dials a public IP, so xray refused to start and XDNS failed (caught by the rc.3
  e2e). XDNS dials a public resolver/server over mKCP, so the VLESS layer now
  carries its own encryption: a server-wide X25519 keypair is minted at bootstrap
  (openssl, no extra binary; stored in `state/keys/xdns.env`), with `decryption`
  on the server XDNS inbound and `encryption` in every client bundle. This also
  hardens XDNS (its DNS-tunnelled VLESS was previously unencrypted) and unblocks it
  for anyone on an already-updated Xray client.
- **Telegram release notification pins its link preview to the release page.**
  The preview showed whatever link appeared first in the notes body (e.g. a
  client's App Store page) instead of the release. It now sets
  `link_preview_options.url` to the release/issue URL. Same fix in moav-client.
- **`moav status` lost published ports** when `docker compose ps --format json`
  returned an array: the array-to-lines split cut inside a container's
  `Publishers` list, so a service with two ports showed none and the next row
  was skipped. The split is now brace-depth aware.

### Testing
- `tests/cli-json-test.sh` — every `--json` shape (valid JSON, stdout-only, no
  planted secret substring), via the real dispatcher with a fake `docker` and
  fake provisioning scripts.
- `tests/install-noninteractive-test.sh` — answers validation, `0600` /
  ownership checks, argv password refusal, `.env` rendering and re-run safety.

## [2.2.4] - 2026-09-02

Operator quality-of-life: bulk user revocation with a single service reset, safer
config donation, and automated PR review / issue triage — plus refreshed
transport and monitoring component versions. Keys, users, and certificates are
untouched.

### Added
- **`moav user revoke --all`** revokes every user in one pass (enumerated from the
  bundle directories), with a confirmation prompt unless `--yes`. Several
  usernames can also be passed at once: `moav user revoke alice bob carol`.
- **Donation resume.** `moav donate` now skips configs already recorded in the
  ledger, so a re-run continues where a previous one stopped;
  `moav donate submit --force` re-submits on purpose (e.g. after regenerating a
  user).
- **Automated PR review and issue triage** via Claude Code — admin-triggered and
  advisory. Comment `@claude review` on a PR or `@claude triage` on an issue. See
  [`docs/devdocs/CLAUDE-REVIEW.md`](docs/devdocs/CLAUDE-REVIEW.md).

### Changed
- **Batch revoke resets the proxy services once.** Revoking several users (or
  `--all`) used to reload sing-box and restart xray/trusttunnel per user — N
  reload cycles that repeatedly dropped live tunnels. It now defers the per-user
  reloads and resets the services once at the end.
- **Component updates:** wstunnel 10.6.2 → 10.7.1 (lower memory on asymmetric
  links, SOCKS5 waits for tunnel establishment, self-signed cert valid ≥1 year),
  TrustTunnel 1.0.33 → 1.1.0 (UDP socket-leak fix, global-IPv6 classification fix,
  opt-in per-user metrics), telemt 3.5.2 → 3.5.5 (carrier negotiation, iOS carrier
  fix), AmneziaWG-go → v3.1.20260828 (obfuscation correctness fixes), Prometheus
  3.13.2 → 3.14.0. No config changes required.

### Fixed
- **Config donation no longer overloads the MahsaNet API on a quota cap.** A
  new-donor submission limit returns HTTP 400; the loop previously kept firing
  every remaining config (all rejected). It now detects the quota message, stops
  the run, and reports what was donated so a later run resumes.

## [2.2.3] - 2026-08-27

AmneziaWG connectivity fixes for the current client apps, restart-proof Snowflake
donation metrics, and a Grafana security update. Keys, users, and certificates
are untouched.

### Added
- **Snowflake donation metrics that survive restarts.** A new `snowflake-exporter`
  parses the proxy's persistent summary log into cumulative lifetime counters and
  trailing-window gauges (1h / 24h / 7d / 14d) for bytes relayed and connections
  served. The proxy's own `-metrics` counters reset to zero on every restart, so
  the Snowflake Grafana dashboard used to read near-zero for proxies that had
  relayed tens of GB; it now shows real lifetime totals and recent windows, while
  per-country and live-throughput panels still come straight from the proxy.

### Changed
- **AmneziaWG header-protection obfuscation (AWG 1.5) is now opt-in**, default off,
  via `AMNEZIAWG_HEADER_PROTECTION`. The default profile keeps the junk-packet and
  magic-header obfuscation that disguises WireGuard while staying compatible with
  both the AmneziaWG and AmneziaVPN apps. Turn it on (and re-issue bundles with
  `moav regenerate-users`) only when every client uses the AmneziaWG app. See
  Upgrading.
- telemt updated to 3.5.2.

### Fixed
- **AmneziaWG / WireGuard bundle import.** An inline comment on `PORT_AMNEZIAWG` /
  `PORT_WIREGUARD` in `.env` leaked into the generated client `Endpoint`
  (`<ip>:51821 # AmneziaWG ...`), so the AmneziaVPN app rejected the config with
  `ErrorCode 900`. The port is now sanitized to digits only.
- **AmneziaWG "connects but no traffic" in the AmneziaVPN app.** The AWG 1.5
  header-protection params are silently dropped by the AmneziaVPN app's `.conf`
  importer, so its handshakes no longer matched a server that required them. With
  header protection now opt-in (above), the default profile works in both apps.

### Security
- Grafana updated to 13.2.0, which includes upstream security fixes.

### Upgrading
- **AmneziaVPN-app users connect but get no traffic?** Your server was generated
  with header protection on. Set `AMNEZIAWG_HEADER_PROTECTION=false` (the new
  default) and run `moav regenerate-users` to re-issue bundles, then have users
  re-download theirs. Users on the dedicated AmneziaWG app are unaffected either
  way. One AmneziaWG interface has a single obfuscation profile, so client and
  server must agree — a client whose old bundle still carries the header-protection
  keys must re-download after regenerating.

## [2.2.2] - 2026-08-23

Two new Grafana dashboards and consistent colours across monitoring; AmneziaWG
moves to **v3 obfuscation** (breaking for existing AmneziaWG users — see
Upgrading); user bundles gain a compact **`moav://`** subscription; plus a batch
of hardening and operator-UX fixes. Keys, users, and certificates are otherwise
untouched.

### Added
- **New "MoaV — Overview" Grafana dashboard.** A cross-protocol operator view
  that pulls active users, traffic, and reach for every protocol into one place.
- **New "MoaV — Research" site-analytics dashboard.** An experimental view
  (behind `ENABLE_SITE_ANALYTICS_RESEARCH`, with an in-dashboard "experimental"
  banner) for aggregate destination/country/port research, a growth chart, and
  Snowflake reach. Counters are range-scoped so panels read as volume over the
  selected window, not an ever-climbing total.
- **Monitoring visualization refresh.** The protocol table is split into
  **active / traffic / provisioned**, VPN protocols are separated from bridges
  (Tor / Snowflake / Conduit), and per-protocol + bridge traffic and
  source-by-protocol panels were added. Every dashboard now uses **one
  consistent colour per country and per protocol**.
- **`moav://` compact subscription.** Each user bundle's `subscription.txt` gains
  a single `moav://` line encoding the whole enabled proxy surface, alongside the
  legacy per-protocol URIs (additive — other clients ignore the scheme).
  [moav-client](https://github.com/MotherofallVPNs/moav-client) expands it and
  dedups it against the legacy URIs. See `docs/MOAV_BUNDLE.md`.
- **Conduit CPU-budget warning.** The conduit sidecar reads its cgroup CPU limit
  and warns when the configured client count exceeds it (compose caps conduit at
  0.5 CPU, so a high `CONDUIT_MAX_COMMON_CLIENTS` silently over-subscribed it).
- **Self-signed-cert note on a fresh install.** When there is no `DOMAIN`, the
  start/bootstrap summary now explains the expected browser
  `ERR_CERT_AUTHORITY_INVALID` warning and how to get a trusted certificate.
- **AmneziaWG v3 obfuscation.** The AmneziaWG sidecar moves from the 1.x
  parameter set (`Jc/Jmin/Jmax`, `S1/S2`, `H1–H4`) to **v3**, which adds
  **header protection** (`HeaderProtectionKey` — ChaCha20-encrypts the
  low-entropy WireGuard message-type/counter header, the main remaining DPI
  tell), plus content padding (`ContentPaddingAddition`), the `S3/S4` crypto
  paddings header protection needs (all `S1–S4` are ≥ 12), randomized rekey /
  timeout / keepalive timings, a `PersistentKeepalive` range, and **v3.1
  `RandomTrailers`** (random-length trailers on handshake/cookie packets).
  `DisableCookies` is available as an opt-in (`AWG_DISABLE_COOKIES=true`,
  default off) — more obfuscation at the cost of WireGuard's handshake-flood DoS
  defence. `amneziawg-go`
  is pinned to `v3.1.20260814` and `amneziawg-tools` to `v3.1.20260812` (a
  matched pair; the Go builder moves to 1.25, which v3 requires). Generated
  configs are validated against a real `awg setconf` + a two-peer handshake, and
  a new `tests/amneziawg-v3-test.sh` pins param generation and the migration.

### Changed
- The AmneziaWG server entrypoint now loads the interface, every obfuscation
  param, and all peers through `awg setconf` (reading the config keys directly)
  instead of a hand-rolled `awg set` arg builder + peer loop — the v3 `awg set`
  tokens are inconsistently named and `header-protection-key` can't be piped
  alongside the private key.
- Traffic-by-protocol is charted as **volume over the selected range** (MB/GB),
  not an instantaneous rate.
- `AWG_DISABLE_COOKIES` moved to the Advanced section of `.env.example`, next to
  the other WireGuard/AmneziaWG variables.

### Fixed
- **`moav regenerate-users` left WireGuard/AmneziaWG on stale peers.** It only
  restarted sing-box + xray, so a regenerated user's key was written to
  `wg0.conf`/`awg0.conf` on disk but never loaded into the running server — the
  tunnel handshook yet the peer was unknown and passed no traffic. It now
  hot-syncs WireGuard peers (`wg syncconf`, non-disruptive) and reloads
  AmneziaWG, guarded so an empty strip can't wipe peers.
- **A malformed `credentials.env` produced broken bundles.** `generate-user.sh`
  now rejects a corrupt or partial credentials file (unparseable, or an empty /
  invalid `USER_UUID`/`USER_PASSWORD` from an aborted write) with a clear
  remediation hint, instead of silently emitting a bundle with empty credentials.
- The telemt dashboard was rebuilt on the metrics that are actually reachable,
  and Research-dashboard counters are range-scoped so panels show volume rather
  than an ever-climbing total.

### Internal
- New regression tests, all wired into CI: AmneziaWG v3 params
  (`amneziawg-v3-test.sh`), `regenerate-users` WG/AWG reload, `moav cert`
  idempotency + domainless no-op, the self-signed-cert note, the MahsaNet
  `protocols` validation, the malformed-`credentials.env` guard, and the
  `moav://` emitter golden test.

### Security
- The MahsaNet donate endpoint (`/api/mahsanet/donate`) now validates the
  `protocols` request body — a bounded list of simple tokens — instead of passing
  it unchecked into the user-provisioning environment.

### Upgrading (breaking for existing AmneziaWG users)
- v3 obfuscation params are **mandatory-match** and there is no version
  negotiation or fallback: a v3 server silently drops handshakes from clients
  that don't carry the identical params, and older client apps can't even parse
  a config that contains the v3 keys. Existing AmneziaWG users must **re-issue**
  their bundles and use a **v3-capable client app**. Run `moav regenerate-users`
  after upgrading — it rebuilds `awg0.conf` with the v3 params (backfilled in
  place, leaving your H/S values untouched) and regenerates every bundle. WG
  keys and identities do not change; `HeaderProtectionKey` is a new, separate
  key shared by all of a server's peers.

## [2.2.1] - 2026-08-17

A patch on 2.2.0: bug fixes, two dependency bumps, and a slimmer README. No new
features, no config changes, nothing breaking. Keys, users and certificates are
untouched.

### Fixed

- **WireGuard / AmneziaWG could hand two users the same IP.** A stored client
  address was reused without checking it was still free, so a duplicate from the
  old peer-count+1 allocator, a state restore, or a regenerate ordering produced
  two `[Peer]` blocks with the same `AllowedIPs` and WireGuard routed neither
  user. The stored IP is now checked against the config and reassigned on a
  collision, keeping the first writer's address and rewriting the loser's state.
  If you have hit WireGuard peers that connect but pass no traffic, this is
  likely why.
- **`moav doctor dns` false-failed a working AWS CloudFront CDN.** The check only
  matched Cloudflare's `cf-ray` header and reported "not proxied" for anything
  else, so a correctly configured CloudFront distribution (verified live,
  returning `404` end to end) was called broken. It now also recognises
  CloudFront (`x-amz-cf-id` / a `cloudfront` via), names which CDN is in front,
  and gives CloudFront-specific remediation.
- **A permanently-DOWN telemt scrape target.** telemt binds its raw metrics
  endpoint to loopback with no config option, so the `telemt` job could never
  come up. Removed it; telemt telemetry already flows through `telemt-exporter`
  via the API. The per-user panels that needed the raw endpoint are tracked for
  a dashboard rebuild plus an upstream metrics-bind request.

### Changed

- **telemt 3.4.23 → 3.4.25** (AES key-schedule zeroization and tighter writer-
  queue memory bounds) and **wstunnel 10.6.1 → 10.6.2** (automatic certificate
  reload). Both verified live; prebuilt-binary pins, no config change.
- **Component bumps**, all verified running: sing-box 1.13.18 → 1.13.19 and
  Xray 26.6.27 → 26.7.28 (rebuilt from source, configs unchanged, serving live
  traffic), and the monitoring pins caught up to what `latest` already pulls —
  Prometheus 3.13.2, Grafana 13.1.3, node_exporter 1.12.1, cAdvisor 0.60.5.
  Grafana 13 and Prometheus 3.13 have run in production with every MoaV
  dashboard throughout; the pins were simply stale. (AmneziaWG 3.0 is *not*
  here — see below.)
- **A shorter README.** The protocol list appeared three times (Protocols table,
  a near-identical Ports table, the domainless list); merged into one Protocols
  table with a `Domain?` column. Added a "See it in action" screenshot grid
  (reusing images hosted in moav-site), dropped the redundant "Deploy Your Own"
  and "After installation" blocks, and folded Community into Support the project.

### Docs

- **AWS CloudFront CDN setup** documented end to end, including the origin
  setting the AWS console hides (HTTP on port 2082), the verify steps, and the
  origin-exposure note. Cross-linked CDN mode from the setup guide.

### Internal

- e2e preserves the Let's Encrypt cert volume across runs (was spending an
  issuance per full/mega run and hitting the 5-per-168h limit); a `fresh_cert`
  dispatch input forces a real issuance when needed. The charts workflow fetches
  tags and skips a single unbuildable chart instead of failing the whole run.
  The release-footer and llms.txt link checks no longer fail when GitHub rate-limits an
  unauthenticated CI request (404/403/429): stable hosts (github.com, x.com,
  t.me) warn instead of blocking, while docs links stay strict.

## [2.2.0] - 2026-08-14

**Monitoring stopped recording which client visited which site.** Everything
else here is secondary to that.

The rest are fixes for problems that only appear on a **running, upgraded**
server, found by testing 2.1.0 on live servers rather than in CI. Two of them
were silent: they reported success and did nothing. Plus Snowflake monitoring
that finally shows who is being served.

Keys, users and certificates are untouched.

### Upgrade Notes

```bash
moav update
moav build snowflake    # 2.14.1, and the metrics endpoint is baked in
moav start              # NOT `moav restart` -- see below
moav doctor             # two new checks report on this box
moav net apply          # if doctor says the tuning file is from an older MoaV
```

`moav start` is required rather than `moav restart`: the sing-box image and the
sing-box exporter are both rebuilt, and a restart reuses the old image.

**If you have ever run the monitoring profile, that data is on disk until it
ages out.** Nothing new is recorded from this release on. To remove it now, see
[Purging old monitoring data](https://moav.sh/docs/OPSEC#purging-old-monitoring-data).

- **`moav start`, not `moav restart`.** This release changes
  `docker-compose.yml`, and `moav restart` restarts containers with their
  existing config. Only `moav start` (`docker compose up -d`) recreates them.
- **`SNOWFLAKE_VERSION` in your `.env` wins over the new default.** The compose
  default is `${SNOWFLAKE_VERSION:-2.14.1}`, so a server whose `.env` pins
  `2.11.0` rebuilds 2.11.0 again. Update the pin, or let `moav update`'s version
  check prompt you.
- **The Snowflake dashboard's history does not carry over.** Its metrics are now
  the proxy's own, under new names; existing panels keep their old series until
  retention expires. Nothing to do, but the graphs will look empty at first.

### Security

- **Monitoring stored `client IP` x `destination hostname`, and kept it for the
  full retention window** ([#297](https://github.com/MotherofallVPNs/MoaV/issues/297)).
  `ghcr.io/zxh326/clash-exporter` was shipped with `-collectDest`, which emits
  one time series per (client, destination) pair. Measured on one live server:
  4,849 client IPs against 7,592 hostnames, 389,324 series, **83% of the entire
  TSDB**, retained 15 days. It is a browsing log keyed by user, on servers whose
  users are the people least able to afford one. No dashboard ever read it.

  The exporter is removed rather than filtered, so re-adding a scrape job cannot
  bring it back. The four aggregate metrics the dashboards actually used now
  come from MoaV's own sing-box exporter, which gained `singbox_active_connections`
  and `singbox_version_info` and corrected its per-user country attribution (the
  client IP is read off the connection-`from` log line and joined to the username
  by connection id, so users no longer all report `XX`).

- **sing-box logged the same pairing to disk**, on every server, not only those
  running monitoring: `[<username>] inbound connection to <host>:443` at the
  default log level. Destinations are now stripped from every line shape before
  anything is written — a 3,000-line sample had them in five — while the client
  IP, username and connection id are kept, because the exporter needs those and
  no consumer needs the hostname. The log written before the upgrade is cleared
  once on start, since it still holds the pairing.

- **Per-user volume and liveness are untouched.** The problem was linkage, not
  visibility: operators still need username, bytes and country for quota and
  abuse handling, and none of that says where anyone went.

- **Optional site analytics**, off unless `ENABLE_SITE_ANALYTICS=true`. Answers
  *what is this proxy used for* without touching who did it: domains folded to
  the registrable name, a domain named only once at least
  `SITE_ANALYTICS_MIN_CLIENTS` (5) distinct clients reached it in a bucket,
  ranked by how many people used it rather than by bytes, and counters that
  advance once per bucket so a timeline cannot be lined up against per-user
  connection counts. Measured on a real server, that threshold discards 94% of
  domains while still attributing about 89% of traffic — because the median
  domain is visited by exactly one person, and that is the part that identifies
  them. On a server with very few users even aggregates leak, which is why it is
  opt-in. `ENABLE_SITE_ANALYTICS_RESEARCH` additionally records destination port
  and protocol, and is a separate switch because a rare port identifies far more
  than a popular domain.

- **Prometheus retention is bounded by size as well as age**
  (`PROMETHEUS_RETENTION_SIZE`, 2 GB). `retention.time` alone cannot stop
  cardinality filling a disk, which is how the above went unnoticed.

### Fixed

- **`moav update` said nothing after changing `docker-compose.yml`.** A compose
  change maps to no service, so the apply summary was skipped entirely and the
  pull read as a no-op — even though `moav start` is exactly what applies it.
  Every step in that summary is numbered now, too: the recreate line was an
  unnumbered footnote and was being skipped.
- **`moav update` suggested building a service that no longer exists.** Deleting
  `exporters/snowflake` left its files in the diff, so the summary printed
  `moav build snowflake snowflake-exporter` and the second half failed with
  "no such service".
- **A bind-mounted config file kept its old contents after an update.** This is
  why the Snowflake dashboard showed *No Data* after a correct upgrade:
  `prometheus.yml` is mounted as a single **file**, a file mount follows the
  **inode**, and git replaces the file — so the container read the old copy
  forever (measured: host inode 508739, container 523302). `moav restart` cannot
  fix that; only a recreate can, and nothing said so.
- **The GeoIP database was re-downloaded on every `moav start`.** `geoip-updater`
  has no `profiles` key, so compose starts it on every `up` — 3.9 MB each time,
  seven times in one evening on a test box. It now stamps the month (the db-ip
  URL is monthly) and skips, writing through a temp file so an interrupted
  download cannot leave a truncated database. The Tor geoip fetch uses a
  conditional request instead, so an unchanged upstream transfers nothing.
- **The build cache cap ignored the disk.** A fixed 4 GB on a 24 GB box left
  4.9 GB of cache with 3.8 GB free — the largest single thing on a disk at 84%.
  It now scales to a quarter of what the cache could grow into, floored at
  512 MB and still capped at 4 GB.
- **Log colours reshuffled between runs.** They were assigned in first-seen
  order, which is distinct within a run but changes whenever containers attach in
  a different order. They are now keyed to the service's position in the sorted
  compose service list: stable across runs, and collision-free.
- **`moav status` listed one-shot plumbing as failures.** `geoip-updater`,
  `tor-geoip-updater` and `bootstrap` fill a volume and exit, so "exited" read as
  a fault in a health table; they are hidden. `certbot` legitimately exits after
  issuing, so it sorts last instead of sitting between running services.

- **`moav doctor peers --fix` died silently on any busy server.** It printed the
  duplicate list and returned to the prompt: no confirmation, no repair, no
  error. The live-owner lookup piped `docker exec … wg show` into an `awk` that
  exits on the first match; the early exit closes the pipe while `wg` is still
  writing, so docker takes `SIGPIPE`, and `pipefail` plus `set -e` killed the run
  with no output. It is a race, which is why a 19-peer server repaired fine and a
  171-peer one failed every time.
- **…and when it did run, the reset did not stick.** All 18 peers reported
  `✓ reset`, `moav regenerate-users` ran clean, and the identical duplicates came
  back. The reset cleared `./state/users/<u>/<proto>.env`, but
  `regenerate-users` provisions in a container reading `/state` from the
  `moav_state` volume — a different tree. Both copies are now cleared.
- **`moav doctor net` reported a tuning file it never checked.** `✓ Tuning file
  present` sat one line above `! tcp_max_syn_backlog = 256`, which reads as
  something on the box overriding us. Nothing was: `net apply` skips a host that
  already has the file, so a server tuned by **v1.8.4** kept that version's 13
  keys forever. The installed keys are now diffed against the current template
  and the missing ones named.
- **CDN could be switched off by upgrading.** `ENABLE_CDN` arrived in 2.1.0
  defaulting to `false`, and an absent flag means "on if `CDN_SUBDOMAIN` is set".
  But `moav update` offers to append every new variable with its default and the
  prompt defaults to yes, so one Enter wrote `ENABLE_CDN=false` and the CDN
  vanished at the next bootstrap. It now writes `true` when a CDN subdomain is
  already configured; an explicit `false` is still obeyed.
- **A donated user could lose their whole bundle.** `regenerate-users` failed
  with `No telemt secret found`, discarding every protocol that user *did* have.
  Donate mode provisions a subset, but the check used the server-wide flag. Every
  other generator was audited against the same case; telemt was the only one.
- **The CDN WebSocket path rotated in silence.** Bootstrap replaces the old
  `/ws` default with a random path, which is right — `/ws` is a guessable
  active-probing target — but CDN is the only protocol whose link carries a path,
  so every other protocol kept working while already-distributed CDN configs
  started returning 404. It now warns and names the recovery.
- **Zombie processes in the admin and grafana containers** (39 and 11 on two live
  servers). Both entrypoints `exec` their app, so PID 1 is python / grafana and
  neither reaps a process it did not spawn. Both now run with an init process.
- **Exporter changes never reached a running container.** `exporters/*/Dockerfile`
  COPYs the code into the image, but `moav update`'s rebuild check excluded
  exporters, with a comment claiming their entrypoints are bind-mounted — true of
  grafana, false of everything in `exporters/`.
- **Snowflake panels plotted lifetime totals as trends** (#183). Prometheus had
  2880 samples over 24h; the data was never missing. Every "over time" panel ran
  `max(<cumulative gauge>)`, so the lines were flat by construction and
  `Total Bandwidth Donated` auto-scaled its axis to the noise band above a large
  number, producing the reported `150.07845 → 150.07848 GB`.

### Added

- **`moav doctor net` decides for itself whether packet drops are still
  happening.** The kernel counters are since-boot and never reset, so after
  `moav net apply` fixed the cause the warning could never clear — and it told
  the operator to run `nstat` twice, ten seconds apart, and diff it by eye. It
  now re-reads after a short pause and reports which counters are still
  climbing, pausing only when something tripped. A failing sysctl check names
  `moav net apply` as the fix.
- **Site analytics panels** on the sing-box dashboard, in a collapsed row so
  they add nothing when the flag is off: share of traffic by site, site traffic
  per hour, destination countries, a Site Usage table (clients, connections,
  bytes) and a **Threshold Cost** panel reporting how many sites the k-anonymity
  gate folded away and how close the nearest miss came — so the threshold can be
  tuned on evidence rather than guessed.
- `PROMETHEUS_RETENTION_TIME` (now 90 days, was a hardcoded 15),
  `PROMETHEUS_RETENTION_SIZE`, `LOG_MAX_SIZE` and `LOG_MAX_FILES`. A long window
  is affordable because the per-user destination series are gone: roughly 7,000
  active series against 389,000 before. The size cap remains the real guard.

- **Snowflake dashboard, rebuilt on the proxy's own metrics.** Beyond the
  per-country panels: rendezvous success rate, countries reached, proxy uptime,
  failed connections per hour, and traffic stats that follow the time picker
  alongside the cumulative totals. Laid out on an explicit grid — every row fills
  the full width and starts where the previous one ended, asserted when the
  dashboard is generated rather than eyeballed.

- **`moav doctor host`** — CPU load against the core count, swap in use, zombie
  processes and the busiest container. Working out why one server felt slow took
  four rounds of `uptime`, `top`, `docker stats` and a `ps` pipeline; this is
  that, in one command. It also names a bandwidth-donation container when it is
  the one saturating a small host.
- **Snowflake: per-country users served** (#183). The proxy has exposed
  `tor_snowflake_proxy_connections_total{country}` since 2.11 and we were not
  reading it. New panels for users by country and failed connections per hour.
- **Snowflake proxy 2.14.1**, with Tor-format geoip fetched into its own volume
  (385,622 IPv4 + 276,646 IPv6 ranges). Without it the proxy logs
  `Error loading geoip db for country based metrics` on every start and every
  connection is labelled `""`.
- **Generated project charts** on a dedicated `chart` branch, embedded by raw URL
  so nothing generated is committed to `main`: star history, test suites per
  release, and documentation translation coverage. Refreshed daily, and the run
  publishes only when a chart actually changed.

### Changed

- **Every dashboard panel that read a cumulative counter raw now wraps it.**
  Those counters restart with their container, so a "total" silently fell to
  zero: on one server `Total Downloaded` read 779 KiB while `Downloaded` over
  the same data read 31.5 MiB, because only the second summed across the reset.
  Audited across all ten dashboards and re-executed all 219 expressions against
  a live Prometheus.
- **Snowflake's connection counts use `max_over_time`, not `increase`.** Those
  counters tick once when a connection completes and then sit flat, and
  `increase()` can only see growth from a previous sample — so every country's
  *first* connection was invisible. Measured at one instant: `increase` saw 2
  countries where `max_over_time` saw 7.
- Panels whose series are labelled (country, user, site, container) colour by
  series name, so one country keeps one colour across time-series panels. Pie
  charts are excluded: Grafana names fields differently for the instant queries
  they use, and by-name paints every slice identically.
- `clash-exporter` is gone, along with `CLASH_EXPORTER_VERSION`,
  `IMAGE_CLASH_EXPORTER` and its `--local` build entry. `moav start` passes
  `--remove-orphans`, so the container disappears on the next start.

- **The Snowflake log-parsing exporter is deleted.** 213 lines of regex over log
  lines, replaced by the proxy's own Prometheus endpoint, which carries the same
  connection and traffic counters plus the per-country breakdown and a failure
  counter we never had. One scrape job replaces an exporter, a Dockerfile, a
  compose service and a scrape job.
- **Packet-drop counters are labelled `since boot`**, with a pointer to `nstat`
  for a rate. `SndbufErrors=633297` reads as an emergency; on both live servers
  it turned out to be months of history with nothing happening now.
- **`FUNDING.yml` addresses are quoted.** Unquoted, the ETH `0x…` value loads as
  an integer under any YAML parser. Both generators regex-parse it and were
  unaffected; the next tool to reach for `safe_load` would not have been.

## [2.1.0] - 2026-08-11

Bug fixes across user-bundle generation, one security fix, and two changed
defaults. Keys, users and certificates are untouched.

### Upgrade Notes

`moav update` prints these for you; they are here so they are on the record:

```bash
moav update
moav build admin        # the admin entrypoint is baked into the image
moav regenerate-users   # existing bundles gain the configs and guide sections below
moav start              # recreate containers on the new image
```

- **`moav build admin` is required, not optional.** The admin container no longer
  receives `ADMIN_PASSWORD` from compose — its entrypoint reads `.env` itself —
  so an un-rebuilt image sees no password and the dashboard fail-closes with 503.
- **`moav regenerate-users` is what makes the bundle fixes visible.** Existing
  users' bundles were generated by the old code; they gain the Slipstream and
  MasterDNS configs, and the TrustTunnel and dnstt sections in their guide, only
  after a regenerate.
- **CDN links keep working on existing servers.** `ENABLE_CDN` now ships `false`,
  but when the variable is absent from your `.env` the previous rule still
  applies (CDN is on if `CDN_SUBDOMAIN` is set), so nothing is lost silently. Add
  `ENABLE_CDN=true` to make it explicit.
- **Donated users get fewer protocols than before, deliberately.** Donate mode
  now restricts to the requested set; previously it leaked the operator's full
  protocol list to the recipient network.

### Fixed
- **Slipstream and MasterDNS configs reach user bundles again.** Both services ran, but no bundle on a live server contained either config — including bootstrap-created users, so this was never limited to users added later. `scripts/user-add.sh` runs on the host and gated each generator on `$STATE_DIR/keys/<key>`, but those keys live in the `moav_state` volume and the host `state/` tree has no `keys/` directory at all. Both guards were bare `if` with no `else`, so the configs were skipped in silence and the command still exited 0 — two last-resort transports served to nobody. `bootstrap` already publishes the client-facing material to host-visible paths (which is why dnstt was unaffected: it reads `outputs/dnstt/server.pub`), so those copies are now mirrored into `$STATE_DIR/keys/` and handed to `secure_state_keys()`. The same gap affected the dashboard, whose add path resolved to the same empty host `state/`. Both guards now warn when a protocol is enabled but its key is missing. Existing users need `moav regenerate-users` to pick the configs up.
- **dnstt now ships its server pubkey per user (`dnstt-server.pub`), and the dashboard reads that.** It was the only protocol without a per-user artifact, so both the guide and the dashboard fell back to a server-wide path and claimed dnstt for *every* user — including donated users, who are provisioned with dnstt off: the dashboard listed dnstt beside a bundle that contained none, and the guide showed a DNS-tunnel section for it. Both now key on the user's own file, like every other protocol. Users also get the key they need for their client instead of having to copy it out of the guide.
- **TrustTunnel and dnstt appear in the bundle guide again.** A user reported TrustTunnel being generated and listed in the admin dashboard while its section was missing from `README.html`. The section was keyed on `trusttunnel.txt`, a filename nothing has ever written — the real artifacts are `trusttunnel.toml` and `.json` — so it was hidden in **every bundle ever produced**. The same phantom-filename bug hid the dnstt section (`dnstt-instructions.txt`, also never written); dnstt is server-wide and has no per-user artifact, so it now keys on the server pubkey the guide already embeds. The other twelve protocols were audited and are correct: `anytls` and `gooserelay` were hidden because they are genuinely disabled.
- **`moav migrate-ip` no longer strands TrustTunnel users on the old server.** It rewrote the same non-existent `trusttunnel.txt`, while `trusttunnel.toml` and `.json` — which do carry the server IP — were left untouched. The DNS-family configs key off the domain and were correctly unaffected.
- **Disabled protocols no longer end up in user bundles.** With `ENABLE_TROJAN=false` and `ENABLE_HYSTERIA2=false`, `moav user add` still produced `trojan.txt`, `hysteria2.txt` and both QR images, so bundles advertised inbounds the operator had switched off. The two add paths had drifted: `generate-user.sh` (container/bootstrap) gated Reality, Trojan, Hysteria2 and TrustTunnel on their flags, while `singbox-user-add.sh` — the host path `moav user add` actually runs — gated only Shadowsocks, AnyTLS and XHTTP. That is why it survived: the bootstrap demo user looked right and every user added afterwards did not. TrustTunnel had a second cause, being gated on `configs/trusttunnel/credentials.toml` existing, which survives disabling the protocol.
- **Donate mode now actually restricts what it hands out.** It set `ENABLE_*` without exporting them, and every sub-script re-sources `.env`, so the overrides never reached `singbox-user-add.sh` or `wg-user-add.sh` — which generate almost everything. A bundle requested as `"reality hysteria2"` still shipped Trojan, Shadowsocks, XHTTP, TrustTunnel, XDNS and CDN to the recipient network. `apply_donate_mode()` now lives in `lib/common.sh`, exports its overrides, and is re-applied after each script's own `.env` load. MasterDNS, XDNS and GooseRelay were never in the disable list and are now included; Shadowsocks is list-driven like its sing-box siblings. Documented in `docs/devdocs/DONATE-MODE.md`, including the checklist for adding a protocol.
- **`llms.txt` links resolve.** The six links under "For agents working in this repo" were relative, so against `https://moav.sh/llms.txt` they resolved to `https://moav.sh/AGENTS.md` and 404'd — they only ever worked when the file was read inside the repo. An agent handed the URL followed them and got nothing, with no error to notice. Now absolute. Reported by a community member.

### Added
- **`moav user sub NAME`** — prints the base64 V2Ray subscription that phone apps import (Streisand, v2rayNG, NekoBox, Hiddify). It hands over the bundle's existing `subscription.txt` rather than re-encoding, so there is no second format to drift.
- **A star-history chart in the README**, generated here rather than embedded. On 2026-06-30 GitHub restricted the stargazers endpoint to a repo's own admins and collaborators, so hosted chart services now return a "GitHub restricted access to star data" notice instead of a chart — while still answering HTTP 200, which makes it look fine. `scripts/gen-star-history.py` builds it with our own token and commits a self-contained SVG: no credential handed to a third party, no request leaving GitHub, and immune to the next policy change. Refreshes daily via a PR, never a direct push.
- **The release footer is generated, not hand-written.** `scripts/render-release-footer.sh` renders it from the same `MOAV_URL_*` variables the CLI footer uses, so release notes and `moav help` cannot disagree. The old heredoc had drifted twice: no community links at all (the v2.0.0 release had them only because they were pasted in by hand), no donation link, and a docs list naming six pages after the rewrite shipped fourteen more. `--check` curls every link and fails on non-200, wired into CI — a renamed docs page would otherwise ship a 404 in the footer of every release from then on.

### Changed
- **CDN links are now opt-in via `ENABLE_CDN`, and off by default.** A CDN link only works once the subdomain is actually proxied through Cloudflare, but `.env.example` shipped `CDN_SUBDOMAIN=cdn` with no flag, so every new server generated CDN links whether or not Cloudflare had been set up — handing users a config that cannot connect. Existing servers are unaffected: when the flag is absent the previous rule still applies (CDN is on if `CDN_SUBDOMAIN` is set), so a working CDN is not silently lost on upgrade. `moav doctor dns` skips the CDN section when the flag is off, and when it is on it now checks the record is **proxied** rather than merely resolving — a grey-cloud record points at the origin, so the link degrades to plain VLESS+WS on a second hostname with none of the resistance the CDN path exists for. On failure it names both required steps, the orange cloud and the Origin Rule sending the hostname to `PORT_CDN`, and links the CDN section of the troubleshooting guide.
- **`moav user base64` says what it is.** It emits a zipped bundle for moav-client's e2e input, and a release tester reasonably read the name as "the base64 subscription" and pasted it into Streisand, which rejected it. Behaviour is unchanged — the name is what moav-client documents — but `AGENTS.md` had described it as printing the user's *subscription* and `moav help` called it a "quick import". Both corrected, and the command now states the distinction in its help and in the line it prints before you paste.
- **New donation addresses.** Monero and two Lightning options (a BOLT12 offer and a Lightning address) added, and the Bitcoin address replaced with a Taproot one. `.github/FUNDING.yml` stays the single source: both READMEs regenerate from it and the website pulls it on deploy. Each was verified before publishing rather than by eye — the Bitcoin address by computing its bech32m checksum, since a mistyped receiving address loses money silently.
- **XHTTP is donated by default.** Added to the shipped `MAHSANET_PROTOCOLS`; MahsaNet supports it as is.
- **The WireGuard-over-wstunnel QR is gone.** Its config points at `127.0.0.1`, so scanning it into a WireGuard app produced a tunnel that connected and carried no traffic — indistinguishable from the real QR as an image, and the exact shape of a bug report we chased. The `.conf` still ships, with the caveat stated in the guide, and stale copies are removed from regenerated bundles. The WireGuard QR itself was investigated and is correct: its payload is byte-identical to the working `.conf`.

### Security
- **Admin container secrets are out of the container config.** `docker inspect moav-admin` printed 130 environment variables including `ADMIN_PASSWORD`, `REALITY_PRIVATE_KEY` and `MAHSANET_API_KEY`, because the compose service used `env_file: .env`, which bakes every value into `Config.Env`. `admin-entrypoint.sh` already runs as root before dropping to the app user — the same place the Clash API secret is read — so it now loads `.env` itself and exports it into the app process only. `Config.Env` is down to 20 variables with none of the three secrets, while the `ENABLE_*`/`PORT_*` toggles still reach the web-admin add path. Parsed literally rather than sourced, since values legitimately contain `|`.

### Documentation
- **`llms.txt` rewritten** with an operating-essentials section — one-command install, `.env` location, admin dashboard and Grafana URLs, `moav help` — plus grouped links and community entries, so an agent has what it needs before following anything.
- **README corrections.** Reconciled claims against the shipped behaviour, restructured around the philosophy, file layout and protocol table, and added the donation and community sections. Farsi rebuilt to match.

### Testing
- Seven suites added, all wired into CI: DNS-tunnel bundle completeness, subscription-vs-bundle-blob distinction, bundle-guide section visibility across all 14 protocols, `ENABLE_*` gating on both add paths, release-footer generation, `llms.txt` link hygiene (structure plus a networked pass), and the `ENABLE_CDN` truth table including the upgrade case. Two networked gates fetch every link the release footer and `llms.txt` publish.
- e2e now asserts protocol gating end to end on a real server: a normal add has everything enabled, two disabled protocols stay out while a still-enabled one stays in, and donate mode yields only the donated set — via **both** the CLI and the dashboard's invocation shape, which is the path the MahsaNet donation actually uses and the one where donate mode was silently a no-op.
- The e2e gating assertions are derived from the `.env` flags and each protocol's domain requirement rather than hardcoded, so the same steps hold in a domainless run. They were written hardcoded first and failed a domainless pass on the assertions rather than on the code.
- e2e also flips toggles on one server and checks the bundle **both** ways — `ENABLE_CDN` off/on, and XHTTP + MasterDNS + WireGuard off/on, one per generation code path (`scripts/lib/xray.sh`, `user-add.sh`'s DNS blocks, `wg-user-add.sh`). Both directions matter: a gate that hid everything would pass a test that only checks for absence, so each pass also asserts the rest of the bundle survives and that the guide's section visibility follows the artifacts.

## [2.0.1] - 2026-08-10

A bug-fix release on top of 2.0.0. No protocol or config changes; keys, users
and certificates are untouched. Upgrade with `moav update && moav build && moav start`.

### Fixed
- **The sing-box Grafana dashboard shows users again.** Every per-user panel read zero — Active Users, Total Users, an empty User Connections table — on servers logging tens of thousands of connections an hour. The exporter took per-user data from `metadata["inboundUser"]` on the Clash API, and that field does not exist: sing-box's `/connections` carries only network, type, host, source/destination and processPath, with no user identifier at any level. Removing the raw Docker socket in 2.0.0 was right, but nothing replaced the log tailer it had fed, so per-user attribution went silently to zero while the protocol panels kept working and masked it. The username appears only in sing-box's log, so sing-box now publishes its log to a file the exporter tails — the same socket-free mechanism the xray exporter already used. Existing installs self-heal on restart; no re-bootstrap. `moav logs sing-box` is unchanged, because the file is mirrored back to stdout (sing-box has one log stream and `log.output` otherwise silences the console).
- **The MahsaNet donation link is now the official MoaV channel, and configurable.** It was hardcoded to a third party's Telegram in two separate places. `MAHSANET_ADS_URL` (ADVANCED section of `.env.example`) drives both the CLI and the admin dashboard, defaulting to `t.me/motherofallvpns`. Sent in the form MahsaNet requires — no scheme, no `@` — which their API does not enforce or normalise, so the wrong shape would have been accepted and kept silently.

- **`moav net` is documented.** It was dispatched but missing from `moav help`, so kernel network tuning was undiscoverable unless you read the source. CI now compares dispatch against help.
- **The profile-selection box lines up again.** Its rows had drifted to 64, 65 and 66 columns inside a 65-column frame, so the right border visibly wobbled. Rows are padded from the label rather than by hand-counted spaces, and a test renders them to check.
- **The `dnstunnel` profile no longer understates itself.** It was labelled "(dnstt + Slipstream)" while also starting MasterDNS and XDNS; all four are named.
- **Community links are consistent everywhere.** They were listed in three places that had drifted — the Ctrl+C goodbye, the `moav help` footer (which never gained the GitHub link) and the interactive-menu exit (which had no links at all). All three now print from one function. The startup banner leads with the website.
- **IPv6 profile names are distinguishable.** The marker was a `-IPv6` suffix on an already-long name, so clients that truncate showed two identical-looking rows for every dual-stack protocol. It now precedes the username, which is the part a reader can afford to lose. Bundle contents are unaffected: `README.html` is keyed on fixed filenames and protocol slugs, never on the label.

### Security
- **The MahsaNet ads link can no longer carry credentials.** Any value containing `@` is refused in favour of the default. Every proxy share link is `user@host`, so one rule covers both MahsaNet's formatting requirement and the leak: an audit of live donated records found 30 whose ads link was a full share link, complete with UUIDs and trojan/hysteria2/obfs passwords, published to a third party. The code path that did it was already gone, but the field was one substitution from doing it again.

### Changed
- **sing-box 1.13.12 → 1.13.18.** Chiefly for 1.13.16, which stops the AnyTLS client from uploading metadata the open-source server never used and that vendors were reportedly using to profile and discriminate against users. The version turned out to be pinned in **nine** places, not the five that were documented — `Dockerfile.bootstrap` and `Dockerfile.client` embed it too, so a partial bump would have shipped a bootstrap rendering configs with a different binary than the server runs. CI now asserts every pin agrees.

### Added
- **sing-box dashboard: Connections by User and Traffic by Protocol panels.** Per-protocol traffic comes from the Clash API's per-connection byte counters, accumulated as deltas per connection id so closing connections do not reset the series.
- **Releases publish `llms.txt` and refresh the docs site automatically.** The AI index ships as a release asset, and tagging a release now dispatches the moav-site deploy, so `moav.sh/install.sh` and the docs go live within minutes of a tag instead of waiting on a manual step.

### Notes
- Per-user *traffic* (as opposed to connections) is still unavailable for sing-box. It needs either sing-box's V2Ray stats API or a one-line upstream addition to the Clash API, which already reports byte counters and tracks the username internally without emitting it.

## [2.0.0] - 2026-08-09

The same protocols, rebuilt underneath: a security and correctness pass, a much
smaller dispatcher (`moav.sh` 9,483 -> 1,076 lines across 15 modules), and a lot
of quietly-broken things fixed. No new protocols; keys, users and certificates
are preserved across the upgrade. See [docs/V2-MIGRATION.md](docs/V2-MIGRATION.md).

### Security
- **sing-box no longer downgrades state-key ownership on every start.** It runs non-root (via `setpriv`) and mounted the state volume read-write only to write its clash cache; the entrypoint's blanket `chown -R moav:moav /state` swept in `state/keys/*` and reset every secret from `root:root` to the moav uid on each start, silently undoing the ownership hardening and the perms repair (this — not stale v1 images — was the real source of 999-owned keys). The cache moves to the moav-owned log volume, `/state` is mounted read-only for sing-box, and the entrypoint chowns only its log dir.

### Fixed
- **`moav user add` no longer fails on WireGuard/AmneziaWG with "no wg/awg key generator available".** When the wg/awg container was not reachable via `docker exec` — its live check flakes under the docker-daemon contention from the sing-box restart earlier in the same add — keygen fell back to `docker run lscr.io/linuxserver/wireguard`, an image normally not pulled (so it failed offline) that ships `wg` but not `awg` (so AmneziaWG could never work through it). It now falls back to the locally-built `moav-wireguard`/`moav-amneziawg` image — always present after build, correct binaries — resolved from the container.
- **`moav doctor` no longer fails a healthy sub-2 GB host.** A 1.9 GB box with monitoring enabled was a hard FAIL; the RAM/monitoring check is now advisory (a warning) and only under 1.5 GB.
- **The Grafana browser-tab favicon is now the MoaV icon.** Grafana serves it from `public/build/img/fav32.png`, but branding only bind-mounted `public/img/` and the entrypoint cannot write `build/img/` (read-only for uid 472); the branded icon is now bind-mounted straight over the served path.
- **The installer's network-tuning prompt** explains why it matters for circumvention traffic (BBR on long/lossy paths, larger UDP buffers for QUIC/WireGuard) and no longer prints a literal `\033[…m` escape sequence.

### Changed
- **Monitoring defaults ON above ~1 GB RAM** (was 2 GB — a "2 GB" VPS reports ~1990 MB `MemTotal`, so the old cutoff defaulted those boxes to monitoring off). `moav doctor` and the install prompts describe it as "runs best with 2 GB+" rather than "requires 2GB".
- **The post-start summary reframes the Psiphon Conduit line as a bandwidth-donation CTA** pointing at `moav donate`.

### Fixed
- **The state-key / bundle permission repair can no longer be bypassed on an upgrade (security review, item D).** The repair ran only on `moav start <profile>` and interactive start; `moav start <service>`, `moav restart`, and a couple of one-off `up` paths skipped it, so an upgraded install could keep old `0644` keys / mis-owned bundles until a full start happened to run. All start/restart paths now funnel through a single guarded `ensure_perms_repaired` (idempotent, runs its one-shots at most once per invocation), so no path can miss it.

### Internal
- **Filled the security-review test gaps.** The admin IP-whitelist test now covers the reverse family-mismatch direction (IPv6 client vs IPv4 rule, and vice-versa — must deny, never raise); the entrypoint strict-mode test pins the load-bearing `|| true` on the admin's clash-secret read (its absence crash-loops a secret-less install) and asserts the admin drops to the non-root `moav` user. Plus a migration-guide note on the uid-2000 ownership caveat for the (atypical) multi-user host.

### Security
- **Hardening from the pre-v2.0.0 security review** (independent adversarial pass over the perms/secret rework since rc.2): the Reality short_id render-guard now anchors to the `short_id`/`shortIds` JSON field instead of a bare substring (an 8-hex id coincidentally appearing inside a UUID could have given a false PASS); the CDN WebSocket path is generated with a 48-bit `openssl` token instead of predictable bash `$RANDOM` (it is an active-probing barrier for a censorship tool); and its value is no longer echoed to the bootstrap log (which lands in transcripts). The review found no critical/high issues — the rc.2→now perms/secret changes are net security-positive.

### Removed
- **The obsolete `scripts/wg-sync-keys.sh` workaround (E4-3).** It manually re-synced WireGuard server keys between the running container and the config files "if you have key mismatch issues after container restarts". It had zero callers, and the mismatch it patched no longer occurs: `wg-user-add.sh` reads the running container's public key and syncs `server.pub` inline on every peer add. The other half of the E4-3 card — retiring the fragile `_fix_perms` chmod dance — was already done in the world-writable-bundles fix, which replaced `chmod 777` with deterministic uid-2000 ownership; `_fix_perms` now sets owner=caller / group=admin / 2770 and is the correct handling, not a workaround, so it stays.

### Added
- **Agent entry points: root `llms.txt` and `AGENTS.md`.** `llms.txt` (llmstxt.org format, mirroring the moav-site one) is a concise project summary + curated index for AI agents landing on the repo; `AGENTS.md` is the deep agent guide (repo layout, build/run, testing, and the conventions that bite — strict mode, `get_env_val`, bash 3.2, host-vs-container paths, uid 2000, secrets-in-state). The `.claude/skills/` stay as operational tools.
- **CI test for nested env-var fallbacks.** `tests/env-fallback-test.sh` verifies every `${PRIMARY:-${SECONDARY:-DEFAULT}}` chain resolves correctly for primary-set / primary-empty+secondary-set / both-unset (XHTTP_REALITY_TARGET→REALITY_TARGET, CDN_ADDRESS→CDN_DOMAIN, CDN_SNI→DOMAIN, CONDUIT_MAX_COMMON_CLIENTS→CONDUIT_MAX_CLIENTS), pins the XHTTP→REALITY chain at all three call sites, and a coverage guard fails CI if a new nested fallback ships untested. Runs under bash 3.2.

### Fixed
- **`XHTTP_REALITY_TARGET` now actually defaults to `REALITY_TARGET`.** The comment claimed "default: same as REALITY_TARGET" but the value was hardcoded to `dl.google.com:443` in `.env.example` and every code path, so changing REALITY_TARGET silently did not change XHTTP's camouflage target. It is now empty in `.env.example` and falls back `XHTTP_REALITY_TARGET -> REALITY_TARGET -> dl.google.com:443` at all sites (bootstrap, xray config-gen, compose).

### Changed
- **The admin dashboard browser title is `MoaV - <domain> - Dashboard`** (falls back to the server IP, or just "MoaV - Dashboard" with no domain), instead of the static "MoaV Dashboard".

### Changed
- **`.env.example` is one reorganized file again, not a slim/full split.** The E4-1 split into `.env.example` + `.env.example.full` is replaced by a single file: the ~29 commonly-configured vars (domain, ACME email, admin password, server identity, protocol toggles, Reality target, common options) sit in a labeled block on top, then a hard `ADVANCED - only change things below if you know what you're doing` separator, then every other tunable with its original comments. Nothing is removed, so a fresh `cp .env.example .env` carries every variable at its intended value (this also un-does the four fresh-install default drifts the split had introduced: CDN on, conduit/snowflake bandwidth, client ports). `moav update`'s version-outdated check and new-variable auto-add read the single file again.

### Fixed
- **Grafana no longer crash-loops over cosmetic branding.** The entrypoint patches a logo into the grafana image's `public/img` dir; on images/hosts where that dir is not writable even as root (seen live on a DigitalOcean droplet with `grafana/grafana:latest`), the one unguarded `cat >` write failed with "Permission denied" and, under `set -e`, killed the entrypoint and restart-looped the container. The write is now best-effort (`if cat … else skip`), so branding degrades gracefully and grafana stays up. A restart-storming grafana was also starving the box's docker daemon, which is the likely trigger for the intermittent "no wg/awg key generator" on `moav user add` right after start.
- **`moav test` no longer warns "couldn't parse the wstunnel server".** It read the endpoint from a `wireguard-instructions.txt` that bundles do not contain; it now reads the `wstunnel client -L … wss://host:port` command from `README.html` (matching the command line, not the surrounding prose) and validates that endpoint.

### Changed
- **cAdvisor logs are quiet.** It logged a multi-line "Filesystem partitions" map (every overlayfs/tmpfs mount) on each housekeeping pass, flooding `docker logs`; added `--stderrthreshold=1 -v=0` so only warnings and up are emitted. Metrics unchanged.
- **The installer's completion banner shows the community links** (Telegram, Twitter/X, GitHub issues) alongside Documentation and Website.

### Changed
- **User bundles show only the protocols the user actually has (#73).** The README guide used to render every protocol section, with "No X config available" filler for anything disabled — a 12-protocol wall where half the entries were dead. Each section and its table-of-contents entry (English and Farsi) is now hidden when the user's bundle has no artifact for that protocol, keyed on the same per-user files the config values already read. `subscription.txt` is untouched (same unconditional format, so `moav-client` and V2Ray apps see no change). Migration for existing users: `moav regenerate-users` — and `moav update` now detects bundle-guide/renderer changes and lists that step in its post-update instructions.

### Fixed
- **Hardened the whole state↔.env generated-secret desync class (the Reality short_id total-outage family).** Generated secrets live in `state/keys`, but docker-compose injects them into the bootstrap container from `.env` — usually empty, since the values are not in `.env`. A render that read the empty injected value silently blanked the secret; for the Reality short_id that rejected *every* client with no error anywhere (PR #152 fixed only Reality, only in two spots). Now a single `load_state_secrets` re-sources the entire class (reality, clash-api, cdn, shadowsocks PSK) from state right before every render, and a post-render assert aborts the bootstrap if state holds a Reality short_id or private key the rendered config does not contain — refusing to ship a config that would silently reject everyone. `moav doctor` gained a matching config↔state short_id check.

### Changed
- **`.env.example` slimmed from 118 vars / 475 lines to a curated 28-var first-run surface.** A new operator now sees only what they actually set (domain, ACME email, admin password, server IP, protocol toggles, and a few common options). Every advanced tunable (component versions, ports, Reality/XHTTP targets, DNS-tunnel subdomains, Telegram/telemt tuning, CDN, bandwidth donation, monitoring, client mode, registry overrides) has a working code/compose default and moved to a new complete reference, **`.env.example.full`** — copy any line into your `.env` to override it. Existing installs are unaffected (their `.env` is untouched; removed keys fall back to the same defaults). `moav update`'s version-outdated check now reads the full reference; its new-variable auto-add still reads the slim file, so an update never re-bloats your `.env` with the advanced set. A drift test keeps the slim file a strict subset of the reference and under a 40-var ceiling.

### Fixed
- **`moav user add` from the CLI could fail WireGuard/AmneziaWG right after `moav start`.** The key generator fell back to `docker compose exec` (which re-parses the whole compose file every call, three times per peer) under a 20s timeout; on a 1-vCPU/1-GB box still settling from a full start, that blew the budget and reported "no wg/awg key generator available" for a perfectly healthy container. It now uses `docker exec` by container name (no compose parse, ~2x faster idle and far more under load) with a 60s ceiling. The web admin was unaffected because it never hit the slow path. Found on the first live 1.9.1 upgrade.
- **`moav doctor` printed network buffers as "0 MiB".** The kernel default (~208 KiB) integer-divided to 0 MiB, reading like a broken probe instead of "buffer is small". Sub-MiB values now print in KiB. (The BBR/qdisc/buffer lines remain advisory until `moav net apply` is run.)
- **`moav test` reported WireGuard/AmneziaWG as a cryptic kernel error.** When the test host lacks the wg/awg kernel module the config is still validated, but the clear "no kernel module in this environment" note was overwritten by the raw `Unknown device type` text. The clear message is now primary and the raw error is demoted to context.

### Changed
- **`moav test` and the built-in client no longer bundle `snowflake-client`.** Snowflake is a Tor pluggable transport that belongs to the standalone `MotherofallVPNs/moav-client`; the server's built-in client exists to validate a user's bundle and the server's net perms. Dropping it removes a heavy Go build stage from every `moav test`.
- **`moav build` now caps the BuildKit cache when it finishes.** The cache had grown to ~4 GB on a live server (most of a "disk 81% full" scare) while images and logs were fine; nothing evicted it. It is *capped, not wiped* (keep ~4 GB of the most-recent layers via `--keep-storage`, tunable with `MOAV_BUILD_CACHE_KEEP`) so the next build stays fast and only unbounded accumulation is trimmed. Cache only — never images, which back the running stack and any rollback.
- **Community links in `moav start` / `moav status` / goodbye now include GitHub issues.** The start success block and the status footer show Telegram, X and the GitHub issues URL; the exit banner points to Telegram for questions and GitHub for bugs. The marketing-flavored "serving Psiphon users (incl. Iran) via the public pool" line after start is gone; the useful `moav conduit link` hint stays.

### Fixed
- **Four upgrade regressions found on the first live 1.9.1 → v2 upgrade.** The key-permissions repair normalized modes but not OWNERSHIP: live installs carry state keys owned by old per-container uids (uid 999 from the v1 dnstt image), and a `cap_drop: ALL` container without `DAC_OVERRIDE` cannot read a 0600 file it does not own even as in-container root. The repair now chowns to root. Second, dnstt, masterdns and slipstream run their daemons as `USER moav` and read their own key directly, so those three keys stay 644 inside the state volume (the mount boundary is the control) — 0600 silently killed all three tunnels. Third, the singbox-exporter crash-looped on the now-0600 Clash secret file: it reads the env var first now (compose already passed it) and any file-read failure is non-fatal. Fourth, the xray access-log tailer could never read the log (xray-core creates it 0600 under xray's non-root uid; the exporter has no DAC_OVERRIDE) — the xray entrypoint now keeps it 644 — and a leftover `result.stderr` reference raised NameError on every stats poll.

### Added
- **Community links in `moav start` and `moav status` output.** Telegram and X shown after "Services started!" and as a footer under the status table.

### Security
- **The Clash API secret file is now 0600 like every other key.** `clash-api.env` was the one deliberate world-readable exception under `state/keys` because the non-root admin app read it directly. The root admin entrypoint now reads it and hands the secret over via environment, so the exception (and the code that actively restored 0644 on every pass) is gone. Requires the admin image to be rebuilt, which `moav update` does.
- **The key-permissions repair now actually reaches existing installs.** The rc.2 fix that tightened `state/keys` to 0600 only ran at the end of a fresh bootstrap; already-bootstrapped installs exit earlier and upgrades never run the bootstrap container at all, so the installs the repair was written for never got it. The repair now also runs inside the early-exit guard and, host-side, on every `moav up`/`moav start`.
- **User bundles are no longer world-writable (or world-readable).** `outputs/bundles` and `state/users` were held together with `chmod 777` / `chmod -R a+rwX` so the non-root admin app and the root-run provisioning paths could both write — leaving every user's WireGuard private keys and share URIs readable *and modifiable* by any local account. The admin user is now pinned to uid 2000, root-run paths chown bundles to it (`grant_admin_rw`), protocol config dirs stay owner-root with group 2000 (`cap_drop: ALL` without `DAC_OVERRIDE` means in-container root reads only as owner), `configs/wireguard`+`configs/amneziawg` (server private keys, container-root consumers) are fully locked, and the sing-box/xray/telemt/trusttunnel config dirs — read by non-root daemons — keep world-read but lose world-write; existing installs are repaired by the admin entrypoint on each start and host-side on every `moav up`/`moav start`. `configs/monitoring` deliberately keeps world-read (grafana and prometheus run as non-root uids). Non-root operators who read bundles directly now need `sudo`.
- **cAdvisor's privileged mode documented as an accepted exception.** Per-container cpu/memory/disk stats require privileged + read-only host mounts (cAdvisor's upstream deployment mode). Scope limits are documented in compose and the README: all mounts `:ro`, metrics-only API, and the service exists only under the opt-in `monitoring` profile.

### Fixed
- **`moav user add` can no longer hang on a wedged container, on any protocol path (#220).** The AmneziaWG freeze fix (a hard deadline on every `docker compose exec/ps/restart`) only covered `user-add.sh`; `wg-user-add.sh` and `singbox-user-add.sh` still had bare calls that would block forever. `compose_timeout` moved to the shared lib and every container call in the three provisioning scripts now goes through it, pinned by a test that greps for bare calls and functionally verifies the deadline fires. e2e now also asserts the AmneziaWG and WireGuard client configs actually materialize when those protocols are enabled.

### Changed
- **`wg-user-add.sh` routed through the shared `wireguard_add_peer`.** The host script re-implemented the lib function and had drifted: it hard-errored on an existing peer instead of re-issuing idempotently, minted fresh keys on every run (invalidating the user's previous bundle), and lacked the incomplete-state-file and third-state (peer-without-state) guards. The orchestration extras (server-key sync from the running interface, hot-add, QR codes) stay in the script; keygen, IP allocation, state write and the `wg0.conf` append are now the same code the container path runs.

### Changed
- **Deduplicated the TrustTunnel... telemt user-add path.** `singbox-user-add.sh` had an inline copy of the telemt config mutation that duplicated `scripts/lib/telemt.sh` and drifted from it; the host caller now uses the shared `telemt_generate_secret` + `telemt_add_user_to_config` (the latter gained a config-path argument so host and container callers share it). Also fixes a latent bug: the inline version minted a fresh MTProxy secret on every re-run, invalidating the user's existing bundle; the lib path reuses the stored secret.

### Internal
- **Regression tests for two security fixes that had none.** The admin CIDR-whitelist matcher is now unit-tested (13 cases incl. IPv6, family mismatch, and malformed-fails-closed) after being lifted to a module-level `ip_matches` function; and `.env` being created `0600` is now asserted at both creation sites. The whitelist bug (every CIDR entry denied everyone) had shipped untested because the repo had no Python tests.

### Fixed
- **Five `.env` reads bypassed the config accessor, and the test that was supposed to catch them was quote-blind.** Workstream C's "no ad-hoc scrapers" gate grepped only the unquoted `cut -d= -f2`, so five sites written as `cut -d'=' -f2` passed it vacuously — including a `CLASH_API_SECRET` read that truncated any secret containing `=` (a routine base64 character), causing a perpetual "stale secret" resync. All five now use `get_env_val`; the gate matches both quoted and unquoted forms.

### Fixed
- **Three strict-mode crashes in cert-wait/fallback paths (grafana, grafana-proxy, trusttunnel).** D4c enabled `set -e`/`-u` on these but left code written for a tolerant shell in the branches that only run *before* Let's Encrypt has issued, invisible to the happy-path e2e. grafana-proxy had the unguarded `certs=$(find_certificates)` that was fixed in grafana but missed in its twin; grafana read `GF_SERVER_CERT_KEY` unbound on the no-cert path, making its HTTP fallback unreachable; and trusttunnel's `((CERT_WAIT_COUNT++))` returned non-zero from zero, killing its cert-wait one second in. Each crashed a fresh install until certbot succeeded.

### Added
- **Community links in the CLI and README.** The `moav` banner and `moav help` footer now show the Telegram support channel (t.me/motherofallvpns) and Twitter/X; the README gained badges and a Community & support section.

### Changed
- **Full strict mode (`set -eu` + pipefail) for every container entrypoint.** The last six (admin, sing-box, snowflake, wstunnel, grafana, grafana-proxy) had never run under `-e`, so each was reviewed per command and then executed in its real base image. Two real hazards were fixed on the way: grafana's certificate lookup returns non-zero before certbot has issued, and a plain `var=$(cmd)` assignment propagates that, so `-e` would have killed grafana on every fresh install; and its cosmetic branding edits could take the container down if the target layer were read-only.
- **Full strict mode for the admin, sing-box, snowflake and wstunnel entrypoints.** `-e` was previously held back on these because they had never run under it. Each was reviewed per command and then executed in its real base image (alpine/ash and debian/dash) to confirm it still reaches its `exec`, including the graceful-degradation branches such as snowflake continuing when it cannot detect a network interface.
- **The admin entrypoint now reports the certificate it will actually use.** It checked only `/certs/live`, so it printed "SSL: Disabled" even when a self-signed fallback existed and TLS was about to be served.

## [2.0.0-rc.2] - 2026-07-30

> ## ⚠️ EXPERIMENTAL. Do not run this on a production server.
>
> This is a release candidate published for testing. It has **not** been run on a long-lived server, and the upgrade path from 1.9.x is **untested**.
>
> If people depend on your server working, stay on **[v1.9.1](https://github.com/MotherofallVPNs/MoaV/releases/tag/v1.9.1)**. That is what `moav.sh` and the install script still serve by default, and this release does not change that.
>
> Use this on a throwaway VPS, and tell us what breaks.

### What this release is

rc.2 is the security and correctness pass on top of rc.1: roughly 60 commits, no new protocols, no new features. It is the result of going looking for what was quietly broken, and building the test infrastructure that found most of it.

**The theme is silent failure.** Several of these bugs produced no error at all:

- The DNS tunnel had not been genuinely tested in months. Its test looked for a bundle file that a refactor had deleted, and a skipped test is not a failed one, so the suite stayed green.
- The connectivity suite could report success while testing nothing. An empty user bundle made every protocol skip, and skips did not count against the result.
- A dead WireGuard tunnel and a healthy one were indistinguishable to the container checks, because nothing asserted that a container was still running.
- An AnyTLS test existed and had never once executed in CI.

Those gaps are the main reason this candidate exists. Finding them changed what a green run is allowed to mean: it now has to prove that specific protocols actually passed.

### Security

Two findings are worth understanding rather than just noting.

**`docker-proxy` was reachable from every container.** It is an unauthenticated Docker API endpoint. The socket proxy filters by URL path and HTTP method, never by request body, so anything able to reach it could create a privileged container with the host filesystem mounted. It sat on one flat network shared by all 29 containers, including every service that terminates untrusted traffic from the internet: sing-box, xray, wireguard, wstunnel, telemt, snowflake, trusttunnel. A memory-safety bug in any protocol server was therefore a path to host root. The proxy now lives on an internal network with only the admin dashboard, and no data-plane traffic changed: the wstunnel to WireGuard and DNS-tunnel to sing-box chains are untouched.

**The admin panel could serve plain HTTP.** If Let's Encrypt had not issued yet, it printed a warning and started anyway, sending the dashboard password (the same secret Grafana uses) in cleartext on a port published to the internet. This was not an edge case. The self-signed fallback was only generated in domainless mode, so every fresh install with a domain spent its first minutes there, and any install with a DNS, port-80 or rate-limit problem stayed there indefinitely. The panel now always has a certificate and refuses to start without TLS, while still preferring Let's Encrypt when it arrives.

Also fixed:

- Server private key material was world-readable at `0644`, including `reality.env` with the Reality private key, the Shadowsocks PSK, the MasterDNS and GooseRelay keys, and the wstunnel secret. Now `0600`, and repaired on existing installs.
- `.env` was created `0644`. It holds `ADMIN_PASSWORD`, `REALITY_PRIVATE_KEY`, `CLASH_API_SECRET` and the Hysteria2 obfuscation password. Now `0600`.
- All four monitoring exporters held unrestricted Docker API access purely to run `docker logs` and `docker exec`. They now read published state files instead.
- `ADMIN_IP_WHITELIST` set to a CIDR such as `10.0.0.0/8` silently denied everyone. It failed closed, so it was never a bypass, but operators who set one locked themselves out and most likely removed the whitelist entirely.
- Grafana gained `no-new-privileges` and `cap_drop: ALL`.

### Bugs you may have hit

- **`moav regenerate-users` failed for every user** if `ENABLE_REALITY=false`. XHTTP is Reality-over-XHTTP and defaults to on, so it still needed those keys. One config flag broke the whole command, with the cause buried in container logs.
- **WireGuard and AmneziaWG peers could be created with an empty public key.** When no key generator was available the peer was written anyway, and on bash 3.2 it did not even error. The peer simply never worked.
- **A Mahsanet API key containing `=` was silently truncated.** Base64 keys routinely end in `=`, and the `.env` reader cut at the first one, so authentication failed in a way that looked exactly like a wrong key.
- **`moav user add` could exit silently**, with no message and no error.
- **A half-written user state file wedged that user permanently.** If a previous run died mid-write, every retry failed the same way and never self-healed.
- **`moav` did not run on macOS at all**, failing with `declare: -A: invalid option` on bash 3.2.
- **The WireGuard peer count printed as `0 0`.**
- **`moav logs --tail` and `moav update -b` with no value** died with `$2: unbound variable` and no usage hint.

### Under the hood

`moav.sh` went from **9,483 lines to 1,038**, a reduction of 89%. It is now a dispatcher over fifteen focused modules rather than one monolith. Every extraction was verified by function-count conservation and byte-identical command output against the previous revision, so behaviour is unchanged by construction.

All 40 ad-hoc `.env` readers now share a single accessor, which is what surfaced the API-key truncation described above.

Container entrypoints were hardened with strict mode, which required fixing the landmines first. One of those is worth repeating: `set -o pipefail` is fatal in `dash` regardless of `|| true`, because `set` is a POSIX special builtin and a failed special builtin exits a non-interactive shell outright.

### Testing

- `moav test` genuinely exercises dnstt again, and AnyTLS has live coverage for the first time.
- The e2e refuses to report success unless the core protocols actually passed. Skips no longer masquerade as a green run.
- Every long-lived container must be running after startup, so a crash-looping service cannot hide behind a passing test.
- The admin panel is probed on each run to confirm that it speaks TLS and refuses cleartext.
- Nine test suites, roughly 150 assertions, run on every change.

### Known gaps, deliberately not fixed

- **The 1.9.x to 2.0 upgrade path is untested.** This is the single biggest unknown, and the main reason this is a candidate rather than a release.
- `cadvisor` still holds a raw Docker socket and runs privileged. It needs both for what it does, so there is no clean fix and it is documented rather than hidden. It only runs if you enable monitoring.
- Client bundles and generated configs are still world-readable on the host.
- AnyTLS provisioning breaks bootstrap when enabled, so it stays off by default.

### Testing this release

On a disposable VPS only:

```bash
git clone https://github.com/MotherofallVPNs/MoaV.git && cd MoaV
git checkout v2.0.0-rc.2
./moav.sh bootstrap
```

Afterwards, `moav doctor` and `moav test <user>` are the two commands worth running. They will tell you more than the install output does. Bug reports, logs, and "this broke on my setup" issues are all genuinely useful.

Full itemised list below.

### Added
- **`moav doctor peers`, duplicate peer-address detection, with `--fix`.** The pre-v2 allocator assigned peer IPs from the count of `[Peer]` blocks, so revoking a user made the next one reuse a live address. WireGuard's crypto-routing maps an address to exactly one peer, so the later claimant takes it and the earlier peer silently stops receiving traffic, a tunnel that handshakes and then passes nothing. The new check reports every duplicated address, the users claiming it, and which of them currently owns it on the running interface (on the reference server: 19 WireGuard addresses shared by 45 peers, 22 AmneziaWG addresses shared by 50). `moav doctor peers --fix [--yes]` keeps the live owner and resets the others, dropping their `[Peer]` block and per-protocol state so the allocator reassigns them on the next `moav regenerate-users`, then lists exactly who needs a new bundle. Read-only by default; the repair prompts unless `--yes`, and refuses non-interactively without it. Block removal was verified against a copy of a real 147-peer config: exactly one peer removed, `[Interface]`, server keys and PostUp rules intact.

### Changed
- **e2e now proves the admin panel is TLS-only**, functionally rather than by inspection: HTTPS must answer and a cleartext request must not be served. It also reports which certificate was bound, which was previously invisible, a domain install must prefer Let's Encrypt over the self-signed fallback.
- **The xray exporter no longer needs the Docker socket**, the last of the four. It ran both `docker exec … statsquery` and `docker logs -f`. xray now publishes stats snapshots to the shared `moav_metrics` volume and writes its **access** log there (its error log still goes to stdout, so `moav logs xray` is unchanged); the access log is size-capped from the same loop that publishes stats. **No monitoring container holds a raw Docker socket now except cadvisor.**
- **WireGuard and AmneziaWG exporters no longer need the Docker socket.** Each ran `docker exec … wg show`, which required unrestricted Docker API access for a read-only scrape. `wg show` needs the tunnel container's network namespace, so those containers now publish their interface state to a shared `moav_metrics` volume (atomically, from the monitor loop they already run) and the exporters read it. Raw socket mounts across the stack: 5 → 3.
- **The sing-box exporter no longer needs the Docker socket.** It tailed `docker logs` to attribute connections to users, which required unrestricted Docker API access. The Clash API already returns `metadata.inboundUser` per connection, and the exporter was already polling it for GeoIP, so counting moved there and the socket mount is gone. Note: polling cannot see a connection that opens *and* closes between samples, so very short bursts read low; the interval is now 15s and tunable via `SINGBOX_POLL_INTERVAL`.
- **Pinned the state-vs-`.env` precedence defences.** The three variables that are authoritative in `state/keys` but also injected by compose (`REALITY_SHORT_ID`, `REALITY_PRIVATE_KEY`, `CDN_WS_PATH`) each have a guard preventing the injected value from shadowing the real one; those guards are now asserted by tests so they cannot be removed as "redundant".
- **Refactor (C1b):** the provisioning tree's `.env` reads now use `get_env_val` too. Workstream C's single-accessor goal is complete for both trees, every `.env` read in the repo resolves values identically (last-wins duplicates, inline comments stripped, whitespace trimmed, `=` preserved).
- **Refactor (C1a):** the 24 ad-hoc `.env` scrapers in the `lib/` tree now use the single `get_env_val` accessor. Beyond removing duplication this fixes inline-comment, surrounding-whitespace and duplicate-key handling at every one of those sites (last-wins instead of emitting every matching line).
- **`set -u` + `pipefail` for the remaining six entrypoints** (admin, grafana, grafana-proxy, sing-box, snowflake, wstunnel), which previously had no `set` line at all. Three SIGPIPE landmines guarded first. `set -e` is deliberately deferred for these, they have never run under it, so every currently-tolerated non-zero exit would become fatal.
- **Strict mode for the conduit/dnstt/trusttunnel/xray entrypoints** (`set -eu` + `pipefail`, up from bare `set -e`). Two landmines fixed first: conduit's key extraction would have died under `pipefail` *before reaching its own empty-key check*, and xray's `xray version | head -1` raises SIGPIPE on a cosmetic line.
- **e2e now asserts every long-lived container is actually running.** `docker compose ps` previously appeared only in the failure-diagnostics step, so a service that crash-looped at startup went unnoticed on a green run, the protocol tests can still pass around it. One-shot jobs (certbot, bootstrap) are exempt; a failure now dumps the offending container's logs.
- **e2e: WireGuard and AmneziaWG are now tested live.** `moav test` grants the client container `NET_ADMIN` + `/dev/net/tun`, the client image gains `wireguard-tools`, and both tests bring up a real tunnel and fetch the exit IP through it. Previously WireGuard "passed" on a DNS resolve of the endpoint; degraded (no-TUN) runs now cap at *warn*.
- **e2e: AnyTLS live test enabled**, `ENABLE_ANYTLS=true` in the domain pass; its test existed but had never run in CI. **`moav regenerate-users` is now exercised as a command** (reconcile + zero-placeholder assertions). CLI smoke adds `doctor peers`, `user base64`, and the standalone packager.
- **Refactor (B13):** extracted the interactive menu and the small commands it fronts (`check`, `conduit`, `admin`, `user base64`, `test`, `client`, usage text) from `moav.sh` into `lib/menu.sh` (570 lines). `moav.sh` is now 1,038 lines, down from 9,483 at the start of the sprint (-89%), and is a dispatcher over fifteen modules. Relocation only; repo total is roughly flat.

### Fixed
- **The admin panel could serve plain HTTP.** If Let's Encrypt had not issued yet it printed a warning and started anyway, sending the operator's HTTP-Basic credential (the same secret as the Grafana password) in cleartext on an internet-published port, the state of every fresh install for its first minutes, and of any install with a DNS or rate-limit problem. The self-signed fallback is now generated in **every** mode (it was domainless-only), the admin container mints a last-resort certificate if none arrived, and the panel **refuses to start without TLS**. Let's Encrypt is still preferred.
- **dnstt was silently untested.** The connectivity test globbed for `dnstt-instructions.txt`, which was removed when the per-user instruction files were retired, so it found no config, reported `skip`, and since skip is not a failure the suite stayed green while the DNS tunnel went unexercised. It now reads the guide (the current carrier) and looks for the server key at `/dnstt`, which is where `moav test` actually mounts it.
- **`docker-proxy` was reachable from every container.** It is an unauthenticated Docker API endpoint, the socket proxy filters path and method, never the request body, so anything on the shared network could create a privileged container with arbitrary bind mounts and take the host. That included every service terminating untrusted internet traffic. It now sits on an internal `moav_mgmt` network with only the admin dashboard. **No data-plane change:** all 27 other services stay on `moav_net`, so the wstunnel→WireGuard and dnstt/Slipstream→sing-box chains are untouched.
- **`secure_state_keys` silently did nothing on BSD/macOS.** Its loose-permission check used `find -perm /077`, which is GNU-only; on BSD `find` errors, the check yields nothing and no key is tightened. Production was unaffected (it runs in a Linux container) but the helper no-opped for anyone running it on a Mac, and its test failed only there. Now reads the mode via `stat` with a GNU-then-BSD fallback.
- **Admin IP whitelist silently denied every CIDR entry.** `ADMIN_IP_WHITELIST=10.0.0.0/8` matched nothing, the old prefix-stripping comparison could never be true for a CIDR, so operators using one locked themselves out. Now matched with real network containment (IPv4 + IPv6). It failed closed, so this was never a bypass.
- **`.env` is now created 0600.** It holds `ADMIN_PASSWORD`, `REALITY_PRIVATE_KEY`, `CLASH_API_SECRET` and the Hysteria2 obfs password, and was created 0644.
- **Grafana gains `no-new-privileges` and `cap_drop: ALL`.** It stays root with a writable filesystem, the entrypoint patches branding into `/usr/share/grafana/public`, which uid 472 cannot write, but neither of those two hardening flags conflicts with that.
- **A `MAHSANET_API_KEY` containing `=` was silently truncated.** The ad-hoc `.env` scrapers use `cut -d= -f2`, which cuts at the *first* `=`, so base64 API keys lost their padding and authentication failed in a way that looked like a wrong key. The credential reads now use the `get_env_val` accessor (`cut -d= -f2-`). The `ADMIN_PASSWORD` read was migrated too; that one was benign (it only tested for empty/default) but shared the same flaw.
- **`set -o pipefail` cannot be guarded with `|| true` in `dash`.** `set` is a POSIX *special* builtin, so a failed `set -o pipefail` exits a non-interactive shell outright, `|| true` never runs. On debian-based images (`/bin/sh` = dash, no pipefail) this killed the entrypoint at line 3 with exit 2 and no output. All `#!/bin/sh` entrypoints now probe support in a subshell first.
- **WireGuard/AmneziaWG containers could report healthy with a dead tunnel.** Both entrypoints ran with no `set` line at all; an empty `PrivateKey` sailed past `wg set`/`awg set` into the monitor loop. They now run under `set -eu` + `pipefail` and fail loudly when required config is missing.
- **WireGuard peer count printed as `0 0`**, `grep -c` already prints `0` and exits 1 on no match, so the `|| echo 0` fallback appended a second zero.
- **Server private key material was world-readable (0644).** Files under `state/keys/` written via heredoc (`reality.env` holding `REALITY_PRIVATE_KEY`, `clash-api.env` with the Clash API secret and Hysteria2 obfs password, `shadowsocks-server.psk`, `masterdns-encrypt.key`, `gooserelay-tunnel.key`, `wstunnel-path.secret`, `cdn.env`, `amneziawg.env`) inherited umask 022, while the `*.key` files written under `umask 077` beside them were correctly 0600. Bootstrap now tightens all secret key material to 0600, this also repairs existing installs on the next bootstrap. Public counterparts (`*.pub`, certs) are left readable. `clash-api.env` is a deliberate exception, the admin container reads it as a non-root user, so it stays readable (tracked separately).
- **A truncated per-user WireGuard/AmneziaWG state file permanently wedged provisioning for that user.** If a previous run died between creating `state/users/<id>/` and writing the key material, the empty `wireguard.env` still won the "load existing keys" branch, so every retry died on `WG_PRIVATE_KEY: unbound variable` and never self-healed. The state file is now validated after sourcing; an incomplete one is ignored with a warning and the user falls through to the existing recovery paths.
- **`moav` failed on bash 3.2 with `declare: -A: invalid option`.** `moav.sh` now checks the bash version up front and prints an actionable message (stock macOS ships 3.2; supported servers ship 5.x). Set `MOAV_SKIP_BASH_CHECK=1` to bypass for read-only commands during development.
- **`moav logs --tail` and `moav update -b` with no value** died with `$2: unbound variable` and no usage hint; both now report which value is missing.
- **`moav regenerate-users` failed for every user when `ENABLE_REALITY=false`.** XHTTP is VLESS+Reality-over-xhttp and `ENABLE_XHTTP` defaults to `true`, but `generate-user.sh` only sourced `reality.env` when Reality itself was enabled, leaving `REALITY_PUBLIC_KEY` unset for a bundle that still read it. Reality/Hysteria2 key material is now sourced whenever it exists, and a missing required key reports which variable and where instead of `unbound variable`.
- **WireGuard/AmneziaWG peers could be created with an empty public key.** When no key generator was available (`wg_keypair` failing with no output), the paired `read` short-circuited and left `client_public_key` unset: a hard crash on bash >= 4, and silently an empty key written into the client config on bash 3.2. Both generators now fail with an actionable message.
- **`moav user add` could die silently.** Under `pipefail`, a `grep | cut` over an empty Reality volume read exited non-zero with no output, so `set -e` killed the command after `[1/3]` with no error.
- **Hardened `*_add_peer` against a state/config mismatch that would hand a user unusable credentials.** The function handled two cases, key material in state (reuse) and no state with no peer (create), but not the third: **no state while the server already has a peer for that user**. It minted a fresh keypair and address, then the "peer already in config, skipping" guard declined to install them, so the regenerated bundle would carry credentials the server has never seen. The private key only ever exists in the user's bundle, so it cannot be recovered. That state is now detected and **nothing is touched**: the existing peer and bundle are left exactly as they are and the operator is told the user can only be re-issued (`moav user revoke` + `moav user add`). **Latent, not active:** on the reference server every user's key material is present in the `moav_moav_state` volume that the container path reads (147/147 for both protocols), so no user was at risk, the host `state/users/` directory holds only the subset created via `moav user add`, which is a red herring when reasoning about this path. Pre-existing since at least 1.9.1; the v2 allocator work changed the address math, not this branch. Verified across all three states against a copy of that server's config: peer + no state returns 2 and mints nothing (server peer byte-identical afterwards), a brand-new user still allocates and appends, and an existing user with state is reused without duplicating the peer.
- **`moav regenerate-users` silently skipped bundles with no state entry.** The A8 shared provisioning path iterates `state/users/*/`, whereas the older command iterated `outputs/bundles/*/`, so a bundle whose credentials had been lost was passed over without a word (one such user existed on the reference server). It is now reported per user and summarised, with the re-issue command.

### Internal
- **`moav.sh` decomposition B12, `lib/service.sh`; the monolith is gone.** The service layer: docker-compose profile selection and persistence, start / stop / restart, status and version reporting, log viewing, and the `moav start|stop|restart|status|logs|profiles` commands with their profile/service name resolution, two slices, **1,572 lines**. This is the densest and most-called part of the old script, which is why the plan deferred it to the end. **`moav.sh` 3,178 → 1,607, down from 9,483 at the start of the sprint (−7,876, −83%)**, now a dispatcher over fourteen focused modules. Verified: function count conserved at 189, no duplicate definitions, and `version`/`help`/`status`/`profiles`/`doctor help`/`users`/`logs` byte-identical against a clean `dev` worktree once the git-branch string in the banner is normalised; the only remaining textual differences are the file path and line number quoted by two **pre-existing** errors (`declare -A` needs bash 4 and macOS ships 3.2; `/dev/tty` in a non-interactive shell), which is exactly what moving code does to an error message.
- **`moav.sh` decomposition B11, `lib/doctor.sh`.** The whole diagnostic suite in one contiguous slice: every `doctor_check_*`, the `DOCTOR_CHECKS` registry that names them, and `moav doctor` itself, **1,156 lines**, the largest extraction of the sprint. Sourced after `nettune` and `peers`, whose checks it calls. `moav.sh` **4,333 → 3,178**; cumulative **9,483 → 3,178 (−6,305, −66.5%)** across thirteen modules. The risk here was the dynamic dispatch, checks are invoked as `"doctor_check_${check_name}"` and so never appear as literal calls, meaning a botched move would fail only at runtime, so verification specifically exercised it: `moav doctor help` still lists all 16 checks, and `doctor net` / `doctor dns` still resolve **across module boundaries** into `lib/nettune.sh` and `lib/dns.sh`. Function count conserved at 189, no duplicate definitions, and all seven probed subcommands byte-identical against a clean `dev` worktree.
- **`moav.sh` decomposition B10, `lib/build.sh`.** Image building: the compose-build wrapper, `moav build` (including `--local`, which builds the monitoring images from source rather than pulling them), the local-build info banner, and the interactive build-services picker, two slices, 346 lines. `moav.sh` **4,678 → 4,333**; cumulative **9,483 → 4,333 (−5,150, −54.3%)** across twelve modules. Verified: function count conserved at 189, no duplicate definitions, and the usual subcommand set byte-identical against a clean `dev` worktree.
- **`moav.sh` decomposition B9, `lib/users.sh`.** User lifecycle from the CLI: the interactive user menu, listing, add / revoke / package, the `moav user` and `moav users` commands, and `moav regenerate-users`. Three non-contiguous slices (240 + 88 + 229 lines) removed in descending order so earlier line numbers stay valid. The provisioning itself stays in `scripts/` (`user-add.sh` on the host, `generate-user.sh` in the container), this is only the CLI surface over it. **`moav.sh` 5,234 → 4,678, now less than half its original size**; cumulative **9,483 → 4,678 (−4,805, −50.7%)** across eleven modules. Verified: function count conserved at 189, no duplicate definitions, and `version`/`help`/`users`/`doctor help`/`cert status` byte-identical against a clean `dev` worktree.
- **`moav.sh` decomposition B8, `lib/bootstrap.sh`.** The host-side wrapper around first-run setup: detecting whether a deployment has been bootstrapped, driving the bootstrap container, `moav bootstrap`, and `moav domainless` (switch to IP-only operation). Unlike the earlier modules this one was **not contiguous**, the state helpers sat ~3,000 lines above the commands, so it moves as two slices (148 + 159 lines), removing the later slice first so the earlier line numbers stay valid. The bootstrap container's own logic remains in `scripts/bootstrap.sh`; this is only the CLI side. `moav.sh` **5,540 → 5,234**; cumulative **9,483 → 5,234 (−4,249, −44.8%)** across ten modules. Verified: function count conserved at 189, no duplicate definitions, and `version`/`help`/`doctor help`/`update --help`/`cert status` byte-identical against a clean `dev` worktree.
- **`moav.sh` decomposition B7, `lib/install.sh`.** Making `moav` available as a command: the `/usr/local/bin` symlink, shell-completion install/removal, and `moav uninstall` (stop and remove containers, optionally images and data), 428 lines, moved verbatim. `moav.sh` **5,967 → 5,540**; cumulative **9,483 → 5,540 (−3,943, −41.6%)** across nine modules. The module header records why the dispatcher keeps its own `$0`/`BASH_SOURCE` resolution: this symlink is exactly what would break if that moved into a lib, since a lib's `BASH_SOURCE` points at the lib. Verified accordingly, a symlinked invocation still resolves `SCRIPT_DIR` and runs, plus function count conserved at 189, no duplicate definitions, and `version`/`help`/`update --help`/`doctor help` byte-identical against `dev`.
- **`moav.sh` decomposition B6, `lib/update.sh`.** `moav update` and the seven functions that work out what an operator must do after pulling a new revision: component-version comparison, detecting config templates that changed under a live deployment, detecting sources needing a rebuild, the post-update apply steps, new-variable detection against `.env.example`, and the dnstt→DNS-tunnel state migration older installs still need, 620 lines, moved verbatim. **`moav.sh` drops below 6,000 for the first time: 6,586 → 5,967.** Cumulative with B0-B5 the dispatcher is down **3,516 lines (−37%)** from 9,483, across eight focused modules. Verified: function count conserved at 189, no duplicate definitions, and `version`/`help`/`update --help`/`cert status`/`doctor help` byte-identical against `dev`.
- **`moav.sh` decomposition B5, `lib/dns.sh`.** DNS handling for the DNS-tunnel protocols moves verbatim: port-53 conflict detection and resolution, the declarative DNS-tunnel registry (metadata for the tunnels sharing port 53), `moav switch-dns`, `moav setup-dns` and zone-file generation, 527 lines. `moav.sh` **7,112 → 6,586**; cumulative with B0-B4 the monolith is down **2,897 lines (−30.5%)** from 9,483. Verified: function count conserved at 189, no duplicate definitions, and `version`/`help`/`cert status`/`doctor help`/`dns` byte-identical against `dev` with `moav doctor dns` still crossing correctly into the extracted module.
- **`moav.sh` decomposition B4, `lib/migrate.sh`, plus the first genuinely dead function removed.** `moav export` / `moav import` (state, configs and bundles as one archive) and `moav migrate-ip` (rewrite the server address across configs and bundles after a VPS move) move verbatim into `lib/migrate.sh`, 644 lines; `moav.sh` **7,755 → 7,112**. Also **deleted `get_cdn_url`**: one occurrence repo-wide, its own definition, while its three sibling URL getters are used 4-6 times each. Worth recording how that was established, because the obvious approach lies, a naive "defined but never called" scan flagged 15 functions and 14 were false positives, since every `doctor_check_*` is invoked as `"doctor_check_${check_name}"` from the registry and so never appears as a literal call. Verified: function count 190 → **189** (exactly the one deletion), no duplicate definitions, and `version`/`help`/`cert status`/`donate status`/`doctor help` byte-identical against `dev`, with `moav export` still dispatching into the extracted module.
- **`moav.sh` decomposition B3, `lib/cert.sh`.** TLS certificate auto-renewal scheduling (the systemd timer, the cron.d fallback, install/uninstall/status) plus the `moav cert` command and the `auto_setup_cert_renew` hook that `moav start` calls, 5 functions and their four path globals, move verbatim into `lib/cert.sh`. 142 lines; `moav.sh` **7,867 → 7,726**. Verified: function count conserved exactly (182 = 126 + 17 + 12 + 22 + 5), no duplicate definitions, and `moav cert status` (the extracted path) plus `version`/`help`/`donate status`/`net status` are all byte-identical in output and exit code against `dev`.
- **`moav.sh` decomposition B2, `lib/donate.sh`.** The MahsaNet config-donation block plus the Conduit/Snowflake donation setup and status views (22 functions, the API endpoint and the donations-ledger path) move verbatim into `lib/donate.sh`, the largest single extraction so far at 1,006 lines. `moav.sh` **8,872 → 7,867**; with B0 and B1 the monolith is down **1,616 lines (−15%)** from 9,483. Also corrected a B1 side effect: the `DOCTOR_CHECKS` registry sat inside the range B1 extracted and was carried into `lib/nettune.sh`, where it does not belong; it is back beside `cmd_doctor` in the dispatcher, ready for the doctor module to claim later. Verified: top-level function count conserved exactly (182 = 131 + 17 + 12 + 22) with no duplicate definitions, and `moav version`, `help`, `donate status`, `doctor help` and `net status` all produce byte-identical output and exit codes against `dev`.
- **`moav.sh` decomposition B1, `lib/nettune.sh`.** Second module out of the monolith (after B0's `lib/common.sh`): the self-contained network-tuning block, BBR/qdisc detection, socket-buffer sizing, the sysctl bundle render/apply/revert, `nt_status`, the PMTU/drops/CGNAT/MTU checks and the `moav net` command, moves verbatim into a top-level `lib/nettune.sh`, along with its only global (`NT_CONF_PATH`). Sourced right after `common` and before the doctor checks, since `doctor_check_net` calls `nt_status`/`nt_check_*` (modules are sourced into one shell, so this is documentation of intent rather than a hard requirement). `moav.sh` 9,257 → 8,872 lines. Verified: the top-level function count is conserved exactly (182 = 153 + 17 + 12) with no duplicate definitions; `moav net status`, `moav version` and `moav help` produce **byte-identical output and exit codes** to `dev`; and `moav doctor`, which calls across the new module boundary, differs only in the line number quoted by a pre-existing `set -u` error, exactly as expected after removing 380 lines. `bash -n` + `shellcheck --severity=error` clean.

## [2.0.0-rc.1] - 2026-07-26

First release candidate for v2.0.0. Please test on a non-critical server before
you rely on it, and report anything odd.

**Fixes you can feel.** Three bugs that quietly shipped broken configs to users
are gone. `moav user add --package` was handing out a zip whose guide still had
26 unfilled `{{PLACEHOLDER}}` markers, wiping out the correctly rendered one, and
it silently produced no archive at all on hosts without `zip`. TrustTunnel client
configs were invalid TOML on every IPv6 capable server, so the client refused to
load them. WireGuard and AmneziaWG peers could be handed an IP address that
another user already had, which is why two users sometimes fought over one
tunnel: on one real server this had already produced 26 duplicate WireGuard
addresses and 28 duplicate AmneziaWG ones.

**Sturdier user provisioning.** `moav bootstrap` and `moav regenerate-users` now
share one implementation for turning your user state into configs and bundles,
with one error contract. Previously they diverged, which is why
`regenerate-users` could heal a server that `bootstrap` silently aborted on.

**Internals.** The provisioning code that was duplicated between the host and
container paths (keys, WireGuard and AmneziaWG, the client guide, the sing-box
and xray server mutations, XHTTP and XDNS, TrustTunnel) is now single sourced in
`scripts/lib/`, and the 9,500 line `moav.sh` has started splitting into modules.
Bundles ship one guide, `README.html`, instead of a pile of per protocol
instruction text files.

**Testing.** The end to end suite now installs its own tooling and refuses to
skip a check when something is missing, which is how several of the bugs above
were found. New gates cover the packaged bundle, the peer IP allocator, and
TrustTunnel config validity.

### Internal
- **Provisioning refactor A8 — one shared "materialize every user" path (`scripts/lib/provision.sh`); completes Workstream A.** `bootstrap` and `moav regenerate-users` both have to make the server match the user state, and both implemented it separately — with **different shell-safety contracts**, which is the divergence behind two incidents this cycle. `bootstrap.sh` sourced `lib/sync.sh` under `set -euo pipefail`, so a single user's failed field-parse aborted the whole reconcile silently; `moav regenerate-users` ran the same code in a `docker … -c` shell **without** `set -e` and therefore survived — which is exactly why "regenerate-users fixes it but bootstrap doesn't" was a real thing operators hit. Both now call `provision_all_users [force]`: mirror host state (authoritative — the import loops skip existing dirs, so a stale/partial one is otherwise never repaired) → materialize a bundle for every user that has credentials → reconcile into the sing-box/xray configs. **Every step is individually guarded**, so the function behaves identically whether or not the caller uses `set -e`: one user's failure never aborts the run, and the reconcile *always* gets a chance to run (a partial bundle is recoverable; an unreconciled server config means users cannot connect at all). Verified with a harness that runs the real function twice — once under `set -euo pipefail`, once without — against a seeded state containing a user whose bundle generation fails and a user with no credentials: **identical output in both modes**, the failing user is reported and skipped, the credential-less user is ignored without error, and the reconcile runs in both cases. `moav regenerate-users` also gets simpler and faster: it was doing one `docker compose run` **per user** (re-passing ~50 `-e` variables each time) plus a second, separate run for the reconcile; it is now a single run that provisions and reconciles, then reloads the proxies. Bootstrap additionally now heals a user that exists in state but never got a bundle. Net +112/−32 lines (a new 82-line lib against inline duplication).
- **Provisioning refactor A7d — host AmneziaWG peer-add via the shared lib; completes A7 and Workstream A's WG/AWG unification.** The host `moav user add` path still generated the AmneziaWG keypair, allocated the client IP and appended the `[Peer]` block itself, even though `lib/amneziawg.sh`'s `amneziawg_add_peer` did exactly that — and had been written *for this caller*: its trailing `extra_used` octet arguments exist so the host can pass the octets scraped from a live `awg show awg0 allowed-ips`, and that parameter had never been wired up. A3b moved the host to the lib's *client-config* renderer; this moves the *peer-add* half, so the host now only scrapes the live octets, calls the lib, reads back the allocated values and keeps its own hot-add (`awg set`) and bundle copy. Two behaviour improvements come with it: the insert is now **idempotent** (the lib skips a user already present in `awg0.conf`; the inline block would have appended a duplicate `[Peer]`), and a keypair already in state is reused instead of silently regenerated. Verified with a harness on a seeded config containing both a revoked-user gap and live-only octets: the allocated address is `max(config, live)+1`, the `amneziawg.env` field set/order and the appended `[Peer]` block are unchanged, and a repeat call adds no second peer. Net −24 lines. **Workstream A's WG/AWG duplication is now fully retired** — both protocols, both halves (allocation + rendering), on both paths.
- **Provisioning refactor A7c — `scripts/lib/trusttunnel.sh` (client bundle single-sourced).** The host `moav user add` path and the container bundle generator each carried their own copy of the TrustTunnel client artifacts (`trusttunnel.toml` + `trusttunnel.json`, ~47 lines) — the largest remaining un-libified duplicate, and it had drifted in a user-visible way (`has_ipv6`, see Fixed above). Both now call `trusttunnel_write_client_bundle <out> <user> <password>`. Container output is otherwise **byte-identical** (verified against the pre-refactor render; passwords containing `&` survive, which the removed `sed`-based paths were fragile about, and the JSON validates). Also removed the dead `trusttunnel_add_user`/`trusttunnel_remove_user` pair from `lib/sing-box.sh` — zero callers repo-wide (leftovers of the same class as the dead `singbox_*` helpers A4 removed; the real server-side `credentials.toml` mutation is inline in `singbox-user-add.sh` on the host and comes from the bootstrap template in the container). Net −43 lines. Third of the four rescoped A7 items.
- **Provisioning refactor A7 rescoped; deleted the dead third user-generator (A7b).** `scripts/generate-single-user.sh` (311 lines) is removed. It was not merely uncalled but **unrunnable**: nothing invoked it anywhere in the tree, `docker-compose.yml` mounts only `bootstrap.sh` / `generate-user.sh` / `scripts/lib` into the bootstrap image, and `Dockerfile.bootstrap` deliberately `COPY`s no scripts — yet the file sourced `/app/lib/*.sh` and exec'd `/app/generate-user.sh`, paths that exist only inside a container where the file itself was absent. It also held the last orphan copies of the server-config mutation and XHTTP client blocks that A4/A6 deferred to A7. The docs that described it as a live path are corrected: `docs/devdocs/PROTOCOL-INTEGRATION-CHECKLIST.md` had a whole "3c" section prescribing edits to it plus a callout claiming it was the container path that "both paths must handle" — replaced with the real topology (container = `generate-user.sh`, host = `user-add.sh`, shared work belongs in `scripts/lib/<proto>.sh`) — and its pre-A5 `sed -i.bak` / `qr_to_base64` / `replace_placeholder` recipes now point at `lib/bundle_readme.py`'s placeholder map, since those mechanisms no longer exist anywhere in the tree. **A7 itself is rescoped:** its premise ("the two entry points differ only in paths + reload strategy") is false — `user-add.sh` generates credentials, mutates six server configs, reloads services and owns batch/`--package`/donate under three privilege models, while `generate-user.sh` only renders a bundle from existing state, never reloads, and is force-idempotent; they share almost nothing directly, carry incompatible `set -e` contracts, and `admin/main.py` screen-scrapes `user-add.sh`'s stdout. The split is a real responsibility boundary and is kept deliberately; the rationale and the replacement items (A7a done, A7b done, A7c `lib/trusttunnel.sh`, A7d host AWG → `amneziawg_add_peer`) are recorded in `docs/devdocs/V2-REFACTOR-PLAN.md`.
- **`moav.sh` decomposition B0 — new top-level `lib/common.sh` + source scaffolding.** First step of retiring the 9,483-line `moav.sh` monolith (which sourced nothing): the file's own "Helper Functions" block — 17 foundation helpers (`check_for_updates`, `get_latest_version`, `version_gt`, `print_header`, `print_section`, `info`/`success`/`warn`/`error`, `prompt`, `confirm`, `press_enter`, the four service-URL getters, `run_command`) — moves verbatim into a new **top-level `lib/`** (distinct from `scripts/lib/`, which holds the protocol generators), and the dispatcher sources it. Modules are *sourced*, not sub-shelled, so the dispatch `case` and every command function are untouched; the top-level function count is conserved exactly (182 = 165 + 17, no duplicate or lost definitions). Per the plan's hard constraints, the colors / `SCRIPT_DIR` / `VERSION` / state globals and the `$0`+`BASH_SOURCE` **symlink resolution stay in the entrypoint, set before the source** — a lib's own `BASH_SOURCE` would point at the lib, and `moav install` symlinks the script into `/usr/local/bin`, so that path is load-bearing. `moav.sh` 9,483 → 9,257 lines. Verified with `bash -n` + `shellcheck --severity=error` on both files, a **symlinked-invocation** run (the resolution hazard), and live `moav version` / `moav help` dispatch spot-checks rendering lib-provided output; the one non-zero exit found (`moav usage`, state-dependent) reproduces identically on `dev`, so it predates this change. See `docs/devdocs/V2-REFACTOR-PLAN.md` (Workstream B).
- **Provisioning refactor A3b (AmneziaWG) — host renders AWG client configs via the shared lib; completes A3b.** The host AmneziaWG block inline in `user-add.sh` re-read the obfuscation params and server key itself and carried its own copies of the two `.conf` templates (direct + IPv6). It now calls `amneziawg_generate_client_config`, matching the WireGuard side: the block already writes `amneziawg.env` with exactly the fields the lib reads, and since the lib takes its obfuscation params from the `awg0.conf` header (see the config-path cleanup below) the output is byte-identical. Three supporting fixes: `lib/amneziawg.sh` is now sourced by `user-add.sh`; `STATE_DIR` + the host `AWG_CONFIG_DIR`/`GOOSERELAY_CONFIG_DIR` overrides are hoisted **above** the per-user loop (they were previously set only *after* the AmneziaWG block, so the lib would have defaulted to the container paths); and the credentials copy now writes to `$STATE_DIR/users/<user>/` instead of a hardcoded `./state/...`, so the generator reads back the same file. Byte-equivalence verified (pre-refactor inline output vs the lib: both `.conf` identical) + `shellcheck --severity=error`; gated by the e2e amneziawg checks. Net −49 lines. Host and container now share one renderer for **both** WireGuard and AmneziaWG.
- **Provisioning refactor A3b (WireGuard) — host renders WG client configs via the shared lib.** The host `moav user add` path (`wg-user-add.sh`) carried its own copies of the three WireGuard `.conf` templates (direct / IPv6 / wstunnel) — byte-identical to `lib/wireguard.sh`'s `wireguard_generate_client_config` once #169 aligned the host `MTU`. It now calls that lib function (reading the `wireguard.env` it already writes + the `server.pub` it already syncs, honoring `SERVER_IPV6`/`PORT_WIREGUARD`), so host and container WireGuard bundles have a single source. Byte-equivalence verified (pre-refactor inline output vs the lib: all three `.conf` identical) + `shellcheck --severity=error`; gated by the e2e wireguard/wstunnel checks. Net −54 lines. (The AmneziaWG host block is inline in `user-add.sh` with a hardcoded `./state` and no lib sourcing — folded in a follow-up.)
- **Bundles: removed the last 5 instruction `.txt`; consumers now read canonical config sources.** The follow-up to the 4-file cleanup: the remaining `slipstream`/`masterdns`/`gooserelay`/`dnstt`/`trusttunnel` instruction files weren't redundant guides — they were **consumed as data** (`bundle_readme.py` embedded three of them into the README, `user-package.sh` parsed the dnstt pubkey out of one, `admin/main.py` detected protocols by their presence). Each consumer is now repointed to a canonical artifact, and the `.txt` are gone: **masterdns** — the lib writes `masterdns-client_config.toml` (the client config; the README embeds that and `admin` detects it); **gooserelay** — the README embeds the already-generated `gooserelay-client_config.json`; **slipstream** — the README section is keyed on `slipstream-cert.pem` (this also fixes a latent bug where `CONFIG_SLIPSTREAM` held the instructions text but was wired into the section's `style=""` display toggle), and a minimal `slipstream-client.conf` now carries the tunnel domain that `client-connect.sh` + the connectivity test read; **dnstt** — the README already rendered from `RB_DNSTT_PUBKEY`/`RB_DNSTT_DOMAIN` env, so `user-package.sh` now reads the pubkey from `outputs/dnstt/server.pub` (fallback `state/keys/dnstt-server.pub.hex`), `admin` detects it server-level (`outputs/dnstt/server.pub`), and the now-unused `dnstt_generate_client_instructions` + its two call sites are removed; **trusttunnel** — the README password comes from `RB_USER_PASSWORD` (fallback now names `trusttunnel.json`), and `client-connect.sh`/`admin` use `.toml`/`.json`. Net −300 lines. Verified with a README render harness (positive: masterdns TOML + gooserelay JSON embedded, dnstt/trusttunnel from env, slipstream section shown, no `instructions.txt` references, no leftover `{{…}}`; negative: absent protocols hide their sections without error) + `shellcheck --severity=error`. Gated by the e2e `test_readme_bundle` + per-protocol checks.
- **Bundles: README.html is the single client guide — dropped 4 redundant instruction `.txt` files.** Each bundle shipped human-readable setup guides (`xhttp.txt`, `xdns.txt`, `wireguard-instructions.txt`, `telegram-proxy-instructions.txt`) that duplicated the per-protocol sections already in `README.html`. They're now removed; the **importable data stays** in its own files (`xhttp-vless.txt`, `xdns-config.json`/`xdns-direct-config.json`, the WireGuard `.conf`s, `telegram-proxy-link.txt`). Before deletion, the template was diffed against each guide — the only content not already present was the XDNS **MTU-tuning tips**, now backfilled into the XDNS section (EN + FA). Two consumers updated: `client-connect.sh` no longer falls back to `xhttp.txt` (the link lives in `xhttp-vless.txt`), and the WG terminal summary drops the stale line. Also, per the same "consistent config paths" cleanup: **WireGuard client configs now carry `MTU = 1280`** on the host `moav user add` path too (the container/lib path already did — host and container WG bundles now match), and `amneziawg_generate_client_config` reads the obfuscation params from the **`awg0.conf` `[Interface]` header** (present on both host and container) instead of `state/keys/amneziawg.env` (container-only) — one config-read path, byte-identical output (the two sources hold identical values, verified against a live server). **Scope:** only the 4 pure-guide files. Five other instruction `.txt` (`slipstream`/`masterdns`/`gooserelay`/`dnstt`/`trusttunnel`) are **consumed as data** — `bundle_readme.py` embeds them into the README, `user-package.sh` parses the dnstt pubkey, `admin/main.py` detects protocols by their presence — so removing those needs a follow-up that first repoints each consumer to the canonical config source. Verified on a live server (removed files absent, kept links/configs present, `xdns` JSON valid, AWG params match the `awg0.conf` header, WG/AWG MTU present) + golden `tests/singbox-links-test.sh` + `shellcheck --severity=error`. Gated by the e2e xhttp/xdns/wireguard/amneziawg + `test_readme_bundle` checks.
- **Provisioning refactor A6 — XHTTP/XDNS client-bundle generation into `lib/xray.sh`.** The host `moav user add` path (`singbox-user-add.sh`) and the container bundle generator (`generate-user.sh`) each carried a near-identical ~195-line copy of the XHTTP + XDNS client-config generation (share link, QR, the `xhttp.txt`/`xdns.txt` guides, the two `xdns-*.json` configs, and the embedded Python that builds the FinalMask `resolvers`). The XHTTP copies were byte-identical; the **XDNS copies had drifted** — the host block lagged the container's `XDNS_METHOD` (txt/aaaa) support and `uuid.env` fallback, and emitted differently-formatted JSON plus three redundant Telegram lines in `xdns.txt`. Both now call `xray_xhttp_link` / `xray_write_xhttp_bundle` / `xray_write_xdns_bundle` (+ the `xray_xdns_finalmask` Python helper) in `lib/xray.sh`, mirroring the `lib/sing-box.sh` share-link builder pattern. The **container form is canonical**, so its output is byte-for-byte unchanged and the host bundle is reconciled up to it (gaining `XDNS_METHOD` + the uuid fallback, losing the redundant lines) — the host↔container de-drift. `generate-user.sh` now sources `lib/xray.sh`; the dead XHTTP copy in the orphan `generate-single-user.sh` is left for A7. Net −194 lines. Verified with a byte-equivalence harness (the pre-refactor container code vs the new lib functions, identical env: all five emitted files — `xhttp-vless.txt`, `xhttp.txt`, `xdns-config.json`, `xdns-direct-config.json`, `xdns.txt` — **byte-identical**, JSON valid) plus the golden `tests/singbox-links-test.sh` and `shellcheck --severity=error`. Gated by the e2e xhttp/xdns + `test_readme_bundle` checks. Stacks on A4 (shares `lib/xray.sh`). See `docs/devdocs/V2-REFACTOR-PLAN.md`.
- **Provisioning refactor A4 — one canonical sing-box/xray server-config mutation (`singbox_add_user` + new `lib/xray.sh`).** Inserting a user's inbound entries into `configs/sing-box/config.json` / `configs/xray/config.json` existed in **five** divergent copies — three different `jq` idioms, three dedup strategies, and three xray-field behaviours — of which two were already **dead code** (`lib/sing-box.sh`'s `singbox_add_user`/`singbox_remove_user`/`singbox_reload`, which also missed AnyTLS + Shadowsocks and had no dedup; and `generate-single-user.sh`'s inline copy). The only correct copy was `sync_server_users` in `lib/sync.sh`: per-inbound-independent idempotency (UUID inbounds dedup by uuid, password inbounds by name — the fix for the SS "invalid request" orphan bug) and a field-adaptive xray insert (`has("clients")` → `clients` else `users`, since Xray v26.5.9 renamed the field). That logic is now the canonical `singbox_add_user <config> <user> <uuid> <pass> <ss_psk>` in `lib/sing-box.sh` and `xray_add_user <config> <uuid> <user>` in a new `lib/xray.sh`; both `sync_server_users` and the host `singbox-user-add.sh` call them (the host previously always wrote xray `settings.users`, silently wrong on a legacy `clients`-field config — now adaptive). The dead lib helpers are removed; `generate-single-user.sh`'s orphan copy is left for A7, which owns collapsing that file. `xray.sh` is sourced by `bootstrap.sh`, the host add path, and the `moav regenerate-users` reconcile shell. Net −80 lines (−168/+88). Verified with the golden `tests/singbox-links-test.sh` (link-gen half untouched) and an isolation harness running the real canonical reconcile against **copies of a live 146-user server's sing-box + xray configs**: the canonical produced **zero changes** against the config the old code built (byte-identical output across every user × inbound), a drop-and-re-add restored the exact inbound membership including the Shadowsocks path, and a second reconcile pass was a no-op (convergent). Gated by the e2e per-protocol reachability checks + `tests/assert-users-reconciled.sh`. See `docs/devdocs/V2-REFACTOR-PLAN.md`.
- **Provisioning refactor A3 — one collision-safe WireGuard/AmneziaWG peer-IP allocator (`net_next_free_octet`).** Peer-IP assignment was implemented four times: the two host paths (`wg-user-add.sh`; the AmneziaWG block inline in `user-add.sh`) scanned the config **and** the running interface for the highest octet and used max+1, while the two `lib/{wireguard,amneziawg}.sh` copies used the peer's `[Peer]`-block **count**+1. The count scheme reused revoked users' addresses: any gap in the peer list handed a still-live IP to a new user. On a real 147-peer server this had already produced **26 duplicate WireGuard octets and 28 duplicate AmneziaWG octets** — up to three users sharing one tunnel IP. All four sites now call a single `net_next_free_octet <config> <prefix> [live_octet …]` in `lib/common.sh`, which merges the config scan with any live-interface octets and returns max+1 (or fails when the /24 is exhausted). `wireguard_add_peer`/`amneziawg_add_peer` drop their `peer_num` argument; `generate-user.sh` no longer computes a peer count; the host loops collapse to the same call with byte-identical output. **Scope:** allocation only — the per-path client-config *rendering* still differs in bundle contents (MTU line, `instructions.txt`/QR, and the AmneziaWG obfuscation-param source: host reads the `awg0.conf` header, the lib reads `state/keys/amneziawg.env`), so folding those bodies is a follow-up. Net +150/−44. Verified with a new `tests/net-alloc-test.sh` unit (9 cases in `ci.yml`: empty/contiguous/gap/dual-stack/live-merge/AWG-prefix/garbage/exhaustion) plus an isolation harness that ran the **real** lib functions against copies of a live server's `wg0.conf`/`awg0.conf` (fresh add = collision-free max+1; the gap case where the old scheme collided on an occupied `.5` now yields `.6`; idempotent re-add reuses the stored IP), and confirmed the host old-loop and new function pick the identical octet on live data. Gated by the e2e wireguard/wstunnel/amneziawg checks. See `docs/devdocs/V2-REFACTOR-PLAN.md`.
- **Provisioning refactor A2 — host DNS-family + Telegram instructions via the shared libs.** The host `user-add.sh` carried its own ~250-line copies of the dnstt / Slipstream / MasterDNS / GooseRelay / telemt client-instruction text (each literally commented "keep in sync with lib/*"), reading keys from `outputs/<proto>/*` while the container path already used the canonical `$STATE_DIR/keys/*`. The host now sources and calls the same `lib/<proto>.sh` `*_generate_client_instructions` the container uses, so host and container bundles can no longer drift; keys come from `$STATE_DIR/keys/*` and GooseRelay's config dir is pointed at the host `configs/gooserelay`. Guards emit a file only when the protocol is enabled and its key/config is present, and each call is `set -e`-safe. Net −219 lines. Verified with a host-context render harness (dnstt/slipstream/masterdns/telemt: files present, keys + server IP rendered, no leftover `KEY_NOT_GENERATED`/`{{}}`) plus the e2e dnstt/slipstream/masterdns/telemt + `test_readme_bundle` gates. Second step of the v2 provisioning unification — see `docs/devdocs/V2-REFACTOR-PLAN.md`.
- **Provisioning refactor A5 — single-source bundle README + subscription (`scripts/lib/bundle-readme.sh` + `bundle_readme.py`).** The ~290-line block that renders each user's client-guide `README.html` from the template and writes `subscription.txt` was duplicated in `user-add.sh` (host) and `generate-user.sh` (container) and had drifted — the two used different `sed` flavors (`-i` vs `-i.bak`), different variable names, and diverging fallbacks. Both are now thin callers of one `render_bundle_readme`, which does **all** substitution in a single Python pass: no `sed` (so no BSD/GNU split), and multiline configs + passwords with shell-special chars (`|`, `&`) are handled natively instead of silently corrupting the guide. `subscription.txt` is now written **unconditionally** (empty when the bundle has no V2Ray-compatible links), fixing the coupling where a bundle could lack the file. Net −576 lines across the two scripts. Verified with a render harness (full/minimal/no-proxy bundles, host + container contexts: no leftover `{{}}`, correct fallbacks, special-char passwords intact, subscription always present) and the e2e `test_readme_bundle` gate. See `docs/devdocs/V2-REFACTOR-PLAN.md`.
- **e2e: 3 named tiers + fix a stale smoke-test path.** The e2e `workflow_dispatch` now takes a single `tier` choice — `default` (domain only), `full` (domain + domainless), `mega` (full + `build --local` + image removal) — replacing the old `full`/`domainless` booleans; a `domainless_only` toggle keeps the Let's-Encrypt-free path. Also fixed `tests/cli-smoke-test.sh`, which still ran `bash site/install.sh` after the installer moved to the repo root — the only failure in the post-cutover e2e (unrelated to bundle generation). (A future tier will drive a real moav-client connection test.)
- **Provisioning refactor A1 — single-source key generation (`scripts/lib/keys.sh`).** The five WireGuard/AmneziaWG client-keypair generators (`user-add.sh`, `wg-user-add.sh`, `generate-single-user.sh`, and the two `lib/{wireguard,amneziawg}.sh` copies) each carried their own tool-selection + CRLF handling — four were patched for the CRLF-key bug, one lib copy was not. They now all call one CRLF-safe `wg_keypair()` (prefers a local `wg`/`awg`, else a running `wireguard`/`amneziawg` container bounded by `timeout -k`, else a throwaway image). No behaviour change — WireGuard/AmneziaWG keys are interchangeable standard Curve25519 keys; verified by the e2e wireguard/amneziawg checks + the share-link golden test. First step of the v2 provisioning unification — see `docs/devdocs/V2-REFACTOR-PLAN.md`.
- **Telegram release notifier** (`.github/workflows/telegram-notify.yml`) — auto-posts to the MoaV Telegram channel when a GitHub Release is published (title + notes excerpt + release/site links), and when an issue is labeled `announce` (title + link — not every issue). Manual `workflow_dispatch` sends a plain test message, or — with a `release_tag` input — fires a **real** notification for any past release (fetched via `gh api`), so the formatting can be tested against a known release. A small `curl` to the Telegram Bot API (no third-party action in the release path); message built + HTML-escaped by `.github/scripts/telegram_format.py`. Needs repo secrets `TELEGRAM_BOT_TOKEN` + `TELEGRAM_CHAT_ID`; sends are skipped cleanly when unset. Release notes render in a monospace code box, and posts are product-labeled (`PRODUCT` env → `MoaV` / `moav-client`) so server and client releases are distinct in the shared channel.

### Changed
- **No-IPv6 servers: proxied traffic now prefers IPv4, silencing "network is unreachable" spam.** On a host without IPv6, clients still hand sing-box AAAA targets (happy-eyeballs), so the `direct` outbound tried to dial IPv6 addresses it can't route — a burst of `network is unreachable` errors and a wasted dial per connection before the client fell back to IPv4. When `SERVER_IPV6` is empty, bootstrap now injects a `resolve` route rule (`strategy: prefer_ipv4`) so sniffed domains re-resolve to IPv4 first. **Only** when there's no server IPv6 — dual-stack servers are untouched — and `prefer_ipv4` still falls back to IPv6, so it can never strand a destination. Validated with `sing-box check` on a fully-rendered config.

- **User docs + website moved to [`moav-site`](https://github.com/MotherofallVPNs/moav-site)** — the end-user documentation (`docs/*.md`), the marketing site (`site/`), `mkdocs.yml`, and the `deploy-site` workflow now live in the `moav-site` repo (served at `https://moav.sh/docs/`); they're removed from the server repo to end the multi-surface doc drift. README/CONTRIBUTING links and the `moav`/`bootstrap` doc hints now point at `moav.sh/docs/…`. The contributor/agent-facing dev docs stay in-repo under `docs/devdocs/`. Runtime files that lived under the moved trees were relocated, not deleted: the client-bundle template `docs/client-guide-template.html` → **`templates/`**, the Grafana/admin branding assets `site/assets/{favicon,logo}` → **`branding/`** (bundle generation and dashboard favicons are unchanged), and the installer `site/install.sh` → repo root **`install.sh`** (its natural source-of-truth home — it clones and versions this repo). The release workflow now attaches `install.sh` as a release asset, and moav-site publishes it at `moav.sh/install.sh` by fetching the latest release at deploy time, so the `curl … | bash` one-liner downloads from the vanity domain (never redirected to a GitHub host that may be blocked in censored networks). The old **`cloud-init.sh` one-click deploy path was dropped** — it duplicated install.sh's prereq/Docker/clone logic (and had already drifted: no low-RAM swapfile guard) while never doing the real config, which always required an interactive SSH session anyway; the deploy-provider flow is now just "create the VPS, SSH in, run the install one-liner." The protocol-roster gate (`gen-protocol-docs.py`) now drift-checks the server README only; the generated overview table lives on the site.

### Fixed
- **TrustTunnel client configs were unparseable on IPv6-capable servers.** `trusttunnel.toml` set `has_ipv6` from `${SERVER_IPV6:+true}${SERVER_IPV6:-false}`, which reads like a ternary but is not one: when `SERVER_IPV6` is set, `:+` yields `true` **and** `:-` yields the address, so the file contained `has_ipv6 = true2001:db8::1` — invalid TOML that the client rejects outright (`TOMLDecodeError`), meaning TrustTunnel simply could not be configured from a MoaV bundle on any dual-stack server. It rendered correctly (`false`) only on IPv4-only hosts, which is why it went unnoticed — including by the e2e, whose TrustTunnel check greps individual fields with `sed`/`grep` and therefore "succeeds" on a syntactically broken file, on a runner that has no IPv6. Now computed as a real boolean. The **host** path had the mirror-image bug: it hardcoded `has_ipv6 = false`, so a user provisioned by `moav user add` never got IPv6 even on a dual-stack server. Both paths now share one renderer (see A7c below), and the e2e TrustTunnel check gained a real TOML **parse** (via `tomllib`) plus a bare-boolean assertion over `has_ipv6`/`killswitch_enabled`/`post_quantum_group_enabled`/`skip_verification`/`anti_dpi`, so this class fails the suite instead of shipping (verified: the guard rejects the old malformed value and accepts the fixed one).
- **`moav user add --package` shipped users a broken client guide.** The zip's `README.html` went out with **~26 raw `{{PLACEHOLDER}}` markers** — including the entire Shadowsocks, XHTTP, AmneziaWG, Telegram-MTProxy, XDNS, CDN, MasterDNS, GooseRelay and Slipstream config blocks — so anyone handed a packaged bundle saw literal `{{CONFIG_SHADOWSOCKS}}` where their connection details belonged. Cause: `scripts/user-package.sh` still carried a **pre-A5 `sed -i.bak`/`awk` renderer** of its own that substituted only 19 of the template's 45 placeholders, and it *overwrote* the correct guide — its file-copy loop (`*.txt *.conf *.yaml *.json`) never copied the `README.html` that `render_bundle_readme` had already rendered correctly into the bundle, then it wrote its own broken render to the same path. This is the exact bug class the A5 single-source README refactor retired; it survived because A5 unified the two provisioning entry points and this third renderer sat behind `--package`. The packager now **copies the bundle's finished artifacts and renders nothing** (and fails loudly if `README.html` is missing rather than shipping a guide-less zip). As a bonus the zip now also carries the **QR images** and the `.pem`/`.toml`/`.gs` files, which the old `.txt/.conf/.yaml/.json` filter silently dropped. Net −273 lines, including the last `sed -i.bak` render path and `qr_to_base64` copy in the tree. **The `--package` path had no test coverage at all** — which is why this shipped — so `tests/cli-smoke-test.sh` now runs `moav user add --package` and asserts the **zip's** guide contains zero unsubstituted placeholders (verified to pass on a good zip and fail on a placeholder-bearing one). Before/after measured on a rendered bundle: 26 placeholders + guide overwritten → 0 placeholders + guide byte-identical to the bundle's.
- **`--package` silently produced no archive on hosts without `zip`.** Found by the new smoke assertion above, on the first run: `zip` is **not** an install prerequisite (`check_prerequisites` covers docker/qrencode, not zip) and `scripts/user-package.sh` never checked for it — while `moav user package` and `moav user base64` both do. Because `user-add.sh` invokes the packager inside an `if`, the non-zero exit was absorbed and `moav user add --package` reported success for a user who got no zip; the success line even named a file (`<user>.zip`) that this script never creates (it writes `<user>-configs.zip`). The packager now checks `zip` up front and fails with install instructions per platform, the success message names the real path, and the failure message notes the user itself was still created. (`moav user add --package` deliberately still exits 0 when only the archive fails — the account and its bundle are complete; the missing extra is reported loudly rather than fatally.) The **e2e preflight now installs the tooling the suite itself needs** (`zip`, `unzip`, `qrencode`) and hard-fails if it cannot, so a missing tool can never become a silently skipped test; the packaged-guide assertion therefore never skips, and when the archive is absent it re-runs the packager inline to surface the reason (the `--package` call sits inside an `if`, so its failure is otherwise invisible).
- **Bootstrap no longer aborts mid-reconcile on servers with SS-less users.** `sync_server_users` is sourced into `bootstrap.sh`, which runs under `set -euo pipefail`. Its per-user parse `ss=$(sed … shadowsocks.env …)` exited non-zero for any user without a `shadowsocks.env` (common on older/large deployments) — `pipefail` turned that into a fatal `set -e` abort, and the `2>/dev/null` hid it, so bootstrap failed with no real error right after "sing-box configuration written" (reproduced on a 145-user server). `moav regenerate-users` was unaffected because it runs the reconcile in a shell without `set -e` — which is why it kept working. Every per-user field parse is now guarded (`|| true` / file-exists check), so a missing file or empty field is a skip, never fatal.
- **Bootstrap reconcile now heals a stale user-state volume — completes the 1.9.1 fix.** The 1.9.1 reconcile read the Docker state volume (`/state`), but `moav user add` writes to the host state dir (`/host-state`); bootstrap's import loop *skips* volume dirs that already exist, so a stale/partial dir (e.g. an aborted run's user missing `credentials.env`) was never repaired and the reconcile skipped that user — leaving `moav update`/`moav bootstrap` still emitting `unknown UUID` for them even on 1.9.1. Bootstrap now force-mirrors host state → volume immediately before the reconcile (as `moav regenerate-users` already did), so host state is authoritative and every user is re-inserted. (`moav regenerate-users` remains the manual heal for an already-running server.)
- **Reconcile now repairs every protocol inbound independently, not just the UUID ones.** `sync_server_users` gated *all* sing-box inserts on `grep -q "$uuid"` — but Shadowsocks/Trojan/AnyTLS/Hysteria2 entries carry only a password, not the UUID. So once Reality re-added a user's UUID, that guard treated the user as fully present and skipped repairing the password inbounds — leaving them in Reality but **missing from Shadowsocks** (client saw `shadowsocks: invalid request`), and likewise Trojan/AnyTLS/Hysteria2. Each insert is now independently idempotent (UUID inbounds dedup by uuid, password inbounds by name), and the xray insert is per-inbound idempotent too. The e2e suite now force-re-bootstraps after `moav user add` and asserts every user is present in **every** enabled inbound (`tests/assert-users-reconciled.sh`).

## [1.9.1] - 2026-07-14

### Fixed
- **`moav update` / re-bootstrap silently orphaned every non-initial user's proxy access.** Bootstrap regenerates the sing-box + xray configs from templates (`envsubst`), which drops the per-user entries `moav user add` inserts incrementally — and the re-add loop never re-inserted them into those proxy configs. So after an update, every user created via `moav user add` failed with `unknown UUID` on Reality/Trojan/AnyTLS/Hysteria2/CDN/XHTTP (the TLS handshake succeeded, then auth rejected them). New `scripts/lib/sync.sh` `sync_server_users` re-inserts **every** user from state into the sing-box + xray configs using their **stored** credentials — idempotent, so already-distributed bundles keep working (no fresh UUIDs) — and it now runs automatically at the end of bootstrap and from `moav regenerate-users` (which also reloads the proxies). Also detects the xray `settings.clients` vs `settings.users` field so it matches whatever the running config uses. **If you're already affected:** `moav regenerate-users` reconciles the running server.
- **`moav test`'s `readme` check false-failed on CDN** — it grepped the rendered README for a "…not configured" sentinel to detect an unfilled section, but the template's CDN QR fallback contains the literal static text `or CDN not configured`, so an enabled-and-filled CDN section still matched (the first post-1.9.0 domain e2e reported `readme: fail` with every protocol passing). The check now positively asserts each enabled protocol's actual **share link** is present in the README instead — immune to static sentinel text, and it still catches the unfilled-placeholder class.

## [1.9.0] - 2026-07-14

### Changed
- **Repository moved to the `MotherofallVPNs` org** — `shayanb/MoaV` is now [`MotherofallVPNs/moav`](https://github.com/MotherofallVPNs/moav), joining `moav-client` and `moav-site` under one org. GitHub 301-redirects the old paths (clones, issues, PRs, releases) so existing installs and links keep working. Swept the hardcoded `shayanb/MoaV` references across the repo (install one-liner `REPO_URL`, README badges, docs, issue templates, CHANGELOG links, the `dns-router` Go module path) to the new home; the personal GitHub Sponsors link is intentionally unchanged.

### Added
- **`moav uninstall` non-interactive flags** — `--yes`/`-y` skips the confirmation prompts, and `--remove-images` also deletes the Docker images (otherwise `--yes` keeps the image cache). Makes uninstall scriptable for automation/CI; interactive behavior is unchanged when no flag is given.
- **`moav bootstrap --yes`** — skips the confirmation prompts, including the "already bootstrapped, re-run?" one. Re-bootstrap is already idempotent (keeps keys/users, regenerates configs), but without a TTY the prompt defaulted to *no* and silently cancelled — so bootstrap was unscriptable. Makes it usable from automation/CI; interactive behavior is unchanged.
- **`moav user base64 <user>`** — emits base64 of a **text-only** bundle (the config files + `subscription.txt`; excludes the QR PNGs and `README.html`, which are the bulk). Paste it into the `moav-client` e2e's `bundle_b64` dispatch input to validate a deployed server against the current client, or use it for a quick client import (`moav user base64 alice | pbcopy`).
- **Single-source protocol roster** (`data/protocols.json` + `scripts/gen-protocol-docs.py`) — the protocol list had drifted across 6+ surfaces (README, `docs/protocols.md`, `site/index.html` meta/JSON-LD, `site/llms.txt`), most visibly AnyTLS and Shadowsocks-2022 missing from some. There is now one canonical roster: the `docs/protocols.md` overview table is **generated** from it (marker-delimited, idempotent), and `site/index.html` + `README.md` + `site/llms.txt` are **drift-checked** against it — `gen-protocol-docs.py --check` fails if any protocol is missing from a surface (run in CI). Fixed the current drift: added the missing **AnyTLS** to the site's meta/OG/JSON-LD/keywords strings and named **wstunnel** in `llms.txt`.
- **CI pipeline** (`.github/workflows/ci.yml`) — runs on every PR to `dev`/`main`: `shellcheck --severity=error` across all 54 shell scripts, `bash -n` parse checks, `go vet` + `go test -race` for `dns-router`, `docker compose config` validation, the share-link golden test, and the protocol-roster drift gate. First automated regression gate for the repo (previously only release/site-deploy workflows existed). Fixed the one error-severity shellcheck finding it surfaced — an unquoted array expansion (`SC2068`) in `moav.sh`'s build path that could re-split service names.
- **Manual/per-release end-to-end test** (`.github/workflows/e2e.yml`) — stands up the full Compose stack on a **self-hosted runner** (a test VPS with a real test domain), provisions a user, and runs `moav test` (`client-test.sh`) against the live server across every enabled protocol, plus the CLI smoke test. Triggered manually (`workflow_dispatch`) and on published releases (nightly is available but disabled by default). Inputs: `verbose`, `full` (see below), and **`domainless`** — a domain-less run that skips Let's Encrypt entirely, so it validates the IP-only protocols and the client-image build without touching the LE rate limit (and needs no test domain). Standard domain runs reuse the `moav_certs` volume across runs (issue once, reuse — LE allows only 5 certs/week per domain); domainless/full runs start from a clean slate. Not on the per-PR path because it builds ~25 images and needs TLS certs. Setup + manual-run instructions in `docs/devdocs/E2E-TESTING.md`.

### Testing
- **`moav test` now covers Shadowsocks-2022 and XDNS** — the two protocols that are **on by default** but previously had no connectivity test. `test_ss` decodes the bundle's `ss://` SIP002 URI (base64url `method:server_psk:user_psk`) and drives a sing-box shadowsocks outbound over a local SOCKS port; `test_xdns` runs the bundle's own Xray client config (`xdns-direct-config.json`, falling back to the via-DNS config) and checks its SOCKS inbound, with a longer timeout and warn-on-failure since DNS tunnels are slow. Both appear in the human + JSON result summaries.
- **`moav test` now covers the remaining protocols** — `test_cdn` drives a real sing-box VLESS+WebSocket outbound through the Cloudflare-fronted endpoint (warn-on-fail, since it depends on the operator's Cloudflare proxied-record + Origin-Rule + SSL setup); `test_wstunnel` validates the WireGuard-over-wstunnel config and verifies the tunnel port actually speaks `wss://` TLS (the 1.9.0 hardening); `test_telemt` was upgraded from a bare `nc -z` to a **Fake-TLS handshake probe** (it decodes the fronted domain from the `tg://` secret and confirms telemt answers a TLS hello, not just an open socket). `test_masterdns` and `test_gooserelay` `skip` honestly with what to check manually — MasterDNS has no standalone client in the harness (MahsaNG v16), and GooseRelay needs a user-deployed Google Apps Script forwarder to reach its exit. Also fixed a latent gap: **`xhttp` was being tested but omitted from the result summaries** — it (and `cdn`/`wstunnel`/`masterdns`/`gooserelay`) now appear in both the human and JSON output. This completes the protocol-test matrix; the e2e runner validates it end-to-end.
- **`moav` CLI smoke test** (`tests/cli-smoke-test.sh`) — beyond the protocol tunnels, this exercises the *tool itself* against the live stack: `help`/`version`/`status`/`users`/`profiles`/`cert status`/`logs`/`check`/`doctor`/`net status`/`conduit-offsets status`, a `user add` → `revoke` lifecycle plus `user add --batch`, `admin password` (non-interactive), `restart`, an `export` → `import` round-trip, `update --help`, `donate status` (display only — never actually donates), `install.sh --help`, and a non-interactive TUI-menu launch — each with a hang-guard timeout, asserting read/report commands exit clean and diagnostics don't crash. Wired into the e2e workflow so a broken CLI command fails the run.
- **e2e FULL mode** — a `full` workflow input that, on top of the standard domain-mode run, also runs the **domainless-mode** lifecycle (reconfigure without a domain, bootstrap → start → provision → test the domainless protocols), `moav build --local` (monitoring images from source), and exercises the **image-removal** path of `moav uninstall`. The standard (default) run stays fast; FULL is opt-in for release/thorough validation.
- **`moav test` now validates the generated bundle `README.html`** — a `test_readme_bundle` check asserts the client guide is fully rendered: no template placeholder (`{{TOKEN}}`) survives substitution, and no protocol whose config file is present in the bundle (i.e. enabled) still shows its "…not enabled/available" sentinel. This catches template↔generator drift — a new `{{CONFIG_X}}` wired into one generation path but not the other (exactly the Shadowsocks/XHTTP gap fixed above) — that connectivity tests can't see. Appears in the human + JSON summaries under `readme` and fails the e2e run.

### Internal
- **Consolidated the test scripts into `tests/`** — `client-test.sh` (protocol harness), `cli-smoke-test.sh` (CLI smoke), and the share-link golden test (`tests/singbox-links-test.sh`) now live in one `tests/` directory with a README describing the three layers, instead of scattered across `scripts/` + `scripts/lib/`. Updated the references (`Dockerfile.client` COPY, `ci.yml`/`e2e.yml`, CONTRIBUTING, docs). Go unit tests stay next to their package (`dns-router/main_test.go`) per Go convention. No behavior change.
- **Deduplicated sing-box share-link construction into `lib/sing-box.sh`** — the Reality/Trojan/AnyTLS/Hysteria2/CDN/Shadowsocks-2022 link templates (plus their IPv6 variants, and the SS SIP002 `base64url(method:server_psk:user_psk)` userinfo encoding) were built identically in two places, `scripts/singbox-user-add.sh` (host add-user path) and `scripts/generate-user.sh` (bundle generator), and had to be kept in sync by hand. They're now single-source builder functions (`singbox_reality_link`, `singbox_trojan_link`, `singbox_anytls_link`, `singbox_hysteria2_link`, `singbox_cdn_link`, `singbox_ss_userinfo`, `singbox_ss_link`) that both scripts call. A pure-function golden test (`tests/singbox-links-test.sh`, 12 cases) locks the exact output, so the extraction is provably byte-identical — no change to any generated link. First step of the v2 provisioning-code consolidation (the server-config `jq` mutations and the `generate-single-user.sh` merge follow next).

### Documentation
- **`CONTRIBUTING.md`** — top-level contributor entry point: dev setup, the PRs-target-`dev` rule, comment/CHANGELOG/test-domain conventions, the local CI commands (shellcheck, go test, the share-link golden test, the roster drift gate), how the single-source protocol roster works, and how to add a protocol. Cross-links the devdocs checklists.
- **v2 docs & compatibility sweep** — reconciled the docs with the shipped 1.8.5 feature set: added a Certificates section to `docs/CLI.md` (`moav cert status/renew/install/uninstall`, `CERT_AUTORENEW`); added the missing **Shadowsocks-2022** section + overview-table row and an **`XDNS_METHOD`** (txt/aaaa) row to `docs/protocols.md`, and updated the wstunnel entry to describe `wss://` + the path secret; added **AnyTLS** to `docs/architecture.md` (plus a new Security & isolation / Service lifecycle section) and to the human-visible/structured surfaces of `site/index.html`, and fixed a stale "version 1.8.2" string there; documented the admin empty-password **fail-closed (503)** behavior in `docs/OPSEC.md`; refreshed `site/llms.txt`

### Changed
- **wstunnel now wraps WireGuard in real TLS (`wss://`) instead of plain `ws://`** — the Let's Encrypt cert was already mounted into the container but unused, so the WebSocket upgrade travelled in cleartext and was trivially DPI-fingerprintable (defeating the whole point of tunnelling WireGuard through "HTTPS"). The entrypoint now serves `wss://` using that cert when `DOMAIN` is set (runs as root to read the root-owned cert, copies it to a tmpfs, then drops to the unprivileged `moav` user via `setpriv` — same pattern sing-box uses), and falls back to plain `ws://` only in domainless mode. Additionally, a per-install **HTTP-upgrade path secret** (`state/keys/wstunnel-path.secret`, generated at bootstrap) is enforced server-side (`--restrict-http-upgrade-path-prefix`) and emitted in every client bundle (`--http-upgrade-path-prefix`), so a scanner probing `:8080` can't complete the upgrade without knowing the path. Generated client commands (bundle instructions + HTML guide, which previously showed an incorrect `wss://` command with the wrong forwarding target) now come from a single shared helper. `moav cert renew` restarts wstunnel alongside the other cert consumers. **Existing installs:** re-run `moav bootstrap` (or `moav update` then restart wstunnel) to generate the secret and pick up `wss://`; until then it degrades gracefully to the previous `ws://` behavior. Requires rebuilding the wstunnel image (`moav build wstunnel`)

### Added
- **XDNS record-mode selector `XDNS_METHOD` (`txt` default, `aaaa` opt-in)** — Xray's finalmask XDNS client can tunnel over AAAA records instead of TXT (upstream [#6123](https://github.com/XTLS/Xray-core/pull/6123)), which is meaningfully higher-throughput per query. Generated client bundles stay on `txt` for the widest client compatibility; set `XDNS_METHOD=aaaa` to emit `x.<domain>:aaaa+udp://…` resolvers. Requires an Xray client core ≥ v26.6.1 (Happ / Xray CLI); server side needs nothing
- **Opt-in telemt anti-DPI knobs** — `TELEMT_CLIENT_MSS` / `TELEMT_CLIENT_MSS_BULK` expose telemt's handshake-MSS clamping (telemt ≥ 3.4.15/3.4.19): fragmenting the MTPROTO handshake defeats MSS-based DPI fingerprinting (e.g. Iran's TSPU), while the `_BULK` value restores MSS for bulk data so throughput isn't tanked. Both default empty (off) — this is a targeted counter to MSS-fingerprinting networks, not a universal default, and upstream ships it off. `TELEMT_CONFIG_STRICT` (default false) makes telemt fail fast on an unknown/typo'd generated key instead of silently ignoring it. Stale upstream doc links in the generated config's comments were refreshed
- **`MASTERDNS_PUBLIC_SUBDOMAIN` — optional alternate MasterDNS subdomain for client bundles** (PR [#112](https://github.com/MotherofallVPNs/moav/pull/112), thanks @vibecodegits) — lets operators hand out a different delegation label than the server's base one (useful when the base label is burned or for staged rotation); the server accepts both, the zone-file generator emits both NS records, and `moav doctor dns` now checks both delegations when the public alias is set

### Fixed
- **`moav user add` could hang at "Adding to AmneziaWG…", and generated a broken AmneziaWG key when it didn't.** Two bugs: (1) `compose_timeout` ran `timeout N` **without `-k`**, so if `docker compose exec` wedged against a stuck container and ignored the SIGTERM, the deadline never fired and `user add` hung until Ctrl-C — now `timeout -k 5` force-kills it. (2) The amneziawg container's `awg genkey` emits **CRLF**, and `$()` strips only the trailing `\n`; the leftover `\r` made the key 45 chars, so `awg pubkey` rejected it (`Key is not the correct length or format`) and the peer was written with a **broken public key** (AmneziaWG then silently failed for that user). All container/host `wg`/`awg` key generation + Reality pubkey derivation (`user-add.sh`, `wg-user-add.sh`, `singbox-user-add.sh`, `generate-single-user.sh`) now strip `\r`. **Existing users** created before this fix have an invalid AmneziaWG key — regenerate them (`moav user revoke NAME` + `moav user add NAME`, or `moav regenerate-users`).
- **Bootstrap-generated bundles left raw `{{…}}` placeholders in the Shadowsocks + XHTTP sections of `README.html`** — the two paths that fill the bundle guide had drifted: `user-add.sh` (`moav user add`) substituted the `{{CONFIG_SHADOWSOCKS}}` / `{{CONFIG_XHTTP}}` / `{{QR_*}}` / `{{PORT_SS}}` placeholders, but `generate-user.sh` (the `moav bootstrap` / `INITIAL_USERS` path) never did — even though it generates the `shadowsocks.txt` / `xhttp-vless.txt` configs + QR codes. So the very first users created at install time got a guide showing literal `{{CONFIG_SHADOWSOCKS}}` for two **on-by-default** protocols. `generate-user.sh` now substitutes the same placeholders; a new bundle-integrity test guards against this class of regression (see Testing).
- **`moav export` failed for a non-root operator** — the state/conduit/cert data is staged into the backup by root containers (so it's root-owned), and the final host-side `tar` (run without `sudo`) then couldn't read `state/keys/*.key` or the conduit datastore (`Permission denied`), aborting the export. It now hands the staged copy back to the invoking user (via a root container) before archiving. A second, separately-triggered failure is also fixed: the post-archive contents listing (`tar -tzf … | head`) took a `SIGPIPE` once a backup had >30 entries — any real deployment — which under `set -o pipefail` failed the whole command; the broken pipe is now tolerated.
- **The `moav-client` image couldn't run `sing-box` at all** — the prebuilt sing-box release is glibc-dynamic (interpreter `/lib64/ld-linux-x86-64.so.2`), but the client image is Alpine/musl, so every sing-box-based protocol test failed `cannot execute: required file not found`. The image now installs real glibc alongside musl (each binary uses its own loader, so the Alpine-musl tools like amneziawg-tools keep working) and creates the loader symlink the binaries name. Affects `moav test` and `moav client connect`.
- **`moav test` reused a stale client image** — it only (re)built `moav-client` when the image was missing, so after a `moav update` bumped a pinned client version (sing-box/xray/wstunnel), `moav test` kept testing the *old* client. It now always builds (Docker's layer cache keeps it cheap when nothing changed).
- **`moav test --json` emitted truncated JSON** — `client-test.sh` runs under `set -euo pipefail` and counted results with `((count++))`, which returns exit 1 when a counter goes 0→1 (bash 4/5), killing the script before it finished printing the JSON. Any run with at least one result tripped it. Uses arithmetic that always succeeds now.
- **Bootstrap could silently blank the Reality `short_id`, breaking every Reality/XHTTP client after an `update` + `bootstrap`.** The sing-box/xray config templates interpolate `${REALITY_SHORT_ID}`, and docker-compose injects `REALITY_SHORT_ID=${REALITY_SHORT_ID:-}` from `.env` into the bootstrap container — but the short_id's source of truth is the **state** (`state/keys/reality.env`), not `.env`. So if `.env`'s `REALITY_SHORT_ID` is empty (it ships empty in `.env.example`, and an update can reset it), that empty value **shadowed the real one at render time**, producing `short_id: [""]`. The server then rejected every client (which sends the real `sid`) with `REALITY: processed invalid connection` (clients saw `received real certificate`) — even though keys, bundles, and services were all intact and unchanged. Both render blocks now **re-source `state/keys/reality.env` immediately before `envsubst`** so the authoritative state value always wins. (The private key was never affected — it isn't passed through `.env`.) **Recovery without updating:** put the real `REALITY_SHORT_ID` (from `state/keys/reality.env`) into `.env`, `rm configs/{sing-box,xray}/config.json`, `moav bootstrap --yes`, `moav restart sing-box xray` — existing user bundles keep working, nothing to re-issue.
- **`moav build` / `moav update` could fail on `Dockerfile.gooserelay` (and `Dockerfile.clash-exporter`) when `proxy.golang.org` TLS-handshake-timed-out** — those two Go builders were missing the `GOPROXY` pipe-fallback (`proxy.golang.org|goproxy.cn|direct`) that xray/dns-router/dnstt/snowflake already had, so a transient failure reaching Google's module CDN aborted the whole build with `net/http: TLS handshake timeout` instead of falling through to the mirror. Reported hitting this on a 1.7.x → 1.8.5 upgrade. The fallback is now baked into both Dockerfiles' `ARG GOPROXY` default (works even if compose doesn't pass it) and the gooserelay compose build block forwards the operator's `.env` `GOPROXY`/`GOSUMDB` overrides
- **DNS tunnel user-bundle drift + dns-router hardening** (PR [#112](https://github.com/MotherofallVPNs/moav/pull/112), thanks @vibecodegits) — dns-router now parses the full DNS question (type/class), answers authoritative NS/SOA at route apexes (some resolvers refuse to follow delegations without them), derives the default NS from the root `DOMAIN`, and derives the SOA serial from `VERSION`; table-driven Go tests added (golden-byte NS/SOA responses, malformed-packet handling). dnstt key provisioning now hard-fails instead of falling back to a world-readable key file. `moav.sh`'s port-53 conflict check no longer flags MoaV's own dns-router listener. Doctor's Reality TCP probe gained nc/curl/bash fallbacks (the `/dev/tcp` probe always failed under `sh`). All `docker compose` calls in `user-add.sh` are timeout-bounded so a wedged Docker daemon can't hang user creation. User revoke now finds users that exist only in Xray/TrustTunnel/telemt inbounds, not just sing-box
## [1.8.6] - 2026-07-13

### Upgrading
- After updating, run **`moav cert install`** if `moav doctor` reports *"Cert auto-renewal is NOT scheduled"* — the auto-renewal shipped in 1.8.5 but has to be installed once (it sets up the systemd timer / cron.d job). Without it a valid cert silently expires at ~90 days and the TLS protocols (Trojan/Hysteria2/AnyTLS/CDN) go down. `moav cert status` shows the current expiry.

### Fixed
- **Reality/XHTTP could break for every client after an `update` + `bootstrap` (silent short_id blanking).** The sing-box/xray config templates interpolate `${REALITY_SHORT_ID}`, and docker-compose passes `REALITY_SHORT_ID=${REALITY_SHORT_ID:-}` from `.env` into the bootstrap container — but the short_id's source of truth is the **state** (`state/keys/reality.env`), not `.env`. `.env.example` ships `REALITY_SHORT_ID=` empty, and an update can reset it, so that empty value **shadowed the real one at render time** and produced `short_id: [""]`. The server then rejected every client (which sends the real `sid`) with `REALITY: processed invalid connection` (clients saw `received real certificate`) — while keys, bundles, services, and certs were all intact and *unchanged*, making it baffling to diagnose. The private key was never affected (it isn't passed through `.env`). Both render blocks now **re-source `state/keys/reality.env` immediately before `envsubst`**, so the authoritative state value always wins. **If you're already hit** (without updating): put the real `REALITY_SHORT_ID` (from `state/keys/reality.env`) into `.env`, `rm configs/{sing-box,xray}/config.json`, `moav bootstrap --yes`, `moav restart sing-box xray` — existing user bundles keep working, nothing to re-issue.

## [1.8.5] - 2026-07-11

### Fixed
- **TLS certificates expired after 90 days because nothing ever renewed them** — two stacked bugs: (1) `scripts/cert-renew.sh` was never scheduled (its cron line was only a comment; no installer, `moav.sh`, or docs step created the job), and (2) the script itself couldn't have worked anyway — the compose `certbot` service overrides `entrypoint: /bin/sh` for one-shot issuance, so `docker compose run --rm certbot renew` executed `/bin/sh renew` instead of certbot (the manual command in TROUBLESHOOTING.md had the same flaw). Fixes: `cert-renew.sh` now forces `--entrypoint certbot`, skips cleanly in domainless mode, and restarts the cert-consuming services (sing-box, trusttunnel, admin, grafana, grafana-proxy — they copy certs at container start, so reload isn't enough) only when the cert actually changed. New `moav cert {status,renew,install,uninstall}` command manages a daily systemd timer (`moav-cert-renew.timer`, cron.d fallback for non-systemd hosts), and `moav start` auto-installs it once when `DOMAIN` is set (opt out: `CERT_AUTORENEW=false`). Existing domain deployments pick this up on the next `moav update` + `moav start` — or immediately via `moav cert install`; if the cert already expired, `moav cert renew` recovers it in place

### Security
- **Admin dashboard now refuses to authenticate any request if `ADMIN_PASSWORD` is empty, unset, or one of the known-insecure defaults** (issue [#126](https://github.com/MotherofallVPNs/moav/issues/126), thanks @raminrez) — not a regression in 1.8.4 (the auth code path has been unchanged since 2026-01-25), but the report surfaced a real defense-in-depth gap: `secrets.compare_digest("", "")` returns `True`, so if `ADMIN_PASSWORD` ever ended up empty (manually edited `.env`, container started before bootstrap completed, etc.) an attacker sending `Authorization: Basic Og==` (base64 of `:`) would bypass auth. `verify_auth` now fails closed with HTTP 503 and a remediation message naming the `.env` key when `ADMIN_PASSWORD` is `""`, `"admin"`, or `"change_me_to_something_secure"`. The most likely cause behind the original report was browser-cached HTTP Basic auth credentials from a previous install — but the empty-password edge case is genuinely exploitable and now closed regardless of whether the reporter's specific install had it

### Changed
- **Monitoring-stack opt-in default is now RAM-aware** — both confirm prompts (first-time + re-enable) default to `N` on hosts with `<2 GB` RAM, `Y` otherwise. Matches the doctor's existing "<2 GB + monitoring = hang risk" warning and the build-concurrency tier model. Operators on 2 GB+ hosts see no change; operators on small VPSes no longer get a default-yes monitoring stack competing for memory with the proxy containers
- **Hysteria2 inbound now sets `ignore_client_bandwidth: true`** (PR [#131](https://github.com/MotherofallVPNs/moav/pull/131)) — with `up_mbps`/`down_mbps` left unset the server uses BBR; this flag keeps clients on BBR too, preventing a client-advertised bandwidth from switching the link to Brutal congestion control and saturating a low-RAM VPS. Note: this is Hysteria2's own QUIC-layer BBR inside sing-box, unrelated to the kernel `tcp_bbr` module — no host dependency.
- **Component bumps: wstunnel 10.5.5 → 10.6.1, telemt 3.4.11 → 3.4.23, Xray-core v26.5.9 → v26.6.27** — each upstream diff reviewed against MoaV's exact configs/CLI/API usage before bumping; no config changes required. Headline reasons: **wstunnel 10.6.1** fixes a process-abort panic (erebe/wstunnel#523) triggerable by a single malformed probe against our public plain-`ws://` port 8080 — every crash dropped all active WireGuard-over-wstunnel sessions and only `restart: unless-stopped` was papering over it (10.6.0 still has the bug; 10.6.1 is the floor). **telemt 3.4.23** brings the 3.4.13–3.4.18 Fake-TLS realism fixes (ServerHello cipher/extension fidelity, ALPN no longer a plaintext marker, synthetic key shares) that directly harden our `tls_emulation = true` mode with zero config change; config keys, `healthcheck --mode liveness`, and all 8 exporter REST endpoints verified unchanged. **Xray v26.6.27** ignores spoofed `X-Forwarded-For` on XHTTP inbounds unless explicitly trusted (XTLS/Xray-core#6309 — closes an IP-spoofing vector for stats/routing), fixes a finalmask UDP buffer/ordering bug that affects XDNS reliability (#6331), and adds XDNS A/AAAA record modes (#6123, client-side opt-in — our generated links stay on TXT for client compatibility). Existing installs: `moav update` maps the `.env` version changes to the matching image rebuilds

### Added
- **AnyTLS protocol (opt-in)** (PR [#132](https://github.com/MotherofallVPNs/moav/pull/132), thanks @ibeezhan) — sing-box-native protocol that defeats TLS-in-TLS fingerprinting for higher stealth than Trojan. Mirrors the Trojan path end-to-end: reuses the existing sing-box container and the Trojan TLS certificate/domain (no new image), listens on TCP `8445` (`PORT_ANYTLS`), off by default (`ENABLE_ANYTLS=false`) because client support is narrower (Hiddify, sing-box SFA/SFI, NekoBox, mihomo, Shadowrocket 2.2.65+). Full provisioning wired: per-user `anytls.txt` + `anytls://` URI + QR + sing-box client JSON in bundles, revoke, client-connect/client-test coverage, EN/FA docs
- **`net.ipv4.tcp_max_syn_backlog = 8192` in the network-tuning bundle** — Linux default is 1024 (128 on small hosts), which drops SYNs under coordinated reconnect bursts (post-censorship-blip waves) or Reality probe floods. Adding it to `/etc/sysctl.d/99-moav-net.conf` and to the installer's first-time bundle. Picked up on next `moav net apply`
- **`moav net apply` prints a verification summary after applying** — calls `nt_status` at the end so the operator sees `✓ bbr active ✓ fq active ✓ rmem_max=32 MiB ...` immediately instead of having to run a second command to confirm the sysctl reload worked
- **`moav doctor net` extended with packet-drop / PMTU / CGNAT / MTU checks** — reads `/proc/net/snmp` + `/proc/net/netstat` for TCP `ListenDrops` + `ListenOverflows` (SYN queue overflow → recommends raising `somaxconn`/`tcp_max_syn_backlog`) and UDP `RcvbufErrors` + `SndbufErrors` (Hysteria2/WireGuard buffer overflow → recommends raising `{r,w}mem_max`). Verifies `tcp_mtu_probing` is on (silent PMTU black-hole recovery). Detects CGNAT (100.64/10 on the default route — hard failure for inbound proxy traffic) and RFC1918 (NAT — warns with the `SERVER_IP` from `.env` for forwarding context). Prints egress + WireGuard MTU with the WG-1420 / Hysteria-1450-1472 recommendations. When the sysctl bundle isn't applied (or kernel doesn't support BBR), the extended checks skip silently rather than fail-flagging a fresh install

## [1.8.4] - 2026-06-05

### Added
- **BBR + kernel network tuning behind an install-time prompt** (task #38) — real-world Portugal→Vilnius test on a Time4VPS box showed BBR ~3× single-flow TCP throughput vs the Linux default (CUBIC 5.45 → BBR 14.8 Mbps), and dramatically faster recovery from packet loss (CUBIC stuck at 2 Mbps for seconds, BBR jumped to 43 Mbps in the next second). UDP buffer bumps also help Hysteria2 and WireGuard at high throughput (quic-go needs ≥7.5 MiB). New `site/install.sh` `maybe_offer_net_tuning()` step asks once during first install, applies on yes (default), skips silently on kernels <4.9 / OpenVZ guests / already-applied installs. Writes to a single dedicated file `/etc/sysctl.d/99-moav-net.conf` so revert is clean (`moav net revert` removes that file and reloads sysctl). Buffer max is auto-capped at 16 MiB on hosts with <2 GB RAM, 32 MiB otherwise. Deliberately excludes `tcp_fastopen` (hostile in censored networks — China Mobile firewalls and ~5% of paths drop SYN+data, so TFO server-side *adds* latency for the exact users this project targets). New `moav net {status,apply,revert}` subcommand and `moav doctor net` check for ongoing visibility. Full per-knob rationale + sources in `docs/OPSEC.md` → "Network tuning"

### Fixed
- **VLESS Reality on `:443` returned RST/0-bytes for every TLS hello when `REALITY_TARGET` host wasn't a real public hostname** (issue [#115](https://github.com/MotherofallVPNs/moav/issues/115), thanks @ibeezhan) — Reality is supposed to fall through to the configured `handshake.server` for any non-Reality TLS hello, so an outside observer sees a real ServerHello from a legit CDN. When the configured host was NXDOMAIN (the bug report had `update.samsung.com:443` set; Samsung doesn't publish that name publicly), sing-box couldn't dial the fallback and dropped the connection — clients saw RST, passive scanners saw a visibly dead `:443`. Same trap exists for `XHTTP_REALITY_TARGET` on Xray's `:2096`. Wiring is now: (1) `run_bootstrap` validates both targets resolve via `getent hosts` before invoking the bootstrap container and prompts for a replacement on NXDOMAIN (up to 3 attempts) with a vetted list; (2) new `moav doctor reality` check `exec`s into the relevant container and `getent hosts` + TCP-probes each configured target, so the next operator hits this at `moav doctor` instead of after issuing broken bundles; (3) `docs/OPSEC.md` gained a "Reality fallback target" section listing vetted globals (`www.cloudflare.com`, `www.apple.com`, `cdn.kernel.org`) and Iran-friendly SNI cover (`www.aparat.com`, `digikala.com`, `taghche.com`).
- **`tcp_fast_open: true` removed from sing-box Reality and Trojan inbounds** — TFO is actively hostile in heavily-censored networks. China Mobile firewalls and ~5% of paths drop SYN+data, so enabling TFO server-side *adds* latency for the exact users this project targets. Unrelated to #115's RST symptom (TCP accept succeeded in the report) but the audit surfaced it as the same "client-facing inbound has middlebox-hostile feature on by default" category and we're explicitly excluding TFO from the BBR/sysctl bundle for the same reason. Existing installs pick up the change on the next bootstrap config regeneration
- **Admin dashboard misreported container status for several services** (issue [#117](https://github.com/MotherofallVPNs/moav/issues/117), thanks @sacredx72) — `admin/main.py:check_service_status` was deciding state by DNS-resolving the container hostname on `moav_net`, but xray was missing from the lookup dict and fell through to a default `"unknown"`; snowflake (host networking, no `moav_net` DNS record) was hardcoded to `"unknown"` regardless of state. The earlier v1.8.4 attempt added a Docker `healthcheck:` block to `docker-compose.yml` for xray (corrected from `xray test -c` to `xray run -test -c` by @ibeezhan in PR #120) — that still helps `docker ps` show a proper Health.Status, but the admin UI never consumed Docker's healthcheck data so the dashboard kept rendering xray as unknown. **Actual fix:** the entire status-detection path was refactored to use a single `/containers/json` call against the docker-socket-proxy (admin already had `DOCKER_HOST=tcp://docker-proxy:2375` env set and `CONTAINERS=1` capability but neither was consumed). One round-trip per dashboard refresh now lists every running container; xray, snowflake, and host-networked services all detect uniformly with no per-service special cases. Same refactor added three previously-missing cards: **masterdns** (4th DNS tunnel, default-on since 1.8.0), **dns-router** (without which all four DNS tunnels silently break since they all route through it on `:53`), and **gooserelay** (opt-in SOCKS5-over-Apps-Script exit). Existing installs pick this up on the next `moav update` + `moav restart admin`
- **telemt logged `Failed to flush beobachten snapshot error=Read-only file system path=beobachten.txt` every ~15 s since v1.8.2** (issue [#117](https://github.com/MotherofallVPNs/moav/issues/117)) — telemt v3.4.x writes a runtime observability snapshot (`beobachten.txt`) relative to its working directory. The container has `read_only: true` with targeted `tmpfs` mounts at `/app/tlsfront`, `/app/cache`, and `/tmp`, but the entrypoint was `cd /app` — and `/app` itself is the read-only image root, so every flush failed. Non-fatal (telemt kept proxying traffic) but log-noisy. Fix: entrypoint now `cd /app/cache` (existing tmpfs) so `beobachten.txt` lands in a writable filesystem. The `tls_front_dir` config key flipped from cwd-relative `"tlsfront"` to absolute `/app/tlsfront` so the cwd change doesn't break TLS fronting. Existing installs pick this up on the next `moav update` + `moav build telemt --no-cache` + `moav restart telemt` (entrypoint is baked into the image)
- **BBR detection missed module-based kernels (skipped network tuning entirely on Ubuntu 24.04)** (PR [#120](https://github.com/MotherofallVPNs/moav/pull/120), thanks @ibeezhan) — most distro kernels ship `tcp_bbr` as a loadable module, absent from `/proc/sys/net/ipv4/tcp_available_congestion_control` until something loads it. The original detection read that list on a fresh boot and concluded "BBR not available," silently skipping the entire network-tuning offer on kernels that fully support it (6.8 / Ubuntu 24.04). Now `modprobe tcp_bbr` runs before the availability check, and the module is persisted across reboots via `/etc/modules-load.d/moav-bbr.conf` (removed on `moav net revert`).
- **`install.sh` failed under `setsid` / non-interactive bootstrap with `bash: /dev/tty: No such device or address`** (PR [#120](https://github.com/MotherofallVPNs/moav/pull/120), thanks @ibeezhan) — the interactive-vs-not guard used `[[ -e /dev/tty ]]`, which is true under setsid (the device node exists) even though opening it returns ENXIO. Detection now actually opens the device, and the `read` redirect is grouped so the open-error is captured instead of leaking to stderr.
- **`moav` aborted at `clear` when `TERM` was unset** (PR [#120](https://github.com/MotherofallVPNs/moav/pull/120), thanks @ibeezhan) — every `cmd_*` called `print_header` → `clear`, and ncurses `clear` exits non-zero and prints `TERM environment variable not set.` when `TERM` is empty. Under `set -e` that tore the script down. `clear` now only runs when stdout is a TTY.
- **`moav` aborted in `ensure_admin_password` on closed stdin** (PR [#120](https://github.com/MotherofallVPNs/moav/pull/120), thanks @ibeezhan) — `read -r input_password` returns non-zero on EOF (e.g. `</dev/null`), and `set -e` aborted before the auto-generate fallback ran. The empty case is meant to be valid; `read` now tolerates EOF and lets the fallback fire.
- **`moav install` exited 1 sourcing `completions/moav.bash` under nounset** (PR [#120](https://github.com/MotherofallVPNs/moav/pull/120), thanks @ibeezhan) — the completion's first line tested `[[ -n "$ZSH_VERSION" ]]`; under bash with `set -u`, `$ZSH_VERSION` is unset and the test aborted the parent shell before the `source ... || true` rescue could catch it. Changed to `${ZSH_VERSION:-}`.

## [1.8.3] - 2026-06-02

### Added
- **Architecture overview page** ([`docs/architecture.md`](docs/architecture.md)) — container topology grouped by Compose profile, dns-router fan-out, bundle generation flow (bootstrap container → state volume → host bundle writer), and the monitoring stack. Registered in the MkDocs nav under About.
- **`site/llms.txt`** at the site root (served at `https://moav.sh/llms.txt`) — [llmstxt.org-spec](https://llmstxt.org/) discovery file with project summary plus categorized links so AI assistants can navigate the docs. Deploys via the existing GitHub Pages workflow.
- **TUI main menu** expanded with four high-value commands previously only reachable via CLI: **Donate configs** (`moav donate`), **Doctor** (`moav doctor`), **Admin password reset** (`moav admin password`), and **Update MoaV** (`moav update`). Existing items 7 and 8 (build/rebuild, export/import) shift to 11 and 12; slots 1–6 unchanged for muscle memory. Menu grouped into "Services / Users & donations / System" with dim headers.
- **New `moav users` sections** for AmneziaWG, Xray (XHTTP + XDNS), TrustTunnel, and Telegram MTProxy — previously the listing only showed sing-box, WireGuard, and bundles, so operators couldn't see who had access to four of the eight per-user services. Each new section reads from the appropriate config file (jq for xray, awk for telemt's TOML, etc.) and shows totals.

### Changed
- **Default CDN transport flipped to WebSocket** — `.env.example`'s `CDN_TRANSPORT` changed from `httpupgrade` to `ws`, and the three matching shell fallback defaults (`scripts/bootstrap.sh`, `scripts/singbox-user-add.sh`, `scripts/generate-user.sh`) now also fall back to `ws` so older installs that lack the `.env` line still pick up the new default. WebSocket is universally supported across V2Ray-family clients, battle-tested in heavy-censorship contexts (Iran/China), and first-class on Cloudflare. Newer Xray clients (≥ v26.x) emit a deprecation warning for `httpupgrade`. Overhead difference (~50 bytes/frame) is negligible. **Existing installs keep their current setting** — only fresh installs / re-bootstraps pick up the new default. Operators specifically needing httpupgrade (CloudFront edge cases) can flip it back.
- **Bootstrap domain prompt re-asks on invalid input** — previously, an unparseable hostname (like `foo bar`) was saved with just a warning. The prompt now loops up to 3 attempts, explaining what a valid hostname needs (a dot, only letters/digits/dots/hyphens). After 3 invalid tries it saves the last value with a warning so the operator can fix `.env` manually. Empty input still means domainless mode.
- **Interactive bootstrap surfaces Cloudflare's required SSL/TLS Flexible setting** — the DNS records prompt previously listed only the Origin Rule as a CDN requirement; operators commonly missed that Cloudflare must also be in **Flexible** SSL/TLS mode (port 2082 is plain HTTP) and got a confusing `525` error after. The prompt now lists both settings up-front, with the 521/525 error decoder inline. `docs/DNS.md`'s Cloudflare CDN section is restructured the same way (Flexible up-front, response-code table for verification).
- **TUI add-user preview lists every service** — the "This will add 'X' to:" screen was stuck on the 1.7-era list (sing-box + WireGuard). Replaced with a grouped 5-line list reflecting what `user-add.sh` actually provisions: proxies (Reality / Trojan / Hysteria2 / SS-2022 / XHTTP / CDN VLESS+WS), VPN (WireGuard direct + wstunnel / AmneziaWG / TrustTunnel), DNS tunnels (dnstt / Slipstream / MasterDNS / XDNS), Telegram MTProxy, and GooseRelay if enabled. Also shows the bundle output path.
- **TUI Admin item goes straight to password reset** — was calling `cmd_admin` (which only prints usage from the menu context); now calls `cmd_admin password` directly, since that's the only useful interactive subcommand. Menu label updated to "Admin password reset." The admin URL is already shown in the main-menu status header.
- **Bootstrap container build message** says "may take a few minutes" instead of "may take a minute" — the first-time build is typically 2–5 minutes on a small VPS.
- **Documentation pass for v1.8.2 drift**: 
  - `docs/CLI.md` profiles table rewritten (was 11 rows missing the `dnstunnel` composite, `telegram`, `xhttp`, `gooserelay`, `amneziawg`, `monitoring`, and `setup` profiles); new "Disabled profiles" subsection under `moav start`; new `moav conduit-offsets` section (was 100% undocumented since 1.7.9).
  - `docs/DNS.md` consolidates the four separate NS-delegation Steps + two redundant "all 4 tunnels coexist on port 53" notes into a single table-based section, and the Cloudflare records table gains the missing `m` and `x` NS rows.
  - `docs/SETUP.md` drops the duplicated profile bullet list (cross-links to CLI.md); the 1.8.2 implementation-detail callout (cleaning behavior, readline, Ctrl-C recovery) replaced with a short user-facing note that the prompt accepts any input format and re-running picks up where you left off.
  - `docs/MONITORING.md` new "Conduit lifetime bandwidth" section documenting the offset watcher, recording rules, and auto-install behavior (1.7.9+ feature that was missing from docs).
  - `docs/philosophy.md` rewritten to integrate the article-derived narrative ("This Is Ours to Build", "What Infrastructure Actually Means", "The Internet Is Closing", "A Global Pattern", "The Arms Race Gets Creative", "You Are Donating Bandwidth", "The Window Is Open") with the existing institutional sections (Human Rights, Why Multi-Protocol Matters, Iran's Shutdown History), plus a cite-ready sources appendix.
  - `docs/client-guide-template.html` (bundle viewer): Telegram MTProxy section 9 now has a clickable "Open in Telegram" button on top of the copy-pastable link; Tor (10) + Psiphon (11) sections converted to collapsible `<details>` to match the V2Ray-compatible cards; WireGuard-over-WebSocket subsection inside WireGuard (6) also collapsible. EN + FA mirrors.

### Fixed
- **Dashboard user-add silently broke after CLI user-revoke** — when an operator ran `sudo moav user revoke X`, `wg-user-revoke.sh` and `awg-user-revoke.sh` did `mktemp + awk > tmp; mv -f tmp orig`. `mv -f` swaps inodes, so the rewritten config ended up `-rw------- root:root`. The admin container (running as `moav:moav`) then couldn't write the same config on the next dashboard user-add → permission denied. Same pattern existed in the sing-box, Xray, and TrustTunnel rewrite paths. Replaced every `mv -f tmp orig` with `cat tmp > orig; rm -f tmp` so the original file's inode (and thus mode + owner) survives. `user-add.sh` and `user-revoke.sh` also run a `chmod a+rw` sweep over the six config files at the top of every invocation, so legacy installs whose perms were already broken self-heal on the next CLI op (no admin container restart required).
- **`moav user revoke` reported "User not found in sing-box (skipping)" for users that did exist** — the outer check used `grep -q "\"name\":\"$USERNAME\"" configs/sing-box/config.json`, which requires `"name":"X"` with no whitespace between `:` and `"`. But `jq -S` (which renders the config) always emits `"name": "X"` with a space. Grep returned false-negative every time, the revoke skipped the sing-box cleanup (and its chain of TrustTunnel + telemt + xray), bundles got deleted but users stayed in the configs. Three checks (`user-revoke.sh`, `singbox-user-revoke.sh`, `singbox-user-add.sh`) replaced with the same jq query `user-list.sh` uses — whitespace-insensitive, source-of-truth consistent.
- **Xray (XHTTP + XDNS) revoke was completely missing.** `singbox-user-revoke.sh` cleaned sing-box, TrustTunnel, and telemt but never touched `configs/xray/config.json`. Revoked users' XHTTP `vless://...?type=xhttp` and XDNS configs kept working. New jq-deletion block in `singbox-user-revoke.sh` removes the user from both `.settings.clients[]` and `.settings.users[]` (the v26.5.9 schema rename made these aliases — bootstrap writes the new `users` field, legacy add wrote `clients`, so we now check + delete in both). Restarts xray to apply.
- **Xray users/clients alias split-brain.** Related to the previous: `moav users` showed "(no users)" for Xray on a working install, because bootstrap-added users live in `.settings.users` (template path) and the listing only checked `.settings.clients`. Fixed in `user-list.sh` (reads both); fixed in `singbox-user-add.sh` (exists-check now scans both; new users now written to the canonical `.settings.users` to match the template).
- **`user-add.sh` GOPROXY auto-heal failed on read-only `.env`** — when the admin container called `user-add.sh`, `sed -i.bak .env` errored with "Read-only file system" because `/project` is mounted read-only inside the admin service. Now heals into a tempfile, sources the tempfile (so env vars load correctly), and only `cat`'s the heal back to `.env` when it's writable (the CLI path). The admin-container path no longer trips on the leading sed failure.
- **Main-menu status line leaked `.env` inline comments** — the admin URL rendered as `https://t7d.my:9443      # Admin dashboard` because `get_admin_url`'s parser (`grep | cut -d= -f2 | tr -d '"'`) stripped quotes but not trailing `# comments`. Routed all four URL helpers (`get_admin_url`, `get_grafana_url`, `get_grafana_cdn_url`, `get_cdn_url`) through the existing `get_env_val` helper which strips both comments and whitespace.

## [1.8.2] - 2026-05-29

### Fixed
- **`moav bootstrap` exited silently right after `✓ .env file exists` on the second run** — moav.sh runs under `set -euo pipefail` and `ensure_admin_password` returned `1` when the password was already set (intended as "no change needed"), which `errexit` turned into a silent abort. The two pre-existing call sites only ran right after `.env` was copied from `.env.example` (so the password was always the insecure default and the function took the prompt+return-0 path), masking the bug. The new `existing-.env` validation hit the "already set" branch. Changed to `return 0` — "already set" is the happy path; no caller inspected the return code
- **Interactive bootstrap accepted `https://t7d.my/` as DOMAIN and wrote it verbatim to `.env`** — broke Let's Encrypt, DNS routing, Reality, and CDN. New `sanitize_domain` helper strips scheme / user@ / path / port / whitespace and lowercases; `is_valid_domain` validates the cleaned result (has a dot, valid chars, no consecutive dots, no leading/trailing punctuation). On a mismatch the bootstrap prints `Cleaned input: 'X' → 'Y'` so the operator sees what landed in `.env`. The same auto-clean runs against any existing malformed `DOMAIN=` on subsequent bootstraps. Domain + email prompts also switched from `read -r` to `read -r -e` so readline editing (arrow keys, ctrl-A/E, backspace) works — previously arrow keys printed raw `ESC[D` sequences
- **Aborted bootstrap left `.env` half-configured; next run skipped the whole prompt block** — pressing Ctrl-C after typing the domain (but before the email prompt) left `DOMAIN` set but `ACME_EMAIL` and `ADMIN_PASSWORD` at their defaults. The next `moav bootstrap` saw `.env file exists` and silently proceeded with missing email and the insecure default password. The existing-.env branch now re-prompts for `ACME_EMAIL` when `DOMAIN` is set but email isn't, and always runs `ensure_admin_password` (idempotent)
- **`update_env_var` left a duplicate `ENABLE_MONITORING=true` at the end of `.env`** — the helper recognized `# X=` (space after `#`) for the uncomment path but not `#X=` (no space). `.env.example:73` ships `#ENABLE_MONITORING=` (no space), so the placeholder was treated as not-present and a new line appended. Regex relaxed to `^#[[:space:]]*X=`. Routed 4 other ad-hoc `grep+sed-or-append` patterns through `update_env_var` (interactive monitoring confirm, monitoring re-enable in `ensure_clash_api_secret`, both domainless disable loops, the `confirm_disabled_profile` flip) — removed an inline `OSTYPE` darwin/linux sed branch as a side effect
- **`moav start <name>` prompt was unclear for `monitoring` and other profiles** — option 1 read `(n/a — covers multiple ENABLE_* flags)` for `monitoring`, even though monitoring is single-flag (`ENABLE_MONITORING`). Added monitoring to the case map. For genuine multi-flag profiles (`proxy`, `dnstunnel`) option 1 now names the underlying flags (e.g. `'proxy' covers ENABLE_REALITY, ENABLE_TROJAN, ENABLE_HYSTERIA2, ENABLE_SS — set one to true in .env, then re-run`). Picking option 1 on a multi-flag profile now prints remediation and skips instead of silently falling through to start-once. All three option labels reworded with action-first wording
- **Disabled services could still start via `DEFAULT_PROFILES` / `--profile all`** (issue [#106](https://github.com/MotherofallVPNs/moav/issues/106), thanks @vibecodegits / Codex) — six code paths hard-coded a profile list that always appended `conduit` and `snowflake`, so `ENABLE_SNOWFLAKE=false` / `ENABLE_CONDUIT=false` were silently overridden and the Snowflake relay actively relayed traffic. New `profile_enabled` / `derive_enabled_profiles` / `filter_disabled_profiles` helpers map each Compose profile to its `ENABLE_*` flag(s); every hard-coded literal now calls the helper. `moav start` filters whatever `DEFAULT_PROFILES` says (stale literals self-heal with a one-line "Skipping disabled profiles: …" note). `moav start all` expands `all` to the derived enabled set instead of `docker compose --profile all up`. Explicit `moav start <name>` with `ENABLE_*=false` now prompts: (1) enable in .env and start, (2) skip, (3) start once without persisting; non-interactive defaults to skip, `--force` bypasses. `snowflake-exporter` moved from `[monitoring, all]` to `[snowflake, all]`. Action: stale `DEFAULT_PROFILES` entries are dropped on next start automatically
- **Domainless bootstrap errored with "DOMAIN is required" right after the operator opted into domainless mode** — both domainless disable loops in moav.sh were only flipping 5 vars; `ENABLE_MASTERDNS` was added in 1.8.0 (default-on) but never propagated, and `scripts/bootstrap.sh` hard-errors when it's on without a domain. Both loops now include `ENABLE_MASTERDNS`; the bootstrap's error message lists all 6 cert-requiring vars (was missing `ENABLE_SLIPSTREAM` + `ENABLE_MASTERDNS`); the domainless "Running in (…)" notice is now derived from `ENABLE_*` so the listed protocols stay accurate. The interactive prompt and standalone `moav domainless` screen also gained the two domainless protocols they'd been omitting: XHTTP and Shadowsocks-2022
- **Domainless mode left `ENABLE_XDNS=true`, triggering a port-53 / systemd-resolved conflict prompt for a router with nothing to route** — XDNS itself doesn't need TLS, but the `dnstunnel` Compose profile pulls in `dns-router`, which is useless without a domain to delegate subdomains against. Domainless disable loop now also flips `ENABLE_XDNS=false`; direct-mode XDNS (port 5356, no subdomain delegation) can be re-enabled manually. The "DNS tunnels" lines in the prompt + `moav domainless` screen now list XDNS alongside dnstt/Slipstream/MasterDNS

## [1.8.1] - 2026-05-28

### Upgrade Notes
- **Shadowsocks-2022 is now on by default.** Existing installs that explicitly set `ENABLE_SS=false` (or any explicit value) in `.env` are unaffected — the explicit value wins. Existing installs with `ENABLE_SS=true` already enabled also see no change. **Fresh installs** (and existing installs that *removed* the `ENABLE_SS` line entirely) now get Shadowsocks generated by default, matching the rest of the on-by-default proxies (Reality, Trojan, Hysteria2, WireGuard, AmneziaWG, TrustTunnel, XHTTP, dnstt, Slipstream, MasterDNS, Telegram MTProxy).
- **No re-bootstrap required.** The Dockerfile-base and per-user-add fixes below take effect on `moav update` → `moav build bootstrap` → next `moav bootstrap` / `moav user add` run. No config regeneration needed for existing users.

### Changed
- **Shadowsocks-2022 enabled by default** — `ENABLE_SS=true` in `.env.example`, matching the other on-by-default proxy protocols. Script fallbacks (`${ENABLE_SS:-false}` → `${ENABLE_SS:-true}` in `bootstrap.sh`, `singbox-user-add.sh`, `generate-user.sh`, `generate-single-user.sh`) align so removing the `.env` line gives the same on-by-default behavior. The deliberate `export ENABLE_SS=false` inside the donate-only branch of `generate-single-user.sh` is unchanged — that's an explicit filter (SS only included in a donation when the operator picked it), not a default. Docs (`README.md`, `README-fa.md`, `docs/SETUP.md`) drop the now-misleading "(when `ENABLE_SS=true`)" qualifier from the port tables, ufw command, and bundle-file listing so the SS row reads plainly like every other default-on protocol

### Fixed
- **`moav bootstrap` failed with `/usr/local/bin/sing-box: cannot execute: required file not found`** — `Dockerfile.bootstrap` was based on `alpine:3.21` (musl), but the prebuilt sing-box 1.13.x binary from upstream releases is glibc-linked — its `PT_INTERP` is `/lib64/ld-linux-x86-64.so.2`, which doesn't exist on Alpine, so `exec` failed with the cryptic "required file not found" (the *interpreter* is missing, not the binary). Switched the bootstrap image base to `debian:bookworm-slim` (matching `Dockerfile.sing-box`) and translated the apk packages to apt-get equivalents (`libqrencode-tools` → `qrencode`, `gettext` → `gettext-base`, adds `ca-certificates`, `tar`). Run `moav build bootstrap --no-cache` after updating to rebuild the image
- **DNS records prompt during `moav bootstrap` was missing the MasterDNS NS row (`m`)** — the on-screen table that tells the operator which DNS records to add at their registrar listed `t.` / `s.` / `x.` (dnstt / Slipstream / XDNS) but not `m.` (MasterDNS), so a fresh install with all four DNS tunnels enabled by default wouldn't know to delegate MasterDNS to the server. Added the missing NS row and updated the section header to mention MasterDNS. The generated BIND zone file (`outputs/dns-records.txt`) and `docs/DNS.md` were already correct — only the interactive prompt was missing the line
- **`moav user add` silently produced an incomplete bundle when `ENABLE_SS=true` was set in `.env` *after* the initial bootstrap** — enabling Shadowsocks in `.env` without re-bootstrapping leaves the server with no `shadowsocks-server.psk` and no `shadowsocks-in` inbound, but `singbox-user-add.sh` was silently skipping SS generation in that state (via two paths — the `jq -e` inbound check and the bundle-gen warn), so a freshly added user's bundle was missing `shadowsocks.txt` / `shadowsocks-qr.png` with no error. Added a loud precondition check that verifies both the server PSK (`/state/keys/shadowsocks-server.psk` in the moav_state volume) and the `shadowsocks-in` inbound exist before generating the per-user PSK; when either is missing it errors with the exact remediation (re-bootstrap with `ENABLE_SS=true`, then re-run the add). Existing users with Shadowsocks already provisioned are unaffected
- **`moav user revoke` reported failure after a successful files-only cleanup** — the success-or-error decision only flipped a `REVOKED` flag when the user was found inside a sing-box / WireGuard / AmneziaWG service entry; pure file cleanup (removing `users/<name>/`) didn't update it, so revoking a user whose service entries had already been cleared (or who only ever existed as files) printed file cleanup successes and *then* errored "User not found — nothing to revoke." Added a `CLEANED_FILES` tracker alongside `REVOKED`; the post-loop summary now distinguishes the three real states — found in services (`"User X has been revoked"`), files-only cleanup (`"User X files cleaned up (no active service entries)"`), or nothing anywhere (the genuine "not found" error). The per-service `[INFO]` skips ("not found in WireGuard / AmneziaWG / …") stay — those are valid for users who were added when those services were disabled

## [1.8.0] - 2026-05-28

### Upgrade Notes
- **Re-bootstrap required; existing installs change behavior.** This release (PR [#102](https://github.com/MotherofallVPNs/moav/pull/102)) adds two services and flips DNS-tunnel defaults, so upgrading an existing install is a breaking change in practice:
  - **MasterDNS and XDNS are now enabled by default** (`ENABLE_MASTERDNS=true`, `ENABLE_XDNS=true`). On `moav update`, an install that didn't have these set will pick up the new defaults via `check_env_additions` and start the new containers. To keep them off, set `ENABLE_MASTERDNS=false` / `ENABLE_XDNS=false` in `.env` before updating.
  - **The new services need keys/configs generated by bootstrap** — MasterDNS and GooseRelay won't function until you re-bootstrap (generates `state/keys/masterdns-encrypt.key` / `gooserelay-tunnel.key` and their configs), rebuild the new images, and recreate containers. Bootstrap is idempotent and preserves existing keys/users.
  - **XDNS direct-mode port moved 53 → 5356.** xray's XDNS inbound is now a dns-router backend (`xray:5355`); the host port for *direct* XDNS access is `PORT_XDNS` (default `5356`). Existing XDNS users on direct-mode bundles must regenerate (`moav regenerate-users`) to pick up the new port; resolver-mode (NS-delegated `x.<domain>`) is unaffected.
  - Apply order: `moav update` → `moav build masterdns gooserelay --no-cache` (serial on low-RAM VPS) → `moav bootstrap` → `moav regenerate-users` → `moav start`.

### Changed
- **sing-box 1.12.23 → 1.13.12** — bumped the multi-protocol core (the Reality / Trojan / Hysteria2 / Shadowsocks / CDN inbounds) to the latest 1.13.x release, and aligned the version across `.env.example`, all Compose build args, and the sing-box / client / bootstrap Dockerfiles (the fallback defaults had drifted to a mix of `1.12.23` / `1.13.2` / `1.12.17`). MoaV regenerates the sing-box config on bootstrap, so `moav bootstrap` after updating; this is a 1.12 → 1.13 minor jump, so verify the stack comes up healthy before relying on it.
- **Snowflake uses the official prebuilt image by default** — `Dockerfile.snowflake` now pulls the `proxy` binary from `thetorproject/snowflake-proxy:v<version>` (matching `SNOWFLAKE_VERSION`) instead of compiling from source, removing one of the heaviest builds (a frequent OOM casualty on small VPSes). The from-source compile is kept as an automatic-fallback stage selectable with `SNOWFLAKE_BINARY=source` (e.g. if Docker Hub is unreachable for the prebuilt image). Our runtime still layers `iproute2` (for `tc` bandwidth limiting) and our entrypoint on top. (`trusttunnel`/`psiphon-conduit` already use prebuilt release binaries; `amneziawg` has no upstream prebuilt and still compiles.)
- **All 4 DNS tunnels enabled by default** — dnstt, Slipstream, MasterDNS, and XDNS all run in parallel on port 53 via `dns-router`, which fans queries out by subdomain suffix (`t.` → dnstt, `s.` → Slipstream, `m.` → MasterDNS, `x.` → XDNS). No `moav switch-dns` is needed; the v1.7.5 port-group mutual exclusion model is retired. XDNS requires a FinalMask-aware client (Happ, Xray CLI) — the container runs regardless; set `ENABLE_XDNS=false` to opt out.
- **XDNS no longer binds host port 53 directly** — xray's XDNS inbound is now an internal dns-router backend (`xray:5355`). The host port for xray shifts to `PORT_XDNS` (default `5356`, was `53`). `PORT_DNS=53` is the single public-facing DNS port, owned by dns-router.
- **`moav switch-dns` reframed** — all four tunnels are in the same group; any combination is valid. Command now described as "enable/disable tunnel daemons" rather than "pick which group owns port 53." Dead port-group conflict check removed. `moav switch-dns dnstt+slipstream+masterdns+xdns` activates all four simultaneously.
- **`moav doctor conflicts`** updated — multi-group conflict checks removed (all tunnels same group); now reports enabled tunnels and checks port 53 availability cleanly.
- **`moav start`** — removed hard-block port-group conflict guard; port 53 check now covers all four tunnels.
- **`moav doctor env`** — removed stale XDNS-vs-dnstt conflict warning; port 53 check unified to cover any enabled tunnel.
- **`docs/TROUBLESHOOTING.md`** — "Port 53 conflict" section rewritten to reflect all-four coexistence; `.env` snippet updated.
- **`docs/DNS.md`** — "Which DNS tunnel" table updated with Default column; all remaining switch-dns/mutual-exclusion notes removed.

### Added
- **One-tap "Import everything" V2Ray subscription in every bundle** — each user bundle now ships a standard **V2Ray subscription** (base64 of the compatible share-links — Reality, CDN, XHTTP, Trojan, Shadowsocks, Hysteria2, IPv4 + IPv6) both as a click-to-copy block at the top of `README.html` (EN + FA) and as a standalone `subscription.txt` file. Paste it once into **MahsaNG v16, v2rayNG, Hiddify, Streisand, or any V2Ray app** to import every proxy protocol at once — it isn't MahsaNG-specific. The DNS tunnels and GooseRelay (their own app tabs) are intentionally excluded; auto-hidden when the bundle has no compatible configs. This makes two things redundant, both removed: the separate per-user "MahsaNG" download button in the admin dashboard (the `.zip` now carries the subscription + all instructions), and the `moav user mahsanet` CLI command + `scripts/user-mahsanet.sh` (its output is now the bundled subscription). The MahsaNet community-network donation API in the dashboard is a separate feature and is unaffected.
- **Optional swapfile prompt in the installer** — on a low-RAM host (≤ ~2.5 GB) with no swap configured, `install.sh` now offers (opt-in) to create and enable a 2 GB `/swapfile` (persisted in `/etc/fstab`), since image builds can briefly exceed RAM and get OOM-killed without swap. Skipped on fully non-interactive installs (cloud-init/CI) — never a silent host change. `moav doctor` now also flags missing swap on low-RAM hosts with the same remedy.
- **MasterDNS DNS tunnel** (PR [#102](https://github.com/MotherofallVPNs/moav/pull/102), thanks @ibeezhan) — `masterking32/MasterDnsVPN` server (ARQ + resolver load-balancing, the DNS tunnel bundled in MahsaNG v16), fronted by dns-router on `m.<domain>`. Enabled by default. The prebuilt binary download is verified against the release's `SHA256SUMS.txt` at build time.
- **GooseRelay exit server** (PR [#102](https://github.com/MotherofallVPNs/moav/pull/102), thanks @ibeezhan) — `kianmhz/GooseRelayVPN` SOCKS5-over-Google-Apps-Script tunnel exit (AES-256-GCM, domain-fronted via google.com), pinned to **v1.7.1** (interoperable with the GooseRelay client in MahsaNG v16). Each user bundle ships **ready-made setup files** so there's nothing to hand-edit: `gooserelay-AppsScript.gs` (the vendored v1.7.1 `Code.gs`, MIT © Kian Haddad, with the `RELAY_URLS` array already pointed at this server) and `gooserelay-client_config.json` (full client config; only the Apps Script Deployment ID is left blank, since it only exists after the user deploys). The user's only manual steps are paste → Deploy → copy the Deployment ID into the config. v1.7.x renamed the single `RELAY_URL` to a `RELAY_URLS` array — reflected throughout. Opt-in (`ENABLE_GOOSERELAY=true`), host port `PORT_GOOSE` (default `8444`). **Note:** MasterDNS and GooseRelay use a single *shared* tunnel key per server (not per-user) — anyone with a bundle that contains the key can use, and decrypt, that tunnel; rotate by re-bootstrapping after regenerating the key.
- **`dns-router` XDNS routing** — `ENABLE_XDNS=true` adds an `x.<domain>` → `xray:5355` route to dns-router, enabling XDNS to coexist with the other three tunnels on port 53. Closes [#99](https://github.com/MotherofallVPNs/moav/issues/99).
- **`dns-router` test suite expanded** — all four tunnels covered: `TestDomainRouting` and `TestDomainIsolation` now verify the full 4-tunnel parallel configuration; `TestBuildRoutes` validates the XDNS-off default (3 routes) and the all-on case (4 routes). Run with `cd dns-router && go test ./... -v`
- **`dns-router/README.md`** — architecture note explaining subdomain-based fan-out and why all four DNS tunnels can coexist on port 53

### Fixed
- **sing-box config rejected by 1.13.0 (legacy inbound fields removed)** — sing-box 1.13 removed the inbound-level `sniff` field (deprecated since 1.11), so the server failed to start: `decode config: inbounds[0]: legacy inbound fields are deprecated in sing-box 1.11.0 and removed in sing-box 1.13.0`. Migrated the config template to the rule-action model: dropped `"sniff": true` from every inbound and added a single `{"action": "sniff"}` route rule, and removed the now-removed legacy `"type": "block"` outbound (it was unused; the `reject` action replaces it). `config.json` regenerates from the template on `moav bootstrap`.
- **`moav doctor` reported a *lower* version as an available update** — the update check only tested the running version against the latest GitHub release *tag* for string inequality, so once VERSION ran ahead of the newest tag (e.g. `v1.8.0` vs the `v1.7.8` tag, since 1.7.9/1.8.0 weren't tagged) it printed "Update available: v1.7.8". It now does a real semver comparison (`version_gt`) — only a genuinely newer release flags an update; running ahead of the latest tag reports "ahead of latest release" and passes
- **Low-RAM build failures (`context deadline exceeded` / OOM-killed compiles)** — `docker compose build` defaults to the bake builder, which fans every image out in parallel; on a 1–2 GB VPS the simultaneous Go compiles (snowflake, amneziawg, sing-box, …) exhaust memory, the box swap-thrashes, and BuildKit's solve deadline expires (`target …: failed to solve: Internal: context deadline exceeded`). All build call-sites now route through a `compose_build()` wrapper that tiers concurrency to detected RAM: ≤3 GB builds serially (`COMPOSE_BAKE=false COMPOSE_PARALLEL_LIMIT=1`), 3–6 GB builds 2-at-a-time, >6 GB keeps Docker's defaults. Override with `MOAV_BUILD_PARALLEL=N`. The post-update apply step no longer hard-codes `--no-cache` (it forced full recompiles; a version bump already busts only the relevant layer) — pass `--no-cache` explicitly when you want a clean rebuild. The `dns-router` Go compile is also pinned to single-package builds (`go build -p=1`, `GOMAXPROCS=1`) so its peak RAM stays low on tiny build hosts.
- **`moav update` now rebuilds source-built services when their code changes** — previously only version-pinned components (xray, telemt, sing-box, …) were queued for rebuild after an update, so a source change to a service with no version pin would land in git but never reach the running container until a manual rebuild. This is exactly how a `dns-router` source change (the all-4-tunnels routing) left old 2-route routers running after updating to 1.8.0 — and why MasterDNS/XDNS got no traffic. A new post-update check diffs the pulled commits and queues any service whose **baked** build inputs changed (its `Dockerfile`, its `COPY`'d entrypoint, or the `dns-router/` Go source); bind-mounted scripts (`bootstrap.sh`, `generate-user.sh`, `lib/`) are correctly ignored since they take effect on the next run without a rebuild
- **Xray crash-loop with XDNS enabled on v26.5.9 (`The feature domain has been removed`)** — Xray v26.x removed the singular `domain` field from the xdns finalmask mask and split it into `domains` (server) / `resolvers` (client). The server inbound (`bootstrap.sh`) and both client config generators still emitted `domain`, so xray refused to load its config and crash-looped — taking down Reality/Trojan/XHTTP along with XDNS. Server now emits `"domains": ["x.<domain>"]`; client configs emit `"resolvers": ["x.<domain>+udp://<server>:<port>"]` (the documented `domain[:method]+udp://server:port` form). **Requires re-bootstrap** (`moav bootstrap`) to regenerate `xray/config.json`, plus `moav regenerate-users` to refresh user XDNS bundles. Needs an Xray v26.4+ client (e.g. MahsaNG v16 / Happ)
- **`moav user add` produced an incomplete bundle for MasterDNS/GooseRelay** — the fast host-side add path generated dnstt/Slipstream/XDNS instructions but not MasterDNS (enabled by default) or GooseRelay, so a freshly added user's bundle was missing `masterdns-instructions.txt` until a follow-up `moav regenerate-users`. `moav user add` now generates both directly (reading the shared per-server tunnel keys from `outputs/`, since the host can't see the `/state` volume), so bundles are complete in one step. The text mirrors `lib/masterdns.sh` / `lib/gooserelay.sh`, so a bundle reads identically whichever path built it
- **`moav update` blocked by generated MasterDNS/GooseRelay config files** — bootstrap writes runtime files into `configs/masterdns/` (`server_config.toml`, `server.domain`) and `configs/gooserelay/` (`server_config.json`), but only the `*_config.*` names were gitignored, so `configs/masterdns/server.domain` showed up as an untracked change and `moav update` refused to pull. `.gitignore` now ignores **everything** generated in those two dirs (keeping only `.gitkeep` and the vendored `Code.gs.template`), so new generated files can't reintroduce the problem
- **`moav user add` failing with `.env: line N: https://goproxy.cn: No such file or directory`** — the `GOPROXY` default (added in 1.7.9) is pipe-separated (`proxy|proxy|direct`), and `scripts/user-add.sh` does `set -a; source .env`. Unquoted, bash parsed the `|` as shell pipes and tried to run the URLs as commands, aborting user creation. `.env.example` now **quotes** the value (Docker Compose strips the quotes when passing it as a build arg), and `user-add.sh` **auto-quotes** an unquoted `GOPROXY` line in place before sourcing — so existing `.env` files self-heal on the next `moav user add`
- **`moav update` blocked by a runtime-modified `conduit_lifetime.rules.yml`** — the Conduit lifetime rules file (added in 1.7.9) was tracked in git but is rewritten at runtime by `update-conduit-offsets.sh` (it bakes the per-install OFFSET values into the file), so `moav update` kept reporting "Local changes detected" and refused to pull. The live file is now **gitignored**; the repo ships `configs/monitoring/conduit_lifetime.rules.yml.template` (offsets at 0) and `moav start` materializes the live file from it on first monitoring start (never clobbering existing offsets). This matches how `xray/config.json`, `telemt/config.toml`, etc. are handled. Existing installs hitting the prompt: pick **Discard** (the watcher re-banks offsets from Prometheus history on the next Conduit restart, or run `scripts/update-conduit-offsets.sh`) — after this update lands, the prompt won't recur

## [1.7.9] - 2026-05-26

### Fixed
- **`get_env_val` 2-argument miscalls in `moav start`** — six call sites passed the *default value* where the function expects the *.env file path* (`get_env_val "ENABLE_DNSTT" "true"` → the literal `true` was grepped as a filename, always returning empty). Effects: the fallback profile builder (used when `DEFAULT_PROFILES` is unset) never added the `dnstunnel`/`amneziawg` profiles, and the v1.7.5 DNS port-group conflict hard-block was silently weakened (`dnstt_enabled`/`slipstream_enabled`/`xdns_start_enabled` always read empty). All now pass `$SCRIPT_DIR/.env` so the flags are read correctly and the conflict check works as intended. Also fixed the same miscall in the new Conduit auto-updater guard (it caused `auto_setup_conduit_offsets` to no-op, so the watcher never auto-installed on `moav start`)
- **`moav regenerate-users` now actually refreshes existing bundles** (issue [#98](https://github.com/MotherofallVPNs/moav/issues/98), thanks @vibecodegits) — it ran `bootstrap /app/generate-user.sh <user>`, but the bootstrap image's `ENTRYPOINT` is `bootstrap.sh`, so the `generate-user.sh` argument was ignored and a *full bootstrap* ran instead. Bootstrap regenerates bundles **without** `force`, so existing files were skipped and stale IP/domain/port values persisted (nothing in the codebase ever passed `force`, so there was no working refresh path). It now invokes `generate-user.sh <user> force` directly (via `--entrypoint /bin/sh`), syncs `/host-state/users` → `/state/users` first so users created with `moav user add` are found during regeneration, and passes the full DNS-tunnel env set (`DNSTT_SUBDOMAIN`, `ENABLE_XDNS`, `XDNS_SUBDOMAIN`, `XDNS_MTU`, `XDNS_RESOLVERS`, `PORT_DNS`, `PORT_XDNS`) so regenerated bundles match the active `.env` instead of falling back to defaults (`t`/`x`/`53`)
- **XDNS bundle UUID could regenerate empty** (issue [#98](https://github.com/MotherofallVPNs/moav/issues/98)) — `generate-user.sh` sources `USER_UUID` from `credentials.env`, but the XDNS block then reset it to empty and only re-read a separate `uuid.env` that doesn't exist on current installs, yielding an XDNS config with a blank `id`. It now prefers the already-loaded `USER_UUID` and lets `uuid.env` override only if present
- **Stale `xdns.txt` after regeneration** (issue [#98](https://github.com/MotherofallVPNs/moav/issues/98)) — `generate-user.sh` rewrote `xdns-config.json`/`xdns-direct-config.json` but not the human-readable `xdns.txt`, so its instructions (domain, resolvers) could drift from the JSON after a config change. It now emits `xdns.txt` from the same values, consistent with `singbox-user-add.sh`

### Added
- **Conduit lifetime bandwidth tracking** (PR [#97](https://github.com/MotherofallVPNs/moav/pull/97), thanks @jSFBay) — `conduit_bytes_downloaded`/`conduit_bytes_uploaded` are in-memory gauges that reset on every Conduit restart, so cumulative contribution was impossible to see in Grafana. New Prometheus recording rules (`configs/monitoring/conduit_lifetime.rules.yml`) maintain `*_lifetime` totals by adding a per-install offset to the live counters, and two **Lifetime Download / Lifetime Upload** stat panels were added to the Conduit dashboard. After a Conduit restart, `scripts/update-conduit-offsets.sh` recovers the pre-restart running total and rewrites the offset, then reloads Prometheus (SIGHUP). Offsets start at 0 for new installs. By default the script reaches Prometheus through the running container (`docker compose exec prometheus`), so it works without publishing port 9091 to the host; set `PROM_URL` to override with a host-reachable address or an external Prometheus. It preflights connectivity and fails with a clear message if Prometheus is unreachable. The offset is derived from the `*_lifetime` metric's high-water mark (not the raw gauge) so it accumulates correctly across multiple restarts
- **Conduit lifetime offsets update automatically** — a systemd watcher (`scripts/conduit-offsets-watch.sh`) reacts to Conduit container `start` events (crash-restarts, host reboots, manual restarts) and runs `update-conduit-offsets.sh` after a short settle delay, so the lifetime totals stay accurate with no manual step. `moav start` auto-installs it the first time Conduit + monitoring are both running (guarded: needs systemd; opt out with `CONDUIT_OFFSETS_AUTOUPDATE=false`). Manage directly with `moav conduit-offsets {install|uninstall|status}`. On hosts without systemd it's skipped and the script can be run by hand or from cron

## [1.7.8] - 2026-05-15

### Upgrade Notes
- **No re-bootstrap required for the Xray `clients` → `users` rename.** Xray v26.5.9 renamed the inbound `clients`/`accounts` key to `users` ([#6083](https://github.com/XTLS/Xray-core/pull/6083)), but kept `clients`/`accounts` as **backward-compatible aliases** — the VLESS/Hysteria/Shadowsocks inbound configs now carry both fields and copy `clients → users` at build time. An existing `configs/xray/config.json` (still using `clients`) loads correctly on v26.5.9 with no crash and no action needed; MoaV's templates emit `users` for fresh installs. Re-bootstrapping (`moav bootstrap`, idempotent, preserves keys + user UUIDs) is **optional** — it just migrates the on-disk config to the new key. To pick up the new `XDNS_RESOLVERS` default in *existing* user bundles, run `moav regenerate-users`. Note: a rebuilt image only takes effect once containers are recreated — use `moav start` (`docker compose up -d`), since `moav restart` reuses the old image

### Added
- **`moav doctor logs` check** — New diagnostic that scans `/var/lib/docker/containers/*/*-json.log` for files over 100 MB, prints them grouped by container name with total MB, and prompts interactively to truncate them in place. Helpful for clearing accumulated logs from pre-1.7.6 containers that were created before the `x-logging` rotation anchor was added (rotation only applies to containers created *after* the upgrade — pre-existing containers keep growing under Docker's unbounded default until they're recreated). Skips the prompt non-interactively (cron / piped runs) and prints the manual `truncate -s 0` command instead. Auto-prefixes `sudo` when not running as root
- **`XDNS_RESOLVERS` env var (multi-resolver fan-out for XDNS)** — New optional CSV env var (default `1.1.1.1,8.8.8.8`) wired into the client-side `xdns-config.json` finalmask settings. Enables Xray's per-PR-#5872 round-robin distribution of DNS queries across multiple public resolvers within a single mKCP session — higher throughput plus a real fallback when one resolver is rate-limited (e.g. during Iran shutdowns when `8.8.8.8` gets throttled or null-routed). Only applied to the DNS-tunnel-mode bundle (`xdns-config.json`); direct mode (`xdns-direct-config.json`) omits the field since it bypasses public DNS entirely. Set `XDNS_RESOLVERS=` (empty) to fall back to single-resolver legacy behavior

### Changed
- **`xray` image now installs the prebuilt release binary instead of compiling from source** — `Dockerfile.xray` downloads the official `Xray-linux-<arch>.zip` for the pinned tag (the same binary the client image already uses, FinalMask/XDNS included) and only falls back to a `go build` from source when the download is unavailable (e.g. GitHub blocked, or no asset for the target arch). This cuts the `xray` build from a multi-minute Go compilation to a few seconds. Source compilation was a leftover from the pre-1.7.4 era of building Xray-core from its `main` branch; now that builds are pinned to release tags, the prebuilt binary is functionally identical. The Go module-proxy resilience knobs below still apply to the fallback path
- **Resilient Go module fetching for source builds** — All services that compile Go from source (xray, amneziawg, dnstt, dns-router, snowflake, and the client image) now build with `GOPROXY=https://proxy.golang.org|https://goproxy.cn|direct` and `GOSUMDB=off`, exposed as overridable `.env` knobs and build args. The pipe (`|`) separator makes Go fall through to the next proxy on **any** error — including the `403 Forbidden` that Google's module CDN returns to a VPS under rate-limiting or regional restriction — whereas the previous comma (`,`) only fell through on 404/410 and would hard-fail the build (e.g. `klauspost/compress@v1.17.4: 403 Forbidden` mid-`xray` build even though the module exists). `goproxy.cn` is not subject to Google's CDN limits; `GOSUMDB=off` drops the matching dependency on Google's checksum server while module integrity stays verified against each upstream repo's committed `go.sum`. Override `GOPROXY`/`GOSUMDB` in `.env` to force Google-only or point at a private Athens mirror
- **`moav update` post-update guidance is now config-aware** — After a self-update pull, `moav update` diffs the pulled commits for changed server config templates (`configs/**/*.template`). When a template changed, it prints a complete ordered apply sequence — `moav build … --no-cache` → `moav bootstrap` (regenerate configs to pick up the change) → `moav regenerate-users` → `moav start` — instead of the previous bare `moav build` hint. This surfaces two non-obvious steps: (1) a config-template change generally wants a re-bootstrap to take effect, not just a rebuild, and (2) `moav build` doesn't recreate containers and `moav restart` reuses the old image, so `moav start` (`docker compose up -d`) is required to actually run rebuilt images. Detection is print-only by design — it never auto-rebuilds or restarts a running node
- **TROUBLESHOOTING.md "Disk space full"** — Documents in-place log truncation (`truncate -s 0` keeps the file descriptor live so Docker keeps writing without a service restart), the `--force-recreate` follow-up to enforce the 10m × 3 rotation policy on still-running pre-1.7.6 containers, and adds `docker builder prune -af` to the common-space-hogs list
- **Xray-core** — Updated v26.3.27 → v26.5.9 (six intermediate releases). Highlights since v26.3.27: **mKCP transport now defaults to an unaggressive congestion-control strategy** (v26.4.13, [#5890](https://github.com/XTLS/Xray-core/pull/5890)) — the old behavior multiplied the congestion window by 20× which got punished harder on lossy networks; the new default respects congestion control and is a free stability win for XDNS in heavily-throttled environments. **XHTTP client memory-leak fix in stream-up/one** (v26.5.9, [#6095](https://github.com/XTLS/Xray-core/pull/6095)) — automatic on rebuild. **XDNS finalmask now supports `resolvers` (client-side multi-resolver fan-out)** (v26.4.13, [#5872](https://github.com/XTLS/Xray-core/pull/5872)) — wired into MoaV's client bundles via the new `XDNS_RESOLVERS` env var (see Added). **XDNS server now uses a single UDP socket for multiple resolvers** (v26.4.25, [#5982](https://github.com/XTLS/Xray-core/pull/5982)) — automatic. Also: TLS outer ALPN camouflage option for WSS/HUS (v26.5.3, [#6034](https://github.com/XTLS/Xray-core/pull/6034)); FinalMask `bbrProfile` for QUIC variants (v26.5.3, [#5869](https://github.com/XTLS/Xray-core/pull/5869), not applicable to MoaV's current mKCP-based XDNS); header-custom finalmask programmable handshake templates (v26.4.15, [#5920](https://github.com/XTLS/Xray-core/pull/5920), MoaV uses `type: xdns` so not directly affected). **Config-schema rename** `clients` / `accounts` → `users` in inbound settings (v26.5.9, [#6083](https://github.com/XTLS/Xray-core/pull/6083)) — MoaV's templates (`configs/xray/config.json.template` and the dynamic `vless-xdns` inbound in `scripts/bootstrap.sh`) now emit `users`, but the rename is **backward-compatible**: Xray keeps `clients`/`accounts` as aliases, so an existing on-disk config keeps working with no re-bootstrap (see Upgrade Notes above)
- **telemt** — Updated 3.4.10 → 3.4.11. Highlights: persistent quota state (`general.quota_state_path`), REST quota-reset endpoint (`POST /v1/users/{username}/reset-quota`), optional strict config validation (`general.config_strict`), per-user source deny lists (`access.user_source_deny` with CIDR matching), and security hardening — constant-time API authorization-header comparison, fail-closed source-deny-list checks at TLS and MTProto handshake stages, rejection of untrusted PROXY-protocol sources before header parsing, and bounded control-plane HTTP timeouts. New TLS health metrics (profile state tracking) and class-based rejected-connection metrics are emitted automatically; existing Grafana panels keep working, dashboard refresh deferred to a follow-up. No new env knobs are exposed by MoaV — operators using the REST API directly can take advantage of the new features by editing `configs/telemt/config.toml`
- **wstunnel** — Updated 10.5.3 → 10.5.5. Bug fixes only: HTTP proxy password no longer leaks into logs ([#500](https://github.com/erebe/wstunnel/issues/500)), TLS platform provider no longer mis-used for DNS resolution ([#501](https://github.com/erebe/wstunnel/issues/501)), `read_system_conf` skipped on Android (improves mobile bundle compatibility), Rust toolchain bumped to 1.95. No CLI or config changes
- **DNS-tunnel docs — reachable-resolver guidance** — Added a new *Reachable DNS resolvers* subsection under `docs/protocols.md` XDNS, with short cross-refs from `docs/DNS.md` (DNS-tunnel section) and `docs/CLIENTS.md` (XDNS Tips). Explains that the right public DNS resolver changes per network during shutdowns (well-known resolvers like `1.1.1.1` / `8.8.8.8` are commonly throttled or null-routed), links to the [findns](https://github.com/SamNet-dev/findns) and [dns-mns](https://gitlab.com/E-Gurl/dns-mns) scanners, and ties the new `XDNS_RESOLVERS` env knob back to the same canonical guidance. The bundled per-user `xdns.txt` shows the actual resolvers the user's config is round-robining over and points to the same scanners. Client-guide HTML keeps its existing one-liner reference (unchanged scanner links, updated to note multi-resolver fan-out is on by default)

## [1.7.7] - 2026-05-01

### Added
- **Shadowsocks-2022 protocol** — New `ENABLE_SS=true` toggle adds a Shadowsocks-2022 inbound to the existing sing-box service (no new container, no new daemon). Defaults to `2022-blake3-aes-128-gcm` for multi-user support (sing-box's SS-2022 multi-user mode only supports the AES variants; `chacha20-poly1305` is single-user only). Per-user PSKs are generated at bootstrap and persisted under `state/users/<id>/shadowsocks.env`; the server PSK lives at `state/keys/shadowsocks-server.psk`. Bootstrap auto-regenerates the SS state if `SS_METHOD` changes and the saved PSK no longer matches the cipher key length. User bundles emit a standard `ss://` URI + QR + sing-box JSON, compatible with NekoBox / Hiddify / Streisand / sing-box clients and the Outline mobile app. Off by default; enable via `ENABLE_SS=true` in `.env` and re-bootstrap. Refs [#93](https://github.com/MotherofallVPNs/moav/issues/93)
- **Container log rotation** — All long-running services in `docker-compose.yml` now use a shared `x-logging` anchor that caps each container's `json-file` log at `max-size: 10m` × `max-file: 3` (~30 MB per container). Previously containers used the Docker default with no size cap, and chatty services (xray, sing-box, telemt, prometheus) could fill `/var/lib/docker/containers` over time on long-running VPS deployments
- **`DNSTT_VERSION` env knob** — dnstt builds (server + client) are now pinned to a configurable git tag (`v1.20260501.0` default) and tracked alongside the other component versions in `moav update` and `moav versions`. Was previously cloned at HEAD with no version visibility

### Fixed
- **dnstt-server silent stalls under load** — Updated dnstt to upstream `v1.20260501.0`, which fixes a bug where the server could keep accepting DNS queries but stop sending responses if `sendLoop` died on a transient `sendto: operation not permitted` (commonly triggered when the host's Netfilter conntrack table overflows under many concurrent users). Process now exits if either `recvLoop` or `sendLoop` returns, and `sendLoop` only logs (no longer dies on) most send errors. See [net4people/bbs#609](https://github.com/net4people/bbs/issues/609)
- **`moav user add` failing on `wireguard/server.pub` permission denied** — `wg-user-add.sh` defensively re-synced the server public key file on every run, but bootstrap chowns `configs/` to `0:1000` with `chmod -R g+r` (read-only for the admin container's uid 1000). The write failed and `set -euo pipefail` aborted the whole user-add flow. The sync is now best-effort: failed writes log a warning and the script proceeds with the in-memory key from `wg show` (which is authoritative)
- **dnstt build fails over bamsoftware.com dumb HTTP** — `Dockerfile.dnstt` and the dnstt-client builder stage in `Dockerfile.client` used `git clone --depth 1 --branch ${DNSTT_VERSION}`, which requires smart-HTTP upload-pack. bamsoftware.com serves git as a static Apache directory and rejected the request with exit 128. Switched to a full clone + `git checkout ${DNSTT_VERSION}` (tag pinning preserved)

## [1.7.6] - 2026-05-01

### Added
- **telemt container healthcheck** — Wired up the `telemt healthcheck … --mode liveness` subcommand (added upstream in 3.4.3) as a Docker healthcheck on the telemt service. `docker compose ps` and `moav doctor` now reflect actual daemon liveness instead of just process-up state

### Changed
- **telemt** — Updated 3.3.39 → 3.4.10. Highlights since 3.3.39: configurable mask timeouts and unlimited `mask_relay_max_bytes` (3.4.0/3.4.5), traffic-control + weighted fairness + 3-leveled pressure model (3.4.1/3.4.4), TLS 1.2/1.3 correctness in fronting + full ServerHello + ALPN in TLS Fetcher (3.4.6), unknown-SNI reject-handshake option (3.4.4), bounded relay queues by bytes (3.4.7), restored active-IP observability for users without unique-IP limits (3.4.8), TimeWindow IP-limit fix and atomic config Includes (3.4.9), and TLS full-cert budget bookkeeping + IP-tracker refactor (3.4.10). No config-file changes required — MoaV's existing `[censorship]` and `[server.api]` sections remain compatible
- **wstunnel** — Updated 10.5.2 → 10.5.3 (proxy-protocol IP-family-mismatch workaround, log-noise reduction, deps bump)
- **Grafana Conduit dashboard** — Region panels now show `CODE: Country Name` (full ISO 3166-1 set, 249 mappings) instead of bare 2-letter codes; *Connected Clients by Region* enlarged and joined by a sortable Mean/Max/Last stats table (PR [#91](https://github.com/MotherofallVPNs/moav/pull/91), thanks @jSFBay)

## [1.7.5] - 2026-04-12

### Added
- **`moav switch-dns`** — New command to switch active DNS tunnel(s) on port 53. Supports single tunnels (`xdns`, `dnstt`, `slipstream`) and same-group combos (`dnstt+slipstream` via dns-router). Flips `ENABLE_*` flags, swaps `PORT_DNS`/`PORT_XDNS`, stops old services, starts new profile. Pre-flight checks for missing state keys (dnstt/slipstream) and offers to re-run bootstrap before starting containers that would otherwise crash-loop
- **`moav doctor conflicts`** — New diagnostic check for DNS tunnel port-group conflicts: multiple groups enabled in `.env`, multiple groups running, config/runtime drift, and dns-router crash loops. Uses a "port group" model where tunnels in the same group (e.g. dnstt+slipstream share dns-router) coexist via subdomain routing, while tunnels in different groups conflict on port 53
- **Per-service state key checks in `moav doctor config`** — Detects when an enabled service (dnstt, slipstream, wireguard, amneziawg) is missing its key files, which previously only surfaced as silent container crash loops

### Changed
- **DNS tunnel defaults flipped** — `ENABLE_DNSTT=true` and `ENABLE_SLIPSTREAM=true` are now the defaults; `ENABLE_XDNS=false`. Rationale: dnstt+Slipstream have broader client-ecosystem support (standalone binaries on 25+ platforms) while XDNS requires a FinalMask-aware Xray client (Happ, Xray CLI). `PORT_DNS=53` and `PORT_XDNS=5353` are the new default port assignments. Switching is a one-command operation via `moav switch-dns xdns`. `moav update` runs an automatic migration that detects sparse `.env` files and pins explicit values based on currently-running containers before `check_env_additions` appends the new defaults — existing installs are never silently flipped
- **`moav start` blocks DNS tunnel conflicts** — Previously only warned; now hard-fails when starting a profile would put tunnels from different port groups on port 53. `--force` bypasses the check. Same-group tunnels (dnstt+slipstream) still allowed to coexist via dns-router multiplexing
- **`dns_tunnels_running` detection for shared containers** — xray serves both XHTTP and XDNS; previously "xray container running" was mis-reported as "xdns running" even when `ENABLE_XDNS=false`. Now requires the enable flag to be true for tunnels on shared containers
- **telemt** — Updated to 3.3.39 (memory hard-bounds, TLS fronting hash compact cert, bounded retries, build info metrics)
- **TrustTunnel** — Updated server to v1.0.33 (deep-link DNS upstreams and server display names)
- **TrustTunnel Client** — Updated to v1.0.49 (deep-link import, DNS socket hardening, `dns_upstreams` moved to `[endpoint]` section)

### Fixed
- **GeoIP database download during bootstrap was slow** — Switched `geoip-updater` from `python:3.11-alpine` (~50 MB) to `curlimages/curl:latest` (~9 MB), eliminating the in-container `apk add curl` step that ran on every invocation. First-run bootstrap is faster and subsequent GeoIP refreshes are near-instant
- **dns-router crash loop under port 53 conflict** — Previously when both XDNS (via xray) and dnstunnel profile were started, dns-router would infinitely restart trying to bind host port 53 already held by xray. Now blocked at `moav start` with a clear error message pointing to `moav switch-dns`
- **Silent dnstt/slipstream crash loops on missing keys** — When `ENABLE_DNSTT=true` or `ENABLE_SLIPSTREAM=true` were set after initial bootstrap, containers started but waited indefinitely for key files that were never generated. `moav switch-dns` now detects missing keys pre-start and offers to bootstrap; `moav doctor` flags the condition explicitly

## [1.7.4] - 2026-03-27

### Added
- **Connection inspector** — `./scripts/inspect-connections.sh` parses sing-box logs with GeoIP country lookup. Filter by country, time range, CSV/JSON export. Shows source IPs, destinations, users, inbounds, error rates per IP
- **Shell completions auto-install** — `moav install` now adds completions to `.bashrc`/`.zshrc` and sources them immediately (no shell restart needed)

### Changed
- **Xray-core** — Updated to v26.3.27 (was building from main branch). Now pinned to release tags for reproducible builds. Key improvements: mKCP ACK fix (better XDNS stability), new Finalmask obfuscation methods (header-custom, Sudoku), XHTTP/H3 with BBR congestion control, expanded mKCP TTI range (10-5000ms)
- **telemt** — Updated from 3.3.28 to 3.3.32. DPI evasion hardening, adaptive TLS fingerprint profiles (Chrome/Firefox/TLS1.2 cascade), parallel health checks, improved concurrency model
- **XHTTP share links** — Added `headers=chrome` parameter for User-Agent spoofing across all HTTP headers (Xray v26.3.27 feature)
- **XDNS client instructions** — Updated to reference Xray v26+, Happ listed for all platforms
- **Shell completions** — Added `donate`, `admin`, `xhttp` profile, `xray` service, all monitoring exporters, service aliases, `--local` build targets
- **OPSEC guide rewrite** — Docker/UFW bypass warning with three mitigation options (IP whitelist, localhost binding, ufw-docker). Admin/monitoring access control section. Docker security hardening documentation. Updated commands, checklist, and monitoring instructions
- **MahsaNet bulk donation** — Adaptive rate limiting: 1s between calls, increases to 3s after first 429. Retries extract wait time from API response

### Fixed
- **`dnstunnel` profile started when disabled** — Hardcoded fallback profile list included `dnstunnel` even when `ENABLE_DNSTT=false`. Now respects `ENABLE_*` flags
- **MkDocs tables not rendering** — 8 tables across 3 docs missing required blank line before table markup
- **Slipstream authoritative mode port** — Direct connection instructions now use `${PORT_DNS}` instead of hardcoded port 53

## [1.7.3] - 2026-03-24

### Added
- **Telemt teardown monitoring** — New Grafana dashboard panels for ME writer teardowns (attempts by reason/mode, success rate, escalations, duration) and exporter metrics from telemt 3.3.27+ API
- **CloudFront troubleshooting** — Diagnostic steps and fix commands for `bad "Sec-WebSocket-Key" header` errors in `docs/TROUBLESHOOTING.md` and `docs/DNS.md`
- **Xray and WireGuard in admin dashboard** — Services grid now includes xray (XHTTP/XDNS) and wireguard; users table shows XHTTP and XDNS protocol tags
- **MahsaNet setup prompt** — Admin dashboard shows collapsed setup section with instructions when MahsaNet API key is not configured
- **Happ client** — Added to all platform client app tables on website and READMEs

### Changed
- **Telemt** — Updated from 3.3.23 to 3.3.28
- **MahsaNet donation rate limiting** — Admin dashboard now pauses every 8 API calls and retries on HTTP 429 with extracted wait time (matches CLI behavior)
- **Admin dashboard mobile layout** — Users table horizontally scrollable, forms stack vertically, protocol checkboxes wrap
- **Admin collapse/panel behavior** — Collapsing a section auto-closes any open create/donate panel; panels expand section when opened
- **README cleanup** — Both EN and FA READMEs updated with current commands (`doctor`, `donate`, `admin password`), removed verbose sections, added admin credentials note
- **Website metadata** — Updated to 16+ protocols, added XDNS/FinalMask/Happ to SEO, version bumped to 1.7.3
- **CloudFront docs** — Added `CDN_TRANSPORT=ws` requirement warning, origin/viewer protocol clarification, fix-existing-distribution CLI commands

### Fixed
- **Admin user creation permission error** ([#85](https://github.com/MotherofallVPNs/moav/issues/85)) — `configs/sing-box/` and other config directories now get `chmod a+rwX` in admin entrypoint; `user-add.sh` uses `su-exec root` fallback when `sudo` is unavailable (admin container)
- **MahsaNet donate panel hidden when collapsed** — Panel CSS exclusion and section auto-expand on toggle

## [1.7.2] - 2026-03-22

### Added
- **DNS zone file export** — `moav doctor` generates a BIND-format zone file (`outputs/dns-records.txt`) with all required DNS records, importable into Cloudflare; includes all protocols even when disabled for easier setup
- **XDNS NS record in DNS setup table** — Bootstrap DNS configuration table now includes XDNS NS delegation (`x.domain`) and a "Used by" column showing which protocols need each record
- **Happ client** — Added to all protocol client app tables in user bundle (iOS, Android, Desktop)
- **XHTTP tag** — Added to Xray-core client app listings
- **XDNS documentation** — Added NS delegation step and port configuration notes to `docs/DNS.md`

### Changed
- **Default protocol toggles** — XDNS and XHTTP now enabled by default; dnstt and Slipstream disabled by default. XDNS uses the latest Xray-core FinalMask technology that is currently working in the most restrictive environments. To use dnstt/Slipstream instead, set `ENABLE_XDNS=false` and `ENABLE_DNSTT=true` in `.env`
- **`PORT_DNS` default** — Changed from `53` to `5353` in `.env.example` to avoid port 53 conflict with XDNS (which is now enabled by default)
- **Docker Compose security hardening** (PR [#81](https://github.com/MotherofallVPNs/moav/pull/81)) — `cap_drop: ALL` with selective `cap_add`, `read_only: true`, `no-new-privileges`, resource limits per service; removed `privileged: true` from WireGuard/AmneziaWG; `gosu` → `setpriv` for capability retention through user switch
- **User bundle template cleanup** — Removed all "When to use" sections; replaced per-protocol "Download Client" blocks with links to unified apps table; streamlined XDNS Telegram proxy instructions
- **CLI help reorganized** — Grouped commands into logical sections (Setup, Services, Users, Donate & Test, Backup & Migration); removed duplicate Migration section; trimmed examples
- **Monitoring prompt** — `ENABLE_MONITORING` no longer pre-set to `false` in `.env.example`; users are now prompted during bootstrap whether to enable monitoring
- **GitHub release action** — Title format changed from "MoaV vX.Y.Z" to "vX.Y.Z"; documentation links updated to moav.sh/docs

### Fixed
- **XDNS user bundle not generated during bootstrap** — `generate-user.sh` now creates `xdns-config.json` and `xdns-direct-config.json` (previously only generated by `singbox-user-add.sh` on host)
- **XDNS user bundle not replaced in `user-add.sh`** — `{{CONFIG_XDNS}}` and `{{CONFIG_XDNS_DIRECT}}` placeholders were not being replaced when creating users from the admin dashboard; added file-based Python replacement
- **Port 53 conflict on fresh install** — Bootstrap and `moav start` now check for systemd-resolved when XDNS is enabled (not just dnstt/Slipstream); auto-disables dnstt/Slipstream if XDNS is active to prevent port 53 double-bind
- **`moav migrate-ip` missing protocols** — Added IP migration for AmneziaWG, Telegram MTProxy, XHTTP, CDN, TrustTunnel, XDNS, and README.html
- **Admin dashboard user creation permission error** — Entrypoint now pre-creates required directories (`outputs/bundles`, `state/users`, etc.) before dropping privileges
- **Bootstrap config permissions** — Generated configs now group-readable (`chown 0:1000`, `chmod g+r`) for non-root admin container
- **`copyConfig()` broken for multiline configs** — Removed guard that blocked copying JSON config blocks; added fallback copy methods
- **Let's Encrypt certificate generation failed** — Decoy nginx missing `NET_BIND_SERVICE` capability (couldn't bind port 80 for ACME challenge); certbot blocked by `read_only: true`
- **Grafana proxy "Host Error"** — Missing `NET_BIND_SERVICE` capability and `/var/log/nginx` tmpfs
- **Grafana plugin install "no space left"** — `/tmp` tmpfs increased from 10MB to 100MB
- **GeoIP database download failed on bootstrap** — `read_only: true` blocked `apk add curl` in geoip-updater container
- **Telemt "Read-only file system" warning** — Added `/app/cache` tmpfs for beobachten snapshot writes
- **Conduit entrypoint** — Fixed `setpriv` compatibility with `no-new-privileges` by adding required capabilities
- **Bash 3.x compatibility** — Replaced `declare -A` associative array (bash 4+ only) with function-based lookup for `--local` build map

## [1.7.0] - 2026-03-19

### Added
- **XDNS protocol (VLESS+mKCP+DNS)** — DNS tunnel via Xray-core FinalMask, encodes VPN traffic inside DNS-like packets for use during heavy internet shutdowns
  - Runs as additional inbound in existing xray container on port 53 (direct, bypasses dns-router)
  - Mutually exclusive with dnstt/Slipstream (both use port 53) — `moav doctor` warns about conflicts
  - Server MTU 900 (return path), client MTU configurable (35/67/130) based on DNS resolver compatibility
  - Client config generated as JSON file in user bundles with Telegram SOCKS proxy deep link
  - Per-inbound traffic stats on Grafana: XDNS vs XHTTP traffic breakdown
  - Best for Telegram and chat apps — not fast enough for web browsing
  - Requires FinalMask-capable client (Happ beta, Xray CLI)
- **Xray-core built from source** — Dockerfile changed from pre-built binary to Go multi-stage build from main branch, ensuring latest FinalMask/XDNS support and PR #5773 mKCP MTU fix
- **`moav doctor` command** (PR [#79](https://github.com/MotherofallVPNs/moav/pull/79)) — 9 diagnostic checks:
  - `docker` — Docker daemon, Compose version, disk usage
  - `memory` — RAM availability, warns if too low for monitoring
  - `disk` — Free disk space with cleanup suggestions
  - `dns` — DNS records for all enabled protocols including XDNS NS delegation
  - `services` — Enabled vs running containers, crash-loop detection
  - `config` — Bootstrap status, config file existence
  - `ports` — Port availability, systemd-resolved conflicts, XDNS/dnstt port 53 conflict
  - `env` — Missing `.env` variables compared to `.env.example`
  - `updates` — Version check against latest GitHub release
- **Xray per-inbound traffic metrics** — `xray_inbound_upload_bytes` and `xray_inbound_download_bytes` with inbound tag label; Grafana panels: "Traffic by Protocol" (timeseries) and "Protocol Traffic Total" (table)

### Fixed
- **DNS NS delegation check** — Fixed `dig +short NS` not returning subdomain NS records; now queries authoritative nameserver's AUTHORITY section
- **Xray user-add to all VLESS inbounds** — New users are added to both `vless-xhttp-reality` and `vless-xdns` inbounds (previously only XHTTP)
- **dns-router graceful exit** — Exits cleanly (exit 0) when no routes configured (XDNS mode), instead of fatal error

### Fixed
- **`moav migrate-ip` missing protocols** — Added IP migration for AmneziaWG, Telegram MTProxy, XHTTP, CDN, TrustTunnel, XDNS, and README.html user bundles
- **Bootstrap config permissions** — Generated configs now group-readable for non-root admin container (`chown 0:1000`, `chmod g+r`)

### Changed
- **telemt** updated to [3.3.23](https://github.com/telemt/telemt/releases/tag/3.3.23)
- **XDNS/dnstt mutual exclusion** — Port 53 can only be used by one DNS tunnel at a time; `moav doctor` and `moav start` warn about conflicts
- **ENABLE_XDNS defaults to false** — opt-in to avoid port 53 conflict with existing dnstt/Slipstream setups

## [1.6.2] - 2026-03-17

### Added
- **`moav donate` unified donation hub** — Shows all 3 services (MahsaNet, Conduit, Snowflake) with live stats, interactive wizard with action menu, setup for all services
- **`moav donate status`** — Live stats for all donation services: MahsaNet config counts, Conduit connected clients and bandwidth, Snowflake people served and bandwidth relayed
- **`moav donate setup`** — Configure Conduit bandwidth/max clients and Snowflake bandwidth/capacity from CLI, with automatic container restart
- **`moav donate info`** — Show Psiphon Conduit Ryve deep link and QR code with usage instructions
- **Telemt anti-DPI tuning documentation** — Collapsible reference in protocols.md with all 17 settings grouped by purpose
- **Grafana browser tab differentiation** — Title changed to "MoaV Grafana" to distinguish from admin dashboard tab; favicon copied to both `img/` and `build/img/` paths; HTML `<title>` tag patched as reliable fallback

### Fixed
- **MahsaNet 429 rate limiting** — Donate flow now detects HTTP 429 throttling, waits the specified cooldown, and retries automatically (no more lost configs during bulk donation)
- **Snowflake stats query** — Fixed `localhost` → `127.0.0.1` for Alpine BusyBox wget IPv6 resolution issue
- **Conduit stats query** — Use `curl` first (conduit has curl, not wget)
- **`_format_bytes_sh`** — Replaced `bc` dependency with portable `awk` arithmetic

### Changed
- **telemt** updated to [3.3.20](https://github.com/telemt/telemt/releases/tag/3.3.20) — draining writers threshold, max_connections limit, per-user IP limit inheritance, data path option

## [1.6.1] - 2026-03-15

### Fixed
- **Xray Stats API traffic parsing** — Output is JSON format, not protobuf text; replaced regex parser with `json.loads()` for correct per-user traffic metrics
- **Xray Stats API `-reset` flag** — Removed `-reset` flag that returned empty values when delta was 0; now reads cumulative values (Prometheus handles rate calculation)
- **sing-box Clash API authentication** — Fixed secret loading from state volume (`/state/keys/clash-api.env`) and auth method (`Authorization: Bearer` header)
- **Bootstrap `local` outside function** — `local` keyword on line 64 caused `bootstrap.sh` to fail in domainless mode ([#77](https://github.com/MotherofallVPNs/moav/issues/77))
- **DNS port 53 check on `moav start all`** — No longer prompts to disable systemd-resolved when DNS tunnels are disabled (`ENABLE_DNSTT=false`)
- **Double monitoring prompt** — `moav start all` no longer asks "Enable monitoring?" twice when `ENABLE_MONITORING=false`
- **Grafana geo panels not rendering** — Moved nested panels to top-level (Grafana requires uncollapsed row children at top level)
- **Grafana geo table empty** — Changed table queries from ephemeral gauge (`active_users_by_country`) to cumulative counter (`connections_by_country`) for sing-box/xray; changed WG/AWG to `count by (country) (peer_active)` to show all peers

### Changed
- **Xray Grafana dashboard layout** — Reorganized panels: User Details table moved to same row as Connection Rate and Connections by User

## [1.6.0] - 2026-03-15

### Added
- **GeoIP country labeling** — Country-level user distribution on Grafana dashboards
  - DB-IP Lite database (free, no API key, local lookups, zero external API calls at runtime)
  - `geoip-updater` one-shot service downloads the MMDB database into shared volume
  - sing-box and xray exporters extract client source IPs from logs, expose `*_connections_by_country` and `*_active_users_by_country` metrics
  - WireGuard and AmneziaWG exporters add `country` label to per-peer metrics, expose `*_active_peers_by_country` aggregate
  - Grafana dashboards: "Geographic Distribution" row with donut pie chart and sorted country table on all 4 dashboards
  - Graceful degradation: missing GeoIP DB returns "XX", existing metrics unaffected
- **Non-root containers** (PR [#68](https://github.com/MotherofallVPNs/moav/pull/68)) — All service containers run as non-root `moav` user
  - `setcap` for privileged port binding (sing-box, wstunnel, telemt, nginx, trusttunnel)
  - `gosu`/`su-exec` privilege drop pattern for services needing root-owned volume fixup
  - Docker socket proxy (`tecnativa/docker-socket-proxy:v0.4.2`) replaces raw socket mount for admin
  - `.dockerignore` prevents secrets from leaking into build context
- **Telemt anti-DPI tuning** — Configurable anti-censorship settings for MTProxy
  - Keepalive payload randomization, timing jitter, warmup jitter, pool hardswap
  - Fast reconnect backoff, config stability snapshots, STUN TCP fallback
  - All 17 settings configurable from `.env` with documentation and upstream doc links
  - Telemt REST API exporter with Grafana panels (ME pool, DC availability, upstream quality, NAT type)
- **Xray Stats API integration** — Per-user upload/download traffic metrics via `-reset` flag for correct incremental accumulation
- **Admin dashboard overhaul** — Collapsible MahsaNet/Users sections, Prometheus-backed aggregate stats (active users, total users, connections, traffic across all protocols), improved footer with server info and live uptime, toast notifications replacing browser alerts
- **`moav donate` command refactor** — Flat command structure (`moav donate`, `moav donate setup`, `moav donate list`, `moav donate delete`) replacing nested `moav donate mahsanet --flag` pattern; interactive wizard with service auto-selection
- **Bootstrap Docker optimization** — sing-box binary downloaded directly instead of pulling full container image (fixes hang in censored networks, [#75](https://github.com/MotherofallVPNs/moav/issues/75)); scripts volume-mounted instead of COPY'd; cached image reuse on subsequent runs

### Fixed
- **Xray IPv6 "network unreachable" errors** — Added blackhole outbound + routing rule to silently drop IPv6 traffic (`::/0`), fixing slowness caused by clients sending raw IPv6 addresses
- **Xray per-user traffic Grafana panels empty** — `statsquery` without `-reset` returns cumulative values causing double-counting; added `-reset` flag and fallback binary path
- **Bootstrap invalidating user bundles** — `generate-user.sh` now guards each protocol with file existence checks, only regenerates when configs are missing or `FORCE_REGENERATE` is set
- **Bootstrap failing for all users on single failure** — Made `generate-user.sh` calls non-fatal (`|| log_error`) so one user's failure doesn't prevent server config generation
- **sing-box cert permission denied after non-root migration** — Entrypoint copies certs to `/tmp/certs/` and rewrites config paths before privilege drop
- **TrustTunnel `sed` on read-only filesystem** — Configs copied to `/tmp/trusttunnel/` before `sed` cert path rewrite
- **TrustTunnel `exec failed: operation not permitted`** — Added `cap_add: NET_ADMIN` to docker-compose for `gosu` + `setcap` to work
- **Conduit `/data` permission denied** — Added `gosu` privilege drop with `chown` for root-owned volumes from pre-migration runs
- **Admin outputs/bundles write permission** — Entrypoint `chown`s writable mounts before `su-exec` privilege drop
- **dnstt/slipstream `depends on undefined service`** — Removed cross-profile `depends_on: sing-box` that broke `moav start dnstunnel` without proxy profile
- **MahsaNet health display `{}%` / `[object Object]`** — Fixed CLI jq filter and dashboard JS to handle non-numeric `health_status_percent` from API
- **wstunnel missing `setcap`** — Added `setcap cap_net_bind_service` for port 443 binding as non-root
- **Xray user-add targeting wrong inbound** — `singbox-user-add.sh` added users to `inbounds[0]` (api-in) instead of the VLESS inbound; fixed to target by tag `vless-xhttp-reality`
- **sing-box GeoIP Clash API auth** — Fixed secret loading from state volume (`/state/keys/clash-api.env`) and auth method (Bearer header)

### Changed
- **Renamed** `telemt-api-exporter` to `telemt-exporter` across all files
- **Exporter build contexts** changed to `./exporters` for shared `geoip.py` module access
- **sing-box version** bumped to 1.13.2 for bootstrap container

## [1.5.1] - 2026-03-14

### Added
- **XHTTP protocol (VLESS+XHTTP+Reality)** — New protocol powered by Xray-core, enabled by default
  - Full bootstrap integration: Xray config generation, user management, bundle generation
  - `moav user add` generates XHTTP share links, human-readable config, and QR codes
  - Donate path support: XHTTP configs can be donated via MahsaNet (CLI and admin dashboard)
  - Client support: `moav client --test` and `moav client --connect` support XHTTP via Xray-core binary
  - Works in domainless mode (uses Reality TLS camouflage, no domain needed)
  - Independent `XHTTP_REALITY_TARGET` config for separate SNI from Reality
- **AWS CloudFront CDN documentation** — Alternative CDN option for regions where Cloudflare is blocked
  - sslip.io workaround for CloudFront's domain-only origin requirement
  - Both Web UI and CLI setup instructions
- **Reality target (SNI) selection guide** — New "Choosing a Reality Target" section in SETUP.md
  - TLS 1.3 + H2 verification command
  - Strategy guide for censored regions (prefer domestic, high-traffic domains)
  - Example targets for Iran (blubank.com, divar.ir, snapp.ir)
- **XHTTP in client Docker image** — Xray-core binary added to `Dockerfile.client` for XHTTP test/connect
- **Xray Grafana monitoring dashboard** — Per-user connection metrics for XHTTP via log-based exporter
  - Total Connections, Active Users, Total Users stat panels
  - Connections & Users over time, Connection Rate time series
  - Per-user connections breakdown and User Details table
  - New `xray-exporter` service (Prometheus metrics on port 9103)

### Fixed
- **XHTTP menu showing "disabled" despite `.env` being correct** — Logic bug in `moav.sh`: `xhttp_enabled` was initialized to `false` and the condition could never set it to `true`
- **XHTTP user bundles not generated on `moav user add`** — `singbox-user-add.sh` was completely missing XHTTP support; added Xray config addition, file generation, and container restart
- **XHTTP donate mode broken** — Both `user-add.sh` and `generate-single-user.sh` were missing XHTTP toggle in donate mode
- **`.env` variable reading with inline comments** — `get_env_val` returned values with trailing comments (e.g., `true # comment`), causing false negatives
- **Admin password reset not updating Grafana** — `moav admin password` now resets the password in Grafana as well
- **Bootstrap logging wrong message when Reality keys exist** — Incorrectly reported generating new keys when reusing existing ones
- **Regenerate block using raw `grep | cut`** — Replaced with `get_env_val` calls for consistent `.env` parsing
- **MahsaNet donate list column alignment** — Fixed URL truncation overflow and misaligned `Used` column
- **XHTTP share link naming** — Changed from `#username-xhttp` to `#MoaV-XHTTP-username` to match other protocols' naming convention

### Changed
- **XHTTP enabled by default** — `ENABLE_XHTTP=true` in `.env.example` (was opt-in `false`)
- **"domain-less" → "domainless"** — Consistent terminology across all docs, scripts, and UI
- **Xray-core** updated to 26.2.6
- **CloudFront docs** — Corrected origin setup (requires domain name, not IP), fixed CLI install link, added `aws sso login` option

## [1.4.7] - 2026-03-14

### Added
- **MahsaNet config donation** — Donate VPN configs to MahsaServer.com (Mahsa VPN app, 2M+ users in Iran) directly from the admin dashboard ([#69](https://github.com/MotherofallVPNs/moav/issues/69))
  - Protocol selection via checkboxes (Reality, Hysteria2, Trojan, CDN, XHTTP, Telegram)
  - `MAHSANET_API_KEY`, `MAHSANET_PROTOCOLS`, `MAHSANET_POOL` config options in `.env`
  - "Donated" tag displayed on admin dashboard for donated configs
  - `DONATE_ONLY_PROTOCOLS` generated only when donation is active
  - Telegram proxy included in default donated protocols
- **`moav admin password` command** — Reset admin dashboard password from the CLI ([#70](https://github.com/MotherofallVPNs/moav/issues/70))
- **MkDocs documentation site** — Project documentation now served via MkDocs with philosophy, protocols, quick-start, and OPSEC pages
- **MahsaNet documentation** — Setup guide for MahsaNet donation flow in SETUP.md and CLI.md

### Fixed
- **Admin dashboard double submission** — Prevented duplicate form submissions from the dashboard
- **Admin password in domainless mode** — Fixed password setup failing without a domain ([#70](https://github.com/MotherofallVPNs/moav/issues/70))
- **Admin container not reflecting password reset** — Container now properly rebuilds to pick up new credentials
- **MahsaNet donation URL** — Fixed incorrect API endpoint for config donation
- **MahsaNet Telegram donation** — Fixed Telegram proxy submission and disabled it by default for MahsaNet
- **`moav build` with multiple services** — Fixed bug when building multiple services in one command
- **Admin dashboard auto-refresh removed** — No more 60-second auto-reload; replaced with manual "Refresh" button in MahsaNet section

### Changed
- **telemt** updated to 3.3.16
- **TrustTunnel** updated to 1.0.17
- **TrustTunnel Client** updated to 1.0.23
- **Admin dashboard** — Default ad URL changed to vahidonline; prefix handling uses `continue` instead of `rewrite`

## [1.4.5] - 2026-03-09

### Fixed
- **Snowflake build failing in Russia** — `git clone` from `gitlab.torproject.org` times out in countries where it's blocked; replaced with `go install` via Go module proxy (`proxy.golang.org`, Google CDN) which bypasses the block. Applies to both `Dockerfile.snowflake` (proxy) and `Dockerfile.client` (snowflake-client)

### Changed
- **DNS documentation refreshed** — New "Do I Need a Domain?" section, domain-less mode guide, split port forwarding tables (domain-less vs with domain), all protocols/ports updated, Raspberry Pi tips, CGNAT troubleshooting
- **telemt** updated to 3.3.14
- **TrustTunnel** updated to 1.0.13
- **TrustTunnel Client** updated to 1.0.19

## [1.4.4] - 2026-03-03

### Added
- **Auto-detect missing `.env` variables** — `moav update` now compares your `.env` with `.env.example` and offers to auto-add new variables with defaults (timestamped separator for easy review)
- **CDN WS path auto-generation** — Bootstrap generates a random realistic API-like path (e.g., `/api/v3/storage/download/update-bundle-4821.bin`) instead of the obvious `/ws`, persisted in state for consistency across regenerations
- **HTTPUpgrade as default CDN transport** — Less fingerprinted by DPI than WebSocket; configurable via `CDN_TRANSPORT` env var (`httpupgrade` or `ws`)
- **TLS fingerprint randomization** — All protocols now use `fp=random` (rotates real browser fingerprints: Chrome, Firefox, Safari, Edge) instead of hardcoded `chrome`
- **Domain naming strategy guide** — New section in DNS docs with good/bad domain name examples and CDN subdomain advice for DPI evasion
- **CDN split SNI/Address/Host** — Client configs now use root domain as TLS SNI (less suspicious to DPI than `cdn.domain.com`), with CDN subdomain only in the encrypted Host header for Cloudflare routing. Optional `CDN_ADDRESS` for full domain separation (`CDN_SNI`, `CDN_ADDRESS` env vars)
- **Cloudflare SSL Flexible requirement** — Added clear documentation about SSL mode requirement across DNS, Setup, and Troubleshooting docs (prevents 525 errors)
- **Shell autocompletion** — `moav install` now installs bash/zsh completions for all commands, subcommands, services, profiles, and protocols; `moav uninstall` removes them
- **Admin dashboard redesign** — Services displayed as cards with auto-fill grid layout, green border for running services; favicon and logo in browser tab/header; centered footer with version and GitHub link
- **`moav user revoke` telemt support** — Revoking a user now removes their MTProxy secret from all three telemt config sections and restarts telemt

### Fixed
- **`moav update` crashing silently** — `check_component_versions()` failed under `set -euo pipefail` when version variables (e.g., `TELEMT_VERSION`, `SLIPSTREAM_VERSION`) were missing from older `.env` files; grep returning exit code 1 killed the script before reaching `check_env_additions()`
- **`moav logs <service>` showing all containers** — Service names like `slipstream` were resolved as profile aliases (→ `dnstunnel`), causing `--profile dnstunnel` to show all DNS tunnel services; now checks exact profile names first, then falls back to service resolution
- **Domainless mode `unbound variable` crash** — `TROJAN_LINK`, `HY2_LINK`, and their IPv6 variants were referenced unconditionally but only set when a domain is configured; all references now guarded with `[[ -n "${VAR:-}" ]]`
- **`moav uninstall` aborting on root-owned files** — Docker-created files under `configs/`, `state/`, `outputs/` are owned by root; `set -euo pipefail` + `rm` = permission denied = script abort; now uses `_wrm()` helper with sudo fallback
- **Permission denied on `state/users/` and `configs/`** — Docker containers create directories as root; non-root users couldn't write when adding/revoking users; added sudo mkdir/chmod fallback in user-add and user-revoke scripts
- **`mv` interactive prompt on Debian/Ubuntu** — Default `mv -i` alias caused scripts to hang waiting for confirmation; all `mv` calls now use `mv -f` across all scripts
- **`xxd: command not found` on minimal systems** — Replaced all `xxd -p` usage with POSIX-portable `od -An -tx1 | tr -d ' \n'` (xxd requires vim package, not installed on minimal Raspberry Pi OS)
- **Docker Compose service status checks always returning true** — `docker compose ps --status running` returns exit code 0 with only a header row even when no containers match; all service-running checks now use `tail -n +2 | grep -q .` to skip the header and verify actual container output exists
- **User add failing when WireGuard not running** — Config file existing was enough to trigger WireGuard peer add attempt; now checks if the Docker service is actually running first, skips gracefully with info message if not
- **Snowflake dashboard false positive** — `check_service_status("snowflake")` was hardcoded to return `"running"`; changed to `"unknown"` with distinct `?` indicator and hover tooltip explaining host networking limitation
- **AmneziaWG `awg` binary missing from Docker image** — Built in multi-stage builder but never copied to final image; added `COPY --from=builder /usr/bin/awg /usr/bin/awg`
- **Grafana dashboard starring silently failing** — `star_dashboards()` used GNU wget flags (`--user`, `--password`, `--auth-no-challenge`) unsupported by BusyBox wget in the official Grafana Alpine image; replaced with `--header "Authorization: Basic ..."` which works everywhere. Also added missing `moav-amneziawg` to star list
- **Dashboard user protocol tags incomplete** — telemt detection checked wrong filename (`telegram-mtproxy.txt` instead of `telegram-proxy-link.txt`); added missing dnstt and Slipstream protocol detection

### Changed
- **CDN bundle files renamed** — `cdn-vless-ws-singbox.json` → `cdn-vless-singbox.json`, `cdn-vless-ws.txt` → `cdn-vless.txt` (reflects transport-agnostic naming)

## [1.4.1] - 2026-03-02

### Added
- **Telegram MTProxy (telemt)** — Rust-based MTProxy with Fake-TLS V2 for direct Telegram access in censored regions
  - New `telemt` service on port 993/tcp (IMAPS port — blends with expected TLS traffic)
  - Fake-TLS V2: real certificate emulation, timing simulation, ALPN enforcement (mimics `dl.google.com`)
  - Per-user 32-hex secrets with configurable connection limits (`TELEMT_MAX_TCP_CONNS`, `TELEMT_MAX_UNIQUE_IPS`)
  - `tg://proxy` and `https://t.me/proxy` links auto-generated in user bundles with QR codes
  - No domain required — works with IP address only (fake-TLS domain is for DPI evasion, not DNS)
  - No client binary needed — users connect via official Telegram app
  - Profile: `telegram` (aliases: `tg`, `mtproxy`, `telemt`)
  - `ENABLE_TELEMT=true` by default
- **Telegram MTProxy Grafana Dashboard** — Per-user connection monitoring
  - Active Users, Total/Bad Connections, Handshake Timeouts, Uptime stat panels
  - Connection Rate, Active Connections & Users, Bandwidth Rate time series
  - Per-user breakdown: Active Connections by User, Unique IPs by User
  - Per-User Details table and ME Health (Messaging Engine) charts
- **`moav user add` telemt integration** — New users automatically get MTProxy secrets and `tg://proxy` links

### Fixed
- **Grafana proxy 502 errors** — Race condition where grafana-proxy started before Grafana was ready; added readiness wait loop
- **Grafana dashboard starring fails on HTTPS** — `star_dashboards()` was using `http://` but Grafana runs HTTPS when certs are found; now uses matching protocol with `--no-check-certificate`
- **dnstt/Slipstream "cannot resolve sing-box" warning** — Race condition where DNS tunnels started before sing-box was registered in Docker DNS; added `depends_on: sing-box: condition: service_healthy`
- **telemt metrics not scraped by Prometheus** — telemt's `metrics_whitelist` defaults to localhost-only; added `metrics_whitelist = ["0.0.0.0/0"]` to generated config
- **`moav restart grafana` restarting entire monitoring stack** — Service names like `grafana`, `prometheus` were being resolved as profile aliases to `monitoring`; `restart`/`stop` now only match exact profile names
- **Slipstream build arguments** — Fixed build failures from incorrect argument passing

### Changed
- **Fake-TLS default domain** — Changed from `www.google.com` to `dl.google.com` (whitelisted during Iran's Jan-Feb 2026 shutdowns, less commonly used as proxy SNI fingerprint)
- **telemt per-user limits configurable** — `TELEMT_MAX_TCP_CONNS` (default: 100) and `TELEMT_MAX_UNIQUE_IPS` (default: 10) via `.env`

## [1.4.0] - 2026-03-01

### Added
- **Slipstream DNS Tunnel** — QUIC-over-DNS protocol (1.5-5x faster than dnstt)
  - New `slipstream` service using pre-built Rust binaries from [slipstream-rust](https://github.com/Mygod/slipstream-rust)
  - Resolver mode (default, ~63 KB/s, stealthier) and authoritative mode (~3.9 MB/s, exposes server IP)
  - ECDSA P-256 self-signed certificate generated during bootstrap
  - Full client support: cert distribution, client instructions, client-test, client-connect
  - Client guide (EN/FA) with protocol description and setup instructions
- **DNS Router** — Lightweight Go UDP forwarder for running multiple DNS tunnels on port 53
  - Routes DNS queries by domain suffix to dnstt or Slipstream backends
  - Supports single-backend mode (routes all traffic when only one tunnel is enabled)
- **`dnstunnel` Profile** — Unified profile for all DNS tunnel services (dns-router + dnstt + Slipstream)
  - Profile aliases: `dnstt`, `dns`, `slip`, `slipstream` all resolve to `dnstunnel`
  - Individual toggles: `ENABLE_DNSTT` and `ENABLE_SLIPSTREAM` control which backends are active
- **`moav logs` Profile Support** — `moav logs dnstunnel` now shows logs for all services in a profile (was silently failing for profile names)

### Fixed
- **Decoy Container Profile Mismatch** — `certbot` depends on `decoy`, but `decoy` was missing profiles (`wireguard`, `dnstunnel`, `trusttunnel`) causing `invalid compose project` errors when starting non-proxy profiles
- **Slipstream Binary on Alpine** — Pre-built Rust binaries are glibc-linked; Slipstream server switched to `debian:bookworm-slim`, client container uses `gcompat` + `libgcc` + `libc6-compat`

### Changed
- **`dnstt` Profile Renamed** — `dnstt` profile renamed to `dnstunnel` (backwards-compatible via alias)
- **dnstt Port Mapping** — dnstt no longer binds host port 53 directly; dns-router handles port 53 and routes to backends

## [1.3.8] - 2026-02-27

### Added
- **Decoy Website** — Interactive backgammon game replaces "Under Construction" page
  - Anti-fingerprinting: randomized titles, headings, footers, and color themes on each container start
  - 8 distinct color palettes, random hex comment to change file hash per deployment
  - Uses nginx `docker-entrypoint.d` mechanism with tmpfs for ephemeral randomized content
- **Connection Optimization Tips in User Bundle** — Inline per-protocol optimization guidance in README.html
  - Reality: TLS Fragment tip with Hiddify/v2rayNG settings, MUX warning (incompatible with Vision)
  - Trojan: TLS Fragment + MUX tips with app-specific values
  - CDN VLESS+WS: MUX tip, note that Fragment doesn't help (TLS at Cloudflare)
  - Hysteria2: no tips (QUIC, nothing to tweak)
- **Multi-user Revoke** — `moav user revoke` now accepts multiple usernames in one command
- **AmneziaWG Revoke** — User revoke now properly removes AmneziaWG peers

### Fixed
- **CDN Domain Empty in User Bundle** — `{{CDN_DOMAIN}}` in README.html was replaced with empty string
  - Root cause: `user-add.sh` and `generate-user.sh` didn't construct `CDN_DOMAIN` from `CDN_SUBDOMAIN` + `DOMAIN`
  - `singbox-user-add.sh` had the construction logic but it didn't propagate to the README generation
- **Certbot Port 80 Conflict** — Certbot standalone mode conflicted with decoy website on port 80
  - Switched certbot from `--standalone` to `--webroot` mode with shared ACME challenge volume
- **Decoy Container Not Picking Up Config** — `docker compose restart` doesn't apply compose file changes; documented need for `--force-recreate`

### Changed
- **sing-box** — Updated to v1.12.23
- **Decoy Website** — Now accessible on HTTP port 80 (was only internal)
- **Client Guide Docs** — Added Connection Optimization section to `docs/CLIENTS.md` (Fragment & MUX per-protocol table)

## [1.3.7] - 2026-02-27

### Added
- **Conduit v2.0.0 Upgrade** — Upgraded Psiphon Conduit to v2.0.0 with native Prometheus metrics
  - Native `/metrics` endpoint replaces custom log-parsing exporter and tcpdump-based GeoIP collector
  - Per-region client breakdown (`conduit_region_connected_clients`, `conduit_region_bytes_downloaded/uploaded`)
  - Ryve deep link displayed in container logs on startup for easy mobile import
  - Slimmed Dockerfile: removed `geoip-bin`, `tcpdump`, `iproute2`, `procps` (no longer needed)
- **Conduit Grafana Dashboard** — New panels for v2 native metrics
  - Live status panel (`conduit_is_live`), max clients panel (`conduit_max_common_clients`)
  - Connected clients by region timeseries chart
- **Build Optimization** — BuildKit cache mounts for Go compilation services
  - Go module and build caches persist across rebuilds (amneziawg, dnstt, snowflake, clash-exporter, client)
  - pip cache mount for admin image

### Fixed
- **Build Reliability** — Fixed Go services failing during parallel `moav build --no-cache`
  - Root cause: 13+ parallel builds saturated network, causing TLS handshake timeouts on Go module downloads
  - Fix: two-phase build — Go services built sequentially first, then remaining services in parallel
  - Phase 2 now filters to only buildable services (skips image-only services like certbot, grafana)
- **Go Version Pinning** — Fixed Dockerfile.amneziawg and Dockerfile.dnstt build failures
  - Pinned amneziawg-go to tag v0.2.16 (was cloning unpinned default branch)
  - Updated dnstt builder from `golang:1.21-alpine` to `golang:1.24-alpine` to match upstream `go.mod`

### Changed
- **Conduit Environment Variables** — `CONDUIT_MAX_CLIENTS` renamed to `CONDUIT_MAX_COMMON_CLIENTS` (backwards-compatible fallback in entrypoint)
- **Prometheus Scrape Target** — Conduit metrics now scraped directly from `psiphon-conduit:9090` (was `conduit-exporter:9101`)
- **Admin Dashboard** — Conduit stats section now shows per-region data from native metrics endpoint
- **Component Versions** — Updated Prometheus default to 3.10.0, sing-box 1.12.22, AmneziaWG tools 1.0.20260223

### Removed
- **conduit-exporter** service — Replaced by Conduit v2 native Prometheus endpoint
- `exporters/conduit/main.py` and `exporters/conduit/Dockerfile` — Custom log parser no longer needed
- `scripts/conduit-stats-collector.sh` — tcpdump-based GeoIP collector replaced by native per-region metrics
- `scripts/conduit-stats.sh` — Live CLI viewer replaced by Grafana dashboard

## [1.3.6] - 2026-02-19

### Added
- **Admin Dashboard User Creation** - Create users directly from the web dashboard
  - "Create User" button in User Bundles section with collapsible form
  - Single user creation by username
  - Batch mode with checkbox: enter username + count to create `name_01`, `name_02`, etc.
  - Real-time script output log with dismiss button
  - Auto-refresh paused during user creation to prevent timeouts on batch operations
  - Scalable timeout: 60s per user in batch mode
- **Admin Dashboard Docker Enhancements** - Admin container can now run user management scripts
  - Full project mount (`/project`) for running `user-add.sh` via API
  - Docker socket mount for `docker compose exec` commands within scripts
  - `qrencode` installed for QR code generation in user bundles
- **AmneziaWG Grafana Dashboard** - Monitoring panel for AmneziaWG connections

### Fixed
- **Bootstrap Key Preservation** - Bootstrap no longer regenerates existing keys on re-run
  - Reality, WireGuard, and AmneziaWG keys preserved across re-bootstrap
  - Prevents breaking existing user configs when re-bootstrapping
- **WireGuard/AmneziaWG User Addition** - Fixed multiple bugs in user-add flow
  - AWG peers now hot-reloaded into running container (previously required restart)
  - AWG IP allocation uses actual IPs from config + running interface (prevents collisions)
  - WG IP allocation checks both config file and running interface
  - Fixed stale peers with `allowed ips: (none)` after re-bootstrap
- **Reality Public Key Derivation** - Fixed empty `pbk=` in Reality client configs
  - Bootstrap no longer clobbers public key when `sing-box generate reality-keypair --private-key` is unavailable
  - Falls back to `wg pubkey` for x25519 key derivation (same curve as WireGuard)
  - `singbox-user-add.sh` auto-derives and saves public key if missing from state
- **dnstt Public Key in README.html** - Fixed empty dnstt pubkey in generated README.html
  - `generate-user.sh` was reading from `dnstt-server.pub` instead of `dnstt-server.pub.hex`
- **User Regeneration** - Fixed WG/AWG config regeneration after re-bootstrap

### Changed
- **Admin Dashboard UI** - Create User form moved from separate card to inline toggle in User Bundles header
- **Documentation** - Added admin dashboard user creation to SETUP.md and CLI.md

## [1.3.5] - 2026-02-18

### Added
- **AmneziaWG protocol** - DPI-resistant WireGuard fork with packet-level obfuscation ([#48](https://github.com/MotherofallVPNs/moav/issues/48))
  - New `amneziawg` Docker service and profile (port 51821/udp)
  - Userspace Go implementation (`amneziawg-go`) for Docker compatibility
  - Random obfuscation parameters (Jc/Jmin/Jmax junk packets, S1/S2 padding, H1-H4 headers)
  - Separate subnet (10.67.67.0/24) from WireGuard (10.66.66.0/24)
  - Full client support: config generation, QR codes, client guide (EN/FA)
  - `awg` alias for `moav start amneziawg`
  - Client container includes `awg-tools` for AmneziaWG connections
- **Protocol Integration Checklist** - Developer documentation for adding new protocols to MoaV
- **Version Bump Checklist** - Developer documentation for release process

### Fixed
- **WireGuard MTU** - Added `MTU = 1280` to all WireGuard configs (server + client)
  - Fixes poor upload speeds on mobile networks behind CGNAT (e.g., Iranian carriers)
  - Applied to: direct, IPv6, and wstunnel-wrapped configs
- Grafana local build edge case fix
- DNS check before dnstt startup
- First start profile selection fix
- Bugfix [#38](https://github.com/MotherofallVPNs/moav/issues/38)
- Bugfix [#44](https://github.com/MotherofallVPNs/moav/issues/44)
- Local building bugfix

### Changed
- Default Snowflake/Conduit bandwidth lowered (due to high usage)
- `awg-tools` updated to v1.0.20250903
- Developer checklists moved to `docs/devdocs/`

## [1.3.4] - 2026-02-14

### Added
- **Local Image Building** - Build container images locally for regions with blocked registries
  - `moav build --local` - builds commonly blocked images (cAdvisor, clash-exporter)
  - `moav build --local SERVICE` - builds specific image (prometheus, grafana, etc.)
  - `moav build --local all` - builds ALL images locally (docker-compose + external)
  - Automatically updates .env to use local images
  - Available images: cadvisor, clash-exporter, prometheus, grafana, node-exporter, nginx, certbot
  - Uses pre-built binaries from GitHub releases (avoids compilation, works on 1GB servers)
  - Version control via `.env` variables (PROMETHEUS_VERSION, GRAFANA_VERSION, etc.)
- **Configurable Container Images** - All external images now configurable via .env
  - `IMAGE_PROMETHEUS`, `IMAGE_GRAFANA`, `IMAGE_NODE_EXPORTER`, `IMAGE_CADVISOR`, etc.
  - Allows use of mirror registries when default registries are blocked
- **Registry Troubleshooting Guide** - New section in TROUBLESHOOTING.md for blocked registries

### Changed
- **Dockerfile Organization** - All Dockerfiles moved to `dockerfiles/` directory
  - Cleaner root directory structure
  - All docker compose commands work unchanged
- **Alpine Base Image** - Updated all Dockerfiles to Alpine 3.21 (from 3.19/3.20)
- **Profile Support for Build** - `moav build monitoring` now works (builds all monitoring services)

### Fixed
- **Uninstall --wipe** - Now properly removes all Docker images
  - Fixed: images with non-default tags (e.g., `moav-nginx:local`) were not being removed
  - Now removes external images (prometheus, grafana, cadvisor, etc.)
  - Shows both built and pulled images before removal
- **Build Counter Bug** - Fixed `moav build --local` stopping after first image due to `set -e` with arithmetic

## [1.3.3] - 2026-02-13

### Added
- **Grafana CDN Proxy** - Access Grafana through Cloudflare CDN for faster loading
  - New `grafana-proxy` nginx service on port 2083 (Cloudflare-supported HTTPS port)
  - Configure with `GRAFANA_SUBDOMAIN` in .env (e.g., `grafana.yourdomain.com:2083`)
  - Dynamic SSL certificate detection (Let's Encrypt or self-signed fallback)
- **Grafana MoaV Branding** - Custom logo, favicon, and app title
  - Replaces default Grafana branding with MoaV logo/favicon
  - Dynamic app title: "MoaV - {DOMAIN}" or "MoaV - {SERVER_IP}" for PWA home screen
  - Note: Uses file replacement since GF_BRANDING_* is Grafana Enterprise-only
- **Dashboard Auto-Starring** - All MoaV dashboards automatically starred on Grafana startup
- **Conduit Peak Clients** - New stat panel showing maximum concurrent clients in time range

### Changed
- **Subdomain Configuration** - Cleaner .env format for CDN settings
  - `GRAFANA_ROOT_URL` → `GRAFANA_SUBDOMAIN` (just subdomain, URL constructed automatically)
  - `CDN_DOMAIN` → `CDN_SUBDOMAIN` (just subdomain, URL constructed automatically)
- **Monitoring Default** - `ENABLE_MONITORING` no longer set in .env.example
  - Users are now prompted when selecting "all" services
  - Prevents accidental monitoring on low-RAM servers
- **Service URLs in output** - `moav start` now shows Grafana CDN URL and VLESS+WS CDN URL when configured

### Fixed
- **Domainless Mode** - Fixed bootstrap failing when running without a domain
  - Now properly disables all TLS protocols including TrustTunnel
  - Handles missing ENABLE_* vars in .env (adds them if not present)
- **CLASH_API_SECRET Flow** - Fixed monitoring setup during bootstrap
  - Secret is now properly copied from state volume to .env
  - `ensure_clash_api_secret()` runs before starting services after bootstrap
- **Entrypoint Permissions** - Added missing executable bit to entrypoint scripts
  - Fixes "modified files" warning during `moav update`
- **sing-box User Connections Table** - Fixed column display
  - Shows: User, Connections, Active (in correct order)
  - Hides metadata fields: __name__, instance, job
- **Snowflake Bandwidth Clarification** - Added tooltips explaining why container metrics (cAdvisor) show higher values than Snowflake dashboard (WebSocket/TLS overhead, broker connections)

## [1.3.1] - 2026-02-11

### Added
- **Conduit Exporter** - Custom Prometheus exporter for Psiphon Conduit metrics
  - Parses `[STATS]` lines from conduit logs
  - Exposes: connected/connecting clients, upload/download totals, uptime
  - New Grafana dashboard: MoaV - Conduit
- **Sing-box User Exporter** - Custom Prometheus exporter for user tracking
  - Parses sing-box logs for `[username]` connection patterns
  - Tracks active users (5-minute window), total users, per-user connections
  - Protocol breakdown (Reality, Trojan, Hysteria2, etc.)
  - Updated sing-box dashboard with user metrics table and protocol pie chart

### Changed
- **Monitoring intervals reduced** - Less CPU overhead
  - cAdvisor housekeeping: 10s → 30s
  - Prometheus scrape interval: 15s → 30s
- **Snowflake dashboard fixed** - Deduplicated metrics using `max()` aggregation
- **Container dashboard improved** - Network traffic now excludes monitoring containers
  - Filters out: prometheus, grafana, cadvisor, node-exporter, all exporters
  - Shows only actual proxy/service traffic
- Snowflake/WireGuard exporters now only run with `monitoring` profile (not standalone)
- Removed `docker compose ps` output after start commands (cleaner output)

### Fixed
- Conduit exporter no longer has cross-profile `depends_on` issue
- Fixed duplicate metrics in Snowflake Grafana dashboard (3x values shown)
- **Snowflake exporter replaced** - Custom optimized version instead of third-party
  - Fixes high CPU usage (20-90%) from inefficient log parsing
  - Uses file position tracking instead of constant re-reading
  - Adaptive sleep intervals (1s when active, 5s when idle)
- **Snowflake dashboard labels fixed** - Now shows user perspective:
  - "Users Downloaded" = bandwidth users received (was confusingly labeled "Upload")
  - "Users Uploaded" = bandwidth users sent (was confusingly labeled "Download")

## [1.3.0] - 2026-02-10

### Added
- **Monitoring Stack** - Optional Grafana + Prometheus observability (`monitoring` profile)
  - Grafana dashboards on port 9444 (configurable via `PORT_GRAFANA`)
  - Prometheus with 15-day retention (internal only, port 9091)
  - Node Exporter for system metrics (CPU, RAM, disk, network)
  - cAdvisor for container metrics (per-container CPU, memory, network)
  - Clash Exporter for sing-box proxy metrics (connections, traffic)
  - WireGuard Exporter for VPN peer statistics (peers, handshakes, traffic)
  - Snowflake Exporter for Tor donation metrics (people served, bandwidth donated)
  - Pre-built dashboards: System, Containers, sing-box, WireGuard, Snowflake
  - Uses existing `ADMIN_PASSWORD` for Grafana authentication
  - `moav start monitoring` or combine with other profiles
- `PORT_GRAFANA` environment variable (default: 9444)
- `ENABLE_MONITORING` toggle in .env
- **Batch user creation** - Create multiple users at once:
  - `moav user add alice bob charlie` - Add multiple named users
  - `moav user add --batch 5` - Create user01, user02, ..., user05
  - `moav user add --batch 10 --prefix team` - Create team01..team10
  - Smart numbering: skips existing users (if user01-03 exist, creates user04, user05)
  - Services reload once at the end (not after each user) for efficiency
  - `--package` flag works with batch mode

### Changed
- Admin dashboard simplified (connection/memory metrics moved to Grafana):
  - Removed Active Connections card
  - Removed Memory Usage card
  - Removed Active Connections table
  - Added Grafana link button in header
  - Kept: Conduit stats, User bundles, Service status, Total upload/download

### Fixed
- **`moav user revoke` menu crash** - User list script was crashing when listing WireGuard peers after a user was revoked
  - Fixed grep pattern to only extract usernames from [Peer] blocks
  - Added proper error handling for missing peer IPs

### Documentation
- Added `docs/MONITORING.md` with complete monitoring stack guide
- Documented: TrustTunnel and dnstt do not have metrics APIs (container metrics still available via cAdvisor)
- Added "Apply .env changes" section to TROUBLESHOOTING.md explaining that containers must be recreated (not just restarted) to pick up `.env` changes

### Added
- **Batch user creation** - Create multiple users at once:
  - `moav user add alice bob charlie` - Add multiple named users
  - `moav user add --batch 5` - Create user01, user02, ..., user05
  - `moav user add --batch 10 --prefix team` - Create team01..team10
  - Smart numbering: skips existing users (if user01-03 exist, creates user04, user05)
  - Services reload once at the end (not after each user) for efficiency
  - `--package` flag works with batch mode

### Fixed
- **`moav user revoke` menu crash** - User list script was crashing when listing WireGuard peers after a user was revoked
  - Fixed grep pattern to only extract usernames from [Peer] blocks
  - Added proper error handling for missing peer IPs

### Documentation
- Added "Apply .env changes" section to TROUBLESHOOTING.md explaining that containers must be recreated (not just restarted) to pick up `.env` changes

## [1.2.5] - 2026-02-07

### Added
- **`moav uninstall` command** - Clean uninstallation with two modes:
  - `moav uninstall` - Remove containers, keep data (.env, keys, bundles)
  - `moav uninstall --wipe` - Complete removal including all configs, keys, and user data
  - Optional Docker images cleanup prompt during --wipe
  - Verbose output showing each file/directory being removed
- **Component version update checking** - `moav update` now compares versions:
  - Compares .env with .env.example after git pull
  - Shows available updates for sing-box, wstunnel, conduit, snowflake, trusttunnel
  - Prompts to update versions in .env
  - Shows rebuild command: `moav build <services> --no-cache`
- **Unified service selection menu** - Beautiful table-based menu for start/stop/restart
  - Consistent UI across all service operations
  - "ALL" option highlighted as "(Recommended)" in green
  - Shows v2ray app compatibility for proxy protocols
- `moav build --no-cache` flag for forcing container rebuilds
- Logs menu "Last 100 lines + follow" option (shows tail then continues following)
- Cloudflare Origin Rule documentation for CDN mode (required for port 2082 routing)

### Changed
- Service selection menu improvements:
  - Proxy description: "Reality, Trojan, Hysteria2 (v2ray apps)"
  - TrustTunnel description: "TrustTunnel VPN (HTTP/2 + QUIC)"
  - Donation services: "Donate bandwidth via Psiphon/Tor"
  - Cancel option dimmed to de-emphasize
- Start/stop/restart now use unified menu instead of separate implementations
- dnstt auto-dependency (adding proxy) only applies to start, not stop/restart operations

### Fixed
- **WireGuard key generation permissions warning** - Now uses `umask 077` to create private keys with secure permissions (owner-only read)
- **Bootstrap missing python3** - Added python3 to Dockerfile.bootstrap for placeholder replacement
- Stop/restart stopping extra services - Auto-adding proxy for dnstt now only happens during start

### Documentation
- Complete CLI.md reference with all moav commands and options
- SETUP.md: Added "Uninstalling MoaV" section, expanded "Breaking Changes" guidance
- TROUBLESHOOTING.md: Added "Breaking changes after update" section with solutions
- DNS.md: Added Cloudflare Origin Rule setup for CDN mode (fixes 521 errors)
- Updated uninstall documentation across all relevant docs

## [1.2.4] - 2026-02-06

### Added
- **TrustTunnel VPN protocol integration** - Modern VPN protocol from AdGuard using HTTP/2 and HTTP/3 (QUIC)
  - New `trusttunnel` Docker service and profile
  - TrustTunnel endpoint on port 4443 (TCP+UDP)
  - Full TOML config generation for CLI client
  - TrustTunnel section in client guide (HTML) with all app fields
  - Admin dashboard: TrustTunnel service status and "TT" protocol tag for users
- TrustTunnel CLI client (`trusttunnel_client`) in client container for testing
- `moav start trusttunnel` and service menu option
- User bundles now include `trusttunnel.toml`, `trusttunnel.txt`, and `trusttunnel.json`

### Changed
- Client test gracefully falls back to endpoint reachability check when TUN device unavailable
- TrustTunnel app store links updated to correct URLs

### Fixed
- **README.html placeholder replacement broken** - Multiple issues fixed:
  - `local` variable used outside function causing script exit with `set -e`
  - sed `&` character interpreted as "matched pattern" in replacement strings
  - awk escape sequence warnings (`\&` treated as plain `&`)
  - Multiline WireGuard configs breaking sed commands
  - Now uses Python-based replacement for reliable handling of special characters and multiline content
- TrustTunnel CLI client requires `--config` flag (was missing)
- TrustTunnel credentials format: `[[client]]` not `[[credentials]]`, `[[main_hosts]]` not `[[hosts]]`

## [1.2.3] - 2026-02-06

### Added
- **CDN-fronted VLESS+WebSocket inbound** - New protocol for Cloudflare CDN-proxied connections
  - sing-box `vless-ws-in` inbound on port 2082 (plain HTTP, Cloudflare terminates TLS)
  - Uses same user UUIDs as Reality (no extra credentials)
  - Client links generated when `CDN_DOMAIN` is set in `.env`
- `CDN_DOMAIN` config option - Set to your Cloudflare-proxied subdomain (e.g., `cdn.yourdomain.com`)
- `CDN_WS_PATH` config option - WebSocket path (default: `/ws`)
- `PORT_CDN` config option - CDN inbound port (default: `2082`, a Cloudflare-allowed HTTP port)
- User bundles now include `cdn-vless-ws.txt`, `cdn-vless-ws-singbox.json`, and QR code when CDN is configured
- Documentation: "Adding a Domain After Domainless Setup" guide in SETUP.md
- Documentation: Full CDN setup guide with Cloudflare configuration steps

### Changed
- `moav status` now displays CDN domain when configured
- User add message now mentions CDN VLESS+WS
- DNS.md Cloudflare section now includes optional `cdn` A record (Proxied)

### Fixed
- **`moav client connect` failing while `moav test` works** - Connect mode was missing IPv6 URI parsing, causing "invalid address" errors when IPv6 configs were present
  - `extract_host()` and `extract_port()` now handle IPv6 URIs (`@[addr]:port` format)
  - Config file discovery now prefers IPv4 configs (`reality.txt`) before falling back to globs (`reality*.txt`)
  - WireGuard endpoint parsing now handles IPv6 addresses
  - Added field validation with debug logging for all protocols
  - Added port numeric validation for Reality and Trojan (was only in test mode)

## [1.2.2] - 2026-02-04

### Breaking Changes
- **Fresh setup required**: This version includes protocol changes (Hysteria2 obfuscation, Reality target) that require regenerating both server configuration and all user configs. Existing users must receive new config files.

### Added
- **Hysteria2 Salamander obfuscation** - Disguises QUIC traffic as random UDP to bypass Iranian/Chinese censorship
- `HYSTERIA2_OBFS_PASSWORD` config option (auto-generated if empty)
- `moav config rebuild` - Regenerates server config and all users with new credentials
- Update available notification in CLI header and admin dashboard
- Admin dashboard: User bundles table now shows creation date, sorted newest first
- Internet accessibility check (exit IP verification) for all protocol tests
- Component version management via `.env` file

### Changed
- Default Reality target changed from `www.microsoft.com` to `dl.google.com` (less fingerprinted in censored regions)
- DNS fallback servers: removed Cloudflare DoH (failing), added Google UDP and Quad9 UDP
- `moav config rebuild` simplified - cleanly regenerates everything instead of complex state preservation
- Admin dashboard UI improvements

### Fixed
- **Critical: dnstt traffic not routing** - sing-box mixed inbound was localhost-only
- **Critical: Client container architecture mismatch** - Fixed arm64/amd64 binary downloads
- Admin dashboard crash on load (`connection_stats` undefined)
- `moav logs` Ctrl+C now returns to menu instead of exiting
- `moav logs proxy` and `moav logs reality` aliases for sing-box
- `moav regenerate-users` now passes Hysteria2 obfuscation password
- `moav test` various fixes for dnstt and validation
- `moav update` conflicts from generated files

### Security
- Hysteria2 obfuscation helps bypass QUIC fingerprinting and blocking in Iran/China

## [1.2.0] - 2026-02-03

### Added
- `moav update -b BRANCH` - switch git branches during update (e.g., `moav update -b dev`)
- Profile aliases for `moav start`: `sing-box`, `singbox`, `reality`, `trojan`, `hysteria` → `proxy`
- Service aliases for restart/stop/logs: `proxy`, `reality` → `sing-box`
- Branch display in header and status when not on `main` branch
- `moav test` verbose flag (`-v` or `--verbose`) for debugging connection issues
- Multiple fallback DNS servers in sing-box config (Google, Cloudflare, Quad9 UDP)

### Changed
- `moav update` now shows help with `--help` flag
- `moav test` now prefers IPv4 configs over IPv6 (tests `reality.txt` before `reality-ipv6.txt`)
- `moav test` treats IPv6 network failures as warnings instead of errors (IPv6 may not be available in container)
- Improved gitignore for generated WireGuard and dnstt files

### Fixed
- `moav update -b BRANCH` arguments not being passed correctly
- Double header display when running `moav` interactive menu
- Script permissions (755) for all shell scripts in repository
- Generated files (server.pub, wg_confs/, coredns/) no longer trigger update conflicts
- **WireGuard-wstunnel not forwarding traffic** - wstunnel was trying to forward to localhost instead of wireguard container (changed `127.0.0.1:51820` to `moav-wireguard:51820`)
- `moav test` now correctly parses IPv6 addresses in URIs (e.g., `[2400:6180::1]:443`)
- `moav test` now validates parsed URI fields before generating config
- `moav test` now shows actual sing-box error messages instead of generic "failed to start"
- `moav test` now validates generated JSON config before running sing-box

## [1.1.2] - 2026-02-02

### Added
- One-click VPS deployment buttons for Hetzner, Linode, Vultr, DigitalOcean
- Cloud-init script for automated VPS provisioning
- First-login welcome prompt for cloud-deployed servers
- Home VPN server documentation (Raspberry Pi, ARM64 support)
- Dynamic DNS (DDNS) guide for home servers (DuckDNS, Cloudflare)
- VPS deployment guide (docs/DEPLOY.md)
- Bootstrap confirmation prompt before running
- Domain-less mode support (WireGuard, Conduit, Snowflake without TLS)
- First-run loading indicator ("First run - checking prerequisites...")
- Disabled service indicators in status display (`*` suffix with legend)
- Disabled service indicators in service selection menu (`(disabled)` text)
- Install script `-b BRANCH` flag for testing feature branches
- Admin dashboard: User Bundles section with download functionality
- `moav update` now shows current branch and warns if not on main/master
- Admin dashboard URL shown in menu, status, and after starting services
- Admin dashboard now works in domain-less mode using self-signed certificates
- Certbot status explanation in `moav status` (clarifies "Exited (0)" is expected)
- Admin URL now shows server public IP instead of localhost
- Bootstrap now auto-detects and saves SERVER_IP to .env if not set

### Changed
- Improved sing-box performance: disabled `sniff_override_destination`, disabled multiplex padding, enabled TCP Fast Open, use local DNS by default
- WireGuard entrypoint bypasses wg-quick to avoid Docker 29 compatibility issues
- WireGuard peer IP assignment now based on peer count (fixes demouser getting server IP)
- Service selection "ALL" now respects ENABLE_* settings (only starts enabled services)
- `moav stop` now uses `docker compose stop` instead of `down` (preserves container state)
- Certbot exits gracefully when no domain configured (domain-less mode)

### Fixed
- Admin dashboard using self-signed cert instead of Let's Encrypt (now waits for certbot)
- Admin dashboard "sing-box API timeout" error (memory endpoint is streaming, now reads first line only)
- WireGuard traffic not flowing (missing iptables FORWARD rule for return traffic)
- WireGuard "Permission denied" error on Docker 29 with Alpine
- WireGuard config parsing stripping trailing "=" from base64 keys
- WireGuard QR code showing "Invalid QR Code" in app due to non-hex IPv6 address (`fd00:moav:wg::` → `fd00:cafe:beef::`)
- WireGuard-wstunnel QR code not being generated in wg-user-add.sh (missing in README.html)
- Conduit status showing "never" even when running ([#7](https://github.com/MotherofallVPNs/moav/issues/7))
- Reality URL `&` characters replaced with placeholder in README.html ([#8](https://github.com/MotherofallVPNs/moav/issues/8))
- Architecture mismatch in Dockerfile.client - now uses TARGETARCH for multi-arch support ([#4](https://github.com/MotherofallVPNs/moav/issues/4))
- Bootstrap failing in domain-less mode (missing ENABLE_* exports, conditional config generation)
- generate-user.sh unconditionally sourcing reality.env (now conditional on ENABLE_REALITY)
- generate-user.sh peer count calculation failing when grep returns no matches

## [1.1.1] - 2025-01-31

### Added
- Website link badge in README
- GitHub issue templates (bug reports, feature requests)
- "Your Protocol?" CTA card in Multi-Protocol Arsenal section
- Server Management demo on website

### Changed
- Status table column widths to accommodate longer service names

## [1.0.2] - 2025-01-31

### Added
- Ctrl+C handler with friendly goodbye message
- README.html generation in user bundles using client-guide-template
- Demo user notice (bilingual EN/FA) for bootstrap demouser
- Server Management demo on website
- Support for comma separator in multi-option selection (e.g., `1,2,4`)

### Changed
- Bootstrap now creates "demouser" when INITIAL_USERS=1 (instead of user01)
- User management menu now loops back after listing users
- Package command now places zip files in `outputs/bundles/` consistently
- Status table widened to accommodate longer service names (psiphon-conduit)
- Removed README.md from user bundles (HTML-only now)

### Fixed
- Export and regenerate-users now correctly find users from bundles directory
- Demo notice placeholders properly removed from non-demo user HTML
- Awk escape sequence warnings in HTML generation
- Package user menu option creating zip in wrong directory

## [1.0.1] - 2025-01-30

### Fixed
- Minor bug fixes and improvements

## [1.0.0] - 2025-01-28

### Added
- Initial release of MoaV multi-protocol circumvention stack
- **Protocols:**
  - Reality (VLESS) - Primary protocol with TLS camouflage
  - Trojan - TLS-based fallback on port 8443
  - Hysteria2 - QUIC/UDP-based for fast connections
  - WireGuard - Full VPN mode (direct and wstunnel-wrapped)
  - DNS Tunnel (dnstt) - Last resort for restrictive networks
  - Tor/Snowflake - Standalone fallback via Tor network
- **Server features:**
  - Docker Compose-based deployment
  - Multi-user management with per-user credentials
  - Automatic TLS certificate management via Caddy
  - Decoy website for traffic camouflage
  - Admin dashboard for monitoring
  - Psiphon Conduit for bandwidth donation
  - Snowflake proxy for Tor network contribution
- **Client features:**
  - Built-in client container for Linux/Docker
  - Test mode for connectivity verification
  - Connect mode with local SOCKS5/HTTP proxy
  - Auto protocol fallback
- **CLI tool (moav.sh):**
  - Interactive menu and command-line interface
  - User management (add/list/revoke)
  - Service management (start/stop/restart/logs)
  - Global installation support
- **Documentation:**
  - Setup guide with prerequisites
  - Client configuration guides for all platforms
  - Troubleshooting guide
  - Farsi (Persian) README

### Security
- Per-user UUID and password generation
- Reality protocol with XTLS Vision flow
- uTLS fingerprint spoofing (Chrome)
- Automatic short ID generation for Reality

[Unreleased]: https://github.com/MotherofallVPNs/moav/compare/v2.6.0-rc.3...HEAD
[2.6.0-rc.3]: https://github.com/MotherofallVPNs/moav/compare/v2.6.0-rc.2...v2.6.0-rc.3
[2.6.0-rc.2]: https://github.com/MotherofallVPNs/moav/compare/v2.6.0-rc.1...v2.6.0-rc.2
[2.6.0-rc.1]: https://github.com/MotherofallVPNs/moav/compare/v2.5.2...v2.6.0-rc.1
[2.5.3]: https://github.com/MotherofallVPNs/moav/compare/v2.5.2...v2.5.3
[2.5.2]: https://github.com/MotherofallVPNs/moav/compare/v2.5.1...v2.5.2
[2.5.1]: https://github.com/MotherofallVPNs/moav/compare/v2.5.0...v2.5.1
[2.5.0]: https://github.com/MotherofallVPNs/moav/compare/v2.4.0...v2.5.0
[2.4.0]: https://github.com/MotherofallVPNs/moav/compare/v2.3.1...v2.4.0
[2.3.1]: https://github.com/MotherofallVPNs/moav/compare/v2.3.0...v2.3.1
[2.3.0]: https://github.com/MotherofallVPNs/moav/compare/v2.2.4...v2.3.0
[2.2.4]: https://github.com/MotherofallVPNs/moav/compare/v2.2.3...v2.2.4
[2.2.3]: https://github.com/MotherofallVPNs/moav/compare/v2.2.2...v2.2.3
[2.2.2]: https://github.com/MotherofallVPNs/moav/compare/v2.2.1...v2.2.2
[2.2.1]: https://github.com/MotherofallVPNs/moav/compare/v2.2.0...v2.2.1
[2.2.0]: https://github.com/MotherofallVPNs/moav/compare/v2.1.0...v2.2.0
[2.1.0]: https://github.com/MotherofallVPNs/moav/compare/v2.0.1...v2.1.0
[2.0.1]: https://github.com/MotherofallVPNs/moav/compare/v2.0.0...v2.0.1
[1.9.1]: https://github.com/MotherofallVPNs/moav/compare/v1.9.0...v1.9.1
[1.9.0]: https://github.com/MotherofallVPNs/moav/compare/v1.8.5...v1.9.0
[1.8.6]: https://github.com/MotherofallVPNs/moav/compare/v1.8.5...v1.8.6
[1.8.5]: https://github.com/MotherofallVPNs/moav/compare/v1.8.4...v1.8.5
[1.8.4]: https://github.com/MotherofallVPNs/moav/compare/v1.8.3...v1.8.4
[1.8.3]: https://github.com/MotherofallVPNs/moav/compare/v1.8.2...v1.8.3
[1.8.2]: https://github.com/MotherofallVPNs/moav/compare/v1.8.1...v1.8.2
[1.8.1]: https://github.com/MotherofallVPNs/moav/compare/v1.8.0...v1.8.1
[1.8.0]: https://github.com/MotherofallVPNs/moav/compare/v1.7.9...v1.8.0
[1.7.9]: https://github.com/MotherofallVPNs/moav/compare/v1.7.8...v1.7.9
[1.7.8]: https://github.com/MotherofallVPNs/moav/compare/v1.7.7...v1.7.8
[1.7.7]: https://github.com/MotherofallVPNs/moav/compare/v1.7.6...v1.7.7
[1.7.6]: https://github.com/MotherofallVPNs/moav/compare/v1.7.5...v1.7.6
[1.7.5]: https://github.com/MotherofallVPNs/moav/compare/v1.7.4...v1.7.5
[1.7.4]: https://github.com/MotherofallVPNs/moav/compare/v1.7.3...v1.7.4
[1.7.3]: https://github.com/MotherofallVPNs/moav/compare/v1.7.2...v1.7.3
[1.7.2]: https://github.com/MotherofallVPNs/moav/compare/v1.7.0...v1.7.2
[1.7.0]: https://github.com/MotherofallVPNs/moav/compare/v1.6.2...v1.7.0
[1.6.2]: https://github.com/MotherofallVPNs/moav/compare/v1.6.1...v1.6.2
[1.6.1]: https://github.com/MotherofallVPNs/moav/compare/v1.6.0...v1.6.1
[1.6.0]: https://github.com/MotherofallVPNs/moav/compare/v1.5.1...v1.6.0
[1.5.1]: https://github.com/MotherofallVPNs/moav/compare/v1.4.7...v1.5.1
[1.4.7]: https://github.com/MotherofallVPNs/moav/compare/v1.4.5...v1.4.7
[1.4.5]: https://github.com/MotherofallVPNs/moav/compare/v1.4.4...v1.4.5
[1.4.4]: https://github.com/MotherofallVPNs/moav/compare/v1.4.1...v1.4.4
[1.4.2]: https://github.com/MotherofallVPNs/moav/compare/v1.4.1...v1.4.2
[1.4.1]: https://github.com/MotherofallVPNs/moav/compare/v1.4.0...v1.4.1
[1.4.0]: https://github.com/MotherofallVPNs/moav/compare/v1.3.8...v1.4.0
[1.3.8]: https://github.com/MotherofallVPNs/moav/compare/v1.3.7...v1.3.8
[1.3.7]: https://github.com/MotherofallVPNs/moav/compare/v1.3.6...v1.3.7
[1.3.6]: https://github.com/MotherofallVPNs/moav/compare/v1.3.5...v1.3.6
[1.3.5]: https://github.com/MotherofallVPNs/moav/compare/v1.3.4...v1.3.5
[1.3.4]: https://github.com/MotherofallVPNs/moav/compare/v1.3.3...v1.3.4
[1.3.3]: https://github.com/MotherofallVPNs/moav/compare/v1.3.1...v1.3.3
[1.3.1]: https://github.com/MotherofallVPNs/moav/compare/v1.3.0...v1.3.1
[1.3.0]: https://github.com/MotherofallVPNs/moav/compare/v1.2.5...v1.3.0
[1.2.5]: https://github.com/MotherofallVPNs/moav/compare/v1.2.4...v1.2.5
[1.2.4]: https://github.com/MotherofallVPNs/moav/compare/v1.2.3...v1.2.4
[1.2.3]: https://github.com/MotherofallVPNs/moav/compare/v1.2.2...v1.2.3
[1.2.2]: https://github.com/MotherofallVPNs/moav/compare/v1.2.0...v1.2.2
[2.0.0]: https://github.com/MotherofallVPNs/moav/compare/v1.9.1...v2.0.0
[1.2.0]: https://github.com/MotherofallVPNs/moav/compare/v1.1.2...v1.2.0
[1.1.2]: https://github.com/MotherofallVPNs/moav/compare/v1.1.1...v1.1.2
[1.1.1]: https://github.com/MotherofallVPNs/moav/compare/v1.0.2...v1.1.1
[1.0.2]: https://github.com/MotherofallVPNs/moav/compare/v1.0.1...v1.0.2
[1.0.1]: https://github.com/MotherofallVPNs/moav/compare/v1.0.0...v1.0.1
[1.0.0]: https://github.com/MotherofallVPNs/moav/releases/tag/v1.0.0
