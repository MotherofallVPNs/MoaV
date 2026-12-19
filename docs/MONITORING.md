# Monitoring notes

Operational notes for the monitoring profile. The dashboards and the exporters'
series are listed in the Grafana dashboards under `configs/monitoring/`; this
page covers behaviour that is not obvious from them.

## Lifetime counters

The sing-box and Xray exporters report **lifetime** totals. A restart of the
exporter, of its container, or of the whole host does not zero them, and a
restart of sing-box or Xray does not lower them.

| Exporter | Saved (counters) | Not saved (live gauges) |
|---|---|---|
| `singbox-exporter` | `singbox_user_connections`, `singbox_connections_by_country`, `singbox_protocol_connections`, `singbox_protocol_bytes_{up,down}`, `singbox_user_bytes_{up,down}` (and the totals derived from them) | `singbox_active_users`, `singbox_user_active`, `singbox_active_users_by_country`, `singbox_active_connections` |
| `xray-exporter` | `xray_user_connections`, `xray_connections_by_country`, `xray_user_{upload,download}_bytes`, `xray_inbound_{upload,download}_bytes`, `xray_{upload,download}_bytes_total` | `xray_active_users`, `xray_user_active`, `xray_active_users_by_country` |

**Where.** One JSON file per exporter, `singbox.json` and `xray.json`, in
`EXPORTER_STATE_DIR` (default `/var/lib/moav-exporter-state`), which is the
`moav_exporter_state` volume (`moav_moav_exporter_state` on the host). The
Snowflake exporter and the destination-site analytics keep their state on the
same volume. The files name your users, like the metrics do, so they are
owner-only (`0600`).

**When.** Written tmp-then-rename at most every 30 seconds
(`EXPORTER_STATE_SAVE_INTERVAL`) and when the container receives SIGTERM, never
per scrape. A hard kill (OOM, `docker kill`) loses at most the last interval.

**Source resets.** sing-box's Clash API reports bytes per open connection and
Xray's stats API per user and inbound, and both start again from zero when
sing-box or Xray restarts. The exporters add each reading by its difference from
the previous one, and add the whole reading when it went *down*. The previous
readings are saved with the totals, so a connection that is still open when the
exporter restarts is not counted a second time. One limit: the Xray stats API
carries no uptime, so if Xray restarts while its exporter is down *and* the new
counter has already passed the old one by the time the exporter returns, the
difference under-counts by the old value.

**Missing or corrupt file.** Logged once (`moav logs singbox-exporter`), the
counters start from zero and the next write replaces the file. A wrong-shaped
entry inside an otherwise good file is dropped on its own.

**Reset the counters.** Stop the exporter, delete its file, start it:

```bash
moav stop singbox-exporter
docker run --rm -v moav_moav_exporter_state:/s alpine:3.24 rm -f /s/singbox.json
moav start singbox-exporter
```

(`xray.json` and `xray-exporter` for Xray.) Prometheus sees the series fall to
zero, which `rate()` and `increase()` treat as a counter reset.
