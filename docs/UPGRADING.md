# Upgrading BloodFS

This document has two audiences: **Part A** for users upgrading a BloodFS binary or
container, and **Part B** for maintainers adopting a new Blood toolchain or authoring
data-format migrations.

The short version: **upgrades are forward-only and safe.** Replace the binary or
image, keep the same data directory, and start it again. If a future release needs a
newer data format, `serve` migrates automatically after taking a backup. Newer data
opened by an older binary is refused with exit code `3` and **zero writes**.

## Part A — Users

### Upgrade checklist

1. **Read the release notes.** [CHANGELOG.md](../CHANGELOG.md) lists added/fixed
   behavior and an **Upgrade notes** block with the Blood toolchain, data format, and
   contract-change status. In-container docs are available at
   `/usr/share/bloodfs/` (for images that ship them) and from the GitHub release.
2. **Stop the server** (or let the container restart), and note the current version:
   `bloodfs version` (or `docker run --rm ghcr.io/lohitcode/bloodfs:0.1 version`).
3. **Optional preflight:** `bloodfs doctor` reports data-directory state, migration
   needs, ports, and configuration warnings without changing anything.
4. **Replace the binary or image**, keeping the same data directory or volume.
5. **Start as usual.** Nothing else is required.

### Binary / source upgrade

```sh
bloodfs doctor                 # read-only preflight
bloodfs version                # current binary + data-dir state
# replace the binary with the new release, then:
bloodfs serve
```

`serve` is the default command, so `bloodfs` with no arguments starts the server.

### Docker and Docker Compose upgrade

`docker-compose.yml` pins the moving minor tag `ghcr.io/lohitcode/bloodfs:0.1` and a
named volume `bloodfs-data` mounted at `/data`.

```sh
# same line (0.1.x -> 0.1.y): pull and recreate
docker compose pull && docker compose up -d
docker compose logs -f bloodfs
```

For a new minor line, edit the image tag (for example `0.1` → `0.2`) and run the same
two commands. To pin exactly, use `X.Y.Z` or an image digest.

### Upgrading from 0.1.0

0.1.0 is the first release and writes **data format 1**. There is no older data format
and no migration to run. `bloodfs migrate --check` reports up to date; `bloodfs
migrate` is a no-op. Existing data directories are kept as-is.

### Automatic migration and backups

- Auto-migration is **on by default** for `serve`. If the data directory's
  `formatVersion` is older than the binary supports, `serve` will migrate it before
  accepting requests, taking a backup first. *(The backup/staged-migration machinery
  will ship with the first format bump; 0.1.0 has no older format to migrate.)*
- Disable auto-migration with `--no-migrate` or `BLOODFS_AUTO_MIGRATE=0`. In that
  case `serve` exits with code `5` and instructions instead of touching the data.
- Offline control: `bloodfs migrate --check` reports whether a migration is needed
  (exit `0` up to date, `1` migration required) without writing; `bloodfs migrate`
  applies it. `migrate` refuses to run while a server holds the data directory lock
  (exit `4`).
- Even though 0.1.0 has no migration, **make a copy of the data directory before any
  upgrade** if the data matters to you; it is your rollback point.

### Exit codes

| Code | Meaning | What to do |
|---|---|---|
| `0` | OK | — |
| `1` | Failed / negative answer | Read the error; check `doctor` |
| `2` | Usage or configuration error | Fix flags, environment, or invalid values |
| `3` | **Data too new** — the data directory was written by a newer BloodFS | Upgrade forward; or restore a backup with the older binary. Zero writes were made |
| `4` | **Data locked** — another `serve` or `migrate` holds the lock | Stop the other process (a second server on the same data dir is not supported) |
| `5` | **Migration blocked** — migration needed but disabled (`--no-migrate`), failed, or the path is not a BloodFS data directory | Re-run without `--no-migrate`, or point `--data-dir` at the right directory |

A process started with the default credentials on a non-loopback host still runs (the
container does this intentionally), but `doctor` and startup warnings flag it. See
[SECURITY.md](../SECURITY.md).

### Downgrades and rollback

BloodFS data is **forward-only**:

- An older binary that does not support the data directory's `formatVersion` exits
  with code `3` and writes nothing — no lock changes, no cleanup, no state file.
- On Docker, changing the tag back after a format bump starts a restart loop whose
  logs contain the exit-3 explanation. Restarting is harmless; the data stays intact.
  Recovery is either **upgrade forward again** or **restore a backup** taken before
  the upgrade.
- Rolling back by restoring a pre-upgrade copy only works safely if the newer server
  has not written data you need; writes made under the new format are lost. Prefer
  upgrading forward.
- Switching profiles (`s3` ↔ `r2`) is not a data migration: existing data is served
  under either profile. Policy differences (for example, region defaults and metadata
  limits) apply to new requests only.

### Frequently asked questions

**Where is my data?** In `BLOODFS_DATA_DIR` (default `~/.local/share/bloodfs`, image
`/data`). Never edit it by hand; `format.json`, `index.json`, `objects/`, and
`uploads/` are internal.

**How do I start fresh?** Stop the server, move the data directory aside (or point
`--data-dir` at a new path), and start again. `--data-dir memory` gives an ephemeral
server that stores nothing on disk.

**Does `doctor` change anything?** No. `doctor`, `version`, and `contract` are
read-only and safe while the server runs.

**The port is already in use.** Another BloodFS server or process owns port 9000;
pick `--port` or stop the other process.

## Part B — Maintainers

> **Whenever a new version of Blood is released:** add a row to the *Blood release watch*
> table in [`ROADMAP.md`](../ROADMAP.md) and upgrade BloodFS to the latest stable Blood in
> the next BloodFS minor, keeping the public contract unchanged. The checklist below and
> the one in `ROADMAP.md` are the same runbook.

### Blood toolchain upgrade runbook

BloodFS pins one Blood toolchain in `workspace.blood` (`toolchain: "0.0.24"`) and
commits `package.lock`. Upgrades should touch `platform/`, the root manifests, and
`package.lock`; errors elsewhere are "ripple" and should be fixed by restoring the
adapter boundary, not by editing domain/wire code.

1. Install and verify the new toolchain:
   ```sh
   blood toolchain install X.Y.Z
   blood --version            # must report X.Y.Z
   ```
   Edit `toolchain: "X.Y.Z"` in `workspace.blood` (no leading `v`). A manifest pin
   older than the compiler's minimum checkout pin fails closed; raise the pin in the
   same change.
2. Read the upstream upgrade notes:
   `~/.blood/toolchains/vX.Y.Z/share/migrations/UPGRADE.md` and `api-diff.txt`
   (also `blood guide upgrading`). Note renames, moved packages, new grants, and
   removed APIs.
3. Update locked packages: `blood pkg update && blood pkg fetch` (moves `.Blood`
   dependencies to the new tag; edit `deps`/grants in `platform/package.blood` and
   `workspace.blood` if packages moved or split).
4. Apply bundled rewrites from a clean git tree:
   `blood rewrite --to X.Y.Z --apply` (preview first without `--apply`). Commit the
   mechanical changes. Migrations do not edit `package.blood` dependencies.
5. Fix compilation adapter-first: `blood check platform/` (expected breakage), then
   `blood check` for the workspace. Any error outside `platform/` is ripple.
6. Finish the local gates:
   ```sh
   blood lint --fix
   blood check
   blood test
   BLOOD_CPU=generic blood build bloodfs.main -o bloodfs
   ```
7. Run contract and upgrade tests (when present under `tests/contract/` and
   `tests/upgrade/`) against the previous stable build and the candidate. The expected
   behavior diff is **empty**; if the new toolchain changes observable behavior (header
   casing, JSON number formatting, date formatting), fix the adapter, not the test.
8. Review licensing: diff Blood's `THIRD-PARTY-NOTICES.md` and `UNICODE-LICENSE.txt`
   at the new tag against the previous pin; update `THIRD-PARTY-NOTICES.md` and
   `scripts/license-allowlist.toml` if components changed. Run
   `scripts/gen-notices.sh --check`.
9. Update `CHANGELOG.md` (Blood toolchain line), this document's ripple table, and the
   toolchain pin in `.github/workflows/*` (CI and Dockerfile `ARG BLOOD_VERSION`),
   then open the PR with the ripple report:
   `blood: OLD → NEW`, platform files changed, files changed outside `platform/`.

`blood-canary.yml` runs this flow weekly and on `repository_dispatch` for new Blood
releases, reporting breakage before adoption is required. The goal is **zero ripple**
for typical Blood bumps.

### Ripple log

Maintainers update this table on every Blood adoption (replace the placeholder row
values when a bump lands).

| BloodFS | Blood | Date | Platform files changed | Ripple outside `platform/` | Notes |
|---|---|---|---|---|---|
| 0.1.0 | 0.0.24 | 2026-12-27 | initial | — | Initial release on Blood 0.0.24 |

### Data-format migration checklist (future bumps)

When a release must change `formatVersion` (index/layout/semantic change), all of the
following are required before release:

- [ ] Bump the format constant in code and document the new `formatVersion` in
      `CHANGELOG.md`; bumps happen only in minors (or prereleases), never patches.
- [ ] Numbered, idempotent steps (`N → N+1`) with stable step IDs; a binary chains
      steps from any older format to its maximum under one lock.
- [ ] Never mutate the old format in place: build the new tree in a new location,
      take a backup first, then commit by atomically replacing `format.json`
      (tmp → fsync → rename → directory fsync).
- [ ] Recover cleanly from a crash at every step; document the journal/recovery
      behavior and test with injected failures.
- [ ] Refuse downgrades with exit `3` and zero writes; keep `--no-migrate` /
      `BLOODFS_AUTO_MIGRATE=0` exiting `5`.
- [ ] Add upgrade tests covering every supported prior format, idempotent re-run,
      concurrent start (exit `4`), and downgrade refusal; keep fixtures deterministic.
- [ ] Update `docs/UPGRADING.md` (backup location, rollback limits), `README.md`, and
      the agent skill (`skills/bloodfs/references/upgrading.md`).
- [ ] Add the release to the compatibility table in `docs/VERSIONING.md` and to
      `CHANGELOG.md` with backup/rollback notes.

### Release checklist

See [RELEASE.md](RELEASE.md) for the tag, image, changelog, and signing/attestation
checklist.
