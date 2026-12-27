# 05 — Product Contract, Versioning & Upgrade UX for BloodFS

**Status:** Research / architecture recommendation for approval
**Date:** 2026-12-27
**Scope:** The durable public contract, versioning scheme, upgrade mechanics/UX, internals boundary, AI-agent usability contract, repo artifact checklist, and open decisions for **BloodFS** (local-dev/CI-only S3 + Cloudflare R2-compatible object storage emulator, 100% Blood).
**Evidence basis:** Local-only. Blood source at `/Users/lohit/Documents/blood` (compiler `0.0.24`, store vintage `#e480e909`), installed skill at `~/.blood/toolchains/v0.0.24/share/skill/`, `blood guide ...`, `blood map`, `blood rewrite --list`, plus direct experiments in a scratch workspace (see Appendix A). External facts are either taken from the orchestrator's web-verified notes (`00-orchestrator-web-notes.md`, 2026-12-27) or marked **UNVERIFIED**. This report complements `04-license-strategy.md` (Apache-2.0, NOTICE, TRADEMARK.md) and must be read with it.

---

## 0. Decisions at a glance

| # | Decision | Recommendation |
|---|---|---|
| 1 | What "upgrade, nothing breaks" means | Every surface in §2 is contract. Inside 0.x, BloodFS ships **zero breaking contract changes**; first legal removal point is `1.0.0`, then only at `X.0.0`. SemVer's 0.x freedom applies to *Blood's* APIs and BloodFS internals, never to the BloodFS contract. |
| 2 | Version axes | Product SemVer `MAJOR.MINOR.PATCH` + compatibility line (`0.4`, later `1.2`) + **data `formatVersion`** (integer, forward-only) + per-command JSON `schema` ids (`bloodfs.status/v1`, …). Blood version is **build metadata**, never a BloodFS version. |
| 3 | Blood relationship | Each BloodFS release pins exactly one Blood toolchain in `workspace.blood` (`toolchain: "0.0.24"`) and a committed `package.lock`. BloodFS adopts each Blood stable release in the next BloodFS **minor** (target ≤ 10 business days); old BloodFS lines are never re-based. |
| 4 | Image tags | `ghcr.io/<owner>/bloodfs:{X.Y.Z, X.Y, latest}` + `nightly` + `X.Y.Z-rc.N` + convenience `blood-<bloodver>`. OCI labels are authoritative for Blood version, data format range, commit. |
| 5 | Data dir | `format.json` is the single commit point; raw payload bytes in hashed plain files (`objects/<bucket>/<h2>/<h2>/<sha256(key)>`), metadata index internal; **staged copy-on-write migration + atomic format.json swap + backup**; forward-only, downgrades refused with exit 3 and zero writes. |
| 6 | Auto-migration | On by default in `serve` (binary and Docker), with automatic backup. `--no-migrate` / `BLOODFS_AUTO_MIGRATE=0` → exit 5 and instructions. `bloodfs migrate [--check]` for offline control. |
| 7 | Exit codes | `0` OK, `1` failed/negative answer, `2` usage/config, `3` data too new, `4` data locked, `5` migration blocked/unsafe. Reserved forever. |
| 8 | CLI JSON is the contract | `--json` stdout is versioned JSON (`schema: "bloodfs.<cmd>/v1"`, additive fields only). Human text is **not** contract. |
| 9 | No proprietary endpoints on 9000 | Enforced by an invariant test: `/_health`, `/healthz`, `/minio/health/live`, `/metrics` behave as S3 bucket/key paths. `status`/`logs`/`tui` use a loopback control listener + `run/state.json`; UI uses 9001 only. |
| 10 | Architecture | Workspace members with compiler-enforced capability walls: `domain` (`caps: []`), `wire`, `profiles`, `store` + `store.fs`/`store.memory`, `platform.*` (the **only** place `std.*`/`pkg/*` are imported), `ui.web`, `app/bloodfs`, `app/bloodfs-mcp`. |
| 11 | Blood upgrade ripple | A Blood bump should change only `platform/*`, `workspace.blood` grants, and `package.lock`. CI records the "ripple" (files changed outside `platform/`) per bump; target 0. |
| 12 | Agents | `SKILL.md` (token-lean) + 8 MCP tools (`list_buckets`, `list_objects`, `head_object`, `get_object`, `put_object`, `delete_object`, `presign_get`, `presign_put`) + `bloodfs status/version/doctor/contract --json` for discovery. Port 9001 API is never for agents. |
| 13 | Release gate | Black-box contract suite (AWS CLI v2, boto3, @aws-sdk/client-s3, raw SigV4 vectors, presign/CORS, pinned ceph/s3-tests subset) runs against **previous stable** and candidate; normalized diff must be empty or match an approved `contract/changes/` record. Golden fixtures from every released version are replayed read-only by the candidate. |
| 14 | License/brand | Align with `04-license-strategy.md`: Apache-2.0, `NOTICE`, `TRADEMARK.md`, `THIRD-PARTY-NOTICES.md`; descriptive tagline; never use AWS/Cloudflare/Anomaly logos or imply endorsement. |

---

## 1. The promise, stated precisely

> **The BloodFS Promise.** A user who upgrades from any released BloodFS `X` to any later released BloodFS `Y` keeps the same wire API (S3/R2 on the configured API port), the same CLI commands/flags/exit codes and `--json` shapes, the same env vars, defaults and precedence, the same ports, the same Docker image usage, and the same data directory. Existing data remains readable and writable. No action is required beyond replacing the binary/image; the only automatic action is a backed-up, crash-safe metadata migration.

This is stronger than SemVer 2.0.0 requires for `0.x`. It is the product's main differentiator versus "another emulator that broke my CI cache in a minor bump," so the versioning scheme must make it *mechanically enforceable*, not aspirational.

### 1.1 Three independent version axes

| Axis | Values | Bumped when | Visible in |
|---|---|---|---|
| **Product version** | SemVer `MAJOR.MINOR.PATCH` (+ prerelease) | Any release (§3.5) | `bloodfs version`, git tag `v0.4.0`, image tags, `CHANGELOG.md` |
| **Compatibility line** | `0.<MINOR>` in 0.x; `<MAJOR>.<MINOR>` after 1.0 (e.g. `0.4`, `1.3`) | Every minor | `version --json.compatibilityLine`, image tag `0.4`, docs |
| **Data format** | `formatVersion` integer, starts at `1`, forward-only | Only when an older BloodFS can no longer safely open a directory written by the new one | `format.json`, `version --json.dataFormat`, image label `dev.bloodfs.data-format.max` |
| **JSON schema id** | `bloodfs.<name>/v1` per command/event family | Only at a product major (never in 0.x/1.x) | Every `--json` document, `bloodfs contract --json` |
| **Blood toolchain** | Blood version `X.Y.Z` (e.g. `0.0.24`) | Every time a release adopts a different pinned compiler | `version --json.blood`, OCI label `dev.bloodfs.blood.version`, `workspace.blood` |

Two rules keep these axes from leaking into each other:

1. **Blood version never orders BloodFS releases.** Blood `0.0.25` can back BloodFS `0.5.0`; two BloodFS releases can share one Blood version. `blood-0.0.24` image tags are convenience aliases with no ordering guarantee.
2. **Data format moves only forward and only in minor releases.** Patch releases never change `formatVersion`. `version --json` exposes `[min, max]` so tooling can decide compatibility without opening the data dir.

### 1.2 What counts as a breaking change

A change is **breaking** if a reasonable existing user's setup, script, or data would need modification. Breaking changes include (non-exhaustive): removing/renaming a CLI command, flag, env var, config key, MCP tool, log event, JSON field, exit code meaning, default port/host/credential/region/data dir, Docker entrypoint/volume/user/healthcheck contract, any reduction in accepted SigV4 inputs, any change that turns a previously successful S3 request into an error (except fixing a deviation from the documented S3/R2 spec, which is a **parity fix**), tightening any documented limit, or changing stored semantics.

**Additive changes** (new optional flag, new JSON field, new log event, new MCP tool, new S3 operation, new env var, relaxed limit, new profile) are not breaking. Consumers of BloodFS JSON are required to **ignore unknown fields and unknown event types**; BloodFS producers are required to **never reuse or repurpose** a field, event, tool, or exit code.

### 1.3 The contract is an artifact, not a document

The binary itself exports its contract: `bloodfs contract --json` (`bloodfs.contract/v1`). CI diffs the frozen contract of the previous stable release against the candidate. Any removal/rename/retype is a machine-detectable failure, not a code-review opinion. `contract/CONTRACT.md` remains the human-normative text; `schemas/*.schema.json` are the normative JSON shapes; `bloodfs contract --json` is the normative feature list.

---

## 2. Contract surface inventory

### 2.0 Master table

| # | Surface | Stability class | Version unit | Enforcement |
|---|---|---|---|---|
| a | S3/R2 wire API on API port 9000: operations, status/error codes, XML shapes, headers, SigV4, presign, limits, `s3`/`r2` profiles, "no proprietary endpoints" | **Stable forever** (listed operations/inputs) | product major | `contract` suite, s3-tests subset, SigV4 vectors, invariant probes |
| b | CLI commands, flags, exit codes, stdout/stderr split, `--json` schemas | **Stable forever**; `--json` shapes additive within major | product major / schema `v1` | JSON Schema tests, CLI golden tests, `contract --json` diff |
| b′ | Human-readable stdout/stderr/log text, help wording, TUI layout, progress output | **Internal** (never parse) | — | snapshot tests as regression aid only |
| c | Env vars, config-file keys, defaults, precedence, secret handling | **Stable forever** | product major | config matrix tests, `doctor` |
| d | Default ports (9000 API, 9001 UI), default bind host, container listen addresses | 9000 **stable forever**; 9001 and default host **stable with deprecation policy** | product major | e2e tests, Docker smoke |
| e | Docker image path, tag scheme, entrypoint/cmd, `/data` volume, image env defaults, healthcheck, non-root user, glibc base, OCI labels | **Stable forever** (labels additive) | product major | image smoke tests, volume-upgrade test in CI |
| f | Data directory: `format.json` schema, payload bytes, compatibility/migration guarantees, downgrade refusal, backup location | **Stable forever** (new versions read all older formats) | `formatVersion` | golden fixtures + upgrade matrix + crash injection |
| f′ | Metadata index engine and file layout, lock file contents, `tmp/`, `run/state.json`, control listener, journal file | **Internal** (sealed by `formatVersion`) | none | migration/rollback tests |
| g | Log event envelope, event names, documented fields, redaction guarantee | **Stable forever**; `msg` text internal | product major / `bloodfs.log/v1` | schema tests, log golden tests |
| h | UI port 9001, `--no-ui` / `BLOODFS_UI=off` guarantees (nothing listens, no feature depends on UI) | Port and disable-behavior **stable with deprecation policy** | — | e2e |
| h′ | UI routes, DOM, styling, theme toggle, internal `/api/*`, preview-as-key implementation, SSR vs Wasm | **Internal** | — | UI tests only |
| i | MCP tool names, input/output schemas, annotations, `serverInfo`, error model | **Stable forever** (additive within major) | product major / `mcp-tools/v1` | MCP schema tests, `contract --json` diff |
| j | `bloodfs contract --json` document | **Stable with deprecation policy**, additive within `schema` v1 | `bloodfs.contract/v1` | contract-diff job |

### 2.1 (a) S3 / R2 wire API, SigV4, profiles — **stable forever**

**Endpoint model.** Port 9000 is *only* S3. Path-style addressing is the contract (`http://<host>:9000/<bucket>/<key>`); every other path segment is a bucket or key. Virtual-hosted-style addressing (`<bucket>.localhost:9000`) may be added later as an additive feature (needs a configurable domain suffix and is profile-gated); clients must not depend on it in 0.x. There is **no** `/_health`, `/healthz`, `/metrics`, `/minio/*`, or `/_admin` on 9000 (invariant test in §4.5).

**Operation baseline (both profiles, full from 0.1.0):**

| Category | Operations |
|---|---|
| Service / bucket | `ListBuckets`, `CreateBucket`, `HeadBucket`, `DeleteBucket`, `GetBucketLocation` |
| Object | `PutObject`, `GetObject` (Range, partNumber, conditional), `HeadObject`, `DeleteObject`, `DeleteObjects`, `CopyObject` |
| Listing | `ListObjectsV2`, `ListObjects` (v1) |
| Multipart | `CreateMultipartUpload`, `UploadPart`, `UploadPartCopy`, `CompleteMultipartUpload`, `AbortMultipartUpload`, `ListParts`, `ListMultipartUploads` |
| Auth | SigV4 header auth, presigned query auth (`X-Amz-*`, 1 s–604,800 s), `UNSIGNED-PAYLOAD`, streaming chunked SigV4 (`STREAMING-AWS4-HMAC-SHA256-PAYLOAD`) |
| Metadata | System metadata (`Content-Type`, `Cache-Control`, `Content-Disposition`, `Content-Encoding`, `Content-Language`, `Expires`), user metadata `x-amz-meta-*`, `Content-MD5` |
| Bucket config | `Get/Put/DeleteBucketCors` (both profiles); lifecycle and bucket encryption are profile-listed in `COMPATIBILITY.md` (R2 supports Get/Put lifecycle and Get encryption, per `00-orchestrator-web-notes.md`) |

Everything else (ACLs, tagging on R2, bucket policies, versioning, object lock, replication, notification, website, analytics, inventory, Select, Object Lambda, …) is governed by the per-profile matrix in generated `docs/COMPATIBILITY.md`. Rules:

- **Unsupported operation** → HTTP `501` with S3 `<Error><Code>NotImplemented</Code>…</Error>` (or the profile's documented AWS-compatible code, e.g. `NotImplemented` / `MethodNotAllowed` as the parity table says). Never HTML, never a hang, never a silent success.
- **Once Full/Core in a release, always Full/Core within the major.** Adding operations or upgrading Partial → Full is additive (minor). Weakening status is breaking.
- **Exact parity status is owned by the S3 parity research + `profiles/` tables**, not by this document; this document fixes the *stability rules* and the baseline above.

**Wire behavior contract (any of these changing is breaking):**

| Area | Contract |
|---|---|
| Error envelope | XML `<Error>` with `<Code>`, `<Message>`, `<Resource>`, `<RequestId>` (+ operation-specific optional fields). `HEAD` errors have an empty body. **Error codes, HTTP statuses, and XML element/attribute names are stable; `<Message>` text is not.** |
| Request IDs | `x-amz-request-id` header on every response (16 lowercase hex chars), same value as `<RequestId>` and the log event `requestId`. Value is not stable; format is. |
| ETags | Double-quoted; standard single-PUT MD5-in-hex form and `"<md5-of-md5s>-<N>"` multipart form where S3/R2 define them. Changing an ETag algorithm for existing data is breaking. |
| Timestamps | XML: ISO-8601 UTC with milliseconds (`2026-12-27T10:12:03.456Z`); HTTP headers: IMF-fixdate. |
| Bucket/object naming | S3 naming rules for `s3`; R2-specific rules in `profiles/r2`. Invalid names → `InvalidBucketName` / `KeyTooLongError` 400, never silent normalization (R2's NFC key normalization is a documented **profile behavior**, applied before storage, not a BloodFS extension). |
| Limits (may only be **relaxed** in minors) | Key ≤ 1,024 UTF-8 bytes; list page ≤ 1,000; presign expiry 1–604,800 s; R2: single part 4.995 GiB, max object 4.995 TiB, 10,000 parts, 5 MiB–5 GiB part size, user metadata 8,192 B; S3: 5 GiB single PUT, 5 TiB object, 5 MiB–5 GiB parts (last part smaller), user metadata 2,048 B, bucket limit per profile. Profile table wins where they differ. |
| SigV4 acceptance set | May **grow** in minors; never shrink. Header names, canonicalization, credential scope `YYYYMMDD/<region>/s3/aws4_request`, payload hashes, clock-skew window, presign expiry evaluation are pinned by static AWS SigV4 test vectors. |
| Clock/expiry | `RequestTimeTooSkewed` window (AWS: ±15 min, UNVERIFIED exact wording in BloodFS) and presigned expiry: S3 profile → `AccessDenied` (`Request has expired`); R2 profile → `403` `ExpiredRequest` (per `00-orchestrator-web-notes.md`). |
| CORS | `OPTIONS` preflight + `Access-Control-*` headers driven by bucket CORS config; presigned browser flows require matching bucket CORS (R2 behavior per notes). |
| Traps | No request-controlled input may reach a Blood trapping operation. A trap exits the process with status 101 (`pkg/http` README); the wire layer uses only recoverable failures and is fuzzed in CI. |

**Profiles.** `BLOODFS_PROFILE=s3|r2`. A profile is a **policy table**, not an API fork: same operations, different limits, defaults, error mappings, and feature flags. Profile names `s3` and `r2` are stable; new profiles are additive (minor). Switching profile is not a data migration with one caveat: once objects exist, the profile recorded in the data dir is informational only — serve with any profile. (R2's NFC key normalization changes keys *at write time*, so switching profile changes how *future* keys are normalized; documented in UPGRADING.)

| Policy | `s3` profile | `r2` profile (per `00-orchestrator-web-notes.md`) |
|---|---|---|
| Default/effective region | `us-east-1`; explicit `BLOODFS_REGION` honored | `auto`; empty and `us-east-1` alias to `auto`; `CreateBucket` `LocationConstraint` empty/`us-east-1` → `auto` |
| ACL / grant headers | Accepted per policy table (e.g. canned `private` no-op); unsupported canned values → `NotImplemented` | Not implemented → `NotImplemented` (501); `x-amz-acl`, `x-amz-grant-*`, `x-amz-expected-bucket-owner` rejected as documented |
| Checksums | `CRC32`, `CRC32C`, `SHA1`, `SHA256`, `CRC64NVME` per S3 rules | `CRC64NVME` full-object only; `CRC32`/`CRC32C`/`SHA1`/`SHA256` composite only |
| Presign expiry error | `AccessDenied` | `403` `ExpiredRequest` |
| Key normalization | None (byte-exact UTF-8) | NFC (default), per R2 unicode-interop docs |
| Per-key write rate | No emulator limit | Documented R2 limit (≈1 write/s/key); profile may return `429 SlowDown` (parity decision) |
| Conditional write on Copy | S3 headers | R2 custom `cf-copy-destination-if-*` plus S3 source conditions |
| SSE-C | Supported or `NotImplemented` (matrix) | Supported |
| Metadata size limit | 2,048 B | 8,192 B |

The exact table lives in `profiles/` and is rendered into `COMPATIBILITY.md`; any change from Unsupported → Supported is additive, never the reverse.

### 2.2 (b) CLI — **stable forever** (commands, flags, exit codes, `--json`); human text internal

| Command | Purpose | Command-specific flags (global flags omitted) | Exit codes | `--json` |
|---|---|---|---|---|
| `bloodfs serve` | Run API (+ UI unless disabled). Foreground; logs to stdout/stderr. | `--no-ui`, `--no-migrate`, `--port`, `--host`, `--ui-port`, `--profile`, `--access-key`, `--secret-key`, `--region`, `--buckets`, `--log-format human\|json`, `--log-level`, `--ring-size` | 0,1,2,3,4,5 | No (`--log-format=json` → NDJSON log events on stdout, schema `bloodfs.log/v1`) |
| `bloodfs status` | Report running server + data-dir state. Read-only, cross-version safe. | `--port` (TCP-only probe when no state file, e.g. memory mode) | 0 running, 1 not running, 2, 3 | `bloodfs.status/v1` |
| `bloodfs logs` | Print or follow the running server's in-memory ring buffer. Read-only. | `--follow`, `--level`, `--limit N`, `--since DUR` | 0,1 (no reachable server),2 | `bloodfs.log/v1` events, one per line (NDJSON, also with `--follow`) |
| `bloodfs doctor` | Preflight/diagnostics. Read-only (never migrates, never locks). | `--strict` (warnings → exit 1) | 0 ok/warn, 1 errors, 2, 3 data too new | `bloodfs.doctor/v1` |
| `bloodfs migrate` | Offline migration, or `--check` report. Refuses if server holds lock. | `--check` | 0 ok/up-to-date, 1 (with `--check`) migration required, 2, 3, 4, 5 | `bloodfs.migrate/v1` |
| `bloodfs version` | Version, build, Blood toolchain, data-format range, data-dir state. Read-only. | — | 0,2 | `bloodfs.version/v1` |
| `bloodfs contract` | Machine-readable contract/capability document. Read-only. | — | 0,2 | `bloodfs.contract/v1` |
| `bloodfs healthcheck` | Liveness probe for Docker/exec supervisors. Read-only. | — | 0 healthy, 1 unhealthy, 2 | No |
| `bloodfs tui` | Terminal dashboard attaching to the running server (pkg/tui). | — | 0,1,2,3 | No |
| `bloodfs help [command]`, `--help`, `--version`, `-V` | Help/version. | — | 0,2 | No |

**Global flags (accepted by every command that makes sense):** `--config PATH`, `--data-dir DIR`, `--json`, `--color auto|always|never`, `--no-color`, `--quiet`/`-q` (suppress non-error human output). `NO_COLOR` is honored. Flags may appear before or after the subcommand (both forms stable).

**Exit codes (reserved forever; never renumbered):**

| Code | Name | Meaning | Typical producers |
|---|---|---|---|
| 0 | `OK` | Success, or positive answer (running, healthy, doctor clean) | all |
| 1 | `FAILED` | Runtime failure **or** negative answer: server not running, unhealthy, doctor found errors, `migrate --check` says migration required | `serve`, `status`, `logs`, `doctor`, `healthcheck`, `migrate --check`, `tui` |
| 2 | `USAGE` | Unknown command/flag, bad flag value, invalid env/config value, invalid `BLOODFS_BUCKETS` entry, explicit `--config` file missing/unparseable | all |
| 3 | `DATA_TOO_NEW` | Data directory `formatVersion` exceeds what this binary supports (downgrade refused; nothing written) | `serve`, `status`, `doctor`, `migrate`, `tui` |
| 4 | `DATA_LOCKED` | Another process holds the data-dir lock | `serve`, `migrate`, `tui` |
| 5 | `MIGRATION_BLOCKED` | Migration needed but disabled (`--no-migrate`), failed, backup failed, or path is not a BloodFS data dir | `serve`, `migrate` |

**Signals & shutdown.** `SIGINT`/`SIGTERM` → stop accepting connections, drain in-flight requests (up to 5 s, matching `pkg/http` `ServeOptions.drain_ms = 5000`), remove `run/state.json`, exit 0. A second signal exits immediately. Sudden death (`SIGKILL`, trap) must leave the data dir recoverable on next start (stale `run/state.json` is ignored because liveness is lock-based; stale `tmp/` is swept).

**Output rules.** Data goes to stdout; diagnostics, warnings, deprecation notices go to stderr. `--json` guarantees exactly one JSON document on stdout for non-streaming commands (no log lines mixed in; logs go to stderr). `logs --json` and `serve --log-format=json` emit NDJSON. **Human-readable output is not a contract**; this is stated in `--help` and `README`.

**Mixed versions.** `status`, `version`, `healthcheck` are designed to work across CLI/server version skew (lenient JSON, additive schema). `logs`, `tui`, and control-channel use are supported only when CLI and server come from the same BloodFS release.

### 2.3 (c) Environment variables, config file, defaults, precedence — **stable forever**

**Precedence (highest → lowest):** CLI flag → env var → config file → built-in default. Empty env var = unset. A present-but-invalid value at any layer is a startup error (exit 2) that names the layer and source (e.g. `BLOODFS_PORT=abc`, `config.toml:7`) and **never echoes secrets** (`pkg/config` provenance + `std.Redacted` fit this). `_FILE` variants override the plain variants.

| Env var | Type / values | Default (built-in) | Notes | Class |
|---|---|---|---|---|
| `BLOODFS_PROFILE` | `s3` \| `r2` | `s3` | Policy table selection | stable |
| `BLOODFS_ACCESS_KEY` | string | `bloodfs` *(open Q3)* | Access key ID; shown in `version`/`status`? No — only in `doctor` as redacted/“default” flag. | stable |
| `BLOODFS_SECRET_KEY` | string (secret) | `bloodfs-dev-secret` *(open Q3)* | Never printed/logged; redacted everywhere | stable |
| `BLOODFS_SECRET_KEY_FILE` | path | unset | Read secret from file (Docker/K8s secrets); overrides `BLOODFS_SECRET_KEY` | additive |
| `BLOODFS_REGION` | string | profile default (`us-east-1` s3, `auto` r2) | Explicit value always wins; profile parity warnings via `doctor` | stable |
| `BLOODFS_DATA_DIR` | path, or `memory` | `$XDG_DATA_HOME/bloodfs` or `~/.local/share/bloodfs` (Linux), `~/Library/Application Support/bloodfs` (macOS), `%LOCALAPPDATA%\bloodfs` (Windows); `/data` in image | Reserved token `memory` = ephemeral MemFs; treat any value containing `/` or `\` or starting with `.` as a path | stable |
| `BLOODFS_HOST` | IP / host | `127.0.0.1`; image sets `0.0.0.0` | Non-loopback bind with default creds → warning (doctor + startup) | stable w/ deprecation |
| `BLOODFS_PORT` | u16 | `9000` | S3 API port; `0` allowed only in tests? No — not supported in 0.x | stable |
| `BLOODFS_UI` | `on` \| `off` | `on` | `off` ≡ `--no-ui`: nothing listens on UI port | stable |
| `BLOODFS_UI_PORT` | u16 | `9001` | UI listener | stable w/ deprecation |
| `BLOODFS_BUCKETS` | comma-separated names | empty | Idempotently create missing buckets at startup; never deletes; invalid name → exit 2 | stable |
| `BLOODFS_CONFIG` | path | `$XDG_CONFIG_HOME/bloodfs/config.toml` or `~/.config/bloodfs/config.toml` | Config file; default path missing = fine, explicit `--config` missing = exit 2 | stable |
| `BLOODFS_LOG_FORMAT` | `human` \| `json` | `human` | `json` → NDJSON `bloodfs.log/v1` on stdout | stable |
| `BLOODFS_LOG_LEVEL` | `debug` \| `info` \| `warn` \| `error` | `info` | Ring buffer respects level | stable |
| `BLOODFS_LOG_RING` | integer 50–100000 | `1000` | Ring capacity (events); UI/logs show dropped count | stable |
| `BLOODFS_AUTO_MIGRATE` | `1` \| `0` | `1` | `0` ≡ `--no-migrate` | stable |
| `NO_COLOR`, `BLOODFS_COLOR` | standard / `auto\|always\|never` | auto (TTY detect) | Styling only | stable |
| `XDG_DATA_HOME`, `XDG_CONFIG_HOME`, `HOME` | standard | OS | Default path resolution only | stable |

**Reserved namespaces.** Only `BLOODFS_*` (plus `NO_COLOR`, `XDG_*`, `HOME`) are read. BloodFS never reads `AWS_*`, `MINIO_*`, or `R2_*` (SDK env belongs to the client). Unknown `BLOODFS_*` variables produce a `doctor` info/warn (`config.unknown_env`) but never fail startup — forward compatibility with newer configs.

**Config file (TOML, via `pkg/toml`/`pkg/config`; keys map 1:1 to env/flag names, snake_case):**

```toml
profile = "s3"
access_key = "bloodfs"
# secret_key = "..."            # prefer BLOODFS_SECRET_KEY / secret_key_file
# secret_key_file = "/run/secrets/bloodfs"
region = "us-east-1"
data_dir = "/var/lib/bloodfs"
host = "127.0.0.1"
port = 9000
buckets = ["uploads", "assets"]
auto_migrate = true

[ui]
enabled = true
port = 9001

[log]
format = "human"
level = "info"
ring = 1000
```

Config keys are contract; unknown keys → startup error exit 2 (`deny_unknown_fields` semantics) so typos never silently change behavior; unknown **env** vars are tolerated because env is a shared namespace. (Asymmetry is deliberate and documented.)

### 2.4 (d) Network ports and addresses

| Item | Contract | Class |
|---|---|---|
| S3 API port | `9000` default; `BLOODFS_PORT`/`--port`/config override. Container exposes 9000. | **Stable forever** |
| UI port | `9001` default; `BLOODFS_UI_PORT`/`--ui-port`; container exposes 9001. | Stable with deprecation policy |
| Default bind host | `127.0.0.1` for binary; `0.0.0.0` inside the image (via image `ENV BLOODFS_HOST=0.0.0.0`); compose publishes `127.0.0.1:9000:9000` and `127.0.0.1:9001:9001` | Stable with deprecation policy |
| UI bind rule | UI listens on the same host as the API. Non-loopback UI → startup warning + `doctor` warn; docs say never expose publicly (UI is an unauthenticated admin console on the assumption it is loopback-only). | Stable with deprecation policy |
| Control channel | Loopback (`127.0.0.1`) ephemeral port for `status`/`logs`/`tui`, recorded in `run/state.json` with a 0600 bearer token; never on 9000; never documented for third parties. | **Internal** |
| Port in use | `serve` fails fast with exit 1, message naming the port and likely holder (`another bloodfs? try 'bloodfs status'`); `doctor` reports `network.api-port` fail. | stable behavior |
| TLS | Not a BloodFS listener in 0.x; HTTP only. Front with a TLS proxy if ever needed (not part of the contract or support). | out of scope |

### 2.5 (e) Docker image — **stable forever** (labels additive)

| Aspect | Contract |
|---|---|
| Image name | `ghcr.io/<owner>/bloodfs` (owner = open Q1). MCP binary ships in the same image; optional alias image `ghcr.io/<owner>/bloodfs-mcp` (same filesystem, `ENTRYPOINT ["/usr/local/bin/bloodfs-mcp"]`). |
| Tags | `X.Y.Z` (immutable, multi-arch index), `X.Y` (moving: newest stable patch of line), `latest` (moving: newest stable, never a prerelease), `X.Y.Z-rc.N` (prerelease), `nightly` (moving, from `main`), `blood-<bloodver>` (moving convenience: newest stable built on that Blood version). No `0` mega-tag. After 1.0: `1`, `1.4`, `1.4.2`. |
| Platforms | `linux/amd64` (x86-64 baseline, compiled `BLOOD_CPU=generic`, i.e. no AVX2 requirement) and `linux/arm64` (`BLOOD_CPU=generic`, no dotprod requirement). Built from the `linux-x64-baseline` / `linux-arm64` targets. |
| Base runtime | glibc-based, digest-pinned: e.g. `gcr.io/distroless/cc-debian12:nonroot` (glibc 2.36). **Not Alpine/musl** (Blood release archives do not run on musl) and no shell. Needs only libc/libm (and as-needed libdl/libpthread); no OpenSSL, no CA bundle (no outbound TLS). |
| Build | Multi-stage: builder with pinned Blood toolchain archive (version from `workspace.blood`, SHA-256 from Blood's `SHA256SUMS.txt`), `blood pkg fetch --frozen`, `blood check`, `blood test`, `blood build`; runtime gets binary + `/usr/share/bloodfs/` docs. Reproducible flags recorded in image labels. |
| User | Non-root `65532:65532` (distroless `nonroot`). `/data` exists in the image owned by that user so a fresh named volume inherits ownership. Bind mounts require host-side ownership (documented). |
| Entrypoint / Cmd | `ENTRYPOINT ["/usr/local/bin/bloodfs"]`, `CMD ["serve"]`. `docker run --rm IMAGE version --json`, `docker run --rm IMAGE doctor`, `docker run --rm IMAGE help` all work. |
| Env defaults in image | `BLOODFS_HOST=0.0.0.0`, `BLOODFS_DATA_DIR=/data`. Everything else built-in. |
| Ports / volume | `EXPOSE 9000 9001`; `VOLUME ["/data"]`. `/data` is the only stateful path; nothing is written outside it (docs read-only). |
| Healthcheck | `HEALTHCHECK --interval=10s --timeout=3s --start-period=5s --retries=3 CMD ["/usr/local/bin/bloodfs", "healthcheck"]`. Healthy ⇔ server process holds the lock, `run/state.json` reachable, API port accepts TCP; no HTTP call to 9000. |
| Signals | `STOPSIGNAL SIGTERM`; graceful drain ≤ 5 s; exit 0. |
| Docs in image | `/usr/share/bloodfs/{CHANGELOG.md, UPGRADING.md, COMPATIBILITY.md, VERSIONING.md, LICENSE, NOTICE, THIRD-PARTY-NOTICES.md, TRADEMARK.md, skill/SKILL.md}` (readable via `docker run --rm --entrypoint cat IMAGE /usr/share/bloodfs/CHANGELOG.md`). |
| OCI labels | See below. |
| Upgrade contract | Any increasing pair of released tags works with the same named volume: `docker compose pull && docker compose up -d`. Downgrading across a format bump fails fast (exit 3 in logs, container restarts are harmless and write nothing). |

**OCI labels (authoritative build metadata):**

```dockerfile
LABEL org.opencontainers.image.title="BloodFS" \
      org.opencontainers.image.description="Local-dev/CI S3 and Cloudflare R2 compatible object storage emulator, written in Blood" \
      org.opencontainers.image.version="0.5.0" \
      org.opencontainers.image.revision="<40-hex git sha>" \
      org.opencontainers.image.created="2027-02-01T09:00:00Z" \
      org.opencontainers.image.source="https://github.com/<owner>/bloodfs" \
      org.opencontainers.image.url="https://github.com/<owner>/bloodfs" \
      org.opencontainers.image.documentation="https://github.com/<owner>/bloodfs/blob/main/docs/UPGRADING.md" \
      org.opencontainers.image.licenses="Apache-2.0" \
      org.opencontainers.image.vendor="<owner>" \
      dev.bloodfs.blood.version="0.0.25" \
      dev.bloodfs.compatibility-line="0.5" \
      dev.bloodfs.data-format.min="1" \
      dev.bloodfs.data-format.max="2" \
      dev.bloodfs.contract.schema="1" \
      dev.bloodfs.target="linux-x86-64-baseline" \
      dev.bloodfs.channel="stable"
```

`dev.bloodfs.*` keys are namespaced, additive-only. `bloodfs version --json` must agree with the labels (tested in `docker.yml`).

### 2.6 (f) Persistent data directory and metadata format — **stable forever via `formatVersion`**

**Design principles.**

1. **`format.json` is the only commit point.** Its atomic replacement (`format.json.tmp` → fsync → rename → directory fsync) is the linearization point of any format change. Everything else in the directory is named by pointers inside `format.json` (`index.path`, `layout`, `blobs.path`).
2. **Payload bytes are plain files, never wrapped.** The raw object body is the file content. Payload files are named by hash of key, not by key, so *every* S3-legal key works on case-insensitive macOS/Windows filesystems, 255-byte component limits, Unicode normalization collisions, and reserved names — while remaining inspectable with ordinary tools and survivable through index-engine changes.
3. **Metadata index is internal and swappable.** It sits behind the `store.Storage` service/`Index` adapter; its engine (today `pkg/kv`; tomorrow `pkg/bsqlite` or custom) and file format are **not** contract. Changing the engine bumps `formatVersion` because an older binary can no longer open the directory — that is the exact trigger rule.
4. **Migrations never mutate the old format in place.** New layout is built in a new directory (`meta.v2/`, `objects.v2/`), committed by swapping `format.json`, and the old tree is garbage-collected afterwards. A crash before the swap leaves v1 fully intact; a crash after leaves v2 fully intact.
5. **Forward-only.** No downgrade tooling in 0.x. Rollback = restore the pre-migration backup with the old binary (index-only migration) — documented, scripted in `UPGRADING.md` only for format v1→v2 index migrations where payload trees are untouched.

**Directory layout (formatVersion 1):**

```text
$BLOODFS_DATA_DIR/                              mode 0700
├── format.json                                 commit point (0600), schema below
├── objects/
│   └── <bucket>/<h0h1>/<h2h3>/<sha256-hex-of-key>    raw object bytes (plain files, 0644)
├── meta/                                       metadata index (INTERNAL: pkg/kv dir for engine "bloodfs.kv")
├── tmp/                                        staging for atomic uploads & migrations (swept on open)
├── run/                                        runtime state (INTERNAL, ephemeral, 0700)
│   ├── state.json                              pid, ports, version, control addr (0600)
│   └── control.token                           bearer token for loopback control (0600)
├── backups/
│   └── 20261227T101500Z-v1-to-v2/              pre-migration backup (format.json, manifest.json, meta/)
├── bloodfs.lock                                flock file (zero bytes; exclusive for serve/migrate)
└── migration.journal                           exists only while a migration is in flight / after a crash
```

- `<h0h1>` = first two hex chars of `sha256(utf8(key))`, `<h2h3>` = next two → 65,536 fan-out buckets, ≤ ~4k entries per leaf at 1M objects (fine on ext4/APFS; tune later — layout identity is `objects-sha256-v1`).
- Multipart uploads stage parts in `tmp/uploads/<uploadId>/<partNumber>`; `CompleteMultipartUpload` streams/concatenates into a temp payload file, fsyncs, atomically renames to its final hashed path, then commits index metadata. Abort/expiry deletes staging.
- **Write ordering invariant:** payload file durable (write temp → fsync → rename → dir fsync) **before** index commit; index commit before response. Orphan payload files not referenced by the index are garbage-collected only when older than a safety window (internal rule; logged as `data.gc` at debug).
- Object versions (if versioning is ever added, likely never on R2 profile) would add `…/<sha256(key)>@<versionId>` under the same fan-out; `layout` string in `format.json` changes with `formatVersion`.

**`format.json` (v1 example shown after a 1→2 migration):**

```json
{
  "kind": "bloodfs.data",
  "formatVersion": 2,
  "minReaderVersion": 2,
  "minWriterVersion": 2,
  "layout": "objects-sha256-v1",
  "index": { "engine": "bloodfs.kv", "engineFormat": 2, "path": "meta.v2" },
  "createdAt": "2026-12-27T10:00:00Z",
  "createdBy": { "bloodfs": "0.1.0", "blood": "0.0.24", "sha": "1a2b3c4" },
  "updatedAt": "2027-02-01T10:15:00Z",
  "updatedBy": { "bloodfs": "0.5.0", "blood": "0.0.25", "sha": "9f8e7d6" },
  "migrations": [
    { "from": 1, "to": 2, "by": "0.5.0", "at": "2027-02-01T10:15:00Z",
      "backup": "backups/20270201T101500Z-v1-to-v2" }
  ]
}
```

Rules: readers ignore unknown keys; writers only ever write a `formatVersion` they fully implement; `minReaderVersion` is reserved and currently equals `formatVersion` (no reader-before-writer window in 0.x; a future minor may lower it only if a format change is provably forward-readable). `index.path` and `layout` are resolved relative to the data dir. `createdBy`/`updatedBy`/`migrations` are informational for `version`/`doctor`/UI and never used for control flow.

**Compatibility matrix (behavior table):**

| Data dir state | `serve` | `migrate` | `version` | `status` | `doctor` | `tui` |
|---|---|---|---|---|---|---|
| absent or empty dir | initialize at `max`, serve | `--check`: 0 up-to-date; apply: initialize | state `empty`/`absent`, exit 0 | not running | pass | same as serve |
| `formatVersion == max` | open, serve | 0 up-to-date | `current` | works | pass | works |
| `formatVersion < max` | auto-migrate (backup) then serve; with `--no-migrate` exit 5 | `--check` exit 1 `migration-required`; apply migrates (exit 0) | exit 0, state `migration-required` | works (read-only read of format.json) | warn `data.migration` | auto-migrate like serve |
| `formatVersion > max` | **exit 3, zero writes** | exit 3 | exit 0, state `too-new` | exit 3 | exit 3 | exit 3 |
| missing `format.json`, directory non-empty | **exit 5**, never guess | exit 5 | exit 0, state `not-a-data-dir` | not running | fail `data.format` | exit 5 |
| `migration.journal` present | recover per §4.1 then proceed | same | state `recovery-pending`? (informational) | works | warn `data.migration` | same as serve |
| lock held by another process | exit 4 | exit 4 | exit 0 (read-only) | reads state, 0 if healthy | runs, reports lock holder | attach (if server) else exit 4 |

**Migration rules.**

- `formatVersion` increments **iff** a prior BloodFS release cannot safely open the directory after the new release has opened it. Purely additive on-disk fields that old binaries ignore (e.g. a new optional index column) do **not** bump it. Index-engine or index-schema replacements, payload-layout changes, and stored-semantics changes **do**.
- **One migration step per integer** (`1→2`, `2→3`, …), each idempotent, each with a permanent ID recorded in `format.json.migrations` (e.g. `kv-index-1-to-2`). New binaries chain steps from any older format to `max` in one run under one lock.
- **Backups required before every migration.** Contents: `format.json`, `manifest.json` (checksums of every backed-up file, sizes, timestamp, from/to, binary versions), the entire `meta/` directory (the index). Payload trees are **not** copied when `layout` is unchanged (documented: backups protect metadata, not object bytes; object bytes are untouched by index migrations). If a future migration changes `layout`, it must copy or hardlink payloads into the new tree and the backup then lists the payload tree too. Backups are never auto-deleted; `doctor` warns when `backups/` exceeds a size threshold and prints the path (`data.backups`), and `bloodfs migrate --check` reports them.
- **Free-space preflight:** index size × 2 + 10% (or payload bytes × 2 + 10% when layout changes). Insufficient → exit 5 before any writes.

### 2.7 (g) Log event schema — **stable forever** (envelope, event names, documented fields); `msg` internal

Two sinks, one event model (`std.Log` + `pkg/log` `Ring`/`Stderr`/`File` primitives are a close fit): human/JSON stdout and a bounded in-memory ring buffer of the same `bloodfs.log/v1` events, exposed to UI, `bloodfs logs`, and the control channel. Never read from or written to a file by default.

**Envelope (every event; all fields always present):**

```json
{"schema":"bloodfs.log/v1","ts":"2026-12-27T10:12:03.456Z","level":"info","event":"request.completed","msg":"GET /photos/cat.jpg 200"}
```

| Field | Type | Notes |
|---|---|---|
| `schema` | const `"bloodfs.log/v1"` | Never changes in 0.x/1.x |
| `ts` | RFC 3339 UTC, millisecond precision | Stable format |
| `level` | `debug` \| `info` \| `warn` \| `error` | Ring respects `BLOODFS_LOG_LEVEL` |
| `event` | dotted lowercase name from the catalog | Unknown events must be ignored by consumers |
| `msg` | string | Human text; content not stable, always present |
| event fields | per catalog | Documented ones stable + additive; undocumented debug extras not stable |

**Event catalog v1:**

| Event | Required fields | When |
|---|---|---|
| `server.starting` | `version`, `bloodVersion`, `profile`, `region`, `dataDir`, `mode` (`filesystem`\|`memory`) | serve begins preflight |
| `server.migrating` | `from`, `to`, `backup` | before migration steps run |
| `migration.completed` | `from`, `to`, `backup`, `durationMs` | after `format.json` swap |
| `server.ready` | `endpoint`, `host`, `port`, `uiUrl` (string\|null), `profile`, `region`, `dataDir`, `dataFormat`, `buckets` | both listeners up, state file written |
| `server.stopping` | `signal`, `inFlight` | drain started |
| `server.stopped` | `graceful` | process about to exit 0 |
| `startup.failed` | `reason` (`config_invalid`\|`port_in_use`\|`data_too_new`\|`data_locked`\|`migration_required`\|`migration_failed`\|`not_a_data_dir`\|`io_error`), `exitCode`, `detail` | fatal pre-listen failure (to stdout if `log-format=json`, else stderr text) |
| `request.completed` | `requestId`, `method`, `path` (no query string), `bucket` (string\|null), `key` (string\|null), `status`, `errorCode` (string\|null), `bytesIn`, `bytesOut`, `durationMs`, `remote`, `auth` `{scheme, accessKeyId (string\|null), profile, ok}` | every S3 request, success or error |
| `deprecation.used` | `surface` (`env`\|`flag`\|`config_key`\|`cli_command`\|`mcp_tool`), `name`, `replacement` (string\|null), `deprecatedSince`, `removalNoEarlierThan` | first use per process per surface |
| `config.warning` | `key`, `message`, `source` (`default`\|`config`\|`env`\|`flag`) | non-fatal config concern (default creds, non-loopback UI, unknown env) |

Example `request.completed`:

```json
{"schema":"bloodfs.log/v1","ts":"2026-12-27T10:12:03.456Z","level":"info","event":"request.completed","msg":"GET /photos/cat.jpg 200","requestId":"7f3a9c2e1b4d5a60","method":"GET","path":"/photos/cat.jpg","bucket":"photos","key":"cat.jpg","status":200,"errorCode":null,"bytesIn":0,"bytesOut":20481,"durationMs":1.82,"remote":"127.0.0.1","auth":{"scheme":"sigv4","accessKeyId":"bloodfs","profile":"s3","ok":true}}
```

Rules: `requestId` equals `x-amz-request-id`; `path` never includes the query string (presign query params are sensitive); `Authorization`, signatures, `X-Amz-Signature`, secret keys, and `BLOODFS_SECRET_KEY*` **never** appear in logs, ring, status, doctor, contract, or UI (redaction invariant, tested). Ring overflow drops oldest silently; the UI/`status` exposes `dropped` count. Adding events/fields is minor; renaming/removing is breaking.

### 2.8 (h) Web UI — port/disable contract; behavior internal

- **Contractual:** UI listens on `BLOODFS_UI_PORT` (default 9001) on the same host as the API **iff** UI is enabled (`BLOODFS_UI=on` and no `--no-ui`). With UI off, nothing listens on 9001 and every feature (API, CLI, MCP, logs, status) works identically. UI is never required for any data operation; every write from the UI goes through the same `domain` + `store.Storage` path as S3 (no second source of truth). UI is an **admin console without authentication** in 0.x: loopback by default, loud warning if bound non-loopback, offline-only assets (no CDN), Host-header allowlist + same-origin checks + CSP to block DNS rebinding/CSRF.
- **Internal (may change in any release):** HTML/SSR vs Wasm, routes, `/api/*` on 9001, DOM, CSS, component structure, exact wording, SSE vs polling, theme persistence key, and the implementation of the four sections (Buckets & Objects, Keys & Snippets, Bucket Settings, Live Request Log) and "Preview as key".
- **Requirements (tested, not contract):** adaptive dark/light/system theme (`prefers-color-scheme` + manual override persisted in `localStorage`), WCAG 2.1 AA (4.5:1 text contrast, keyboard operability, focus visible, labels, `aria-live` for the log stream), "Preview as key" is **read-only** and clearly labeled as a policy simulation, never reveals the secret key after initial setup, snippets generated from current host/port/profile.
- **Agents must not use the 9001 API** (it is internal and unversioned for third parties).

### 2.9 (i) MCP tool surface (`bloodfs-mcp`) — tool names/schemas **stable forever** (additive within major)

Transport: stdio (`pkg/mcp` + `pkg/mcp/stdio`, line-framed JSON-RPC; 4 MiB max message by default). Protocol versions: whatever `pkg/mcp` dual-era support provides at build time (at Blood 0.0.24: `2025-06-18`, `2025-11-25`, `2026-07-28`; handshake and modern era); adding protocol versions is additive. `serverInfo.name = "bloodfs-mcp"`, `serverInfo.version = <BloodFS version>`, `instructions` carries a short version/upgrade-discovery hint. The MCP server calls **only public S3 endpoints** (`BLOODFS_ENDPOINT`, default `http://127.0.0.1:9000`), path-style, SigV4, with `allow_http`/`allow_private_ips` enabled in the HTTP client config (the `pkg/http` client refuses cleartext and private addresses by default — internal implementation note). It never opens the data dir.

Config env: `BLOODFS_ENDPOINT`, `BLOODFS_ACCESS_KEY`, `BLOODFS_SECRET_KEY`/`_FILE`, `BLOODFS_REGION`, `BLOODFS_PROFILE`, `BLOODFS_MCP_MAX_BYTES` (default 1 MiB inline cap), `BLOODFS_MCP_READ_ONLY=1` (write tools return an MCP tool error).

| Tool | S3 call | Input (required *, optional) | Output (`structuredContent`) | Hints |
|---|---|---|---|---|
| `list_buckets` | `ListBuckets` | — | `{buckets:[{name, creationDate}]}` | readOnly |
| `list_objects` | `ListObjectsV2` | `bucket*`, `prefix`, `delimiter`, `maxKeys` (≤1000), `continuationToken`, `startAfter` | `{objects:[{key, size, etag, lastModified}], commonPrefixes:[string], isTruncated, nextContinuationToken?}` | readOnly |
| `head_object` | `HeadObject` | `bucket*`, `key*` | `{contentType, contentLength, etag, lastModified, metadata:{…}, checksum?:{algorithm,value}}` | readOnly |
| `get_object` | `GetObject` | `bucket*`, `key*`, `range` (e.g. `bytes=0-1023`), `maxBytes` | `{contentType, etag, lastModified, size, bytesReturned, truncated, encoding:"utf8"\|"base64", text?, base64?}` | readOnly |
| `put_object` | `PutObject` | `bucket*`, `key*`, `body` (UTF-8 text) or `bodyBase64`, `contentType`, `metadata`, `ifNoneMatch` | `{etag, size}` | destructive (overwrites), idempotent |
| `delete_object` | `DeleteObject` | `bucket*`, `key*` | `{deleted:true}` (S3 semantics: succeeds if absent) | destructive, idempotent |
| `presign_get` | local SigV4 presign (no network) | `bucket*`, `key*`, `expiresIn` (default 3600, 1–604800) | `{url, method:"GET", expiresAt}` | not readOnly, idempotent |
| `presign_put` | local SigV4 presign | `bucket*`, `key*`, `expiresIn`, `contentType` | `{url, method:"PUT", headers:{…}, expiresAt}` | not readOnly, idempotent |

- Every tool returns `content[0].text` (one-line human summary) **and** `structuredContent` matching its declared `outputSchema`. Failures are tool results with `isError: true` and S3 error code in text (`NoSuchKey`, `NoSuchBucket`, `AccessDenied`, `PreconditionFailed`), not JSON-RPC errors; JSON-RPC errors only for protocol/validation faults.
- `get_object` inline cap: base64 inflates by 4/3, so default inline limit is **1 MiB** (max 2 MiB, well inside the 4 MiB stdio frame); larger objects return a truncation error directing the agent to `presign_get` or the AWS SDK. Binary payloads are returned as base64 with `encoding:"base64"`.
- Deferred (candidates, additive in later minors): `create_bucket`, `delete_bucket`, `copy_object`, `delete_objects`. Deliberately **not** in v1 so the surface stays small and permanent.
- Versioning: names/schemas frozen at `mcp-tools/v1`; new optional input fields and new tools are minor; removal/rename needs a major and the deprecation policy (description marked deprecated, listed in `contract --json.deprecations`).

---

## 3. Versioning scheme

### 3.1 BloodFS SemVer and the "contract-stable 0.x" rule

- Format: SemVer 2.0.0 `MAJOR.MINOR.PATCH[-PRERELEASE][+BUILD]` (parse/compare with `pkg/semver`). Binaries print without `v`; git tags use `v0.5.0`.
- **Compatibility line**: `0.<MINOR>` while `MAJOR == 0`; `<MAJOR>.<MINOR>` after 1.0.
- **Contract rule:** patches and minors are strictly additive/fix-only. **No contract surface is removed or changed incompatibly in any 0.x release.** `1.0.0` is the first release where deprecated surfaces may be removed (only if the deprecation window in §3.6 is satisfied); afterwards removals happen only at `X.0.0`.
- **What 0.x honestly signals:** pre-1.0 is about the *implementation*, not the contract — Blood toolchain is pre-1.0, coverage (% of S3 API), scale/performance, Windows support, and the deprecation sweep all mature. `1.0.0` = full matrix over the supported baseline, data format ≥ 2 shipped and stable for ≥ 2 minor lines, deprecation-removal mechanism exercised, and the upgrade/fixture window demonstrated for every prior release.

### 3.2 Relationship to Blood

| Fact | Rule |
|---|---|
| Pinning | `workspace.blood` contains `toolchain: "0.0.24"`; `package.lock` pins `.Blood` packages at that tag. CI verifies `blood --version` equals the pin before building. No floating toolchains in releases. |
| Version arithmetic | None. BloodFS `0.5.0` built on Blood `0.0.25`; BloodFS `0.4.0` and `0.4.1` may both be on Blood `0.0.24`. The mapping is a published table (`README`, `version --json`, `CHANGELOG.md`, `docs/COMPATIBILITY.md`). |
| Adoption | The first BloodFS **minor** after a Blood stable release adopts that toolchain (target ≤ 10 business days) and carries any Blood-enabled features/fixes. A patch may adopt a new Blood toolchain only for an urgent security/correctness fix and only if no contract surface and no `formatVersion` change. |
| Old lines | Never re-based. `0.4.x` stays on its pinned Blood version for its support life. |
| Blood breaking BloodFS | Absorbed inside `platform/*` (§5). If a Blood change is a regression for BloodFS, BloodFS stays on the old pin and reports the Blood bug; no user-visible contract change. |
| Canary | `blood-canary.yml` runs weekly and on Blood releases against the newest Blood toolchain: `blood toolchain install`, edit pin in a throwaway branch, `blood pkg update`, `blood rewrite --to <ver> --apply --allow-dirty`, `blood check`, `blood test`; opens an issue on failure. Catches Blood breaks before BloodFS has to adopt them. |
| Blood `UPGRADE.md`/`api-diff.txt`/`migrations` | Maintainers read them at `~/.blood/toolchains/v<X.Y.Z>/share/migrations/` (verified path from `blood guide upgrading`); `blood rewrite --to X.Y.Z` applies bundled renames/replacements. |

### 3.3 Git tags, image tags, OCI labels

| Kind | Scheme | Notes |
|---|---|---|
| Git tag | `vX.Y.Z`, `vX.Y.Z-rc.N` | Annotated; release workflow verifies tag == `bloodfs version --json.version` |
| Image immutable | `X.Y.Z` (multi-arch index) | Pin this or the `@sha256:` digest in production |
| Image moving (line) | `X.Y` | Default in `docker-compose.yml`; receives patches. Never crosses compatibility lines |
| Image moving (stable) | `latest` | Quickstart only; never points at rc/nightly; docs recommend `X.Y` or `X.Y.Z` |
| Prerelease | `X.Y.Z-rc.N` | Same source as final; fixtures built only from finals |
| Nightly | `nightly` | Built from `main` with pinned toolchain; **may** carry the next `formatVersion`; not for durable data |
| Blood-aligned | `blood-0.0.24` | Moving convenience tag: newest stable BloodFS built with Blood 0.0.24. Not reproducible; OCI labels are authoritative |
| MCP alias | `ghcr.io/<owner>/bloodfs-mcp:{X.Y.Z, X.Y, latest}` | Thin image over the same rootfs, entrypoint `bloodfs-mcp` |
| No | `0`, `0.5.0-blood-0.0.24`, `stable` | Avoid tag sprawl and ambiguous ordering |

**Release immutability:** a published version (git tag, image digest, archive, fixture) is never modified. Fixes ship as a new patch. GitHub release notes are regenerated only by adding errata.

### 3.4 Channels, cadence, support window

| Channel | Artifact | Cadence | Stability |
|---|---|---|---|
| `stable` | `X.Y.Z`, `X.Y`, `latest` | Patches as needed (critical ≤ 1 week); minors for features or Blood adoption (target ≤ 10 business days after a Blood stable) | Contract applies in full |
| `rc` | `X.Y.Z-rc.N` | At least 3 days before each minor stable; same code, pre-release flag | Contract applies; prerelease may introduce the next `formatVersion` (documented, backup still taken) |
| `nightly` | `nightly` | Daily from `main` | No contract; may be mid-feature; not for durable data |

**Support window.** Security fixes, data-loss/corruption fixes, and critical parity fixes are backported to the **latest stable compatibility line and the immediately previous line** (`0.5.x`, `0.4.x`), for at least **6 months** after the newer line's release. Older lines get no fixes but retain the full forward-upgrade guarantee. Because each line pins one Blood version, a Blood security fix flows to BloodFS through the minor that adopts it; a backport to an older line is possible only if it stays on that line's Blood pin.

### 3.5 What bumps what

| Change | Product version | `formatVersion` | Notes |
|---|---|---|---|
| S3/R2 parity bug fix (now matches spec; even if a user relied on the wrong behavior) | patch | — | Listed under `Fixed` with "parity" label |
| Bug fix, perf, docs, internal refactor, UI-only change | patch | — | No contract change |
| New S3/R2 operation or profile-listed feature; relaxed limit; broader SigV4 acceptance | minor | — or +1 | Additive; `contract --json` diff shows added entries |
| New CLI command/flag, env var, config key, JSON field, log event, MCP tool, profile | minor | — | Additive only |
| New Blood toolchain adoption | minor (patch only for urgent fix) | — or +1 | Default vehicle for Blood features |
| Metadata index engine/schema or payload layout change | minor | **+1** | Auto-migration + backup + fixtures + upgrade matrix |
| Semantics of stored metadata change (e.g. ETag derivation for existing objects) | minor | **+1** | Migration recomputes/records |
| Deprecation announcement | minor | — | Warnings + docs + `contract --json.deprecations` |
| Removal of a deprecated contract surface | **major only** (first possible: `1.0.0`) | maybe +1 | Only after §3.6 window |
| Change to a default (port, host, creds, region, data dir, log format), exit code, Docker contract | **major only** | — | Never in 0.x/1.x |
| UI behavior, DOM, internal API, Wasm/SSR swap | patch or minor (any) | — | Internal |

### 3.6 Deprecation policy

- **Window:** deprecated in minor `X.Y.0`; removal no earlier than the **later** of (a) the next major release and (b) **2 minor releases and 12 months** after the deprecation release. In 0.x nothing is removed; the earliest removal is `1.0.0` (or `2.0.0` for things deprecated after 1.0).
- **Behavior while deprecated:** old surface keeps working identically; new surface exists alongside.
- **Warning surfaces:** first use per process emits stderr `warning: <surface> <name> is deprecated since <ver>; use <replacement>; removal no earlier than <ver>` and log event `deprecation.used`; `bloodfs doctor` reports `config.deprecated` (warn; `--strict` fails); `bloodfs contract --json.deprecations[]` lists `{surface, name, replacement, deprecatedSince, removalNoEarlierThan}`; `CHANGELOG.md` `### Deprecated`; `docs/COMPATIBILITY.md` marks the row.
- **S3 wire:** no deprecations planned — the wire only grows. A deprecated-but-still-accepted request behavior would emit `deprecation.used` in logs (a `Warning` header is optional, not promised). Accepted auth/inputs are never removed outside a major.
- **MCP:** deprecated tools stay callable and get "(deprecated; use X)" in `description` + `tools/list_changed` notification when a replacement ships.

---

## 4. Upgrade mechanics and UX

### 4.1 Binary upgrade in place (same data dir)

**User flow (nothing to do beyond replacing the binary):**

```sh
# 1. replace binary (brew/archive/install script) — same path, same env, same data dir
# 2. optional preflight
bloodfs doctor
# 3. start as usual
bloodfs serve
```

```text
$ bloodfs serve --data-dir /var/lib/bloodfs
bloodfs 0.5.0 (built with Blood 0.0.25)
data dir /var/lib/bloodfs: data format v1 → v2
backup: /var/lib/bloodfs/backups/20270201T101500Z-v1-to-v2 (metadata index, 4.2 MiB)
migration v1 → v2: complete (kv-index-1-to-2, 412 ms)
S3 API   http://127.0.0.1:9000  (profile s3, region us-east-1)
Web UI   http://127.0.0.1:9001  (disable: --no-ui)
Buckets  uploads, assets
ready
```

**Algorithm (normative; implemented in `store.fs`, surfaced by `serve`/`migrate`):**

1. **Resolve config** (flags → env → file → defaults). Invalid → exit 2 before touching anything.
2. **Acquire lock:** `std.sys.Fs.try_lock_path("<data>/bloodfs.lock", .Exclusive)`. Busy → exit 4 with message naming the data dir; `serve` suggests `bloodfs status`. `bloodfs.lock` stays held for the process lifetime; the OS releases flock on any exit/crash, so there is no stale lock. (Children inherit no lock; `migrate` and `serve` are serialized by the same file.)
3. **Inspect `format.json`:**
   - Absent + directory empty/absent → write `format.json` atomically at `max`, create `objects/`, `meta/`, `tmp/`, `run/`, `backups/` → serve.
   - Absent + directory non-empty → exit 5 `not_a_data_dir`; write nothing.
   - `formatVersion > max` → exit 3 (below).
   - `formatVersion == max` → clean stale `tmp/`/`run/` if no live holder → serve.
   - `formatVersion < max` → step 4.
4. **Migration decision:** if `BLOODFS_AUTO_MIGRATE=0` or `--no-migrate` → exit 5 with `bloodfs migrate` instructions (JSON `startup.failed.reason = "migration_required"`). Otherwise migrate.
5. **Preflight:** writable data dir, free space ≥ 2× index + 10% (or 2× payloads + 10% if `layout` changes), backup destination writable, no conflicting journal (if present → recovery first, §step 8).
6. **Backup:** `backups/<UTC-compact>-v<from>-to-v<to>/` containing `manifest.json` (checksums, sizes, from/to, binary versions/timestamps), `format.json`, and a consistent copy of `meta/` (or the current `index.path`; payloads only when `layout` changes, via copy or hardlink). fsync files and directory.
7. **Stage & commit:** write `migration.journal` (`{from, to, next: 1, backup, steps: [...], pid, startedAt}`; atomic, fsynced). For each step `from+1..=to`: build the new tree in a **new directory** (`meta.v2/`; possibly `objects.v2/`), record step completion in the journal, fsync. Then atomically replace `format.json` (tmp + fsync + rename + dir fsync) pointing at the new `index.path`/`layout` and appending `migrations[]`. This single rename is the commit point.
8. **Crash recovery on next open:** journal present + `format.json` still at old version → the old tree and old `format.json` are untouched; delete staged `*.v2` trees (or leave for inspection under `tmp/`) and remove journal, then re-run migration (idempotent). Journal present + `format.json` already at new version → commit succeeded; finish by removing journal and old tree. A journal without backup or with mismatched checksums → exit 5, never guess. `version` and `doctor` surface `recovery-pending` informationally.
9. **Post-commit:** remove old index tree (or move to `tmp/trash` swept later); keep backup; log `migration.completed`; serve.

**Refuse-downgrade behavior (never corrupt, zero writes):**

```text
$ bloodfs serve --data-dir /var/lib/bloodfs          # bloodfs 0.4.3 (supports data format up to v1)
bloodfs: error: data directory /var/lib/bloodfs uses data format v2
  written by: bloodfs 0.5.0 (Blood 0.0.25), 2027-02-01T10:15:00Z
  this binary: bloodfs 0.4.3 (Blood 0.0.24) supports formats v1..v1
  nothing was modified. Upgrade to bloodfs 0.5.0 or newer.
  To roll back: see docs/UPGRADING.md#rolling-back (restore backups/20270201T101500Z-v1-to-v2 with the old binary).
$ echo $?
3
```

With `BLOODFS_LOG_FORMAT=json`, the same failure prints a single `startup.failed` event with `"reason":"data_too_new","exitCode":3,"dataFormat":2,"supportedMax":1`. The exit-3 path performs **no writes at all** (no lock file content change, no tmp cleanup, no state file). Tested by hashing the whole data dir before/after with the old binary.

**Rollback (documented, manual, same-format only):** stop the server; with the old binary, restore `backups/<ts>-v1-to-v2/format.json` and its `meta/` tree under the names that `format.json` declares, remove the new tree and `migrations` entry (the backup's `format.json` is a verbatim copy, so this is "copy backup back"); payloads untouched. This only works across index-only migrations and only until the old server has written data under the new format — after that, rollback loses newer writes. UPGRADING.md says this explicitly and recommends upgrading forward instead.

**Why not downgrade-aware shared formats?** Supporting N-1 readers of a new format doubles the write-path obligations for every future change and encourages rollbacks across semantic changes. Forward-only + backups + explicit refusal is the same posture used by serious local databases and is honest to users.

### 4.2 Commands for "what changed" and upgrade state

#### `bloodfs version [--json]`

Human (first line is stable enough for `grep` in docs, but scripts must use `--json`):

```text
bloodfs 0.5.0 (built with Blood 0.0.25, stable)
  compatibility line 0.5 · contract schema 1 · data formats 1..2 · commit 9f8e7d6 · 2027-02-01
  data dir /var/lib/bloodfs: format v2, current (written by 0.5.0; 1 migration recorded)
```

```json
{
  "schema": "bloodfs.version/v1",
  "version": "0.5.0",
  "compatibilityLine": "0.5",
  "channel": "stable",
  "gitSha": "9f8e7d6c5b4a39281706f5e4d3c2b1a09f8e7d6c",
  "buildDate": "2027-02-01T09:00:00Z",
  "target": "aarch64-apple-darwin",
  "blood": { "version": "0.0.25", "channel": "stable" },
  "contract": { "schema": 1, "since": "0.1.0" },
  "dataFormat": { "min": 1, "max": 2 },
  "mcp": { "protocols": ["2025-06-18", "2025-11-25", "2026-07-28"] },
  "dataDir": {
    "dir": "/var/lib/bloodfs",
    "mode": "filesystem",
    "exists": true,
    "formatVersion": 2,
    "state": "current",
    "writtenBy": { "bloodfs": "0.5.0", "blood": "0.0.25" },
    "migrations": [
      { "from": 1, "to": 2, "by": "0.5.0", "at": "2027-02-01T10:15:00Z", "backup": "backups/20270201T101500Z-v1-to-v2" }
    ]
  }
}
```

`state` ∈ `absent | empty | current | migration-required | too-new | not-a-data-dir | recovery-pending | memory`. `version` exits 0 regardless of `state` (it reports; it does not judge). `dataDir` is omitted only if `--no-data-dir`-like resolution is impossible — never: it is resolved from flags/env/file/defaults, with `exists:false` if missing.

#### `bloodfs status [--json]`

```json
{
  "schema": "bloodfs.status/v1",
  "cliVersion": "0.5.0",
  "running": true,
  "server": {
    "pid": 48213,
    "version": "0.5.0",
    "bloodVersion": "0.0.25",
    "startedAt": "2027-02-01T10:15:02.120Z",
    "uptimeSeconds": 3721,
    "endpoint": "http://127.0.0.1:9000",
    "host": "127.0.0.1",
    "port": 9000,
    "profile": "s3",
    "region": "us-east-1",
    "ui": { "enabled": true, "url": "http://127.0.0.1:9001" },
    "logFormat": "human"
  },
  "data": {
    "mode": "filesystem",
    "dir": "/var/lib/bloodfs",
    "formatVersion": 2,
    "supportedFormat": { "min": 1, "max": 2 },
    "state": "current"
  },
  "buckets": { "count": 2, "names": ["assets", "uploads"] },
  "logRing": { "capacity": 1000, "dropped": 0 }
}
```

When not running: `running:false`, `server:null`, `buckets:null`, `logRing:null`; `data` filled from `format.json` when readable; exit 1. When the data dir is newer (`state:"too-new"`): exit 3, JSON still printed (agents need the reason). `--port N` (without a readable data dir, e.g. memory mode) does a TCP-connect probe and returns `running` true/false with `server` populated only from what the probe/state file provides. Liveness definition: `bloodfs.lock` held + `run/state.json` PID alive + TCP connect succeeds.

#### `bloodfs doctor [--json]`

```json
{
  "schema": "bloodfs.doctor/v1",
  "ok": true,
  "summary": { "errors": 0, "warnings": 1, "passed": 10, "skipped": 1 },
  "build": { "version": "0.5.0", "bloodVersion": "0.0.25", "target": "aarch64-apple-darwin", "dataFormatMax": 2 },
  "checks": [
    { "id": "config.deprecated", "status": "warn",
      "title": "Deprecated config in use",
      "detail": "BLOODFS_LEGACY_OPT is deprecated since 0.5.0 (use BLOODFS_OPT); removal no earlier than 1.0.0.",
      "fix": "Rename the variable in your shell/compose file.", "docs": "docs/VERSIONING.md#deprecation-policy" },
    { "id": "data.migration", "status": "pass",
      "title": "Data format is supported and current",
      "detail": "format v2 (1..2); last migration v1→v2 on 2027-02-01 by 0.5.0; backup backups/20270201T101500Z-v1-to-v2." },
    { "id": "network.api-port", "status": "skip", "title": "API port 9000 is owned by the running server (pid 48213)" }
  ]
}
```

`status` ∈ `pass | warn | fail | skip`. Stable check IDs:

| Check ID | Fail / warn when |
|---|---|
| `config.valid` | fail: config/flag/env cannot be resolved (doctor can still run with `--data-dir` to test a data dir) |
| `config.deprecated` | warn: deprecated env/flag/config key in use |
| `config.unknown` | warn: unknown `BLOODFS_*` env var or unknown config key (fail for config key) |
| `credentials.defaults` | warn: default access/secret key in use (stronger wording when `host` is non-loopback) |
| `network.api-port` | fail: port busy and not owned by a running BloodFS; skip if owned |
| `network.ui-port` | fail: busy and not owned; skipped when UI off |
| `network.exposure` | warn: non-loopback API host, UI enabled on non-loopback host, or default creds + non-loopback |
| `data.dir` | fail: path exists but is not a directory / not readable |
| `data.writable` | fail: cannot create/write (only when server not running); skip otherwise |
| `data.lock` | pass/skip with holder info; never fail because a server is running |
| `data.format` | fail: not a BloodFS data dir or unreadable `format.json`; **exit 3** when newer than binary |
| `data.migration` | warn: migration pending (`migration-required`), backup leftovers, `recovery-pending` |
| `data.disk-space` | warn: less than migration headroom or < 500 MiB free |
| `data.backups` | warn: backups directory large or older than 90 days |
| `server.health` | fail: `run/state.json` says running but lock/PID/TCP disagree (stale state); warn: running server version ≠ CLI version |
| `profile.parity` | warn: settings contradict the active profile (e.g. `r2` profile with region set to `us-east-1` explicitly, S3-only knobs in config, unsupported feature flag requested) |
| `mcp.endpoint` | skip unless `BLOODFS_ENDPOINT` set: warn if endpoint TCP-unreachable |

Exit codes: 0 (no fail; `--strict` → warnings fail), 1 (fail), 2 (usage), 3 (data too new, even with `--json`). Doctor never modifies anything and is safe while the server runs. Sample human line: `[warn] config.deprecated  BLOODFS_LEGACY_OPT is deprecated since 0.5.0; use BLOODFS_OPT (removal no earlier than 1.0.0)`.

#### `bloodfs migrate [--check] [--json]`

Default action: apply pending migrations offline. `--check`: report only. Refuses with exit 4 if the lock is held (server running). JSON:

```json
{
  "schema": "bloodfs.migrate/v1",
  "dataDir": "/var/lib/bloodfs",
  "from": 1, "to": 2,
  "supported": { "min": 1, "max": 2 },
  "status": "migrated",
  "backup": "/var/lib/bloodfs/backups/20270201T101500Z-v1-to-v2",
  "steps": [ { "id": "kv-index-1-to-2", "description": "Rebuild metadata index into meta.v2", "durationMs": 412 } ],
  "journalCleared": true
}
```

`status` ∈ `up-to-date | migration-required | migrated | too-new | locked | not-a-data-dir | failed`. Exit codes: without `--check`: 0 migrated/up-to-date, 3 too-new, 4 locked, 5 blocked/failed. With `--check`: 0 up-to-date, 1 migration-required, 3, 4, 5.

### 4.3 Docker upgrade flows

`docker-compose.yml` (shipped at repo root, usable as-is):

```yaml
services:
  bloodfs:
    image: ghcr.io/<owner>/bloodfs:0.5        # moving patch tag of the 0.5 line; pin 0.5.0 or a digest for full reproducibility
    ports:
      - "127.0.0.1:9000:9000"                 # S3 API — loopback only by default
      - "127.0.0.1:9001:9001"                 # Web UI — loopback only; remove or set BLOODFS_UI=off to disable
    environment:
      BLOODFS_PROFILE: s3
      BLOODFS_ACCESS_KEY: bloodfs
      BLOODFS_SECRET_KEY: ${BLOODFS_SECRET_KEY:-bloodfs-dev-secret}
      BLOODFS_BUCKETS: uploads
    volumes:
      - bloodfs-data:/data
    restart: unless-stopped
    healthcheck:
      test: ["CMD", "/usr/local/bin/bloodfs", "healthcheck"]
      interval: 10s
      timeout: 3s
      retries: 3
      start_period: 5s

volumes:
  bloodfs-data:
```

**Patch upgrade (same line):** `docker compose pull && docker compose up -d` — same `formatVersion`; nothing to migrate; healthcheck goes green; no downtime beyond the container restart.

**Line upgrade (may migrate):**

```sh
# 0. read what changes (docs ship inside the image; no network needed beyond the pull)
docker run --rm --entrypoint cat ghcr.io/<owner>/bloodfs:0.5 /usr/share/bloodfs/CHANGELOG.md
# 1. bump the tag in compose (0.4 -> 0.5 or 0.4.9 -> 0.5.0) and pull
docker compose pull
# 2. optional: offline preflight on the stopped volume
docker compose stop
docker compose run --rm bloodfs doctor
docker compose run --rm bloodfs migrate --check
# 3. up; serve migrates automatically (backup appears in the volume under /data/backups)
docker compose up -d
docker compose logs -f bloodfs      # expect: server.migrating, migration.completed, server.ready
# 4. verify
docker compose ps                   # healthy
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:9000/   # 403 (S3 XML), not connection refused
```

**Downgrade on Docker:** changing the tag back after a format bump yields a restart loop whose logs contain `startup.failed` with `"reason":"data_too_new","exitCode":3` and the human explanation. Restarting does not corrupt anything (zero writes). Recovery is either upgrade forward or the manual backup restore in `UPGRADING.md`. Docs call this out next to the `latest` warning.

**Image hygiene:** labels, SBOM (`application/vnd.cyclonedx+json` attestation), build provenance attestation, and keyless signature on the digest (per `04-license-strategy.md §6.6`). `nightly` never carries `latest`; `latest` moves only after `release.yml` finishes all gates.

### 4.4 In-place upgrade test strategy

**Golden data-dir fixtures.**

- **Producer:** the release job of every stable version builds fixtures using only the freshly built **released binary** and black-box S3 calls (AWS CLI + a small scripted SigV4 client; never internal APIs, never hand-edited). Artifact: `bloodfs-fixtures-<version>.tar.zst` attached to the GitHub release, plus an entry in `fixtures/registry.json` (committed by the release PR/bot): `{version, dataFormat, bloodVersion, sha256, sizeBytes, createdAt, url}`.
- **Fixture content (small, adversarial, deterministic keys/values):** two buckets; zero-byte object; small text and binary objects; a 6 MiB object (multipart 5 MiB + 1 MiB, completed); keys with spaces, `+`, `%`, non-ASCII (`héllo/世界.txt`), a 1,024-byte key, `a/b` vs `a//b` vs `a/b/`, uppercase/lowercase pairs (`A` vs `a`), leading/trailing dots; user metadata (mixed case keys → lowercased), `Content-Type`/`Cache-Control`/`Content-Disposition`, `Content-MD5`; a copy-created object; a deleted object (tombstone behavior); CORS config on one bucket (if profile supports it at that version). Written twice by two fresh binary runs; manifests must be byte-identical (fixtures are deterministic).
- **Manifest (`manifest.json`, fixture schema `bloodfs.fixture/v1`):** bucket list + creation order-independent expectations; per object: `key`, `size`, `sha256(body)`, `etag`, `contentType`, `metadata`, `lastModified` (recorded, not compared for equality across versions), and for multipart `parts[]` (part numbers, sizes, ETags); expected `ListObjectsV2` pages for `prefix/delimiter/max-keys/start-after` cases; CORS JSON. Plus the fixture's `formatVersion` and `bloodVersion`.
- **Consumer (`fixtures/verify.sh`):** takes `--from <fixture dir>` and runs against the candidate: copies the fixture to a temp dir, records a tree hash, starts candidate `serve` on an ephemeral port, waits for `status --json.running`, verifies every manifest expectation through S3 (GET bytes → sha256, ETag, headers, metadata, listing pages, multipart `ListParts`); then compares "before" manifest (old semantics) with "after" (same); stops the server; checks `format.json.formatVersion == candidate.max`, `migrations[]` recorded, backup present if migrated.

**Upgrade matrix (`upgrade.yml`):**

| Dimension | Values |
|---|---|
| Old versions | **All** entries in `fixtures/registry.json` (every stable ever). PRs: oldest, each `formatVersion` boundary's oldest and newest, previous stable. Nightly/release: full matrix |
| Candidate | PR build (from source with pinned toolchain) for PRs; release-candidate binary / image for releases |
| Scenarios per pair | (1) auto-migrate + full manifest verify; (2) `--no-migrate` on a format-bumping pair → exit 5, tree hash unchanged; (3) `migrate --check` exit codes; (4) `migrate` then `serve`; (5) idempotent re-run (second `serve` sees current, no backup); (6) concurrent second `serve` → exit 4; (7) `SIGKILL` during migration at each injected failpoint (`BLOODFS_TEST_FAILPOINT=after_backup|after_step:N|before_commit|after_commit`, compiled only when `-Dtest-build`/const flag; never in release binaries) → old format intact and old binary opens it (before commit) or new format intact (after commit), next start recovers; (8) downgrade: old binary on migrated dir → exit 3 + tree hash unchanged; (9) Docker: previous image → new image on the same named volume in a throwaway DinD/compose job. |

**Runtime:** fixtures are ≤ ~12 MiB each; the full matrix is minutes, run nightly and as a release gate. Adding a release adds one row — the matrix is O(releases), not O(releases²) per release.

### 4.5 API contract tests as the release gate

**Suite (`contract/suite/`, black-box, endpoint + creds + profile as inputs):**

| Component | What it proves |
|---|---|
| Raw HTTP SigV4 vectors | Canonical request/string-to-sign/signature against static AWS test vectors, header + query auth, streaming chunked, `UNSIGNED-PAYLOAD`, skewed clock, wrong region, tampered headers, presign expiry (profile-specific code) |
| AWS CLI v2 scripts | `aws s3 mb/ls/cp/sync/rm`, `--endpoint-url`, multipart thresholds, `presign`, `s3api` ops, error output |
| boto3 suite | High-level + client ops, paginators, transfer manager (multipart), conditional writes (`IfNoneMatch="*"`), checksum modes, presigned URLs |
| @aws-sdk/client-s3 (Node) suite | `forcePathStyle: true` path, middleware, streaming bodies, checksum behavior, abort |
| Presign + CORS (raw HTTP) | Preflight `OPTIONS`, `Access-Control-*` headers, presigned GET/PUT from a browser-like Origin, expired URL error shape |
| Ceph `s3-tests` subset | Pinned upstream commit, explicit test list + `known-skips.json` (reason + profile + since); broadest S3 edge-case coverage. (Requires Ceph-specific config for some tests; the pinned subset is curated. Upstream behavior UNVERIFIED offline) |
| Invariants | No proprietary endpoints on 9000 (`/_health`, `/healthz`, `/minio/health/live`, `/metrics`, `/_admin` answered as S3 paths); unknown ops → XML `NotImplemented`; every error body parses as S3 `<Error>`; no response leaks secrets; no trap/101 on malformed inputs/fuzz corpus |
| Semantic checks | ETag/checksum correctness, conditional request matrix, multipart part replacement/abort semantics, list pagination ordering and delimiters, metadata round-trip, Range/partNumber reads |

Every case emits a canonical result record: `{case, profile, status: pass|fail|skip, httpStatus?, s3Code?, normalizedDigest?}` (normalization: XML element order as emitted, whitespace-trimmed `<Message>` elided, volatile fields — `RequestId`, `Date`, `LastModified`, `ETag` for random bodies — replaced by placeholders).

**Gate (`contract.yml`):**

1. Run suite against **previous stable** (pulled by image digest from GHCR, `linux/amd64`) and **candidate** on identical inputs, for both `s3` and `r2` profiles (two instances, separate data dirs).
2. `tools/contract/diff.py`: diff canonical results. Pass if empty; otherwise the diff must match an entry in `contract/changes/v<target>.md` (`--allow-file`, entries carry case id, old/new result, rationale, `approved-by`). The PR must carry the `contract-change` label and CODEOWNERS approval; an unapproved difference fails.
3. `bloodfs contract --json` diff (previous frozen `contract/releases/<ver>.json` vs candidate): semver-aware checker permits only additions (new commands/flags/env/ops/tools/events/fields); any removal/rename/retype fails unless listed as an allowed removal at a major release.
4. JSON Schema diff for every `schemas/*.schema.json`: additive-only check within `v1` (no removed/renamed/retyped properties, no new `required` fields on outputs, no removed enum values).
5. On success, the candidate's contract snapshot is frozen to `contract/releases/<version>.json`; the compatibility matrix `compat-<version>.json` is generated and attached to the release; `docs/COMPATIBILITY.md` is regenerated in the release commit and must be clean.

**Compatibility matrix artifact (`compat-<version>.json`, human view in `docs/COMPATIBILITY.md`):**

```json
{
  "schema": "bloodfs.compatibility/v1",
  "version": "0.5.0",
  "bloodVersion": "0.0.25",
  "dataFormat": { "min": 1, "max": 2 },
  "contractSchema": 1,
  "profiles": {
    "s3": { "operations": { "s3.ListObjectsV2": { "status": "full", "since": "0.1.0" }, "s3.GetObjectTagging": { "status": "full", "since": "0.3.0" }, "s3.SelectObjectContent": { "status": "unsupported", "since": "0.1.0" } },
            "limits": { "keyBytes": 1024, "metadataBytes": 2048, "singlePutBytes": 5368709120, "partsMax": 10000 } },
    "r2": { "operations": { "s3.ListObjectsV2": { "status": "full", "since": "0.1.0" }, "s3.PutBucketAcl": { "status": "unsupported", "since": "0.1.0" } },
            "limits": { "keyBytes": 1024, "metadataBytes": 8192, "singlePartBytes": 5363466240, "objectBytes": 5496215961600, "partsMax": 10000 },
            "region": { "default": "auto", "aliases": ["", "us-east-1"] } }
  },
  "upgrade": { "fixturesFrom": ["0.1.0", "0.2.0", "0.3.0", "0.4.0", "0.4.1"], "testedTo": "0.5.0", "downgradeRefused": true },
  "tests": { "suiteDigest": "sha256:…", "cases": 812, "passed": 812, "failed": 0, "skipped": 37, "diffVsPreviousStable": "none" }
}
```

`docs/COMPATIBILITY.md` is generated from this JSON: an operations × profile table with status and "since" version, limits, upgrade-tested versions, planned/unsupported list, and the exact tool versions used (AWS CLI, boto3, @aws-sdk/client-s3, s3-tests commit). **Do not edit by hand** header at the top.

---

## 5. The "internals may change" boundary and port/adapter architecture

### 5.1 What BloodFS developers may change in a Blood upgrade

| May change freely (with format rules) | Must not change (contract) |
|---|---|
| Module/file layout inside layers; `std.*`/`pkg/*` version and API usage (confined to `platform/*`); `needs`/`provide`/grants wiring; error types inside a layer | Wire behavior, XML shapes, status/error codes, SigV4 acceptance, limits (§2.1) |
| Metadata index engine (`pkg/kv` → `pkg/bsqlite` → custom), index schema, WAL/compaction internals; payload-file naming **only** with `formatVersion` + migration | `format.json` semantics, forward migration guarantee, downgrade refusal, backup rule, payload bytes being raw |
| HTTP server internals (`pkg/http` today; future server, HTTP/2, reactor/worker split, streaming implementation) | Ports, no-proprietary-endpoints invariant, drain-on-signal behavior, trap-free request handling |
| JSON encode/decode implementation, logging backend, crypto primitives, time formatting internals, config loader internals | JSON `schema` ids and field names; log envelope/events; env/defaults/precedence; redaction; clock/skew semantics |
| UI implementation: SSR HTML today, Wasm (`pkg/ui` web) or anything later; DOM, assets, internal API | UI port + disable behavior + "no feature depends on UI" + UI writes go through `store.Storage` |
| MCP transport internals (staying on `pkg/mcp`/stdio) and tool handler implementations | MCP tool names, schemas, annotations, error model, `serverInfo` |
| Performance work, batching, caching (in-memory only; no on-disk caches that change format without `formatVersion`) | Data durability ordering (payload durable before index commit; atomic `format.json` swap) |

### 5.2 Workspace structure (Blood workspace members, not one giant package)

**Why multi-package workspace:** Blood's `caps` are enforced per package (verified in a scratch workspace, Appendix A): a `caps: []` package cannot depend on a package that declares `.Net`; every `pkg` dependency needs `Dep { caps }` plus a root `Grant` in `workspace.blood`. That makes the dependency rule *compiler-checked*: `domain` and `wire` and `profiles` literally cannot import `platform.http` or provide host layers. A single package would lose that wall and couple every Blood API change to the whole tree. At the same time, packages stay coarse (≈ 12–15 members), with folders/files inside them — Blood's own guidance folds 3+ `x_*` files into `x/` and keeps one namespace per package.

```text
bloodfs/                                  # repo root (workspace root)
├── workspace.blood                       # toolchain: "0.0.24"; members; grants
├── package.lock  blood-lint.json
├── app/
│   ├── bloodfs/                          # package "bloodfs", entry "bloodfs.main" — CLI, wiring, presenters
│   └── bloodfs-mcp/                      # package "bloodfs-mcp", entry "bloodfs_mcp.main" — MCP stdio server
├── domain/                               # package "domain", caps: []  — pure S3 semantics & model
│   ├── bucket.blood  object.blood  multipart.blood  listing.blood  conditions.blood  range.blood  errors.blood
├── wire/                                 # package "wire" — protocol codecs & auth (pure)
│   ├── xml/                              # S3 request/response XML codecs, error rendering
│   ├── sigv4/                            # canonical request, string-to-sign, chunked streaming verifier (HMAC via platform.crypto)
│   └── http/                             # header <-> domain mapping, status mapping
├── profiles/                             # package "profiles" — pure policy tables (s3.blood, r2.blood, limits.blood)
├── store/                                # package "store" — `Storage` service, types, errors, format.json schema, migration planner
├── store/fs/                             # package "store.fs" — FsStore: payload files, atomic writes, locking, migrations, index glue
├── store/memory/                         # package "store.memory" — MemStore (MemFs-backed) for BLOODFS_DATA_DIR=memory + tests
├── platform/                             # the ONLY place that imports std.* / pkg/* — thin adapters
│   ├── http/                             # pkg/http: listener (loopback vs ANY), server, request/response, SSE
│   ├── fs/                               # std.sys.Fs: atomic write, fsync, rename, lock_path, walk
│   ├── crypto/                           # std.crypto HmacSha256/Sha256, ct_eq, random, hex
│   ├── time/                             # std.time + pkg/time: UTC now, RFC3339/IMF-fixdate formatting
│   ├── json/                             # std.json wrappers, canonical JSON helpers
│   ├── config/                           # pkg/config + pkg/toml: layered snapshot, provenance, redaction
│   ├── log/                              # std.Log + pkg/log Ring/Stderr sinks
│   ├── terminal/                         # pkg/tui + pkg/terminal (only app `tui` depends on it; optional)
│   └── index.kv/                         # pkg/kv adapter behind store's Index interface (swappable)
├── ui/
│   └── web/                              # package "ui.web" — SSR pages, static assets, SSE, internal API (no contract)
├── contract/  schemas/  fixtures/  tools/  skills/bloodfs/  docs/  examples/  .github/
```

`workspace.blood` sketch:

```blood
Workspace {
    toolchain: "0.0.24"
    members: [
        "domain", "wire", "profiles",
        "store", "store/fs", "store/memory",
        "platform/http", "platform/fs", "platform/crypto", "platform/time",
        "platform/json", "platform/config", "platform/log", "platform/index.kv",
        "ui/web", "app/bloodfs", "app/bloodfs-mcp"
    ]
    grants: [
        // one Grant per pkg-backed platform package, e.g.
        Grant { via: ["platform.http", "http"], caps: [.Clock, .Fs, .Net, .Process, .Random, .Scheduler] }
        // ...remaining grants for fs/crypto/json/config/log/index.kv/terminal
    ]
}
```

### 5.3 Boundaries (services, not class hierarchies)

| Boundary | Kind | Notes |
|---|---|---|
| `store.Storage` | Blood `service` + `layer store.Fs: store.Storage`, `layer store.Memory: store.Storage` | Mirrors `std.sys.Fs` / `MemFs`. Primitives, not S3 verbs: buckets (`create`, `get`, `delete`, `list`), objects (`head`, `get`/stream, `put` from temp file or bytes, `delete`, `list` with prefix/delimiter/cursor), multipart staging (`create_upload`, `put_part`, `get_part`, `list_parts`, `complete_upload`, `abort_upload`, `list_uploads`), conditional commits (`put_if(condition, …)` atomic), config docs (CORS etc.), `format_version`, `backup`. Domain composes S3 verbs from these. |
| `store.Index` (internal to `store.fs`, adapter `platform.index.kv`) | Service hidden behind `FsStore` | `get/put/delete/scan_prefix/commit(batch)/snapshot` on keys `b:<bucket>`, `o:<bucket>\0<key>`, `u:<bucket>\0<uploadId>`, `p:<bucket>\0<uploadId>\0<part>`. Swapping `pkg/kv` → `pkg/bsqlite` touches `platform.index.kv` + `store.fs` glue only. |
| `domain` | Pure functions over owned data | Request validation, bucket/key rules, conditional evaluation, listing pagination/delimiter logic, multipart assembly plan, state transitions, ETag derivation inputs, authorization decisions. No `needs` (CI lint: no `needs {` and no `std.sys`/`platform.`/`pkg.` references in `domain/`, `wire/`, `profiles/`; `caps: []` provides the rest). |
| `wire.sigv4` | Pure canonicalization; HMAC/hex/`ct_eq` via `needs { platform.crypto }` or injected functions | Deterministic test vectors; no clock access (time passed in) → unit tests need no capabilities. |
| `profiles` | Pure data tables | `s3`, `r2`; `profiles.lookup(profile)` returns limits, flags, error mappings, region rules. `wire`/`domain` consult tables, never `if profile == "r2"` scattered in code. |
| `platform.*` | Thin adapters + BloodFS-owned types | Rule: **no Blood type from `std`/`pkg` appears in any public signature outside `platform/*`** (owned request/response/stream/error types at the boundary). When Blood renames a method or moves a type (e.g. `ui.motion` → `motion`, `http.SafeHtml` → `pkg/html` in Blood 0.0.23/0.0.24 — real examples from Blood's release notes), the fix is inside `platform/`. |
| `ui.web` | Presentation | Depends on `domain`, `profiles`, `store` types; HTML built with `pkg/html` (behind `platform` or thin direct use allowed only here); reads the log ring from `platform.log`; no direct filesystem access except through `Storage`. |
| `app/bloodfs` | Composition root | Parses CLI (`std.os.args`/`std.sys.Env`), resolves config, chooses `provide` layers (`store.Fs`/`store.Memory`, `platform.http` loopback vs any, `ui.web` on/off, control listener), implements command presenters (`status/version/doctor/...` JSON structs `@derive(std.Json)` with `rename_all: "camelCase"`). `main() -> u8` returns exit codes; never `std.os.exit`. |
| `app/bloodfs-mcp` | Separate binary | `pkg/mcp` + `pkg/mcp/stdio` + HTTP S3 client via `platform.http` (client with `allow_http`, `allow_private_ips`). Never touches `store` or the data dir. |

Dependency direction (acyclic): `app → {ui, store.fs, store.memory, wire, profiles, domain, platform.*}`; `ui → {store, domain, profiles, platform.*}`; `store.fs → {store, domain, platform.*}`; `store → domain`; `wire → {domain, profiles, platform.crypto}`; `profiles → ∅`; `domain → ∅`; `platform.* → Blood std/pkg only`.

### 5.4 Why a Blood upgrade becomes mechanical — runbook and metric

**Maintainer runbook: adopt Blood `X.Y.Z`** (also in `docs/UPGRADING.md` Part B):

1. `blood toolchain install X.Y.Z`; confirm `blood --version`; edit `toolchain: "X.Y.Z"` in `workspace.blood`.
2. Read `~/.blood/toolchains/vX.Y.Z/share/migrations/UPGRADE.md` and `api-diff.txt` (`blood guide upgrading`). Note package moves/renames, new required `grants`, removed/changed APIs.
3. `blood pkg update && blood pkg fetch` (moves `.Blood` locks to the new tag; edit `deps`/`grants` in `platform/*/package.blood` + `workspace.blood` when packages moved or split — verify with `blood pkg why`).
4. `blood rewrite --to X.Y.Z --apply` (from a clean git tree; `--allow-dirty` in a throwaway branch for canary) for bundled renames/replacements; commit.
5. `blood check platform/` → fix compile errors in `platform/*` first (expected); then `blood check` for the whole workspace. Any error outside `platform/` is "ripple": fix by restoring the wrapper's signature/behavior, not by editing domain/wire (root cause is an adapter leak).
6. `blood lint --fix` (preview with `--dry-run`), `blood check`, `blood test`, `blood build bloodfs.main`, `blood build bloodfs_mcp.main`.
7. Run `contract/suite` against previous stable and candidate; run `upgrade.yml` against all fixtures. Expected contract diff: empty (a Blood bump must not change behavior). If a Blood change alters behavior (e.g. HTTP header casing, JSON number formatting, time formatting), fix the adapter, not the test.
8. PR body auto-filled with **ripple report**: `blood: 0.0.24 → 0.0.25`, `platform files changed: N`, `files outside platform/: M (list)`, `contract diff: none`, `fixture matrix: all pass`. Reviewer attention is proportional to M.
9. Release notes record the new pin and any adapter notes; `package.lock` and `workspace.blood` changes are the audit trail.

**Ripple metric:** the goal is `M = 0` for typical Blood bumps and small, reviewed exceptions when Blood changes cross-cutting behavior (e.g. a new `std.json` escaping rule). A "Blood upgrade health" table in `docs/UPGRADING.md` logs each bump (Blood version, BloodFS version, platform files changed, ripple count, notes). If ripple grows, the fix is to strengthen `platform/`.

**Canary (`blood-canary.yml`)** runs the same steps against each new Blood toolchain (weekly + on Blood release) and reports compile errors grouped by layer before BloodFS has to adopt it; breakage in `platform/` only is a normal, small PR.

### 5.5 Blood-specific facts that shape the architecture (all verified locally)

| Fact | Consequence for BloodFS |
|---|---|
| `http.serve` listens on `127.0.0.1` only; `http.serve_with(port, ServeOptions { addr: http.ANY_ADDR }, …)` / `http.listen_on(ANY_ADDR, …)` for all interfaces; `ServeOptions.drain_ms` default 5000 | `platform.http` exposes one `listen(host, port)` that maps `127.0.0.1` → loopback and `0.0.0.0` → `ANY_ADDR`; drain behavior comes from the adapter |
| `pkg/http` server helpers: `serve_on_signals(listener, signals, …)`, `BoundServer`, `Exchange`, `WorkerPool`, SSE, `begin_chunks/write_chunk/finish_chunks`, `PreparedReply` | Streaming GET/PUT, multipart assembly, presigned downloads, and UI SSE all have supported primitives; isolate them in `platform.http` because their APIs are the most likely to move |
| A trap in a handler exits the process with status 101 and skips `defer` (documented in `pkg/http`) | Wire layer must be trap-free on request data (`get_view`, `checked_*`, explicit bounds); fuzz corpus in CI; Docker `restart: unless-stopped` is a safety net, not the strategy |
| `pkg/http` client refuses cleartext `http://` and private IPs unless `allow_http: true` / `allow_private_ips: true` | `bloodfs-mcp` and contract tests must enable both deliberately (config lives in `platform.http` client adapter) |
| `std.crypto` (HmacSha256, Sha256, `ct_eq`, random) and `pkg/http` TLS are explicitly "pre-alpha, unaudited, not for production" | Local-dev/CI positioning is honest: plain HTTP only in 0.x, loopback default, no TLS listener, `SECURITY.md` states SigV4 compatibility is not a hardened security boundary. SigV4 verification uses `std.crypto.ct_eq` for signature comparison |
| `pkg/kv` is a crash-safe embedded LSM (WAL, `CURRENT/MANIFEST`, `LOCK`, `Stable` fsync modes, `KvDb` is linear, `open` takes an exclusive `LOCK`) | Strong default index engine for `platform.index.kv`; its `LOCK` is internal to `meta/`, separate from BloodFS's data-dir `bloodfs.lock` (`std.sys.Fs.lock_path`/`try_lock_path`, flock) |
| `std.sys.Fs.lock_path` / `try_lock_path` (flock), directory fsync/rename primitives, `std.sys.Signals` | Data-dir lock and atomic replace primitives exist in `std`; wrap in `platform.fs` |
| `pkg/config`: layered loader, provenance, `std.Redacted`, accumulated errors | Direct fit for flags/env/TOML precedence and secret-safe errors; wrap in `platform.config` |
| `pkg/log`: `Ring`, `Stderr`, `File`, `Filter`, `With` over `std.Log` | Ring buffer + stderr/stdout sinks reuse these behind `platform.log`; the `bloodfs.log/v1` envelope stays BloodFS-owned |
| `pkg/semver`, `pkg/toml`, `pkg/html`, `pkg/mcp`, `pkg/mcp/stdio`, `pkg/verify`, `pkg/tui`, `pkg/terminal` | Version checks/config/HTML UI/MCP/TUI/property tests all exist in Blood; no external non-Blood dependencies needed (keeps the `ffi` guard at zero, per `04-license-strategy.md`) |
| Blood 0.0.23/0.0.24 churn (examples from `releases/v0.0.23.md` and `migrations/to-0.0.24.blood`): HTML builder moved `http.SafeHtml`→`pkg/html`, `ui.motion.*`→`motion.*`, non-place `mut` arguments refused, `mut`/`move` call-site rules, `namespace` requirements for external packages | Each of these would otherwise touch dozens of files; each is absorbed by `platform/*` plus a `blood rewrite --to` pass |
| Release targets: `linux-x64` (x86-64-v3/AVX2), `linux-x64` baseline (`BLOOD_CPU=generic`), `linux-arm64`, `macos-arm64`, `windows-x64` (experimental); no musl release archives; compiler archive gated at glibc ≤ 2.27, tool table lists glibc 2.34+ | Docker: glibc base, build with `BLOOD_CPU=generic`; binary archives for Linux/macOS, Windows later (open Q6). Release CI must verify `ldd` shows only libc/libm (etc.) and that the binary runs on the oldest supported distro (e.g. debian:12-slim, ubuntu:22.04) |
| Workspace `caps`: `Dep { caps }` + root `Grant` required; `caps: []` package cannot depend on `.Net` package (verified); `caps` does not restrict caller-passed `needs` | Compiler enforces the layer wall; domain purity additionally enforced by a lint script forbidding `needs {`/`std.sys`/`pkg.`/`platform.` in `domain/`, `wire/`, `profiles/` |

---

## 6. AI-agent usability contract

### 6.1 `SKILL.md` (installed at `skills/bloodfs/SKILL.md` in repo, copied to `/usr/share/bloodfs/skill/` in images)

Budget: **≤ 2,500 tokens / ~180 lines** for `SKILL.md`; detail moves to `references/`. Structure:

| Section | Content (token-lean) | ~Lines |
|---|---|---|
| Frontmatter | `name: bloodfs`; `description` with concrete triggers: local S3/R2 emulator, port 9000, buckets/objects, presigned URLs, `bloodfs` CLI, BloodFS upgrade/doctor | 4 |
| When to use / not | Use for local S3/R2 work and BloodFS state/upgrades. Not for production storage, not for editing the data dir by hand, not for the 9001 UI API | 5 |
| Connect in 30 seconds | Endpoint `http://127.0.0.1:9000`, defaults (`bloodfs` / `bloodfs-dev-secret`, region `us-east-1`; r2 profile: region `auto`), path-style required, env-profile switches, one `aws s3` example, one boto3/client snippet with `endpoint_url`, `forcePathStyle: true`. "Data ops only via standard S3 API/SDKs" | 30 |
| Discover state (JSON only) | Table: `bloodfs status --json` (running? version? data format? buckets), `bloodfs version --json` (binary, Blood version, format range, data-dir state), `bloodfs doctor --json` (problems + fixes), `bloodfs logs --json --follow`, `bloodfs contract --json` (capabilities) — with the 6–8 fields that matter | 25 |
| Safety rules | Never edit/delete files in `BLOODFS_DATA_DIR`; never run `migrate` while `status --json.running` is true (exit 4); never downgrade when `version --json.dataDir.state == "too-new"`; run `doctor --json` before version changes; secrets never in commands (use env) | 15 |
| Profiles & gotchas | `s3` vs `r2` differences table pointer (`references/operations.md`); unsupported ops return `501 NotImplemented` XML; R2 NFC keys, `ExpiredRequest`; no `/_health` on 9000; UI 9001 is not an API | 20 |
| MCP | Tool names + one-line purpose; when to use CLI vs MCP; `serverInfo.version` = BloodFS version | 15 |
| Troubleshooting | Symptom → command → action: exit 3, exit 4, exit 5, connection refused, `SignatureDoesNotMatch` (region/creds/clock), `NoSuchBucket` (`BLOODFS_BUCKETS`), stale CI container | 25 |
| References | Links to `references/cli-json.md` (full schemas), `references/operations.md` (generated matrix), `references/mcp.md`, `references/upgrading.md` | 4 |

Rules for the skill: every command in `SKILL.md` is executed in a doc-test in CI against the built binary; `references/operations.md` and the MCP tool list are generated from `bloodfs contract --json`/`schemas/` (`tools/gen-skill.sh --check`). The skill never hardcodes the operation matrix (it changes every minor); it points at `bloodfs contract --json` and `references/operations.md`.

### 6.2 Discovery rules without proprietary S3 endpoints

| Agent has | How it discovers version / upgrade state |
|---|---|
| Shell + `bloodfs` | `bloodfs status --json`, `version --json`, `doctor --json`, `contract --json` (primary contract for agents) |
| Only MCP (`bloodfs-mcp`) | `initialize`/`server/discover` → `serverInfo.version` (BloodFS version) + `instructions` (one line: "S3 at BLOODFS_ENDPOINT; for upgrade/state details run `bloodfs doctor --json`"); `tools/list` is self-describing. No version/state tool is needed in v1 (candidates if demand appears: `get_server_info` — additive) |
| Container only | OCI labels via `docker inspect`; docs at `/usr/share/bloodfs/`; `docker run --rm IMAGE version --json` |
| Anything else | **Never** port 9001 (internal API), never a custom endpoint on 9000 (does not exist), never read `run/state.json` (internal; may change) |

Agent contract: `status`, `version`, `doctor`, `contract`, `logs` are **read-only**; `migrate` is offline-only and refuses with exit 4 when a server runs; exit codes 3/4/5 are stable and machine-actionable.

### 6.3 JSON documents agents and scripts can rely on

All defined in §4.2 and §2.7: `bloodfs.version/v1`, `bloodfs.status/v1`, `bloodfs.doctor/v1`, `bloodfs.migrate/v1`, `bloodfs.contract/v1`, `bloodfs.log/v1`. Consumers ignore unknown fields. `bloodfs.contract/v1` example (abridged):

```json
{
  "schema": "bloodfs.contract/v1",
  "product": "bloodfs",
  "version": "0.5.0",
  "compatibilityLine": "0.5",
  "blood": { "version": "0.0.25" },
  "surfaces": {
    "wire": { "profiles": ["s3", "r2"], "addressing": ["path-style"], "operations": [
      { "id": "ListObjectsV2", "profiles": { "s3": "full", "r2": "full" }, "since": "0.1.0" },
      { "id": "SelectObjectContent", "profiles": { "s3": "unsupported", "r2": "unsupported" }, "since": "0.1.0" }
    ] },
    "cli": { "commands": [
      { "name": "serve", "json": false, "exitCodes": [0, 1, 2, 3, 4, 5] },
      { "name": "status", "json": "bloodfs.status/v1", "exitCodes": [0, 1, 2, 3] }
    ] },
    "env": [ { "name": "BLOODFS_PROFILE", "default": "s3", "values": ["s3", "r2"], "deprecated": false } ],
    "ports": { "api": 9000, "ui": 9001 },
    "exitCodes": { "0": "ok", "1": "failed", "2": "usage", "3": "data_too_new", "4": "data_locked", "5": "migration_blocked" },
    "jsonSchemas": { "version": "bloodfs.version/v1", "status": "bloodfs.status/v1", "doctor": "bloodfs.doctor/v1", "migrate": "bloodfs.migrate/v1", "log": "bloodfs.log/v1", "contract": "bloodfs.contract/v1" },
    "logEvents": ["server.starting", "server.migrating", "migration.completed", "server.ready", "server.stopping", "server.stopped", "startup.failed", "request.completed", "deprecation.used", "config.warning"],
    "mcpTools": ["list_buckets", "list_objects", "head_object", "get_object", "put_object", "delete_object", "presign_get", "presign_put"],
    "dataFormat": { "min": 1, "max": 2 },
    "deprecations": []
  }
}
```

---

## 7. Repo skeleton and artifact checklist

```text
bloodfs/
├── README.md                      # positioning, non-goals, quickstart, compatibility summary, license/security links
├── LICENSE  NOTICE  THIRD-PARTY-NOTICES.md  TRADEMARK.md   # per 04-license-strategy.md (Apache-2.0; Blood MIT notices)
├── SECURITY.md  CONTRIBUTING.md  CODE_OF_CONDUCT.md  CHANGELOG.md
├── workspace.blood  package.lock  blood-lint.json  .gitignore  .gitattributes  .editorconfig
├── Dockerfile  docker-compose.yml  .dockerignore
├── app/bloodfs/  app/bloodfs-mcp/  domain/  wire/  profiles/  store/  store/fs/  store/memory/  platform/*/  ui/web/
├── contract/
│   ├── CONTRACT.md                # normative human contract (this report §2 distilled, version-less)
│   ├── release-policy.md?         # or folded into docs/VERSIONING.md
│   ├── releases/<version>.json    # frozen `bloodfs contract --json` per release (generated)
│   ├── changes/v<target>.md       # approved contract-change records (required for non-empty diff)
│   └── suite/                     # black-box suite: raw-sigv4/, aws-cli/, boto3/, aws-sdk-js/, presign-cors/, s3-tests/ (list + known-skips), invariants/
├── schemas/
│   ├── version.v1.schema.json  status.v1.schema.json  doctor.v1.schema.json  migrate.v1.schema.json
│   ├── log-event.v1.schema.json  contract.v1.schema.json  mcp-tools.v1.schema.json  format-json.v1.schema.json
├── fixtures/registry.json  fixtures/build.sh  fixtures/verify.sh   # artifacts live on GitHub Releases
├── tools/
│   ├── contract/run.sh  tools/contract/diff.py  tools/contract/check_manifest.py  tools/contract/check_schemas.py
│   ├── compat/generate.py         # compat-<ver>.json -> docs/COMPATIBILITY.md
│   ├── gen-skill.sh               # contract -> references/operations.md; doc-test SKILL.md commands
│   ├── release/*                  # archive build, fixtures, checksums, GHCR tagging, labels check
│   └── ripple-report.sh           # files changed outside platform/ during Blood bumps
├── docs/
│   ├── PLAN.md  ARCHITECTURE.md  VERSIONING.md  UPGRADING.md  COMPATIBILITY.md  AGENT_SETUP.md?  PLATFORM.md?
├── skills/bloodfs/SKILL.md  references/{cli-json,operations,mcp,upgrading,troubleshooting}.md
├── examples/                      # aws-cli.sh, boto3.py, node.mjs, compose/, presigned-upload.html
└── .github/
    ├── CODEOWNERS  PULL_REQUEST_TEMPLATE.md  release/tools.json (release metadata)
    └── workflows/{ci,contract,upgrade,docker,release,nightly,blood-canary,dco,license}.yml
```

| Artifact | Required content | Gate / notes |
|---|---|---|
| `README.md` | One-line positioning ("BloodFS — an S3/R2-compatible object-storage emulator for the Blood language"; not affiliated/endorsed by Anomaly); **non-goals warning** (local-dev/CI only, not production storage, no HA/replication/durability SLA, HTTP only, unaudited crypto, single credential, not 100% of every S3 feature — see COMPATIBILITY); 30-second quickstart (Docker + binary + `aws s3 ls`); default creds table; compatibility & upgrade promise in 5 lines; links to COMPATIBILITY/VERSIONING/UPGRADING/SKILL/CHANGELOG | Reviewed every release for drift |
| `CHANGELOG.md` | Keep a Changelog 1.1.0 + SemVer; `## [Unreleased]`; per release: `### Added / Changed / Deprecated / Removed / Fixed / Security`, an **Upgrade notes** line, **Blood toolchain** (`0.0.24 → 0.0.25`), **Data format** (`1 → 2`, backup path, migration ID), **Contract changes** reference (`contract/changes/v0.5.0.md` or "none"); parity fixes labelled; copy shipped in image and release notes | `tools/release` extracts the section for GitHub release; release fails if missing |
| `docs/PLAN.md` | Scope/non-goals, milestones (0.1 → 1.0), release plan, open decisions with owners, definition of done for 0.x/1.0 | — |
| `docs/ARCHITECTURE.md` | Layers/packages, dependency rules, `Storage`/`Index` boundaries, data-dir layout, migration algorithm, locking, request path (streaming, multipart, conditional commits), threading/worker model, security model, UI architecture, MCP sidecar | Diagram + "what may change" table (§5.1) |
| `docs/VERSIONING.md` | §1 and §3 of this report: promise, axes, compatibility lines, tag scheme, channels, cadence, support window, what-bumps-what, deprecation policy, current compatibility table (BloodFS ↔ Blood ↔ data format) | Normative for maintainers and users |
| `docs/UPGRADING.md` | **Part A (users):** upgrade paths (binary, Docker, compose), automatic migration, backups, rollback caveats, exit codes 3/4/5, exit-code reference, "once forward, stay forward", Docker downgrade recovery, FAQ. **Part B (maintainers):** Blood upgrade runbook (§5.4), canary, ripple log table, migration authoring checklist (step id, backup manifest, failpoints, fixtures, docs), release checklist | Doc-tested commands; linked from error messages and UI |
| `docs/COMPATIBILITY.md` | **Generated** from `compat-<version>.json`: operations × profile with status/since, limits, upgrade-tested fixtures, test tool versions, known meaningful differences from AWS S3 and Cloudflare R2, unsupported list | CI `--check` regenerates and diffs; never hand-edited |
| `contract/CONTRACT.md` | Normative stability rules + surface inventory (this report §1–§2, without version-specific numbers) | Changes need CODEOWNERS |
| `schemas/*.schema.json` | JSON Schema 2020-12 for every `--json` output, log event, MCP tool input/output, `format.json` | Additive-only diff check in CI |
| `skills/bloodfs/SKILL.md` + `references/` | §6.1 | Generated parts checked; commands doc-tested |
| `Dockerfile` | Multi-stage, pinned toolchain + checksum, `BLOOD_CPU=generic`, distroless nonroot, labels, `/data`, executable healthcheck, docs copied | `docker.yml`: labels == `version --json`, healthcheck, nonroot, no shell needed |
| `docker-compose.yml` | §4.3; `X.Y` tag, loopback port publishing, named volume, env template, healthcheck | Used verbatim in Docker upgrade test |
| `.github/workflows/ci.yml` | `blood check`, `blood lint`, `blood test`, builds for linux-x64-baseline, linux-arm64, macos-arm64 (cross/native per runner), unit + loopback integration tests, windowed fault tests | Required PR check |
| `.github/workflows/contract.yml` | §4.5 gate (prev stable vs candidate, both profiles, manifest + schema diffs) | Required PR check + release gate |
| `.github/workflows/upgrade.yml` | §4.4 matrix (PR subset; nightly/release full), failpoint tests, downgrade test, Docker volume upgrade | Required for release |
| `.github/workflows/docker.yml` | buildx multi-arch, labels/SBOM/provenance/signature, push tags on release, image smoke (nonroot, healthcheck, `version --json`, `doctor`) | On `main`, tags, PR (build only) |
| `.github/workflows/release.yml` | Validate tag == version, toolchain pin, run full gates, build archives + `SHA256SUMS.txt`, build/upload fixtures + update `fixtures/registry.json`, attach `compat-<version>.json` + `contract-<version>.json`, extract CHANGELOG notes, publish GitHub release, move GHCR `X.Y`/`latest`/`blood-<ver>` only after gates | Tag `v*` |
| `.github/workflows/nightly.yml` | Build `main`, publish `:nightly`, full contract + upgrade matrices, report | Daily cron; never touches stable tags |
| `.github/workflows/blood-canary.yml` | §3.2/§5.4 canary against newest Blood toolchain; opens/updates an issue with the ripple report | Weekly + Blood release |
| `.github/CODEOWNERS` | Owners for `contract/**`, `schemas/**`, `docs/UPGRADING.md`, `.github/workflows/release.yml`, `profiles/**` | Required reviewers for contract changes |
| `license.yml`, `dco.yml`, `SECURITY.md` | Per `04-license-strategy.md`: allowlist, `ffi` guard (zero), SPDX headers, notices freshness; DCO sign-off; private reporting + scope statement | Required PR checks |

---

## 8. Open questions for the user (max 8, with recommended defaults)

| # | Question | Recommended default |
|---|---|---|
| 1 | **GitHub owner/namespace** for the repo, `ghcr.io/<owner>/bloodfs`, and OCI `vendor`/copyright holder (individual vs company vs org)? | `<owner>` = the same org that owns the BloodFS repo (e.g. `anomalyco` only if Anomaly adopts it as a companion project; otherwise a dedicated org/user). Decide before first `docker push`; everything in this report uses a placeholder. Copyright holder goes in `NOTICE`/SPDX (see `04-license-strategy.md`). |
| 2 | **Name/trademark**: proceed with "BloodFS" and ask Anomaly for written comfort (descriptive "Blood" use, non-affiliation disclaimer, no logos)? | Yes: keep `bloodfs` binary/image names, always pair with the descriptor "S3/R2-compatible object-storage emulator for the Blood language", add non-affiliation line to README/`NOTICE`, never use AWS/Cloudflare/Anomaly marks beyond nominative compatibility statements; be ready to rename brand strings only. |
| 3 | **Default credentials**: fixed documented dev defaults, or generated/required secrets? | Fixed dev defaults `BLOODFS_ACCESS_KEY=bloodfs`, `BLOODFS_SECRET_KEY=bloodfs-dev-secret`, region `us-east-1` (`s3`) / `auto` (`r2`); warn loudly (startup + `doctor`) when defaults are used, especially on non-loopback hosts; never refuse (keeps zero-config Docker quickstart working); `_FILE` variants for real secrets. |
| 4 | **Data-dir default & payload layout**: platform data dirs + hashed plain payload files + index (not a human-readable key mirror)? | Yes. Defaults: `~/.local/share/bloodfs` (Linux), `~/Library/Application Support/bloodfs` (macOS), `%LOCALAPPDATA%\bloodfs` (Windows), `/data` (image). Payload files are raw bytes at `objects/<bucket>/<h2>/<h2>/<sha256(key)>`; keys live only in the index; human-browsable export is a UI/CLI feature, never the storage format. |
| 5 | **UI technology for 0.x** (UI stays internal either way): SSR HTML + progressive enhancement vs a Wasm app from `pkg/ui`? | SSR HTML over `pkg/http` + `pkg/html` with a small hand-written vanilla JS/SSE layer; zero non-Blood frontend build chain; Wasm (`pkg/ui` web) is pre-alpha, adds `wasm-ld`/toolchain weight and a large bundle, and can replace the UI later because it is not contract. |
| 6 | **Baseline, support window, and platform matrix**: guarantee every public release's data dir upgrades forever; fixes for current + previous line? | Fixtures and forward-upgrade guarantee start at the **first public release (0.1.0)** and are never dropped. Fixes: latest line + previous line, ≥ 6 months. Release matrix: `linux-x64` baseline (no AVX2), `linux-arm64` generic, `macos-arm64`, Docker `amd64`+`arm64`; Windows experimental/unsupported until Blood's Windows target matures. |
| 7 | **Blood-aligned tags, auto-migration, and the memory token**: publish `blood-<ver>` moving tags; auto-migrate on by default with backup; `BLOODFS_DATA_DIR=memory` reserved for MemFs? | Yes to all three. OCI labels authoritative; `blood-0.0.24` documented as non-reproducible convenience. Auto-migrate default on with mandatory backup and `--no-migrate` / `BLOODFS_AUTO_MIGRATE=0` escape hatch (exit 5). `memory` (no path separator) = ephemeral MemFs; any value with `/`, `\`, or leading `.` is a path. |
| 8 | **MCP distribution and contract-change authority**: MCP binary in the main image + alias image; who may approve `contract/changes/*` and schema changes? | Ship `bloodfs-mcp` in the main image plus a thin `ghcr.io/<owner>/bloodfs-mcp` alias; stdio only in 0.x. One maintainer group (CODEOWNERS on `contract/**`, `schemas/**`, `profiles/**`) must approve any non-empty contract diff and every `contract/changes/*` record; the release gate cannot be bypassed by a single label without that review. |

---

## Appendix A — Verified local facts (what this report checked)

| Check | Result |
|---|---|
| `blood --version` | `blood 0.0.24 (store vintage #e480e909)` |
| `blood guide packages` | One `package.blood` per package; `workspace.blood` groups members; dot-chained package names for nested boundaries; kebab-case app folders/names; `Dep { caps }` + root `Grant`; `toolchain: "X.Y.Z"` pin; `.Blood` fetch at compiler tag; `blood pkg update/fetch/lock` |
| `blood guide upgrading`, `blood rewrite --list` | `UPGRADE.md`/`api-diff.txt` under `~/.blood/toolchains/v<X.Y.Z>/share/migrations/`; passes: `namespace-semicolon`, `explicit-visibility`, `bare-match-variant`, `leading-dot`, `callable-type`, `attribute-syntax`; `blood rewrite --to X.Y.Z [--apply]`; `blood lint --fix` |
| Blood release notes `releases/v0.0.23.md`, `releases/migrations/to-0.0.24.blood` | Concrete API churn examples (HTML builder move, `ui.motion` → `motion`, non-place `mut` refusal, external `namespace` requirement) |
| `docs/targets.md`, `docs/blood-defaults.md`, `docs/releasing.md`, `.github/release/tools.json` | Targets, `BLOOD_CPU=generic`, x86-64 baseline target, glibc floors, musl caveat, release/tool metadata patterns |
| Scratch workspace experiment (`blood new --workspace`, members `platform/http`, `domain`, `app/bloodfs`) | `Workspace { members: [...] }` requires explicit member folders; `grants` only in root `workspace.blood`; `Dep { caps }` required on direct deps; `caps: []` package rejected when depending on a `.Net` package; `main` needs `provide { std.sys.Host }`; `blood check`, `blood map`, `blood build` succeed |
| `pkg/http/README.md`, `pkg/http/app/routes.blood` | `http.serve` loopback-only; `serve_with` + `ANY_ADDR`; `ServeOptions { addr = LOOPBACK, drain_ms = 5000 }`; signal-aware serving; trap = process exit 101; client `allow_http`/`allow_private_ips`; loopback test call; streaming/chunked/SSE/WorkerPool primitives |
| `pkg/kv/README.md` | Pure-Blood LSM: WAL, MANIFEST/CURRENT, LOCK, `KvDb` linear, crash safety, `Stable` fsync |
| `pkg/mcp/README.md`, `pkg/mcp/package.blood`, `pkg/mcp/stdio/package.blood`, `pkg/mcp/types.blood`, `pkg/mcp/session.blood` | Protocol versions `2025-06-18`, `2025-11-25`, `2026-07-28`; `Tool.Annotations` with `read_only_hint`, `destructive_hint`, `idempotent_hint`, `open_world_hint`; `Tool.Result.text/error/structured`; `Session.Config.new(name, version)` + `instructions`; `max_message_bytes` default 4 MiB; stdio runner specifics |
| `pkg/config`, `pkg/log`, `pkg/semver`, `pkg/verify`, `pkg/tui`, `pkg/time`, `pkg/watch` READMEs | Layered config with provenance + `std.Redacted`; `log.Ring`/`Stderr`/`File`; strict SemVer + Cargo-style reqs; property/model verification; TUI toolkit; TZif time zone handling |
| `std.crypto` (`blood map`) | `HmacSha256`, `ct_eq`, SHA-2 family, AEADs present (all marked pre-alpha/unaudited by Blood) |
| `std.sys.Fs` (`blood map`) | `Fs.lock_path`, `try_lock_path`, `lock_path_within` (flock-based), `Fs.with_lock` |
| `std.json` derive docs | `rename`, `rename_all`, `omit_empty`, `deny_unknown_fields` available for schema structs |
| `04-license-strategy.md` | Apache-2.0 single license, NOTICE/TRADEMARK/THIRD-PARTY-NOTICES, DCO, brand risk mitigation, OCI label `org.opencontainers.image.licenses=Apache-2.0`, SBOM/provenance |
| `00-orchestrator-web-notes.md` | R2 facts: region `auto` with `us-east-1`/empty alias; bucket/object op support lists; checksum support matrix; conditional ops; limits (1,024-byte key, 8,192-byte metadata, 4.995 GiB single part, 4.995 TiB object, 10,000 parts, 1 s–7 d presign); `403 ExpiredRequest`; NFC key normalization |

## Appendix B — External / unverified items

- Exact S3-profile behavior for ACL headers, checksums (`x-amz-checksum-*`, default CRC64NVME on new AWS SDKs), and error-code wording is owned by the S3 parity research + generated `COMPATIBILITY.md`; values in §2.1's profile table for R2 come from `00-orchestrator-web-notes.md`; S3-side counterparts are **UNVERIFIED** here.
- Whether any prebuilt Blood builder container image exists (UNVERIFIED); the Dockerfile plan assumes building from Blood release archives with SHA-256 verification, which is documented in Blood's skill.
- Upstream ceph/s3-tests runtime requirements, version, and how many tests are portable to a non-Ceph endpoint: **UNVERIFIED**; the pinned subset + known-skips file must be established when implementing `contract/suite`.
- Behavior of Blood's HTTP/2 client/server for S3 streaming edge cases (100-continue, chunked trailers, `Expect`) is not assessed here; `wire` tests should pin it before relying on `pkg/http` streaming for SigV4 chunked uploads.
- Docker Hub/GHCR tag immutability settings and GHCR retention policies are external and **UNVERIFIED**; the release workflow must treat published digests as immutable by convention and by test.
