# Release Process

This document is the maintainer checklist for cutting a BloodFS release. For user
upgrade behavior see [UPGRADING.md](UPGRADING.md); for versioning rules see
[VERSIONING.md](VERSIONING.md).

## Version sources

A release version appears in exactly these places and must agree:

| Place | Value for 0.1.0 |
|---|---|
| `core/version.blood` → `BUILD_VERSION` | `0.1.0` |
| `app/package.blood` → `version` | `0.1.0` |
| Git tag (annotated) | `v0.1.0` |
| `CHANGELOG.md` heading | `## [0.1.0] - 2026-12-27` |
| `Dockerfile` OCI label `org.opencontainers.image.version` | `0.1.0` |
| Image tags | `0.1.0`, `0.1`, `latest`, `blood-0.0.24` |

The Blood toolchain pin lives in `workspace.blood` (`toolchain: "0.0.24"`) and is
mirrored in `package.lock`, `Dockerfile` (`ARG BLOOD_VERSION=0.0.24`), and the CI
workflows. `release.yml` fails if the tag does not equal `BUILD_VERSION`.

## Pre-release checklist

- [ ] Version bumped in `core/version.blood`, `app/package.blood`, and the
      `Dockerfile` label; `CHANGELOG.md` has a dated section with **Upgrade notes**
      (Blood toolchain, data format, contract changes).
- [ ] `workspace.blood` pins the intended Blood version; `package.lock` is current
      (`blood pkg lock --frozen` / `blood pkg fetch` clean).
- [ ] `blood check`, `blood lint`, and `blood test` pass; contract tests under
      `tests/contract/` pass (when present).
- [ ] If `formatVersion` changed: migration tests, upgrade tests, backup/rollback
      docs, and the migration checklist in [UPGRADING.md](UPGRADING.md) are complete.
- [ ] `scripts/gen-notices.sh --check` and `scripts/check-spdx.sh` pass.
- [ ] If the Blood pin changed: Blood's `THIRD-PARTY-NOTICES.md` and
      `UNICODE-LICENSE.txt` were diffed against the previous pin and
      `THIRD-PARTY-NOTICES.md` updated.
- [ ] No new `ffi`/native dependencies without an allowlist entry and notices.
- [ ] `docker build -t bloodfs:dev .` succeeds and `docker run --rm bloodfs:dev
      version` reports the release version.
- [ ] Docs updated for any user-visible change: `README.md`,
      `docs/COMPATIBILITY.md`, `docs/UPGRADING.md`, `skills/bloodfs/`.
- [ ] `SECURITY.md` "Supported versions" lists the new line.
- [ ] `TRADEMARK.md` / disclaimers still current; no third-party logos added.

## Cutting the release

1. Merge the version-bump and changelog PR to `main`; wait for CI to pass.
2. Tag the commit and push the tag:
   ```sh
   git tag -a v0.1.0 -m "BloodFS 0.1.0"
   git push origin v0.1.0
   ```
3. `.github/workflows/release.yml` triggers on `v*` tags:
   - **Verify job:** checks tag == `BUILD_VERSION`, installs pinned Blood `0.0.24`
     with `.github/workflows/ci.yml`'s installer step, runs `blood check`,
     `blood lint`, `blood test`, builds the binary (`BLOOD_CPU=generic`), runs
     contract tests when present, and produces `dist/bloodfs` + `SHA256SUMS.txt`.
   - **Image job:** builds and pushes the multi-arch image
     (`linux/amd64,linux/arm64`) and tags it `X.Y.Z`, `X.Y`, `latest`, and
     `blood-<blood-version>` (e.g. `blood-0.0.24`). `latest` never points at a
     prerelease. No `0` mega-tag.
   - **GitHub Release job:** extracts the `## [X.Y.Z]` section from `CHANGELOG.md`,
     creates the release with notes and assets (binary, checksums, license files).
4. Watch the workflow to completion; verify the release page, image tags, and
   checksums.

Published tags, image digests, and release assets are **immutable**. Fixes ship as a
new patch release. GitHub release notes may only receive errata (never silently
rewritten).

## Image tags

| Tag | Meaning | When pushed |
|---|---|---|
| `X.Y.Z` | Immutable release | `release.yml` on tag |
| `X.Y` | Newest patch of the line | `release.yml` on tag |
| `latest` | Newest stable release | `release.yml` on tag (final releases) |
| `blood-<ver>` | Newest stable built with that Blood toolchain | `release.yml` on tag |
| `dev` | Built from `main` | `docker.yml` on `main` |
| `nightly` (planned) | Scheduled build from `main` | Planned; never moves `latest` |

`docker-compose.yml` uses the moving minor tag (`0.1`); pin `X.Y.Z` or a digest for
reproducibility.

## OCI labels

Images carry these labels (set in `Dockerfile` and `docker.yml` metadata):

- `org.opencontainers.image.title="BloodFS"`
- `org.opencontainers.image.description` — S3/R2-compatible emulator for local dev and CI, written in Blood
- `org.opencontainers.image.licenses="Apache-2.0"`
- `org.opencontainers.image.source="https://github.com/lohitcode/bloodfs"`
- `org.opencontainers.image.version`, `.revision`, `.created`
- `org.opencontainers.image.vendor="BloodFS contributors"`, `.authors="BloodFS contributors"`
- `org.opencontainers.image.documentation`, `.url`

Images also include `LICENSE`, `NOTICE`, `THIRD-PARTY-NOTICES.md`, and
`UNICODE-LICENSE.txt` under `/licenses/`, and the agent skill under
`/usr/share/bloodfs/skill/`.

## SBOM, provenance, and signing

Current workflow behavior:

- `docker.yml` / `release.yml` request BuildKit SBOM and provenance attestations
  (`sbom: true`, `provenance: mode=max`) and attach them to the image in GHCR.
- `release.yml` publishes `SHA256SUMS.txt` with the GitHub release assets.

Required before public GA / 1.0 (placeholders are commented in
`.github/workflows/release.yml` where these steps belong):

- [ ] **SBOM:** generate CycloneDX (and optionally SPDX) JSON per artifact —
  binaries, source archive, and each image platform — and attach to the GitHub
  release and as an OCI referrer. Record Blood-inherited components from
  `THIRD-PARTY-NOTICES.md`.
- [ ] **Provenance:** GitHub OIDC build-provenance attestations for binaries and
  images (`permissions: id-token: write`, `attestations: write`).
- [ ] **Signing:** keyless Sigstore/cosign signatures for images (published to the
  registry and transparency log) and for `SHA256SUMS.txt`; document verification
  steps in the release notes.
- [ ] **Pinning:** pin third-party GitHub Actions by commit SHA.
- [ ] Verify the license allowlist against the SBOM (`scripts/license-allowlist.toml`)
  and confirm no new `ffi`/native dependencies.

## Upgrade notes requirements

Every release's `CHANGELOG.md` section must contain an **Upgrade notes** block with:

- **Blood toolchain:** the pinned version (e.g. `0.0.24`), and whether it changed.
- **Data format:** the `formatVersion` written, and whether a migration exists. If a
  new format is introduced, document the backup path, migration step IDs, automatic
  migration behavior, and rollback limits (see `UPGRADING.md`).
- **Contract changes:** `none` for additive/fix releases, or a reference to the
  approved contract-change record when a change was approved.

`release.yml` uses the changelog section as the GitHub release body; a missing
section fails the release job.

## Post-release verification

- `docker run --rm ghcr.io/lohitcode/bloodfs:X.Y.Z version` matches the tag.
- Image labels (`docker inspect`) match `.version` and `org.opencontainers.image.source`.
- `docker run --rm ghcr.io/lohitcode/bloodfs:X.Y.Z help` lists the expected commands.
- `sha256sum -c SHA256SUMS.txt` passes for downloaded assets.
- A fresh volume starts and serves `http://127.0.0.1:9000` (Docker quickstart from
  the README), and upgrading a volume from the previous minor works per
  `UPGRADING.md`.
