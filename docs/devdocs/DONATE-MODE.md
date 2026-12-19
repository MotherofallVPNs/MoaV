# Donate mode

Donate mode creates **lightweight users whose configs are handed to another
network** (MahsaNet today) instead of to one of your own users. Those recipients
import a share link into a phone app — they never run a client daemon, never get
a tunnel device, and never control a DNS resolver.

That single fact decides what is donatable.

## What it is

Setting `DONATE_ONLY_PROTOCOLS` on a `user add` switches it into donate mode:

```bash
DONATE_ONLY_PROTOCOLS="reality hysteria2" ./scripts/user-add.sh alice
```

The value is a **space-separated list of protocol tokens**. Everything not in
that list is disabled for that user, so the bundle carries only what was asked
for.

## Who sets it

| Caller | Where | Source of the list |
|---|---|---|
| CLI | `lib/donate.sh` (`export DONATE_ONLY_PROTOCOLS`) | `MAHSANET_PROTOCOLS` in `.env`, default `"reality hysteria2"` |
| Admin dashboard | `admin/main.py`, MahsaNet batch endpoint | request body `protocols`, defaulting to `MAHSANET_PROTOCOLS` |

Both end at the same place: `scripts/user-add.sh`, the `DONATE_ONLY` block.

## Donatable vs not

**Donatable** — sing-box / xray protocols that travel as a single share link or
subscription entry:

`reality` · `trojan` · `anytls` · `hysteria2` · `shadowsocks` · `telegram` ·
`xhttp` · `cdn`

**Never donated**, forced off regardless of `.env`:

WireGuard · AmneziaWG · TrustTunnel · GooseRelay · Lantern · dnstt ·
Slipstream (deprecated) · MasterDNS · XDNS

The reason is the same for all of them: each needs something the recipient
cannot get from a pasted link — a client-side daemon, a `wg`/`awg` tunnel
device, or an NS delegation pointed at your server. Donating one would produce a
config that looks valid and cannot connect.

`cdn` is the odd one out: it has no `ENABLE_` flag and is switched by clearing
`CDN_SUBDOMAIN`.

## Monitoring donated configs

Two things are worth watching, and they come from different places.

**What MahsaServer says about the configs.** The `mahsanet-exporter` container
(monitoring profile, `exporters/mahsanet/`) polls
`GET /backend/api/v1/config/` every 5 minutes with `MAHSANET_API_KEY`. The API's
public schema (`https://www.mahsaserver.com/backend/api/schema/`) gives, per
config: `is_active`, `health_status_percent`, `num_consumed`,
`user_rating_count`, `status`, `last_xray_run`. That is all there is: no bytes,
no quota, no usage endpoint. The exporter publishes those fields as
`moav_mahsanet_*` and nothing it would have to invent.

Two of those fields no longer carry a per-config value, and the exporter says so
rather than inventing one. `health_status_percent` is an empty object on every
config, so `moav_mahsanet_health_reported_configs` is 0 and the health panels are
blank. `status` is an object holding MahsaServer's own checker summary -- a
`last_run` identical on every config in the list plus two ISP-report maps that
have been empty on every one of them -- so those configs are counted under
`moav_mahsanet_configs_by_status{status="unreported"}`, not under `other`, which
is kept for a shape the exporter could not reduce at all. The one live field in
that object is published separately as `moav_mahsanet_checker_last_run_seconds`:
MahsaServer's checker freshness, shared by the whole list and not per config.
`last_xray_run` is still a real per-config timestamp, but most configs sit months
behind the checker's last run, which `moav_mahsanet_configs_by_check_age` buckets
by age instead of publishing a timestamp series per config.

**What donated users do on this server.** A donated config is an ordinary
sing-box or Xray user, so it already has per-user series
(`singbox_user_connections`, `singbox_user_bytes_up/down`,
`xray_user_upload_bytes`, ...). Nothing in those series says the user is donated,
and the username prefix (`mahsa` by default) is chosen by the operator, so
matching on the name would be a guess. The ledger is the record:
`outputs/mahsanet-donations.json`, written by the CLI and the admin dashboard on
every successful donation. The exporter publishes it as

```
moav_mahsanet_donated_user{user="mahsa01"} 1
```

and a dashboard scopes any per-user series to donated users with a join:

```
sum(increase(singbox_user_bytes_down[$__range]) and on (user) moav_mahsanet_donated_user)
```

The ledger also maps a MahsaServer config hash to the local user and protocol
behind it, which is how the per-config series get their `user` and `protocol`
labels. A config the ledger does not record (donated from another server with
the same key, or before `moav donate remove` cleared the ledger) is counted in
`moav_mahsanet_configs_untracked` and named from its link's scheme.

Rules the exporter keeps, and `tests/mahsanet-exporter-test.sh` pins:

- The key is read from the mounted `.env` at poll time. It is not in the
  container's `environment` (compose bakes that into `Config.Env`).
- The key goes to the configured API host only. Redirects are refused, and
  pages are requested by offset rather than by following the `next` URL.
- A config's `url` is a share link with credentials. It is read to name the
  protocol and is never logged, stored or used as a label.
- No key, no ledger, a dead API: a warning and an idle exporter. API-derived
  series are withdrawn 15 minutes after the last good poll.
- `.env` is a single-file bind mount, which follows the inode. `sed -i` and
  most editors replace the file, so a running exporter keeps reading the old
  copy. It does not exit to be restarted (a container that restarts itself
  reads as a crash loop, and the e2e run fails on any restart count that
  grew): it publishes `moav_mahsanet_env_file_stale 1`, warns once, and the
  dashboard's status tile reads "Restart exporter" when the old copy has no
  working key. `moav donate setup` restarts the exporter after saving a key;
  after a hand edit, `moav restart mahsanet-exporter`.
- The filter follows the ledger as it is. Charts apply it point by point;
  range tiles and tables apply the ledger at the end of the range to the whole
  range. `moav donate remove` clears the ledger, and with it the donated half.

Telegram MTProxy can be donated but has no per-user series, so it appears in the
MahsaServer half of the dashboard and not in the per-user half.

## Adding a protocol to donate mode

1. Confirm it is actually donatable by the test above: can a recipient use it
   with **only** a share link or subscription entry, no daemon and no DNS
   control? If not, stop — it belongs in the forced-off list.
2. Add a `_donated <token> && ENABLE_X=true || ENABLE_X=false` line to the
   donatable block in `scripts/user-add.sh`.
3. Make sure the generator honours `ENABLE_X` on **both** add paths —
   `scripts/singbox-user-add.sh` (host, what `moav user add` runs) and
   `scripts/generate-user.sh` (container/bootstrap). They drifted apart once and
   shipped protocols that were switched off;
   `tests/enable-flag-gating-test.sh` guards that now.
4. Add the token to `MAHSANET_PROTOCOLS` in `.env.example` only if it should be
   donated **by default**.
5. If the dashboard should offer it, it is already list-driven — the endpoint
   validates against the same set.

## Gotcha

Donate mode only sets the `ENABLE_*` variables. It relies on each generator
actually checking its flag. A generator that keys on "does this config file
exist" instead of its flag will keep producing configs in donate mode, because
those files are server-wide and survive the toggle. TrustTunnel had exactly that
bug: it was gated on `configs/trusttunnel/credentials.toml` existing.
