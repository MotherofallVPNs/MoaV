# Pinned checksums for downloaded build artifacts

Every release asset a Dockerfile downloads is checked against a sha256 pinned in
this repo, and every `git clone` of a tag is checked against a pinned commit. A
mismatch fails the build. A version with no pin also fails the build: nothing is
installed unverified.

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

Exit codes: `0` verified, `1` no pin or mismatch, `4` the download itself failed.
Only `4` may be treated as "optional tool unavailable" or trigger a source
fallback (see `Dockerfile.client` and `Dockerfile.xray`).

## Bumping a version

1. Change the version in `.env.example`, `docker-compose.yml` and the Dockerfile
   `ARG` as usual (Renovate does this part).
2. Run `scripts/update-checksums.sh`. It downloads each asset for the versions in
   `.env.example`, hashes it, resolves each git tag, and appends the missing pins.
3. Review the new lines against the upstream release before committing: the
   GitHub release page shows a sha256 per asset, and several projects publish a
   checksum file (`sha256sums.txt`, `.dgst`, `.sha256`).
4. Commit the pin files with the bump.

A Renovate PR bumps versions only, so `tests/checksums-test.sh` fails on it until
step 2 is run on that branch. That is on purpose.

Old lines can stay: they keep a server whose `.env` still names the previous
version building. Remove them when that version should no longer be built.

Other commands:

```bash
scripts/update-checksums.sh --check    # offline: every version in .env.example has its pins (CI runs this)
scripts/update-checksums.sh --verify   # re-download everything and compare with the pins
```

## Adding a download

Add a line to the `manifest` in `scripts/update-checksums.sh` (`file` or `git`,
component, version variable, URL with `{v}` for the version), run the script,
and use `fetch-verified.sh` in the Dockerfile. `tests/checksums-test.sh` fails
on a `curl`/`wget`/`ADD` download or a `git clone` that skips it.

## Running a version that is not pinned

Add its line to the pin file by hand: download the asset, check it against the
upstream release, and append `<sha256>  <version>/<asset>`.

## Not covered here

- **Slipstream** (`Dockerfile.slipstream`, `Dockerfile.client`) pins its frozen
  release inline, and **MasterDNS** checks the `SHA256SUMS.txt` published with
  each release.
- **Snowflake** takes its binary from the upstream image
  `thetorproject/snowflake-proxy:v<version>`, which is pulled by tag.
- Package managers (`apt`, `apk`, `pip`, Go modules) and base images.
- Data fetched at run time: the db-ip GeoIP database and Tor's geoip files.
