# End-to-End Testing (self-hosted runner)

> **Using Claude Code?** The `moav-e2e` skill (`.claude/skills/moav-e2e/`) is an
> agent-facing runbook for this: how to trigger/watch the workflow, read the
> pass/warn/skip/fail matrix, and a table of known failure modes → fixes. This
> page is the human setup guide.


`moav test` (`tests/client-test.sh`) verifies real connectivity through each
protocol by standing up client-side tunnels against a **live** MoaV server and
checking the exit IP. The per-PR CI (`.github/workflows/ci.yml`) only lints and
unit-tests — it never brings the stack up. Full e2e is a separate workflow
(`.github/workflows/e2e.yml`) that runs on a **self-hosted runner**, because it:

- builds ~25 container images,
- needs a **real domain + Let's Encrypt certs** for the TLS protocols (Trojan,
  Hysteria2, AnyTLS, CDN), which a stock GitHub-hosted runner can't provide, and
- exercises UDP/QUIC/DNS transports that ephemeral CI networks block.

It runs **manually** (`workflow_dispatch`) and **on each published release**.
(A nightly `schedule` trigger is available but disabled by default — re-add the
`schedule:` block to `e2e.yml` to enable it.) GitHub-hosted runners are
intentionally not used.

> **The workflow must live on the repo's *default* branch** (`main`) for GitHub
> to show "Run workflow" and to fire the `release`/`schedule` triggers — that's
> a GitHub rule for `workflow_dispatch`. When you dispatch it, pick the branch
> to test (e.g. `dev`) as the ref; `actions/checkout` runs that branch's code.

---

## What you need

- A **dedicated test VPS** you can wipe freely, with **no other MoaV install on
  it** — the e2e job binds the standard MoaV host ports and would collide with a
  running stack. **≥ 2 vCPU / 4 GB RAM** (it builds ~25 images, several compiled
  from Go — 1 GB will OOM).
- **Docker + Docker Compose installed on the VPS.** The e2e job runs
  `moav build`/`docker compose` directly on the runner; **it does not install
  Docker for you** — that's a host prerequisite (see step 0 below).
- A **test domain** with DNS pointing at that VPS (A record, plus the DNS-tunnel
  NS records if you want those protocols to pass — see [DNS.md](../DNS.md)).
- Admin access to the GitHub repo (to add a runner + secrets).

> Use a **dedicated throwaway domain**, not your production `moav.sh` — the e2e
> run issues real certs and reconfigures the whole stack.

---

## 0. Install Docker (prerequisite)

The e2e job needs Docker on the runner, and the `docker` group must exist
**before** you add the runner user to it. On a fresh Ubuntu box:

```bash
# as root
curl -fsSL https://get.docker.com | sh      # installs Docker + the compose plugin
docker --version && docker compose version  # verify both
```

If you skip this you'll see `usermod: group 'docker' does not exist` in the next
step — that means Docker isn't installed, not that the e2e run will install it.

## 1. Register the self-hosted runner

### Permissions

- To reach **repo → Settings → Actions → Runners → New self-hosted runner** you
  need **Admin** on the repo. That page shows a **registration token** —
  auto-generated, scoped to registering one runner, and it **expires in ~1 hour**.
  You don't create or manage this token yourself; generate a fresh one right
  before you run `./config.sh`. (If you script registration via the API instead,
  a PAT with the `repo` scope can mint a registration token — but the UI is
  simpler.)

### Do NOT run as root

The runner's `./config.sh` **refuses to run as root or under `sudo`**
(`Must not run with sudo`). If you're logged in as `root`, create a dedicated
non-root user first — it needs Docker access (the e2e job builds/starts the
stack) and passwordless `sudo` (moav's host-side steps occasionally call it):

```bash
# as root
adduser --disabled-password --gecos "" gh-runner
usermod -aG docker gh-runner
echo 'gh-runner ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/gh-runner
```

### Download + configure

Get the latest runner version from
<https://github.com/actions/runner/releases/latest> (the "New self-hosted
runner" page also prints the exact current commands). Then, **as the non-root
user**:

```bash
su - gh-runner                       # NOT root, NO sudo for config.sh
mkdir -p ~/actions-runner && cd ~/actions-runner
curl -o actions-runner-linux-x64.tar.gz -L \
  https://github.com/actions/runner/releases/download/vX.Y.Z/actions-runner-linux-x64-X.Y.Z.tar.gz
tar xzf actions-runner-linux-x64.tar.gz

# configure — IMPORTANT: add the `moav-e2e` label the workflow targets.
# Use a FRESH token (the UI one expires in ~1h).
./config.sh --url https://github.com/MotherofallVPNs/moav \
  --token <FRESH_REGISTRATION_TOKEN> \
  --labels moav-e2e \
  --name moav-e2e-vps
```

The workflow selects this runner via `runs-on: [self-hosted, moav-e2e]`, so the
`moav-e2e` label is required.

> Escape hatch: `RUNNER_ALLOW_RUNASROOT=1 ./config.sh ...` lets it configure as
> root, but running Actions as root is discouraged — prefer the dedicated user.

### Reclaim-workspace pre-job hook (REQUIRED for repeat runs)

MoaV's containers run as root and write root-owned files into the bind-mounted
host dirs (`configs/`, `state/`, `outputs/`). The runner user can't delete those,
so the **next** run's `actions/checkout` fails to clean the workspace
(`Error: EACCES: permission denied, rmdir .../configs/amneziawg`). The e2e job's
teardown chowns the workspace back, but that only helps if a run *reaches*
teardown — a run that fails or is cancelled early leaves the mess, and the next
checkout then can't self-heal.

The robust fix is a **pre-job hook** that reclaims ownership *before* checkout,
every job. Set it up once:

```bash
cat > /home/gh-runner/reclaim-workspace.sh <<'EOF'
#!/bin/bash
sudo chown -R "$(id -u):$(id -g)" "$HOME/actions-runner/_work" 2>/dev/null || true
EOF
chmod +x /home/gh-runner/reclaim-workspace.sh

grep -q ACTIONS_RUNNER_HOOK_JOB_STARTED /home/gh-runner/actions-runner/.env \
  || echo 'ACTIONS_RUNNER_HOOK_JOB_STARTED=/home/gh-runner/reclaim-workspace.sh' \
       >> /home/gh-runner/actions-runner/.env
```

(The hook relies on the runner user's passwordless `sudo`, set up above.) Restart
the service after adding it so it picks up the new `.env`.

### Run it as a service (survives reboots)

Unlike `config.sh`, the service installer **does** use `sudo`, and takes the
runner's username so the service runs as that user:

```bash
sudo ./svc.sh install gh-runner
sudo ./svc.sh start
sudo ./svc.sh status
```

Verify the runner shows up **Idle** under Settings → Actions → Runners, then
trigger the workflow (§3).

---

## 2. Add the repo secrets

**repo → Settings → Secrets and variables → Actions → New repository secret:**

| Secret | Value |
|---|---|
| `E2E_DOMAIN` | the test domain (e.g. `test.example.com`) |
| `E2E_ACME_EMAIL` | email for Let's Encrypt on the test domain |
| `E2E_ADMIN_PASSWORD` | any strong password (the run sets it in `.env`) |
| `E2E_SERVER_IP` | *(optional)* the VPS public IP; auto-detected if omitted |

The workflow writes these into a fresh `.env` (copied from `.env.example`) and
sets `INITIAL_USERS=1` + `DEFAULT_PROFILES=all` (`INITIAL_USERS` is a **count**,
not a name; the run then adds a named `e2e-test` user to also exercise
`moav user add`).

A domainless pass saves the enabled profile set instead of `all`
(`tests/e2e-enabled-profiles.sh`). `moav bootstrap --yes` starts the saved
profiles as they are, and the compose profile `all` holds trusttunnel and
dns-router whatever `ENABLE_*` says; without a domain both crash-loop.

---

## 3. Run it

- **Manually:** repo → **Actions → e2e → Run workflow**, choose the branch to
  test (e.g. `dev`), then optionally tick the inputs below. The recommended way
  to validate a branch before release. If you don't see "e2e" in the Actions
  list, the workflow isn't on the **default branch** yet (see the note at the top).
- **On push to `main`:** runs automatically on every merge to `main` (domain
  mode). Reuses the `moav_certs` volume, so it won't burn the LE rate limit.
- **On release:** fires automatically when a GitHub Release is published.
- **Nightly:** disabled by default (re-add the `schedule:` block to enable).

**Run inputs:**

| Input | Effect |
|---|---|
| `tier` | **`default`** — domain mode only (fast). **`full`** — domain **+** a second domainless phase. **`mega`** — full **+** `build --local` (monitoring images from source) **+** `uninstall --wipe --remove-images` on teardown. `full`/`mega` re-issue a cert (see below). |
| `verbose` | Per-protocol debug output from `client-test.sh` (`-v`). |
| `domainless_only` | **No DOMAIN / no cert** — certbot self-skips, so this **never touches the Let's Encrypt rate limit**. Runs the IP-only protocols (Reality, XHTTP, Shadowsocks, WireGuard, Lantern…) and still builds the client image — the fast way to validate everything *except* the TLS-domain protocols. Overrides the tier's domain portion; needs no `E2E_DOMAIN`/`E2E_ACME_EMAIL`. This is also the free way to run the [Lantern gate](#lantern-all-five-protocols-live-then-revoke). |

> A future tier (or an extension of `full`) will also drive a real **moav-client** connection test end-to-end.

**Cert reuse & the LE rate limit.** Let's Encrypt allows only **5 certs/week per
exact domain**. A `default` (domain) run therefore **keeps the `moav_certs`
volume** on teardown (`uninstall --yes`, `down` without `-v`), so the next run
reuses the existing cert instead of re-issuing — you can run it many times a day.
`full`/`mega` runs wipe the volume (fresh issuance); don't run them more than a
few times a week against the same domain or you'll hit the limit
("*too many certificates … retry after …*"). If you do get blocked, use
`domainless_only` to keep testing in the meantime.

The **e2e-results** artifact (JSON + raw log) is attached to every run. The job
fails if any protocol reports `fail`; `warn`/`skip` (e.g. an unconfigured
DNS-tunnel NS record, or IPv6 unavailable) do not fail the build.

---

## Running e2e by hand (no CI)

You can reproduce exactly what the workflow does directly on the test VPS:

```bash
git clone https://github.com/MotherofallVPNs/moav && cd moav
cp .env.example .env
# edit .env: set DOMAIN, ACME_EMAIL, ADMIN_PASSWORD, SERVER_IP,
#            INITIAL_USERS=1, DEFAULT_PROFILES=all
#            (leave DOMAIN empty to reproduce a domainless run — no cert; then
#            also turn off the domain-only protocols as the workflow does and
#            run `bash tests/e2e-enabled-profiles.sh` instead of saving `all`)
#            ENABLE_SNELL=true and ENABLE_LANTERN=true (off by default; the
#            workflow turns both on)

./moav.sh build
./moav.sh bootstrap        # generates keys, obtains certs, creates the user
./moav.sh start all
sleep 45                   # let services settle

./moav.sh user add e2e-test      # the workflow tests a user it adds itself
./moav.sh test e2e-test          # human-readable results
./moav.sh test e2e-test --json   # machine-readable (what CI evaluates)

./moav.sh stop                   # teardown
```

Add `-v` to `moav test` for per-protocol debug output when a protocol fails.

---

## Interpreting results

`moav test` reports one of `pass` / `warn` / `skip` / `fail` per protocol:

- **pass** — connected and confirmed a real exit IP.
- **warn** — reachable but not fully confirmed (e.g. XDNS over a throttled
  resolver, or an IPv6-only config on an IPv4-only path). Does not fail CI.
- **skip** — the protocol isn't in the bundle, or a required client binary
  isn't present. Does not fail CI.
- **fail** — a protocol that should work didn't. **Fails CI.**

If a DNS-tunnel protocol (dnstt/MasterDNS/XDNS) warns or fails,
first check the NS delegation for its subdomain (`moav doctor dns`) and that the
resolver in the bundle is reachable from the runner — DNS tunnels are the most
environment-sensitive transports.

---

## Coverage map (audited 2026-07-28)

What each protocol's green result actually proves. "Live" = a real client
connects and fetches an exit IP through the tunnel.

| Strength | Protocols |
|---|---|
| **Live exit-IP** | reality, trojan, hysteria2, ss, xhttp |
| **Live exit-IP, once per protocol, then revoke** | lantern: `lantern-shadowsocks`, `lantern-samizdat`, `lantern-reflex`, `lantern-hysteria2`, `lantern-algeneva`, each through a local proxy routed to that outbound alone, plus `lantern` for the urltest group and its failover. Required to pass; see [below](#lantern-all-five-protocols-live-then-revoke) |
| Live, warn-gated | cdn (operator Cloudflare), xdns (resolver-sensitive) |
| **Live exit-IP, once per transport** | trusttunnel: an HTTP/2 pass and an HTTP/3 pass, each with the other transport firewalled off (the client switches transport on its own otherwise). Either one failing is a `fail`. Without `/dev/net/tun` it degrades to a port-reachability pass |
| Live if binary present, else warn | dnstt |
| Expected `skip` (deprecated) | slipstream: off by default since 2026-11-23 and no longer routed by dns-router, so e2e bundles carry no Slipstream config. Do not re-enable it in e2e; the test is removed with the service in a later release. |

> **`skip` is not a pass, and it is not a failure either.** dnstt sat at `skip`
> for months after its per-user instruction file was retired — the test globbed
> for a name that no longer existed, found nothing, and returned early. The
> suite stayed green while a DNS tunnel went entirely unexercised. When a
> protocol's status changes to `skip`, treat it as lost coverage and find out
> why; the same pattern is still open for AnyTLS.
| Live **only where a WG kernel module exists** | wireguard, amneziawg (see below) |
| Handshake probe only | telemt (Fake-TLS handshake, no MTProto session) |
| Never runs in CI yet | anytls (test exists; blocked on a provisioning bug — enabling it breaks bootstrap; tracked on the board) |
| Config + DNS path, no tunnel | masterdns: validates `masterdns-client_config.toml` (domain, generated key, method) and that the `m` subdomain has an NS delegation in public DNS (`warn` if not). No standalone client, so no traffic is carried. (It used to look for `masterdns-instructions.txt`, which bundles stopped shipping, so it always skipped.) |
| Untestable from harness, always skip | gooserelay (needs deployed Apps Script; reads `gooserelay-client_config.json`) |

**WireGuard / AmneziaWG — read this before trusting a green.** The live test
runs inside the `moav-client` container (`moav test` grants it `NET_ADMIN` +
`/dev/net/tun`). But bringing up a WG interface needs *either* the `wireguard`
kernel module *or* a userspace impl (wireguard-go / boringtun) — the CI runner's
container has **neither**, so `wg-quick up` cannot create the interface and the
test reports **warn** (an honest "no WG capability here"), not pass. It only
reaches a real exit-IP pass on a host with the kernel module — i.e. a real
server, which is the upgrade-in-place milestone, not the fresh-install CI.

So in CI today, WG/AWG are **warn**, and the fresh-install guarantee rests on
the five live-exit-IP protocols above (and on Lantern's five). This is a deliberate honesty fix: WG used
to report *pass* on a mere DNS resolve of the endpoint. To make WG/AWG genuinely
live in CI, add a userspace impl to `Dockerfile.client` and set
`WG_QUICK_USERSPACE_IMPLEMENTATION` — filed as a follow-up.

### Lantern: all five protocols live, then revoke

Lantern is off by default (`ENABLE_LANTERN=false` in `.env.example`). The
workflow turns it on in every pass, the way it does Snell. It also sets
`LANTERN_PROTOCOLS` to all five by name: ALGeneva is opt-in (it has no TLS, so
an empty `LANTERN_PROTOCOLS` serves the other four), and without that line the
gate would fail on `lantern-algeneva`. It needs no domain
and no certificate, so **`domainless_only` exercises all of it without touching
Let's Encrypt** and can be repeated freely:

```bash
gh workflow run e2e.yml -R MotherofallVPNs/MoaV --ref <branch> -f domainless_only=true
```

The default tier (the same command without `-f domainless_only=true`) runs the
same Lantern checks in domain mode. It reuses the preserved certificate, so it
spends no issuance either.

What a green run proves, against the real `lantern` container on its published
ports (8446 to 8450):

- **Each protocol on its own.** A user's `lantern.json` races its five
  outbounds behind a urltest group, which by itself would exercise only the
  fastest. `moav test` starts one lantern-box client on the bundle's own
  outbounds, gives each a local proxy routed to that outbound and nothing else,
  and fetches through every one: `lantern-shadowsocks`, `lantern-samizdat`,
  `lantern-reflex`, `lantern-hysteria2` (the Hysteria2X client), `lantern-algeneva`.
- **The group, and its failover** (`lantern`). Traffic through the bundle as
  shipped (selector → urltest), then again with every protocol but one pointed
  at a closed port: the group has to leave the dead ones and settle on the one
  left.
- **Revoke.** A dedicated step adds a user, confirms all five pass, runs
  `moav user revoke`, and requires the bundle that user still holds to **fail on
  all five**. lantern-box has no reload, so add and revoke restart the
  container; the step waits on the container's own health check. A bearer that
  is down refuses everyone, so `e2e-test`, who was not revoked, must still pass
  afterwards.

*Evaluate results* requires all six entries to be `pass`
(`tests/e2e-lantern-assert.sh`). A `skip` there is a failure: it means the
bundle had no `lantern.json` or the client image had no lantern-box.

Three things make this work, and break it when they drift:

- **The client image carries lantern-box.** sing-box cannot load `lantern.json`
  (no samizdat, reflex, algeneva or hysteria2x outbound). `Dockerfile.client`
  fetches the same pinned release as `Dockerfile.lantern`, through
  `fetch-verified.sh`, and ships it with its glibc (the image is Alpine). It is
  an optional tool: if the download fails the image still builds and the
  Lantern test reports `skip`, which the gate then fails.
- **`moav test` tells the test whether Lantern is on.** After `ENABLE_LANTERN`
  is switched off a bundle keeps its `lantern.json` only until the next
  `moav regenerate-users`, which removes it like the files of any disabled
  protocol. Until then a disabled bearer is a `skip`, not five failures.
- **The runner keeps access to `configs/lantern` by ACL**
  (`tests/e2e-runner-access.sh`). The Lantern entrypoint hands its files back
  to `root:2000` on every start, so a plain `chown` to the runner would last
  until the first `user add` and the next one would fail its write check.

The same test, the assert script and the revoke sequence run per PR against a
loopback lantern-box server in `tests/lantern-provision-test.sh` (no Docker).
What only the self-hosted run shows is the real stack: the compose service,
its published ports and egress rules, `moav user add` and `revoke` restarting
the container, and the client image built by `moav test`.

Lifecycle covered: bootstrap → start → `user add` (bundle non-empty) → forced
**re-bootstrap** (orphan guard + per-inbound reconcile assert) →
**`regenerate-users`** (command itself; asserts reconcile + zero unrendered
placeholders) → per-protocol connectivity → **Lantern revoke** (a revoked user
is refused on all five protocols) → CLI smoke (~25 subcommands incl.
`--package` zip render assert, `user base64`, standalone packager,
`doctor peers`) → **toggle flip, regenerate after disable** → uninstall.

**Toggle flip, regenerate after disable.** The earlier flip steps add a new
user after changing a flag. This one keeps one user and flips the server under
them: every protocol the `.env` enables is turned off (all but Reality, then
Reality alone), the configs are re-rendered (re-bootstrap) and
`moav regenerate-users` is run, and the protocol must then be gone from the
sing-box config and from that user's bundle, guide and subscription, and back
after it is turned on again. `tests/e2e-toggle-flip.sh` holds the per-protocol
table (files, guide section, subscription scheme, inbound tag);
`tests/e2e-toggle-flip-test.sh` checks the table against the code per PR, so a
new `ENABLE_*` protocol cannot ship without a row. It runs last because it
re-renders the live configs three times.

**The contract it asserts: a regenerated bundle holds only the enabled
protocols.** `moav regenerate-users` runs `scripts/generate-user.sh` with
`force`. Each protocol block there writes its files while the flag is on, and
with the flag off its `else` branch hands the same files to `remove_disabled`,
which deletes them and logs each one:
`removing <path> (protocol <name> disabled)`. The guide and `subscription.txt`
are rendered from the files in the bundle, so the section and the link go with
them, and `moav-bundle.txt` is removed once nothing it carries is enabled.
Without `force` (bootstrap, `moav user add`) nothing is removed. The per-PR
test runs the real `generate-user.sh` for this: Reality, Trojan, Hysteria2 and
XHTTP generated and flipped, every other row of the table seeded as a file.

## Known gaps (deliberate, tracked)

- **`moav update` end-to-end** (self-update, migrations, template-change
  detection): deferred with the upgrade-in-place test to near v2.0.0 —
  fresh-install proof is the current bar.
- **`migrate-ip`, `setup-dns` / `switch-dns`, `domainless` (the command)**: not
  exercised; domainless is simulated by editing `.env`.
- **Config matrix**: connectivity runs only on "all-on" (domain) and the
  IP-only subset (domainless). The toggle-flip step regenerates with
  `ENABLE_REALITY=false` and with everything but Reality off, but checks
  configs and bundles there, not traffic. No single-protocol-in-isolation pass.
- **Toggle flip, what it does not look at**: whether the container of a
  disabled protocol is stopped, and the configs of the stand-alone services
  (xray, WireGuard, AmneziaWG, telemt, TrustTunnel, the DNS tunnels, Lantern),
  which bootstrap leaves as they are when the protocol is off. CDN keeps its own
  step (new users only). Slipstream and GooseRelay are off in every e2e `.env`,
  so their rows never run.
- **wstunnel**: TLS handshake on the wss port only — no tunnel traffic.
- **telemt**: handshake-level by design (no headless MTProto client).

When any of these bites during development: per project policy, add the test in
the same PR that fixes the bug — failing on the unfixed tree first.
