# BloodFS Public Contract (normative)

This file is the human-normative summary of the BloodFS public contract. JSON shapes live in
[`schemas/`](../schemas/); the binary exports a machine-readable feature list via
`bloodfs contract --json` (`bloodfs.contract/v1`). Rule changes require a review from the
CODEOWNERS of `contract/**` and `schemas/**`.

## The promise

A user who upgrades from any released BloodFS `X` to any later released BloodFS `Y` keeps:

- the same **S3/R2 wire API** on the configured API port (operations, status/error codes, XML
  element names, header names, SigV4 acceptance, limits, `s3`/`r2` profiles);
- the same **CLI** commands, flags, exit codes, stdout/stderr split, and `--json` schemas;
- the same **environment variables**, defaults and precedence (`flags > env > defaults`);
- the same **ports** (API `9000`, UI `9001`) and bind-host defaults;
- the same **Docker** image usage (entrypoint, `serve` cmd, `/data` volume, non-root, ports,
  image tag scheme, OCI labels);
- the same **data directory**: `format.json`, `formatVersion` semantics, forward-only
  migrations with backup, downgrade refusal with exit code `3` and zero writes;
- the same **log event envelope** and documented fields, and the same **MCP tool** names/schemas
  once MCP ships.

No action is required beyond replacing the binary or image. The only automatic action is a
backed-up, crash-safe metadata migration.

Inside `0.x` BloodFS makes **zero breaking contract changes**. The first legal removal point is
`1.0.0`, and after that only `X.0.0`. (SemVer's `0.x` freedom applies to Blood's APIs and to
BloodFS internals — never to this contract.)

## What counts as breaking

A change is breaking when a reasonable existing setup, script, or data directory would need to
change. Examples: removing or renaming a CLI command, flag, env var, MCP tool, log event, JSON
field, or exit-code meaning; changing a default port, host, credential, region, or data dir;
any reduction of the accepted SigV4 input set; turning a previously successful S3 request into
an error (except fixing a documented deviation from S3/R2, which is a **parity fix**); tightening
a documented limit; changing ETag semantics; changing stored data semantics.

**Additive changes** (new optional flag, new JSON field, new log event, new MCP tool, new S3
operation, new env var, relaxed limit, new profile) are not breaking. Consumers of BloodFS JSON
must ignore unknown fields and unknown event types; BloodFS must never reuse or repurpose a
field, event, tool, or exit code.

## Contract surfaces

| # | Surface | Stability | Version unit | Enforcement |
|---|---|---|---|---|
| a | S3/R2 wire API on port 9000: operations, status/error codes, XML shapes, headers, SigV4, presign, limits, profiles, **no proprietary endpoints** | Stable forever (listed operations/inputs) | product major | contract suite, scoped `ceph/s3-tests`, SigV4 vectors, invariant probes |
| b | CLI commands, flags, exit codes, stdout/stderr split, `--json` schemas | Stable forever; JSON shapes additive within `v1` | product major / schema id | JSON Schema tests, CLI goldens, `contract --json` diff |
| b′ | Human-readable stdout/stderr/log text, help wording, TUI layout | Internal | — | snapshot tests only |
| c | Env vars, defaults, precedence, secret handling | Stable forever | product major | config matrix tests, `doctor` |
| d | Ports: 9000 API; 9001 UI; bind-host defaults | 9000 stable forever; 9001 and host stable with deprecation policy | product major | e2e + Docker smoke |
| e | Docker image, tags, entrypoint/cmd, `/data`, env defaults, non-root, glibc base, OCI labels | Stable forever (labels additive) | product major | image smoke + volume upgrade test |
| f | Data directory: `format.json` schema, payload bytes, migration/backup/downgrade guarantees | Stable forever (new builds read all older formats) | `formatVersion` | golden fixtures + upgrade matrix + crash injection |
| f′ | Metadata index engine and file layout, lock file, `tmp/`, control listener | Internal (sealed by `formatVersion`) | — | migration/rollback tests |
| g | Log event envelope, event names, documented fields, redaction guarantee | Stable forever; `msg` text internal | product major / `bloodfs.log/v1` | schema tests, log goldens |
| h | UI port 9001 and `--no-ui`/`BLOODFS_UI=off` guarantee (nothing listens; no feature depends on the UI) | Port + disable behavior stable with deprecation policy | — | e2e |
| h′ | UI routes, DOM, styling, internal `/api/*`, SSR vs Wasm, "Preview as key" internals | Internal | — | UI tests only |
| i | MCP tool names, input/output schemas, annotations, `serverInfo`, error model (once shipped) | Stable forever (additive within major) | product major / schema id | MCP schema tests, contract diff |
| j | `bloodfs contract --json` document | Stable, additive within `bloodfs.contract/v1` | schema id | contract-diff job |

## Wire invariants (any change is breaking)

- **No proprietary endpoints on the API port.** `/_health`, `/healthz`, `/minio/health/live`,
  `/metrics`, `/_ui` and similar paths are S3 bucket/key paths on the API port.
- **Error envelope:** XML with a bare `<Error>` root (no namespace) containing `Code`,
  `Message`, `Resource`, `RequestId`; `HEAD` errors have an empty body. Error codes, HTTP
  statuses and element names are stable; `<Message>` text is not.
- **Request ids:** `x-amz-request-id` and `x-amz-id-2` (16 lowercase hex chars) on every
  response; the same id appears in `<RequestId>` and the request log entry.
- **ETags:** double-quoted; single PUT = MD5 hex of the payload; multipart = `"<md5-of-md5s>-<N>"`.
- **Timestamps:** XML uses ISO-8601 UTC with milliseconds; HTTP headers use IMF-fixdate.
- **Limits may only be relaxed** in minors (key ≤ 1,024 bytes; list page ≤ 1,000; presign expiry
  1–604,800 s; 10,000 parts; 5 MiB minimum non-final part; user metadata 2,048 B on `s3`,
  8,192 B on `r2`).
- **SigV4 acceptance may grow, never shrink.**
- **Atomic conditional writes:** `If-Match`/`If-None-Match`/`If-Modified-Since`/
  `If-Unmodified-Since` on `PutObject`, `CompleteMultipartUpload` and `CopyObject` are evaluated
  at commit time; concurrent `If-None-Match: *` succeeds for at most one writer.
- **Response checksums:** `x-amz-checksum-*` headers are returned on GET/HEAD only when
  `x-amz-checksum-mode: ENABLED`, and the value must be correct for the returned bytes.
- **Traps:** no request-controlled input may reach a trapping operation; the wire layer uses
  recoverable failures only.

## Version axes

| Axis | Values | Bumped when | Visible in |
|---|---|---|---|
| Product version | SemVer `MAJOR.MINOR.PATCH[-rc.N]` | any release | `bloodfs version`, git tag `vX.Y.Z`, image tags, `CHANGELOG.md` |
| Compatibility line | `0.<MINOR>` (later `<MAJOR>.<MINOR>`) | every minor | `version --json.compatibilityLine`, image tag `0.1` |
| Data format | `formatVersion` integer, starts at 1, forward-only | only when an older build can no longer safely open the directory | `format.json`, `version --json.dataFormatMax`, image label `dev.bloodfs.data-format.max` |
| JSON schema ids | `bloodfs.<name>/v1` | only at a product major | every `--json` document |
| Blood toolchain | `X.Y.Z` (e.g. `0.0.24`) | whenever the pinned compiler changes | `version --json.blood`, `workspace.blood`, OCI label `dev.bloodfs.blood.version` |

Blood version never orders BloodFS releases, and BloodFS never changes its own version because
of a Blood bump. Each BloodFS minor adopts the newest stable Blood at release time (see
[`ROADMAP.md`](../ROADMAP.md)).

## Exit codes (reserved forever)

| Code | Meaning |
|---|---|
| `0` | success / positive answer |
| `1` | failed / negative answer (`doctor` found a failing check) |
| `2` | usage or configuration error |
| `3` | data directory is too new for this binary (downgrade refused; zero writes) |
| `4` | data directory is locked by a running server |
| `5` | migration blocked or unsafe (e.g. `--no-migrate` with a pending migration) |

## Deprecation policy

- Deprecations are announced in `CHANGELOG.md` and `bloodfs doctor`/`bloodfs contract --json`
  (`deprecations` list), emit one warning line on use, and remain functional for at least
  **two minor releases and 12 months**.
- Removals happen only at a major release (`1.0.0` is the first legal point for anything
  deprecated during `0.x`).
- Existing acceptors (parsers, SigV4 inputs, config keys) are never tightened inside a major.

## Changing the contract

1. Open a PR that edits this file, the matching `schemas/*.schema.json`, and adds a record in
   `contract/changes/v<target>.md` describing old → new behavior and migration notes.
2. CI diffs `bloodfs contract --json` against the previous stable release; any non-additive
   difference requires CODEOWNERS approval and a matching change record.
3. Additive contract changes ship in a **minor**; contract-preserving internal changes ship in
   a minor or patch. A Blood toolchain bump is never a contract change.
