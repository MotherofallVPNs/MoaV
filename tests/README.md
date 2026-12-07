# MoaV tests

MoaV's test scripts. Three layers, cheapest first:

| File | Layer | Needs | Run by |
|---|---|---|---|
| `singbox-links-test.sh` | **Unit** — golden test for the sing-box share-link builders (pure string functions in `scripts/lib/sing-box.sh`) | nothing (no Docker, no server) | `ci.yml`, locally |
| `cli-json-test.sh` | **Unit** — every `--json` shape (`status`, `doctor`, `user list|add|remove`): valid JSON, stdout-only, no secret substrings; real dispatcher, fake `docker` + provisioning scripts | bash 4+, jq, python3 | `ci.yml`, locally |
| `install-noninteractive-test.sh` | **Unit** — `install.sh` answers/env mode: fail-closed validation, `0600` answers file, no argv password, `.env` rendering | nothing | `ci.yml`, locally |
| `checksums-test.sh` | **Unit** — every version in `.env.example` has a pinned SHA256 (or commit) in `dockerfiles/checksums/`, no Dockerfile downloads or clones around `fetch-verified.sh`, and the helper fails on a mismatch (after one re-download), warns and continues on a missing pin, and fails on a moved tag | nothing (offline) | `ci.yml`, locally |
| `checksum-softfail-test.sh` | **Unit** — a checksum mismatch holds back only its image (`moav build` exit 0, recorded, left out of `moav start` with its dependents unless an earlier image exists, shown by `moav doctor checksums` and `status --json`); unpinned `.env` versions warn; client optional tools skip; monitoring `TARGETARCH`; MasterDNS repo pin; `moav update` monitoring-version sync | nothing (offline, stubs) | `ci.yml`, locally (the `.env` rewrite needs GNU `sed`) |
| `trusttunnel-interop-test.sh` | **Interop** — builds `Dockerfile.trusttunnel` at the pinned version, validates the rendered templates with the endpoint's own parser, then drives it with the pinned official client over HTTP/2 and HTTP/3 (each with the other transport firewalled off). Also checks `EGRESS_ISOLATION` through the endpoint: with it on, a private Docker address and targets on DappNode's `172.33.0.0/16` and `10.20.0.0/24` are refused; with it off, all three are reached | Docker + `/dev/net/tun` (static checks run without) | `ci.yml`, locally |
| `cli-smoke-test.sh` | **CLI smoke** — every `moav` command against a live stack (help/status/users/doctor/cert/export→import/user add+revoke/admin password/…), each hang-guarded | a running MoaV stack | `e2e.yml`, locally |
| `client-test.sh` | **Protocol e2e** — real connectivity per protocol, checking the exit IP (Lantern: each of its five protocols, then the urltest group and its failover). Runs **inside the `moav-client` container** (copied to `/app/` by `dockerfiles/Dockerfile.client`); invoked via `moav test <user>` | a live MoaV server + the client image | `e2e.yml` (`moav test`), locally |

Go unit tests live next to their package by Go convention (e.g. `dns-router/main_test.go`), not here.

## Running

```bash
# Unit (fast, no dependencies)
bash tests/singbox-links-test.sh

# CLI smoke — needs the stack up
./moav.sh start all && bash tests/cli-smoke-test.sh

# Protocol e2e — needs a live server + a provisioned user
./moav.sh user add e2e-test
./moav.sh test e2e-test --json     # runs client-test.sh inside the client container
```

The full end-to-end suite (build → bootstrap → start → provision → protocol matrix + CLI
smoke, on a self-hosted runner) is `.github/workflows/e2e.yml`. Setup + run modes
(domainless / domain / full) and result interpretation: [`docs/devdocs/E2E-TESTING.md`](../docs/devdocs/E2E-TESTING.md).
Agents: see the `moav-e2e` skill (`.claude/skills/moav-e2e/`).
