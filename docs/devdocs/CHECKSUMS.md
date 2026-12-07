# Pinned checksums for downloaded build artifacts

Every release asset a Dockerfile downloads is checked against a sha256 pinned in
this repo, and every `git clone` of a tag is checked against a pinned commit.

## What happens when a check does not pass

A checksum problem never fails `moav build`, `moav start`, `moav apply` or an
install. It is contained to the one image:

| Case | What happens |
|---|---|
| **Mismatch with a pin** | Downloaded once more (a truncated or proxied body is not tampering). Still different: that one image is not built, with `MOAV-CHECKSUM-MISMATCH artifact=... version=... pins=... expected=... actual=...` and a one-line fix in the build log. `moav build` carries on with the rest and records the service in `.moav_build.blocked`. `moav start` leaves it out (and what depends on it) only if no earlier image exists; a running container keeps its previous image. `moav doctor checksums`, `moav doctor services`, `moav status` (`checksum_blocked` in `--json`) and `moav apply` (`[moav-apply] blocked=...`, `blocked` in `--status --json`) show it. Exit codes stay 0. The next successful build of that service clears it. |
| **No pin for the version** (an older or newer version in `.env`) | `MOAV-CHECKSUM-UNPINNED ...` and a warning, then the build continues with the file as downloaded. `moav build` lists such versions before it starts, and `moav doctor checksums` reports them as a warning. |
| **Download failed** | As before: the build step fails, except for the optional client tools and the Xray source fallback. |
| **Optional client tool mismatched** (Xray, wstunnel, TrustTunnel client, awg-tools, lantern-box in `Dockerfile.client`) | That tool is left out with a warning; the client image builds. |

The one exception is the **bootstrap** image: it makes the keys every service
needs, so a mismatch on its sing-box download stops `moav bootstrap`, with the
same `MOAV-CHECKSUM-MISMATCH` line.

`CI` is stricter than a server: `scripts/update-checksums.sh --check` (in
`tests/checksums-test.sh`) fails when a version in `.env.example` has no pin.

## Where the pins live

| What | File | Line format |
|---|---|---|
| Release assets (tarballs, zips, binaries) | `dockerfiles/checksums/<component>.sha256` | `<sha256>  <version>/<asset file name>` |
| Git tags built from source | `dockerfiles/checksums/<component>.commit` | `<commit>  <tag>` |

`dockerfiles/fetch-verified.sh` does the check. A Dockerfile bind-mounts it with
the pin file it needs for that one `RUN` (nothing is left in the image) and
calls it instead of `curl`/`wget`:

```dockerfile
RUN --mount=type=bind,source=dockerfiles/fetch-verified.sh,target=/pins/fetch-verified.sh \
    --mount=type=bind,source=dockerfiles/checksums/sing-box.sha256,target=/pins/sing-box.sha256 \
    sh /pins/fetch-verified.sh fetch /pins/sing-box.sha256 "${SINGBOX_VERSION}" \
        "https://github.com/SagerNet/sing-box/releases/download/v${SINGBOX_VERSION}/sing-box-${SINGBOX_VERSION}-linux-${TARGETARCH}.tar.gz" \
        sing-box.tar.gz && \
    tar -xzf sing-box.tar.gz
```

For a source build, clone as before and then check the commit:

```dockerfile
RUN --mount=type=bind,source=dockerfiles/fetch-verified.sh,target=/pins/fetch-verified.sh \
    --mount=type=bind,source=dockerfiles/checksums/dnstt.commit,target=/pins/dnstt.commit \
    git clone https://www.bamsoftware.com/git/dnstt.git . && \
    git checkout ${DNSTT_VERSION} && \
    sh /pins/fetch-verified.sh commit /pins/dnstt.commit "${DNSTT_VERSION}" .
```

Mount the one pin file, not the directory: a mount is part of the layer's cache
key, so mounting all of `dockerfiles/checksums/` would re-download every image
whenever any component is bumped. `RUN --mount` needs BuildKit, which the Go
builds already require.

Exit codes: `0` verified, or no pin (warned, file kept); `1` mismatch with the
pin (file removed); `2` usage; `4` the download itself failed. Only `4` may
trigger a source fallback (`Dockerfile.xray`); an optional tool may skip on `1`
or `4` (`Dockerfile.client`). A required download must let `1` fail its `RUN`:
that is what tells `moav build` to hold the image back.

## Bumping a version

1. Change the version in `.env.example`, `docker-compose.yml` and the Dockerfile
   `ARG` as usual (Renovate does this part).
2. Run `scripts/update-checksums.sh`. It downloads each asset for the versions in
   `.env.example`, hashes it, resolves each git tag, and appends the missing pins.
   A GitHub release asset is also compared with the sha256 GitHub recorded when
   it was uploaded (the release API's `digest`); a difference stops the script.
3. Review the new lines against the upstream release before committing: the
   GitHub release page shows a sha256 per asset, and several projects publish a
   checksum file (`sha256sums.txt`, `SHA256SUMS.txt`, `.dgst`, `.sha256`).
4. Commit the pin files with the bump.

Old lines can stay: they keep a server whose `.env` still names the previous
version verified. Remove them when that version should no longer be built.

### Renovate bumps

`.github/workflows/renovate-checksums.yml` runs on every Renovate PR (a
`renovate/*` branch of this repo, into `dev`). When a pin is missing it runs
step 2 and pushes the new lines to the Renovate branch as
`github-actions[bot]`, which `.github/renovate.json` lists in
`gitIgnoredAuthors` so Renovate keeps rebasing the branch. CI then runs again on
that commit. The reviewer still does step 3.

It needs a repository secret, **`CHECKSUMS_PUSH_TOKEN`**: a fine-grained
personal access token (or a GitHub App installation token) for
`MotherofallVPNs/MoaV` with **Contents: read and write**. `GITHUB_TOKEN` is not
enough: a commit pushed with it does not start CI. If the secret is missing, or
the push is refused, the job posts (and then keeps updating) one PR comment with
the commands to run by hand and the pins it computed:

```bash
git fetch origin <renovate-branch> && git switch <renovate-branch>
scripts/update-checksums.sh
git add dockerfiles/checksums && git commit -m "chore(deps): pin checksums for the bumped versions" && git push
```

A missing secret leaves the job green (the comment says what to do; the red
`tests/checksums-test.sh` in CI is the gate). A refused push, a failed download
or a hash that differs from GitHub's digest fails the job.

Other commands:

```bash
scripts/update-checksums.sh --check    # offline: every version in .env.example has its pins (CI runs this)
scripts/update-checksums.sh --verify   # re-download everything and compare with the pins
scripts/update-checksums.sh --check --env .env   # which versions in a server's .env have no pin
```

### Lantern (lantern-box)

`Dockerfile.lantern` downloads `lantern-box_<version>_linux_<arch>.tar.gz` from
the [getlantern/lantern-box](https://github.com/getlantern/lantern-box/releases)
release for `LANTERN_VERSION` and checks it against
`dockerfiles/checksums/lantern-box.sha256`, the same way as sing-box.
`Dockerfile.client` fetches the same asset against the same pins, as an optional
tool: `moav test` drives a user's `lantern.json` with it. The pin
file carries `linux_amd64` and `linux_arm64` for the images, and `darwin_amd64`
and `darwin_arm64` for `tests/lantern-infra-test.sh`,
`tests/lantern-provision-test.sh` and `tests/lantern-monitoring-test.sh`, which
run the real binary on a developer's machine.

To refresh it: change `LANTERN_VERSION` in `.env.example`, `docker-compose.yml`,
`Dockerfile.lantern` and `Dockerfile.client`, run `scripts/update-checksums.sh`, and compare the new
lines with the release's own `lantern-box_<version>_checksums.txt`. Then run
`bash tests/lantern-infra-test.sh`: it renders MoaV's server config and has the
new binary check it, which is what catches a release that renamed or dropped an
inbound option. `bash tests/lantern-monitoring-test.sh` does the same for the
monitoring path: it passes traffic over all five protocols and fails if the new
binary's Clash API no longer reports the inbound tags `lantern-exporter` maps. Upstream tags a release on almost every merge, so expect a bump
in most of Renovate's weekly runs.

## Adding a download

Add a line to the `manifest` in `scripts/update-checksums.sh` (`file` or `git`,
component, version variable, URL with `{v}` for the version), run the script,
and use `fetch-verified.sh` in the Dockerfile. `tests/checksums-test.sh` fails
on a `curl`/`wget`/`ADD` download or a `git clone` that skips it.

## Running a version that is not pinned

It builds, unverified, with a warning. To have it verified, add its line to the
pin file by hand: download the asset, check it against the upstream release, and
append `<sha256>  <version>/<asset>`. The `actual=` field of the
`MOAV-CHECKSUM-UNPINNED` line is the hash of what was downloaded.

## Not covered here

- **Slipstream** (`Dockerfile.slipstream`, `Dockerfile.client`) pins its frozen
  release inline.
- **Snowflake** takes its binary from the upstream image
  `thetorproject/snowflake-proxy:v<version>`, which is pulled by tag.
- Package managers (`apt`, `apk`, `pip`, Go modules) and base images by tag.
  Snowflake, the base images and the pip installs are tracked on the MoaV v2
  board as one follow-up.
- Data fetched at run time: the db-ip GeoIP database and Tor's geoip files.
