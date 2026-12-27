# BloodFS Roadmap & Blood Release Watch

This file is the maintainers' tracker for **Blood releases** and the **BloodFS release train**. It is the
first place to edit whenever a new Blood version ships.

> **Standing note — whenever a new version of Blood is released:**
> add a row to the [Blood release watch](#blood-release-watch) table below, then upgrade BloodFS to the
> **latest stable Blood release** (Blood has no separate LTS line before 1.0; "LTS" here means the newest
> tagged stable toolchain) in the next BloodFS **minor** release — targeting ≤ 10 business days after the
> Blood tag. The upgrade must **not** change the BloodFS public contract: the S3/R2 wire API, CLI commands,
> flags, `--json` schemas, environment variables, defaults, ports, Docker image usage and data-directory
> `formatVersion` stay the same. Only internals may change (language features, `platform/*` adapters,
> package layout, index engine). See [docs/UPGRADING.md](docs/UPGRADING.md) Part B for the runbook and
> [docs/VERSIONING.md](docs/VERSIONING.md) for the promise.

## How to notice a new Blood release

- `blood update --check` — exit `0` when the installed compiler is current, `1` when a newer stable is
  available.
- https://github.com/anomalyco/blood/releases — release tags (Blood tags releases frequently; only
  tagged releases are adopted, never an untagged `main` snapshot).
- `blood toolchain list` — installed toolchains; the pin lives in `workspace.blood` (`toolchain: "X.Y.Z"`).

When one of these reports a new version, add it to the table **immediately** (even before the upgrade
lands) with status `watching`, then open/execute the upgrade using the runbook.

## Blood release watch

| Blood version | Released | Adopt in BloodFS | Status | Notes |
|---|---|---|---|---|
| `0.0.24` | 2026-12-26 | `0.1.x` (current pin) | **adopted** | First pinned toolchain: S3/R2 core, SigV4, aws-chunked + checksums, CORS, multipart, CLI, Docker. |
| _next Blood tag_ | _date_ | _next BloodFS minor_ | _watching_ | Add a row here when `blood update --check` / GitHub Releases shows a newer tag. |

Status values: `watching` → `in progress` → `adopted` (or `blocked` with reason and issue link).

## Upgrade checklist (Blood `A.B.C` → `X.Y.Z`)

1. Add the row to the table above (`watching`).
2. `blood toolchain install X.Y.Z`, read `~/.blood/toolchains/vX.Y.Z/share/migrations/UPGRADE.md` and
   `api-diff.txt`.
3. Bump `toolchain: "X.Y.Z"` in `workspace.blood`; run `BLOOD_TOOLCHAIN=local blood pkg update` and commit
   `package.lock` (official packages lock to the compiler tag).
4. `blood rewrite --to X.Y.Z --from A.B.C --apply` on a clean branch, then `blood lint --fix --dry-run` /
   `blood lint --fix`.
5. Fix compile errors in `platform/*` first; any change needed outside `platform/*` is "ripple" — record it
   in the upgrade PR (target: 0 files outside `platform/*`).
6. `blood check`, `blood test`, `blood build bloodfs.main`.
7. Run the contract suite (`tests/contract/run.sh`) against the previous stable binary and the candidate:
   normalized results must be identical. Replay the golden data-dir fixtures (read/write) with the candidate.
8. If behaviour changed (headers, JSON, time formatting, path decoding), fix the adapter — never the
   contract tests. Only a new BloodFS **minor** may carry an intentional, documented contract change and
   only via `contract/changes/` (additive preferred; removals wait for `1.0.0`).
9. Record the new pin in `CHANGELOG.md` (`Blood toolchain: A.B.C → X.Y.Z`) and mark the watch row `adopted`.
10. Release BloodFS `0.Y.0` (or the next patch if the bump is urgent and purely internal). Old BloodFS lines
    are never re-based onto newer Blood; they receive critical fixes only as new patch releases on their own
    pinned toolchain.

## BloodFS release train (planned)

| BloodFS | Theme | Blood pin | Data format | Contract |
|---|---|---|---|---|
| `0.1.0` | Core S3/R2 server, CLI, Docker, tests, docs, comparison harness | `0.0.24` | 1 | initial contract, frozen inside 0.x |
| `0.2.0` | `status` / `logs [--follow]` CLI + loopback control channel, structured lifecycle log events, optional TOML config, `_FILE` secrets, SSE live log | latest stable | 1 | additive: new commands, flags, env vars |
| `0.3.0` | Durable metadata index (`pkg/kv` or `sql.sqlite`), streaming request bodies / worker lane, HTTP/2, virtual-host suffixes | latest stable | 1 (migrates later only via formatVersion bump) | additive: S3 operations/relaxed limits |
| `0.4.0` | `bloodfs-mcp` sidecar, `SKILL.md` polish, scoped `ceph/s3-tests` parity matrix, benchmark report refresh | latest stable | 1 | additive: MCP tools |
| `1.0.0` | Contract freeze, first legal removal point for anything deprecated in 0.x | latest stable | 1+ | major |

> Every BloodFS release adopts the newest stable Blood available at release time. If Blood releases more
> than once between BloodFS minors, the intermediate versions are noted in the watch table as `skipped`
> (never adopted) and the next minor jumps directly to the newest tag.
