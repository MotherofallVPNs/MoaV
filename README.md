<div align="center">

<img src="branding/logo.png" alt="MoaV logo" width="130">

# Mother of all VPNs

**Multi-protocol Internet censorship circumvention stack, optimized for hostile network environments.**

[![Website](https://img.shields.io/badge/website-moav.sh-06b6d4.svg)](https://moav.sh) [![Docs](https://img.shields.io/badge/docs-moav.sh%2Fdocs-2563eb.svg)](https://moav.sh/docs/) [![Release](https://img.shields.io/github/v/release/MotherofallVPNs/MoaV?label=release&color=16a34a&logo=github&logoColor=white)](https://github.com/MotherofallVPNs/MoaV/releases/latest) [![Pre-release](https://img.shields.io/github/v/release/MotherofallVPNs/MoaV?include_prereleases&label=pre-release&color=f59e0b&logo=github&logoColor=white)](https://github.com/MotherofallVPNs/MoaV/releases)

[![Protocols](https://img.shields.io/badge/protocols-16%2B-ef4444.svg)](#protocols) [![moav-client](https://img.shields.io/badge/client-moav--client-06b6d4.svg?logo=github&logoColor=white)](https://github.com/MotherofallVPNs/moav-client) [![MoaV Deploy](https://img.shields.io/badge/app-MoaV--Deploy-7c3aed.svg?logo=github&logoColor=white)](https://github.com/MotherofallVPNs/moav-deploy-app) [![DappNode](https://img.shields.io/badge/DappNode-moav.public.dappnode.eth-0a84ff.svg)](https://github.com/MotherofallVPNs/moav-dappnode) [![AI agents](https://img.shields.io/badge/AI_agents-AGENTS.md-8b5cf6.svg)](AGENTS.md) [![Telegram](https://img.shields.io/badge/Telegram-motherofallvpns-2CA5E0.svg?logo=telegram)](https://t.me/motherofallvpns) [![X](https://img.shields.io/badge/X-@motherofallvpns-000000.svg?logo=x)](https://x.com/motherofallvpns)

[![License: MIT](https://img.shields.io/badge/license-MIT-22c55e.svg)](LICENSE) [![Stars](https://img.shields.io/github/stars/MotherofallVPNs/MoaV?style=social)](https://github.com/MotherofallVPNs/MoaV/stargazers) [![Forks](https://img.shields.io/github/forks/MotherofallVPNs/MoaV?style=social)](https://github.com/MotherofallVPNs/MoaV/network/members) [![Last commit](https://img.shields.io/github/last-commit/MotherofallVPNs/MoaV/dev?label=last%20commit&color=64748b)](https://github.com/MotherofallVPNs/MoaV/commits/dev)

🇬🇧 [English](README.md) &nbsp;·&nbsp; 🇮🇷 [فارسی](README-fa.md)

📱 **[MoaV Deploy](https://github.com/MotherofallVPNs/moav-deploy-app)**: install and manage a MoaV server from your phone (Android and iOS, [docs](https://moav.sh/docs/deploy/)).

[![Google Play](https://img.shields.io/badge/Google_Play-beta-34A853.svg?logo=googleplay&logoColor=white)](https://play.google.com/store/apps/details?id=org.motherofallvpns.moavdeploy) [![TestFlight](https://img.shields.io/badge/iOS-TestFlight-0D96F6.svg?logo=apple&logoColor=white)](https://testflight.apple.com/join/7S972Bwk)

Built and maintained by the **[MoaV](https://github.com/MotherofallVPNs)** community.

</div>

---

## Why MoaV exists

No single transport survives every censor. A protocol that works this morning can be
fingerprinted by the afternoon, and the person depending on it has no way to know in
advance which one will hold.

So MoaV ships many at once, from the same server and the same user bundle. When one
path stops working the user switches to another instead of waiting for someone to
re-deploy. That is the whole idea; everything else here is in service of it.

Read the [Mission](https://moav.sh/docs/mission), the [Threat Model](https://moav.sh/docs/threat-model)
for what MoaV does and does not protect, and the [Philosophy](https://moav.sh/docs/philosophy)
for the longer argument.

---

## Table of Contents

**Links** &nbsp;·&nbsp; [Website](https://moav.sh) &nbsp;·&nbsp; [Docs](https://moav.sh/docs/) &nbsp;·&nbsp; [Telegram](https://t.me/motherofallvpns) &nbsp;·&nbsp; [moav-client](https://github.com/MotherofallVPNs/moav-client) &nbsp;·&nbsp; [MoaV Deploy](https://github.com/MotherofallVPNs/moav-deploy-app)

**Get started** &nbsp;·&nbsp; [Why MoaV exists](#why-moav-exists) &nbsp;·&nbsp; [Features](#features) &nbsp;·&nbsp; [See it in action](#see-it-in-action) &nbsp;·&nbsp; [Quick Start](#quick-start) &nbsp;·&nbsp; [Requirements](#requirements)

**Use it** &nbsp;·&nbsp; [Using MoaV](#using-moav) &nbsp;·&nbsp; [Client Apps](#client-apps) &nbsp;·&nbsp; [Documentation](#documentation)

**Under the hood** &nbsp;·&nbsp; [Architecture](#architecture) &nbsp;·&nbsp; [Protocols](#protocols) &nbsp;·&nbsp; [Project Structure](#project-structure) &nbsp;·&nbsp; [Security](#security)

**Help out** &nbsp;·&nbsp; [Support the project](#support-the-project) &nbsp;·&nbsp; [Related projects](#related-projects)

**More** &nbsp;·&nbsp; [License](#license) &nbsp;·&nbsp; [Changelog](#changelog) &nbsp;·&nbsp; [Disclaimer](#disclaimer)

---

![How it works](https://github.com/user-attachments/assets/60e1726f-2733-4d49-9fa2-30be8c2dbeb5)

---

## Features

- **Multiple protocols** — 18+ circumvention transports and fallback paths, plus optional Psiphon, Tor and MahsaNet donation integrations:
  - **High-stealth proxy** — Reality (VLESS), Trojan, Hysteria2, XHTTP (VLESS+XHTTP+Reality), CDN (VLESS+WS via Cloudflare)
  - **Full VPN** — WireGuard (direct & wstunnel), AmneziaWG
  - **Specialty** — TrustTunnel (HTTP/2+QUIC), Telegram MTProxy (fake-TLS), Shadowsocks-2022, GooseRelay (SOCKS5 via Google Apps Script), Lantern (native lantern-box bearer: Samizdat, Reflex, Hysteria2X, ALGeneva; experimental)
  - **DNS tunnels** — dnstt, MasterDNS, and XDNS — all run simultaneously on port 53 via `dns-router` (Slipstream is deprecated, see below)
- **Stealth-first** - All traffic looks like normal or garbled HTTPS, WebSocket, DNS, or IMAPS
- **Per-user credentials** - Create, revoke, and manage users independently
- **Easy deployment** - Docker Compose based, single command setup
- **Cross-platform** - Popular clients on iOS, Android, macOS, Windows, and Linux; QR codes and links for easy import
- **Compact `moav://` subscription** - one line encodes the whole enabled proxy surface ([docs](https://moav.sh/docs/moav-bundle))
- **[Decoy website](https://moav.sh/docs/decoy)** - Serves innocent content to unauthenticated visitors
- **Home server ready** - Run on Raspberry Pi or any ARM64/x64 Linux as a personal VPN
- **[Psiphon Conduit](https://github.com/Psiphon-Inc/conduit)** - Optional bandwidth donation to help others bypass censorship
- **[Tor Snowflake](https://snowflake.torproject.org/)** - Optional bandwidth donation to help Tor users bypass censorship
- **[MahsaNet](https://www.mahsaserver.com/)** - Donate VPN configs to help Mahsa VPN users (12M+ users in Iran)
- **Monitoring** - Optional Grafana + Prometheus observability stack
- **Open source & self-hosted** - Run your own, audit the code, contribute back
- **Forever free** - No subscriptions, no accounts, no paywalls; MIT licensed

> **[Read the full documentation](https://moav.sh/docs/)** — setup guides, CLI reference, client apps, monitoring, OPSEC, and more.

## See it in action

<table>
  <tr>
    <td width="50%" align="center">
      <a href="https://moav.sh/docs/SETUP"><img src="https://raw.githubusercontent.com/MotherofallVPNs/moav-site/main/docs/assets/admin-dashboard.jpg" alt="Admin dashboard"></a>
      <br><sub><b>Admin dashboard</b> · users, services and live status</sub>
    </td>
    <td width="50%" align="center">
      <a href="https://moav.sh/docs/MONITORING"><img src="https://raw.githubusercontent.com/MotherofallVPNs/moav-site/main/docs/assets/grafana-dashboard.jpg" alt="Grafana monitoring"></a>
      <br><sub><b>Grafana</b> · per-protocol throughput and health</sub>
    </td>
  </tr>
  <tr>
    <td width="50%" align="center">
      <a href="https://moav.sh/docs/SETUP"><img src="https://raw.githubusercontent.com/MotherofallVPNs/moav-site/main/docs/assets/service-management.jpg" alt="Service management"></a>
      <br><sub><b>Service management</b> · toggle protocols per container</sub>
    </td>
    <td width="50%" align="center">
      <a href="https://github.com/MotherofallVPNs/moav-client"><img src="https://raw.githubusercontent.com/MotherofallVPNs/moav-site/main/docs/assets/moav-client-dashboard.gif" alt="moav-client"></a>
      <br><sub><b>moav-client</b> · probes every endpoint, routes the fastest</sub>
    </td>
  </tr>
</table>

## Quick Start

**One-liner install** (recommended):

```bash
curl -fsSL moav.sh/install.sh | bash
```

This will:
- Install prerequisites (Docker, git, qrencode) if missing
- Clone MoaV to `/opt/moav`
- Prompt for domain, email, and admin password
- Offer to install `moav` command globally
- Launch the interactive setup

**Non-interactive install** (automation, cloud-init, the deploy app): answers
come from the environment or from a `KEY=VALUE` file that must be mode `0600`.
The admin password is never accepted on the command line, and a missing
required value aborts the install instead of falling back to a default:

```bash
MOAV_NONINTERACTIVE=1 MOAV_DOMAIN=vpn.example.com MOAV_EMAIL=you@example.com \
MOAV_ADMIN_PASSWORD='...' ENABLE_TROJAN=false bash install.sh
#   or: bash install.sh --answers /root/moav-answers.env   (0600; same keys)
#   MOAV_DOMAINLESS=1 opts into domainless mode; MOAV_BOOTSTRAP=1 also runs
#   'moav bootstrap --yes' (which now honours the saved DEFAULT_PROFILES).
```

**Manual install** (alternative):

```bash
git clone https://github.com/MotherofallVPNs/moav.git
cd moav
cp .env.example .env
nano .env  # Set DOMAIN, ACME_EMAIL, ADMIN_PASSWORD
./moav.sh
```

<img src="docs/assets/moav.sh.png" alt="MoaV Interactive Menu" width="350">

Then use `moav` from anywhere. See the [Setup Guide](https://moav.sh/docs/SETUP) for complete instructions, the [CLI Reference](https://moav.sh/docs/CLI) for every command, or [Using MoaV](#using-moav) below for the day-to-day essentials.

**Run it on a DappNode** (no VPS): if you run a [DappNode](https://dappnode.com), MoaV is a one-click package on the public DAppStore. Open the **DAppStore → Public** tab and search **moav**, or install `moav.public.dappnode.eth` by name; two bandwidth-donation relays, `moav-snowflake` and `moav-conduit`, are packaged the same way. Setup, ports and the signing-key notice are in the [moav-dappnode](https://github.com/MotherofallVPNs/moav-dappnode) repo.

## Architecture

```
                                                              ┌───────────────┐  ┌───────────────┐
       ┌───────────────┐                                      │ Psiphon Users │  │   Tor Users   │
       │  Your Clients │                                      │  (worldwide)  │  │  (worldwide)  │
       │   (private)   │                                      └───────┬───────┘  └───────┬───────┘
       └───────┬───────┘                                              │                  │
               │                                                      │                  │
               ├─────────────────┐                                    │                  │
               │                 │ (when IP blocked)                  │                  │
               │          ┌──────┴───────┐                            │                  │
               │          │ Cloudflare   │                            │                  │
               │          │  CDN (VLESS) │                            │                  │
               │          └──────┬───────┘                            │                  │
               │                 │                                    │                  │
┌──────────────╪─────────────────╪────────────────────────────────────╪──────────────────╪─────────┐
│              │                 │          Restricted Internet       │                  │         │
└──────────────╪─────────────────╪────────────────────────────────────╪──────────────────╪─────────┘
               │                 │                                    │                  │
╔══════════════╪═════════════════╪════════════════════════════════════╪══════════════════╪═════════╗
║              │                 │                                    │                  │         ║
║     ┌────────┼─────────────────┼───────┼──────┐                     │                  │         ║
║     │        │         │       │       │      │                     │                  │         ║
║     ▼        ▼         ▼       ▼       ▼      ▼                     ▼                  ▼         ║
║ ┌─────────┐┌─────────┐┌───────┐┌─────────┐┌────────┐          ┌───────────┐      ┌───────────┐   ║
║ │ Reality ││WireGuard││ Trust ││  DNS    ││Telegram│          │           │      │           │   ║
║ │ 443/tcp ││51820/udp││Tunnel ││ 53/udp  ││MTProxy │          │  Conduit  │      │ Snowflake │   ║
║ │ Trojan  ││AmneziaWG││4443/  │├─────────┤│993/tcp │          │  (donate  │      │  (donate  │   ║
║ │8443/tcp ││51821/udp││tcp+udp││  dnstt  │└───┬────┘          │ bandwidth)│      │ bandwidth)│   ║
║ │Hysteria2││wstunnel ││       ││Slipstrm │    │               └─────┬─────┘      └─────┬─────┘   ║
║ │ 443/udp ││8080/tcp ││       │└────┬────┘    │                     │                  │         ║
║ │ CDN WS  │└────┬────┘└───┬───┘     │         │                     │                  │         ║
║ │2082/tcp │     │         │         │         │  ┌────────────────┐ │                  │     M   ║
║ ├─────────┤     │         │         │         │  │ Grafana  :9444 │ │                  │     O   ║
║ │ sing-box│     │         │         │         │  │ Prometheus     │ │                  │     A   ║
║ └────┬────┘     │         │         │         │  └────────────────┘ │                  │     V   ║
║      │          │         │         │         │                     │                  │         ║
╚══════╪══════════╪═════════╪═════════╪═════════╪═════════════════════╪══════════════════╪═════════╝
       │          │         │         │         │                     │                  │
       ▼          ▼         ▼         ▼         ▼                     ▼                  ▼
┌─────────────────────────────────────────────────────────────────────────────────────────────────┐
│                                        Open Internet                                            │
└─────────────────────────────────────────────────────────────────────────────────────────────────┘
```

## Protocols

| Protocol | Port (open) | Domain? | Stealth | Speed | Default | Use Case |
|----------|-------------|---------|---------|-------|---------|----------|
| Reality (VLESS) | 443/tcp | No¹ | ★★★★★ | ★★★★☆ | ✅ | Primary; a strong first choice where it works |
| Hysteria2 | 443/udp | Yes | ★★★★☆ | ★★★★★ | ✅ | Fast, works when TCP throttled |
| Trojan | 8443/tcp | Yes | ★★★★☆ | ★★★★☆ | ✅ | Backup, uses your domain |
| AnyTLS | 8445/tcp | Yes | ★★★★★ | ★★★★☆ | ⬜ | Defeats TLS-in-TLS fingerprinting |
| Shadowsocks-2022 | 8388/tcp+udp | No | ★★★★☆ | ★★★★☆ | ✅ | AEAD-2022 anti-probing; Outline-app compatible |
| Snell | 8389/tcp | No | ★★★★☆ | ★★★★☆ | ✅ | Lightweight TCP proxy, HTTP obfs, shared-key; Surge/Stash/Mihomo (not v2rayNG/Hiddify) |
| CDN (VLESS+WS) | 2082/tcp² | via CDN² | ★★★★★ | ★★★☆☆ | ⬜ | When the server IP is blocked; needs a CDN in front |
| TrustTunnel | 4443/tcp+udp | Yes | ★★★★★ | ★★★★☆ | ✅ | HTTP/2 & QUIC, looks like HTTPS |
| WireGuard (Direct) | 51820/udp | No | ★★★☆☆ | ★★★★★ | ✅ | Full VPN, simple setup |
| AmneziaWG | 51821/udp | No | ★★★★★ | ★★★★☆ | ✅ | Obfuscated WireGuard, resists common DPI signatures |
| WireGuard (wstunnel) | 8080/tcp | No | ★★★★☆ | ★★★★☆ | ✅ | VPN when UDP is blocked |
| DNS Tunnel (dnstt) | 53/udp | Yes³ | ★★★☆☆ | ★☆☆☆☆ | ✅ | Last resort, hard to block |
| Slipstream ⁵ | 53/udp | Yes³ | ★★★☆☆ | ★★☆☆☆ | ⬜ | **Deprecated**: off by default, no longer routed; use MasterDNS or dnstt |
| MasterDNS | 53/udp | Yes³ | ★★★☆☆ | ★★★☆☆ | ✅ | Advanced DNS tunnel (ARQ + resolver LB), MahsaNG v16 |
| XDNS (VLESS+mKCP+DNS) | 53/udp | Yes³ | ★★★☆☆ | ★☆☆☆☆ | ✅ | DNS tunnel via Xray FinalMask |
| GooseRelay | 8444/tcp | No | ★★★★★ | ★★☆☆☆ | ⬜ | SOCKS5 via Google Apps Script, fronted as google.com, MahsaNG v16 |
| Lantern ⁶ | 8446-8450 | No | ★★★☆☆ | ★★★★☆ | ⬜ | **Experimental**: lantern-box (sing-box + Lantern's evasion protocols) serving Samizdat, Reflex, Hysteria2 for Hysteria2X, ALGeneva and Shadowsocks-2022; each user gets one auto-failover config for a lantern-box client |
| Telegram MTProxy | 993/tcp | No | ★★★★☆ | ★★★☆☆ | ✅ | Fake-TLS V2, direct Telegram access |
| XHTTP (VLESS+XHTTP+Reality) | 2096/tcp | No | ★★★★★ | ★★★★☆ | ✅ | Xray-core, no domain needed |

¹ Reality borrows a public SNI via `REALITY_TARGET`, so no domain of your own is needed.
² CDN opens **2082** on the origin; clients connect on **443** through the CDN. Cloudflare needs a domain, CloudFront needs none. See [DNS → CDN mode](https://moav.sh/docs/DNS/#cdn-mode).
³ DNS tunnels need NS delegation on your domain; they all share `53/udp`.
⁴ **No domain?** Every protocol marked **No** above (Reality, Shadowsocks-2022, WireGuard, AmneziaWG, WireGuard-over-wstunnel, Telegram MTProxy, GooseRelay, Lantern, XHTTP), plus the admin dashboard (self-signed) and both bandwidth-donation relays, run without one. Run `moav` and pick "No domain", or `moav domainless`. The domain-only protocols are skipped.
⁵ **Slipstream is deprecated** (2026-11-23): its upstream, slipstream-rust, is archived, and MasterDNS and dnstt cover the same DNS-tunnel use case. New installs ship with `ENABLE_SLIPSTREAM=false`, and `dns-router` no longer routes the `s.` subdomain, so existing Slipstream clients stop connecting after this update even if your `.env` still says `true`. To migrate: make sure `ENABLE_MASTERDNS=true` (and/or `ENABLE_DNSTT=true`) with its NS record in place (`moav doctor dns`), run `moav switch-dns dnstt+masterdns+xdns` (or set `ENABLE_SLIPSTREAM=false`), then `moav regenerate-users` and send users their new bundles. The Slipstream service and code are removed entirely in a later release.
⁶ **Lantern is experimental and off by default** (`ENABLE_LANTERN=true` to try it). MoaV runs the upstream [lantern-box](https://github.com/getlantern/lantern-box) binary directly on a config it authors, the way it runs sing-box: Shadowsocks-2022 on `8446/tcp+udp`, Samizdat on `8447/tcp`, Reflex on `8448/tcp`, Hysteria2 (for Hysteria2X clients) on `8449/udp` and ALGeneva on `8450/tcp`; `LANTERN_PROTOCOLS` picks a subset. Every user gets a credential of their own on all five, and one file in their bundle, `lantern.json`, that races the five and moves on by itself when one is blocked. **It needs a [lantern-box](https://github.com/getlantern/lantern-box/releases) client** (Linux or macOS: `lantern-box run --config lantern.json --geo-city-url "" --geo-isp-url ""`, then use the SOCKS5/HTTP proxy on `127.0.0.1:1080`; the two `--geo-…-url ""` flags stop the client fetching GeoIP databases from a Lantern-run host on every start, and the bundle does no geo-routing, so nothing is lost); sing-box, Hiddify and v2rayNG cannot load it, and there is no QR code or share link. Adding or revoking a user restarts the `lantern` container, since lantern-box has no reload. There is no manager and no admin API, and nothing reports to Lantern's network. With the `monitoring` profile, the **MoaV - Lantern** Grafana dashboard splits traffic, connections and connected clients across the five protocols; `lantern-exporter` reads them from lantern-box's Clash API, which listens on the Docker network only (never published) behind a secret minted on every start. lantern-box does not report which user a connection belongs to, so the dashboard has no per-user chart; the admin dashboard lists which users have Lantern.

**Management ports** (not protocols, open only if you use them): `9443` admin dashboard · `9444` Grafana · `80/tcp` Let's Encrypt (setup only).

**Default** = enabled in `.env.example`; services still only run under their profile (`moav start <name>`). **Bandwidth donation** — [Psiphon Conduit](#related-projects), [Tor Snowflake](#related-projects), [MahsaNet](#related-projects) — are actions (`moav donate` / `moav start conduit`), not protocols; see [Support the project](#support-the-project).

## Using MoaV

```bash
moav                          # interactive menu over everything below
moav status                   # what's running, which profiles, health at a glance
moav doctor                   # diagnose DNS, ports, certificates, resources
moav logs sing-box            # tail a service

moav user add alice --package # create a user and build their .zip bundle
moav user add --batch 10      # ten at once
moav user list                # who exists
moav user revoke alice        # revoke immediately
moav test alice               # prove alice's configs actually pass traffic

moav start proxy admin        # start specific profiles
moav restart sing-box         # apply an .env change to one service
moav donate                   # donate configs/bandwidth (MahsaNet, Psiphon, Snowflake)

moav status --json            # machine-readable, secret-free: also doctor, user list,
moav user add alice --json    #   user add/remove and test (no keys, links or server IPs)
```

Each user gets `outputs/bundles/<username>/` with config files, QR codes and a
`README.html` guide, plus a base64 **V2Ray subscription** in `subscription.txt` that
imports every proxy protocol at once into [MahsaNG](https://github.com/GFW-knocker/MahsaNG),
v2rayNG or Hiddify. See the [MahsaNG import guide](https://moav.sh/docs/mahsanet).

To verify a bundle from a client's point of view, [**moav-client**](https://github.com/MotherofallVPNs/moav-client) ingests the subscription, probes every endpoint through its own tunnel and routes through whichever is live and fastest.

**Dashboards** — password for both is set during install (`ADMIN_PASSWORD` in `.env`),
reset with `moav admin password`:

| | URL | Login |
|---|---|---|
| **Admin dashboard** | `https://your-server:9443` | any username — only the password is checked |
| **Grafana** | `https://your-server:9444` | user `admin` |

**Profiles:** `proxy`, `wireguard`, `amneziawg`, `dnstunnel`, `trusttunnel`, `telegram`, `xhttp`, `admin`, `conduit`, `snowflake`, `gooserelay`, `lantern`, `monitoring`, `all`

**Moving to a new server:** `moav export`, then on the new host `moav import moav-backup-*.tar.gz`
and `moav migrate-ip <new-ip>`. Walkthrough in the [Setup Guide](https://moav.sh/docs/SETUP#server-migration).

**Psiphon Conduit:** once `conduit` is running it already serves Psiphon users through the
public pool — nothing to share. `moav conduit link` prints a private claim link/QR for
specific people; it embeds the private key, so share it only via Personal Pairing inside
Ryve. See [Psiphon Conduit](https://moav.sh/docs/protocols#psiphon-conduit).

### Updating

```bash
moav update                   # pull the new release; nothing is rebuilt or restarted yet
moav apply                    # make it live: build, refresh bundles, recreate containers
moav update --apply           # or both in one go
```

`moav apply` and `moav update --apply` are **available from 2.5.1**. `moav apply` never
prompts and is safe to re-run, and `moav update` ends by pointing at it. A server on 2.5.0
or older does not know `--apply` yet: run `moav update` first, then `moav apply`.

**Containers restarting in a loop after an update** (admin, Prometheus or dns-router with
"Permission denied")? Check with `moav doctor perms`, repair the checkout with
`moav doctor perms --fix`, then run `moav apply`.

<details>
<summary><strong>Legacy (pre-2.5.1): the manual update steps. Will be removed in a future release.</strong></summary>

<!-- LEGACY-PRE-2.5.1: remove together with the other legacy update guidance (CHANGELOG 2.5.1, Deprecated) -->

Only for a checkout that stays on 2.5.0 or older (for example pinned to an older tag),
which has no `moav apply`. After `moav update`, run the steps it prints, in order:

```bash
moav build                    # build the new images (changes nothing that is running)
moav bootstrap                # only if the update says config templates changed
moav regenerate-users         # only if the update says to refresh the user bundles
moav start                    # recreate containers on the new images
```

From 2.5.1 on, `moav apply` runs all of this in one command.

</details>

Every command, flag and environment variable: **[CLI Reference](https://moav.sh/docs/CLI)**.

## Client Apps

| Platform | Recommended Apps |
|----------|------------------|
| iOS | Happ, Streisand, Hiddify, WireGuard, Shadowrocket |
| Android | Happ, v2rayNG, Hiddify, WireGuard, NekoBox |
| macOS | Happ, Hiddify, Streisand, WireGuard |
| Windows | Happ, v2rayN, Hiddify, WireGuard |
| Linux | Hiddify, sing-box, WireGuard |

See the [Client Setup guide](https://moav.sh/docs/CLIENTS) for the complete list and setup instructions, or [**moav-client**](https://github.com/MotherofallVPNs/moav-client) ([docs](https://moav.sh/docs/client)) for a desktop/CLI client with automatic failover.

## Documentation

Full docs: **[moav.sh/docs](https://moav.sh/docs/)**

**Deploy** — [Quick Start](https://moav.sh/docs/quick-start) · [Setup Guide](https://moav.sh/docs/SETUP) · [VPS Deployment](https://moav.sh/docs/DEPLOY) · [DNS Configuration](https://moav.sh/docs/DNS) · [Video Tutorials](https://moav.sh/docs/video-tutorials)

**Understand** — [Supported Protocols](https://moav.sh/docs/protocols) · [Architecture](https://moav.sh/docs/architecture) · [Threat Model](https://moav.sh/docs/threat-model) · [Mission](https://moav.sh/docs/mission) · [Impact](https://moav.sh/docs/impact) · [Philosophy](https://moav.sh/docs/philosophy)

**Connect users** — [Client Apps](https://moav.sh/docs/CLIENTS) · [MahsaNG Import](https://moav.sh/docs/mahsanet) · [MoaV Client](https://moav.sh/docs/client)

**Operate** — [CLI Reference](https://moav.sh/docs/CLI) · [Monitoring](https://moav.sh/docs/MONITORING) · [Troubleshooting](https://moav.sh/docs/TROUBLESHOOTING) · [OPSEC Guide](https://moav.sh/docs/OPSEC)

**Contribute** — [Development & Testing](https://moav.sh/docs/development) · [Translating the Docs](https://moav.sh/docs/TRANSLATING) · [Support MoaV](https://moav.sh/docs/support)

**For AI agents** — [Run MoaV with an agent](https://moav.sh/docs/ai-agent) to set up from a bare VPS, [AGENTS.md](AGENTS.md) for working in this repo, [llms.txt](https://moav.sh/llms.txt) as a compact index, [llms-full.txt](https://moav.sh/llms-full.txt) for the whole corpus.

## Requirements

**Server:**
- Debian 12, Ubuntu 22.04/24.04
- 1 vCPU, 1 GB RAM minimum (2 vCPU, 2 GB RAM if using monitoring)
- Public IPv4
- Domain name (optional - see Domain-less Mode below)

**Ports:** each protocol's port and whether it needs a domain are in the [Protocols](#protocols) table above — open only the ones you enable.

**Known limitation (ARM64):** the built-in test client (`moav test`, `moav client`) cannot run AmneziaWG on ARM64 hosts. It installs `awg` from the upstream amneziawg-tools release, which ships an x86_64 binary only, so the AmneziaWG check fails there while the other protocols test normally. The AmneziaWG server builds `awg` from source and runs on ARM64, as does the [moav-client](https://github.com/MotherofallVPNs/moav-client) AmneziaWG sidecar. Revisit when an arm64 `awg` build is available: [amneziawg-tools releases](https://github.com/amnezia-vpn/amneziawg-tools/releases).

## Project Structure

```
MoaV/
├── moav.sh              # the CLI: argument parsing, then straight into a cmd_* function
├── lib/                 # 15 host-side modules — service, users, bootstrap, doctor,
│                        #   cert, migrate, donate, nettune, dns, peers, menu, …
├── scripts/             # container entrypoints + provisioning
│   ├── *-entrypoint.sh  #   one per service
│   └── lib/             #   shared libraries, mounted into containers as /app/lib
├── configs/             # *.template files (tracked) rendered into *.json/*.conf (gitignored)
├── dockerfiles/         # image builds, one per service
├── exporters/           # Prometheus exporters (sing-box, xray, wireguard, amneziawg, lantern, …)
├── dns-router/          # Go daemon fanning port 53 out to the four DNS tunnels
├── admin/               # FastAPI dashboard
├── web/                 # decoy website
├── data/                # protocols.json — the protocol roster, source of truth
├── tests/               # the regression suite, named after the bug class each pins
├── docs/devdocs/        # contributor docs (the user docs live in moav-site)
├── contrib/             # optional operator-contributed tools (opt-in, not core) — see contrib/README.md
├── docker-compose.yml
└── .env.example         # annotated config reference; commonly-changed vars up top
```

`moav.sh` is a dispatcher — the logic lives in `lib/`. `outputs/` (user bundles) and
`state/` (keys) are generated and gitignored.

## Security

- All protocols require authentication
- Decoy website for unauthenticated traffic
- Per-user credentials with instant revocation
- Minimal logging (no URLs, no content)
- TLS 1.3 everywhere

**Container privileges.** Docker API access is confined to a filtered socket
proxy on a management-only network, and the monitoring exporters read published
state files instead of the socket. The one accepted exception is **cAdvisor**
(optional `monitoring` profile): per-container CPU/memory/disk stats require
privileged mode with read-only host mounts, which is its upstream deployment
mode. If that trade-off is not acceptable, run without the monitoring profile.

See the [OPSEC guide](https://moav.sh/docs/OPSEC) for security guidelines.

**Found a vulnerability?** Report it privately, not in a public issue. See [SECURITY.md](SECURITY.md).

## Support the project

**Run a server.** The highest-leverage thing you can do. Every MoaV server is capacity
that did not exist before — for your family, your colleagues, or people you will never
meet. Nobody runs infrastructure on your behalf; the network *is* the people running
servers. A $5/month VPS or a Raspberry Pi is enough.

**Donate capacity you already have.** Relay for other circumvention networks without
having users of your own — `moav start conduit` (Psiphon) and `moav start snowflake`
(Tor), both opt-in and capped. Or donate configs to [MahsaNet](https://www.mahsaserver.com/)
with `moav donate`, which hands them to users in Iran who cannot set up a server.

**Contribute or translate.** Bugs, protocols, packaging, docs — see
[Development & Testing](https://moav.sh/docs/development). Translation is the most useful
non-code contribution: the docs are scaffolded for Farsi and Russian and one page is a
complete contribution ([how to translate](https://moav.sh/docs/TRANSLATING)). Bug reports
count too — a reproducible report with `moav doctor` output is often more work than the fix.

> Never paste bundles, `.env` contents or share links into an issue — they contain live keys.

**Fund the infrastructure.** Test servers for the end-to-end suite, domains, build
capacity. Not salaries.

<!-- FUNDING:START -->
| Platform | Link |
|---|---|
| **GitHub Sponsors** | [github.com/sponsors/shayanb](https://github.com/sponsors/shayanb) |
| **Buy Me a Coffee** | [buymeacoffee.com/pangana](https://buymeacoffee.com/pangana) |

| Coin | Address |
|---|---|
| **Bitcoin (BTC)** | `bc1p6rpwzkgrlvpkre0n94fqayafpw47kl2j5lmvhvl0rfrtzm94wvvsmd3w5s` |
| **Ethereum (ETH)** ¹ | `0xB4D06BDb0C2f1D81E0b0b805Ed813F4ffe960aE2` |
| **Monero (XMR)** | `8BmduJgZLok9xiaX8FboSWBBbzYAugqLxUts7eZNsF2x9QDhk3Ua7iwQufBBNB8VFzcMEMAE1Uo6PjQvAYNYHmXsBRbqQqG` |
| **Zcash (ZEC)** | `u1pclheucppc87qlffh9m8wjfw87w2nka40w9nxjuqnyppj0kx9xp7z9rg6wx556662y5f8dtfyeynmm2lnz5aqvaqzmnpajlq0mnmkntdqzqqegk8lwv09cnudf3ttzm3878p3030j3lwupj257rmmv9p3ea32hgwsuf3jdh8ycv7q587` |
| **Lightning** | `lno1zrxq8pjw7qjlm68mtp7e3yvxee4y5xrgjhhyf2fxhlphpckrvevh50u0q0zdgjjahpdv7tnd9vstumyrw43snsmfmlzv0pgkqrjkgy48tsne6qsr0k64d8rz4k394pmre2rgnmstdxqsfj0w4dsmq2ec73ssek5wzqtqqv7argu9ptk09h9vfvvvham5xnwe306zjw6lptxx0d2yfk5rlvznjwefmsrmmpu8qnkqmghe0v96c8qy3m3nqgm977ay8f5p6k2d2ll2j3knnc8c4s6haufe203jx4ufy8z25tsscqqseg8jzh2qykejnc9sp2v4qm3z2q` |
| **Lightning Address** | `shayan@bitrefill.me` |
| **Tron** ² | `TBSCbnTZCELrMnioobZMkah5r9qS6B1tC6` |

¹ **Ethereum (ETH)** — same address on every EVM chain (Arbitrum, Optimism, Base, Gnosis…) and any ERC20 (USDC, USDT, DAI…)

² **Tron** — TRX and TRC-20 only — not interchangeable with the EVM address
<!-- FUNDING:END -->

Addresses are generated from [`.github/FUNDING.yml`](.github/FUNDING.yml), the single
source of truth, so what you see here is whatever that file says. Take them from this
page or the repository over HTTPS and check the first and last characters after pasting.
**We will never DM you an address.**

**Come say hi.** [Telegram](https://t.me/motherofallvpns) for questions, help and release announcements · [X](https://x.com/motherofallvpns) · [GitHub Issues](https://github.com/MotherofallVPNs/MoaV/issues) for bugs and feature requests · [docs](https://moav.sh/docs).

## Related projects

MoaV is a deployment layer. The protocol work belongs to these projects:

**Companion client** — [moav-client](https://github.com/MotherofallVPNs/moav-client): desktop/CLI
client that ingests a MoaV subscription, probes every endpoint through its own tunnel and routes
through whichever is live and fastest ([docs](https://moav.sh/docs/client)).

**Mobile admin app**: [MoaV Deploy](https://github.com/MotherofallVPNs/moav-deploy-app) is an Android/iOS
app that installs, manages and monitors a MoaV server over SSH. A server admin tool, not a VPN
client ([docs](https://moav.sh/docs/deploy/)).

**Protocol engines**

| Project | What MoaV uses it for |
|---|---|
| [sing-box](https://github.com/SagerNet/sing-box) | Reality, Trojan, AnyTLS, Hysteria2, Shadowsocks-2022, CDN VLESS+WS |
| [Xray-core](https://github.com/XTLS/Xray-core) | XHTTP and XDNS |
| [REALITY](https://github.com/XTLS/REALITY) | the TLS camouflage Reality and XHTTP are built on |
| [AmneziaWG](https://github.com/amnezia-vpn/amneziawg-go) · [tools](https://github.com/amnezia-vpn/amneziawg-tools) | DPI-resistant WireGuard |
| [WireGuard](https://www.wireguard.com/) | the direct UDP VPN |
| [wstunnel](https://github.com/erebe/wstunnel) | WireGuard over `wss://` when UDP is blocked |
| [TrustTunnel](https://github.com/TrustTunnel/TrustTunnel) · [client](https://github.com/TrustTunnel/TrustTunnelClient) | HTTP/2 + QUIC transport |
| [telemt](https://github.com/telemt/telemt) | Telegram MTProxy (fake-TLS) |
| [dnstt](https://www.bamsoftware.com/software/dnstt/) | the original DNS tunnel |
| [Slipstream](https://github.com/net2share/slipstream-rust-build) | QUIC-over-DNS (deprecated, being removed) |
| [MasterDNS](https://github.com/masterking32/MasterDnsVPN) | ARQ + resolver load-balancing DNS tunnel |
| [GooseRelay](https://github.com/kianmhz/GooseRelayVPN) | SOCKS5 over Google Apps Script |
| [Lantern](https://github.com/getlantern/lantern-box) | lantern-box: sing-box plus Samizdat, Reflex, ALGeneva, WATER, Hysteria2X and the Outline smart dialer; the release binary run unmodified on a MoaV-authored config |

**Networks you can donate capacity to**

| Project | |
|---|---|
| [Psiphon Conduit](https://github.com/Psiphon-Inc/conduit) | relay for Psiphon users |
| [Tor Snowflake](https://snowflake.torproject.org/) | relay for Tor users |
| [MahsaNet](https://www.mahsaserver.com/) · [MahsaNG](https://github.com/GFW-knocker/MahsaNG) | config donation and the client most Iranian users have |

**Monitoring** — [Prometheus](https://github.com/prometheus/prometheus), [Grafana](https://github.com/grafana/grafana),
[node_exporter](https://github.com/prometheus/node_exporter), [cAdvisor](https://github.com/google/cadvisor).

Pinned versions for all of these live in [`.env.example`](.env.example).

## License

MIT

## Changelog
See [CHANGELOG.md](CHANGELOG.md) for release notes and version history.

## Stars over time

<a href="https://github.com/MotherofallVPNs/MoaV/stargazers">
  <img src="https://raw.githubusercontent.com/MotherofallVPNs/MoaV/refs/heads/chart/star-history.svg" alt="MoaV star history" width="800">
</a>

Every star helps someone else find a way through. Thank you.

<table>
  <tr>
    <td><a href="https://raw.githubusercontent.com/MotherofallVPNs/MoaV/refs/heads/chart/clone-history.svg"><img src="https://raw.githubusercontent.com/MotherofallVPNs/MoaV/refs/heads/chart/clone-history.svg" alt="MoaV clone history" width="400"></a></td>
    <td><a href="https://raw.githubusercontent.com/MotherofallVPNs/MoaV/refs/heads/chart/view-history.svg"><img src="https://raw.githubusercontent.com/MotherofallVPNs/MoaV/refs/heads/chart/view-history.svg" alt="MoaV view history" width="400"></a></td>
  </tr>
  <tr>
    <td><a href="https://raw.githubusercontent.com/MotherofallVPNs/MoaV/refs/heads/chart/clone-history-moav-client.svg"><img src="https://raw.githubusercontent.com/MotherofallVPNs/MoaV/refs/heads/chart/clone-history-moav-client.svg" alt="moav-client clone history" width="400"></a></td>
    <td><a href="https://raw.githubusercontent.com/MotherofallVPNs/MoaV/refs/heads/chart/view-history-moav-client.svg"><img src="https://raw.githubusercontent.com/MotherofallVPNs/MoaV/refs/heads/chart/view-history-moav-client.svg" alt="moav-client view history" width="400"></a></td>
  </tr>
</table>

---
## Disclaimer

This project provides **general-purpose open-source networking software** only.

It is not a service, not a platform, and not an operated network.

The authors and contributors:
- Do not operate infrastructure
- Do not provide access
- Do not distribute credentials
- Do not manage users
- Do not coordinate deployments

All usage, deployment, and operation are the sole responsibility of third parties.

This software is provided **“AS IS”**, without warranty of any kind.  
The authors and contributors accept **no liability** for any use or misuse of this software.

Users are responsible for complying with all applicable laws and regulations.
