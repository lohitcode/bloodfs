# Versioning and Compatibility Policy

This document defines what BloodFS promises across releases, which version numbers
mean what, and how changes are classified. It is normative for maintainers and users.

## The promise

> A user who upgrades from any released BloodFS version to a later released version
> keeps the same wire API on port 9000 (the documented operations in
> [COMPATIBILITY.md](COMPATIBILITY.md)), the same CLI commands, flags, and exit codes,
> the same environment variables and defaults, the same Docker usage, and the same
> data directory. Existing data stays readable and writable. No manual migration is
> required beyond replacing the binary or image; any future format migration is
> automatic (with a backup) or refuses safely.

This is deliberately stronger than SemVer requires for `0.x`. During `0.x`, SemVer's
freedom applies to **Blood's** APIs and BloodFS internals, never to the BloodFS public
contract.

## Version axes

| Axis | Values | Bumped when | Visible in |
|---|---|---|---|
| Product version | SemVer `MAJOR.MINOR.PATCH` (+ prerelease) | Any release | `bloodfs version`, git tag `v0.1.0`, image tags, `CHANGELOG.md` |
| Compatibility line | `0.<MINOR>` in 0.x (e.g. `0.1`) | Every minor | Image tag `0.1`, docs |
| Data format | integer `formatVersion`, forward-only; currently `1` | Only when an older release can no longer safely open a directory written by the new one | `format.json`, image labels |
| Blood toolchain | `X.Y.Z`, pinned in `workspace.blood` and `package.lock`; currently `0.0.24` | When a release adopts a different pinned compiler | `bloodfs version`, `CHANGELOG.md`, `workspace.blood` |
| JSON schemas | `bloodfs.<name>/v1` where `--json` output is specified | Only at a product major | `--json` documents, `bloodfs contract --json` |

Rules:

- **Blood's version never orders BloodFS releases.** Blood `0.0.25` can back BloodFS
  `0.2.0`; two BloodFS releases can share a Blood version. Image tag `blood-<ver>`
  (convenience, added at release time) is not an ordering guarantee.
- **Data format moves only forward, and only in a minor.** Patch releases never change
  `formatVersion`. Downgrades across a format bump are refused with exit code `3`
  and zero writes.

## What counts as breaking

A change is breaking if an existing user's setup, script, or data would need
modification. Examples: removing or renaming a CLI command, flag, env var, exit code
meaning, operation, documented header/error code, or profile; changing a default
(port, host, credentials, region, data dir, log format) or Docker entrypoint, volume,
user, or image behavior; any change that turns a previously accepted SigV4 input into
an error; narrowing a documented limit; or changing stored semantics.

A fix that makes BloodFS match the documented S3/R2 behavior is a **parity fix** (a
patch release), even if a test relied on the old deviation.

Additive changes are not breaking: new optional flags, operations, profiles, env vars,
JSON fields, log events, or relaxed limits. Consumers of JSON must ignore unknown
fields; producers must never reuse or repurpose a field or exit code.

## Contract surfaces

Stable across 0.x (changes only at a major, and removals only after the deprecation
window):

- **Wire API on port 9000:** documented operations, status/error codes, XML shapes,
  required headers, SigV4 and presigned-URL acceptance, limits, `s3`/`r2` profile
  behavior, and the rule that 9000 serves only the S3/R2 API.
- **CLI:** command names (`serve`, `version`, `doctor`, `contract`, `migrate`, `help`),
  flags, stdout/stderr contract, and `--json` output shapes.
- **Exit codes** (reserved forever): `0` ok, `1` failed, `2` usage/config, `3` data
  too new, `4` data locked, `5` migration blocked.
- **Environment variables and defaults** listed in the README.
- **Ports:** 9000 API (forever); 9001 optional web console (on by default; disabled by
  `--no-ui` or `BLOODFS_UI=off`, which guarantee nothing listens there).
- **Container:** image `ghcr.io/lohitcode/bloodfs`, tag scheme, `serve` entrypoint,
  `/data` volume, image env defaults (`BLOODFS_HOST=0.0.0.0`, `BLOODFS_DATA_DIR=/data`,
  `BLOODFS_PORT=9000`), non-root user, glibc runtime, OCI labels.
- **Data format:** `format.json`, forward migration, downgrade refusal, payload bytes
  as raw files.
- **Human-readable text** (CLI prose, log wording, help text) is **not** contract.

## Tags, images, and channels

| Kind | Scheme | Notes |
|---|---|---|
| Git tag | `vX.Y.Z` (annotated; `vX.Y.Z-rc.N` for prereleases) | Must match the version reported by `bloodfs version` |
| Image immutable | `X.Y.Z` and `X.Y.Z-rc.N` | Multi-arch `linux/amd64`, `linux/arm64`; pin by tag or digest |
| Image moving line | `X.Y` (e.g. `0.1`) | Newest stable patch of that minor; never crosses lines |
| Image moving stable | `latest` | Newest stable release; never a prerelease |
| Image dev/nightly | `dev`, `nightly` | Built from `main`; no contract; not for durable data |
| Blood convenience | `blood-0.0.24` | Moving tag: newest stable BloodFS built with that Blood version; not reproducible |

In 0.1.0 the published artifacts are the git tag `v0.1.0`, the GitHub release, and
GHCR images tagged `0.1.0`, `0.1`, `latest`, `blood-0.0.24`, plus `:dev` from `main`.

Channels:

- **stable** — releases; full contract applies.
- **rc** (planned for future minors) — `X.Y.Z-rc.N`; may introduce the next
  `formatVersion`, still with backup-before-migrate.
- **dev / nightly** — built from `main`; may be mid-feature; no contract.

**Support window:** fixes land on the latest stable line (and, once multiple lines
exist, the immediately previous line) for at least 6 months after the newer line's
release. Older lines receive no fixes but keep the forward-upgrade guarantee. Because
each line pins one Blood version, a Blood security fix reaches BloodFS through the
minor that adopts it.

## What bumps what

| Change | Product version | Data format |
|---|---|---|
| Parity fix, bug fix, docs, internal refactor | patch | — |
| New operation, profile-listed feature, relaxed limit, broader SigV4 acceptance | minor | — |
| New CLI command/flag, env var, JSON field, log event, profile | minor | — |
| New Blood toolchain adoption | minor (patch only for an urgent security fix without contract or format changes) | — or +1 |
| Index/layout change or stored-metadata semantic change | minor | **+1** |
| Deprecation announcement | minor | — |
| Removal of a deprecated surface | major only (earliest `1.0.0`) | maybe +1 |
| Change to a default, exit code, or Docker contract | major only | — |

## Relationship to Blood

- Each BloodFS release pins exactly one Blood toolchain in `workspace.blood` and a
  committed `package.lock`. CI verifies `blood --version` equals the pin before
  building. No floating toolchains in releases.
- The first BloodFS **minor** after a Blood stable release adopts that toolchain
  (target: within 10 business days). Old BloodFS lines are never re-based.
- Blood upgrades are absorbed in `platform/` (the adapter layer); changes outside it
  are tracked as "ripple" in [UPGRADING.md](UPGRADING.md) Part B.
- If a Blood change regresses BloodFS behavior, BloodFS fixes its adapter or stays on
  the old pin; user-visible contract behavior does not change.

## Deprecation policy

- In 0.x **nothing is removed**, and no stable default or exit code changes. The
  earliest removal point is `1.0.0`.
- Deprecations are announced in a minor release: the old surface keeps working
  identically, the new surface ships alongside it, `CHANGELOG.md` lists it under
  `Deprecated`, and `bloodfs doctor` warns when it is used (`--strict` fails).
- Removal requires the later of the next major release and two minor releases plus
  12 months after the deprecation announcement.

## Current compatibility table

| BloodFS | Compatibility line | Blood toolchain | Data format | Contract |
|---|---|---|---|---|
| 0.1.0 | 0.1 | 0.0.24 | 1 | initial (0.1) |
