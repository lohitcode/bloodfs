# BloodFS Upgrading (Agent Guide)

Full documentation: `docs/UPGRADING.md` (Part A users, Part B maintainers) and
`docs/VERSIONING.md`. This file is the short, safe procedure for agents.

## Promise

Within 0.x, BloodFS keeps the same port 9000 wire API, CLI commands/flags/exit codes,
env vars and defaults, Docker usage, and data directory across releases. Upgrading =
replace the binary or image and restart. Data is **forward-only**: newer data is never
opened by older binaries (exit `3`, zero writes).

## Inspect before touching anything (read-only)

```sh
bloodfs version --json       # version, blood, dataFormatMin/Max, dataDirState
bloodfs doctor --json        # ok, summary, checks[] with status/fix
bloodfs contract --json      # capabilities if you need operation support
```

Decide from `dataDirState` (observed values in 0.1.0; ignore unknown future values):

| State | Meaning | Action |
|---|---|---|
| `not-initialized` | Fresh data dir (no `format.json` yet) | Start `serve`; it initializes format 1 |
| `ok` | Format matches binary | Start `serve` |
| `too-new` | Data written by a newer BloodFS | **Do not start or migrate.** Upgrade BloodFS forward; or restore a backup with the old binary |
| `memory` | Ephemeral `--data-dir memory` | Nothing persists |

If a data directory has a `format.json` older than the binary, `serve` will
auto-migrate it with a backup; with `--no-migrate` / `BLOODFS_AUTO_MIGRATE=0` it exits
`5`. A non-empty directory that is not a BloodFS data directory must not be
initialized or deleted — pick the correct `--data-dir`.

## Upgrade procedure

1. Read `CHANGELOG.md` for the target version: Added/Fixed and the **Upgrade notes**
   block (Blood toolchain, data format, contract changes).
2. Stop the server (or container).
3. Optional: copy the data directory as a manual rollback point.
4. Replace the binary or pull the new image (same data dir/volume).
5. Run `bloodfs doctor --json` (preflight), then start `bloodfs serve`.
6. On a format bump, `serve` migrates automatically after a backup (future releases;
   0.1.0 writes format 1 only, nothing to migrate). With `--no-migrate` or
   `BLOODFS_AUTO_MIGRATE=0`, `serve` exits `5` instead of touching data.
7. Verify with `bloodfs version --json` (`dataDirState` should be `ok`) and a
   simple S3 call (`aws --endpoint-url http://127.0.0.1:9000 s3 ls`).

### Docker / Compose

```sh
docker compose pull && docker compose up -d
docker compose logs -f bloodfs
# quick check: a connection (403 S3 XML) means the API is up
```

Compose uses `ghcr.io/lohitcode/bloodfs:0.1` (moving patch tag) with volume
`bloodfs-data:/data`. For a new minor line, change the tag (e.g. `0.2`) and repeat.

## Rules for agents

- **Never edit data-directory files by hand** (`format.json`, `index.json`, `index.wal`,
  `objects/`, `uploads/`). Only S3 operations and `bloodfs migrate` may change them.
- **Never run `migrate` while a server is running.** It exits `4` (data locked); stop
  the server first. One server per data directory.
- **Never downgrade** when `dataDirState` is `too-new` or `serve` exits `3`.
  Zero writes occurred; upgrade forward or restore a backup with the old binary.
- **Do not work around exit `5`** by deleting or rewriting `format.json`. Fix the
  `--data-dir` path, remove `--no-migrate`, or run `migrate`.
- **Keep a backup** before any upgrade that might migrate (copy the data dir while
  the server is stopped).
- **Switching profiles** (`s3` ↔ `r2`) is safe: existing data is served under either
  profile; policy differences apply to new requests.

## Exit codes you may encounter

| Code | Meaning | Agent action |
|---|---|---|
| `0` | OK | Continue |
| `1` | Failed / negative answer | Inspect stderr and `doctor --json`; `migrate --check` exit 1 means migration required |
| `2` | Usage/config error | Fix flags/env; do not retry unchanged |
| `3` | Data too new | Upgrade forward; never force |
| `4` | Data locked | Stop the other process; retry once it is gone |
| `5` | Migration blocked / not a data dir | Re-run without `--no-migrate` or fix `--data-dir` |

## Rollback

Forward-only by design. Restoring a pre-upgrade copy only works if the newer server
has not written data you need; writes under the new format are lost. Prefer upgrading
forward and reporting the problem.
