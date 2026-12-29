# BloodFS CLI JSON Output (0.1.0)

`--json` prints **one JSON document on stdout** for `version`, `doctor`, `contract`,
and `migrate`. Diagnostics and warnings go to stderr. Human-readable text is not a
contract; JSON fields are additive within a schema version — ignore unknown fields
and unknown enum values. `bloodfs contract --json` is the authoritative capability
document for the running binary.

Schema IDs in 0.1.0: `bloodfs.version/v1`, `bloodfs.doctor/v1`,
`bloodfs.contract/v1`, `bloodfs.migrate/v1`. `serve --log-format json` emits NDJSON
events with schema `bloodfs.log/v1`.

## Exit codes (stable forever)

| Code | Meaning |
|---|---|
| 0 | Success or positive answer |
| 1 | Failure or negative answer (e.g. `doctor` reports `"ok": false`) |
| 2 | Usage error: unknown command/flag, invalid flag or env value |
| 3 | Data too new: data directory written by a newer BloodFS; nothing written |
| 4 | Data locked: another process holds the data-directory lock |
| 5 | Migration blocked: migration needed but disabled/failed, or not a BloodFS data dir |

JSON is still printed on non-zero exits where a document applies (`doctor` with
errors, `migrate` for `too-new`); always check the exit code too.

## `bloodfs version --json`

```json
{"schema":"bloodfs.version/v1","product":"bloodfs","version":"0.1.0","compatibilityLine":"0.1","blood":"0.0.24","dataFormatMin":1,"dataFormatMax":1,"dataDirState":"ok"}
```

- `version` — BloodFS SemVer; `compatibilityLine` — `0.1`.
- `blood` — pinned Blood toolchain version (`0.0.24`).
- `dataFormatMin` / `dataFormatMax` — data formats this binary can open (`1`..`1`).
- `dataDirState` — observed values in 0.1.0: `not-initialized` (no data dir yet),
  `ok` (readable format within supported range), `too-new` (format newer than this
  binary), `memory` (`--data-dir memory`). Additional states may be added.
- `version` exits `0` regardless of state (it reports; it does not judge). Use
  `dataDirState == "too-new"` to refuse a downgrade.

## `bloodfs doctor --json`

```json
{
  "schema": "bloodfs.doctor/v1",
  "version": "0.1.0",
  "ok": true,
  "dataDirState": "ok",
  "checks": [
    {"name": "data-dir", "status": "ok", "message": "data directory is at formatVersion 1"},
    {"name": "credentials", "status": "warn", "message": "using the documented development credentials (bloodfs / bloodfs-dev-secret); set BLOODFS_ACCESS_KEY and BLOODFS_SECRET_KEY to change them"},
    {"name": "network", "status": "ok", "message": "bound to loopback (127.0.0.1)"}
  ]
}
```

- `ok` is `true` when no check has `status: "fail"`; warnings alone keep `ok` true.
- `checks[]`: `name` (stable identifier: `data-dir`, `data-format`, `profile`,
  `durability`, `credentials`, `network`, `port`, `buckets`, `toolchain`, `writable`, ...),
  `status` (`ok | warn | fail`), `message`. Show `message` to the user; unknown
  check names must be ignored.
- Exit code is `0` when `ok` is true, `1` when `ok` is false (for example a
  `too-new` data directory is reported as a failed `data-dir` check with exit 1).
- `doctor` is read-only and safe to run while the server is running.

## `bloodfs contract --json`

Top-level keys in 0.1.0: `schema`, `product`, `version`, `compatibilityLine`,
`blood`, `profiles`, `operations`, `cliCommands`, `envVars`, `exitCodes`,
`dataFormatMax`, `mcpTools`, `unsupportedOperations`, `features`, `limits`,
`jsonSchemas`, `logFields`, `formats`.

```json
{
  "schema": "bloodfs.contract/v1",
  "product": "bloodfs",
  "version": "0.1.0",
  "compatibilityLine": "0.1",
  "blood": "0.0.24",
  "profiles": ["s3", "r2"],
  "operations": ["ListBuckets", "CreateBucket", "HeadBucket", "DeleteBucket", "GetBucketLocation", "PutBucketCors", "GetBucketCors", "DeleteBucketCors", "ListObjectsV2", "ListObjects", "PutObject", "GetObject", "HeadObject", "DeleteObject", "DeleteObjects", "CopyObject", "CreateMultipartUpload", "UploadPart", "ListParts", "CompleteMultipartUpload", "AbortMultipartUpload", "ListMultipartUploads"],
  "cliCommands": ["serve", "version", "doctor", "contract", "migrate", "help"],
  "envVars": ["BLOODFS_PROFILE", "BLOODFS_ACCESS_KEY", "BLOODFS_SECRET_KEY", "BLOODFS_REGION", "BLOODFS_DATA_DIR", "BLOODFS_PORT", "BLOODFS_HOST", "BLOODFS_BUCKETS", "BLOODFS_LOG_FORMAT", "BLOODFS_MAX_BODY_BYTES", "BLOODFS_MAX_HEAD_BYTES", "BLOODFS_MAX_HEADERS", "BLOODFS_CLOCK_SKEW_SECONDS", "BLOODFS_AUTO_MIGRATE", "BLOODFS_UI", "BLOODFS_UI_PORT", "BLOODFS_PUBLIC_ENDPOINT", "BLOODFS_DURABILITY", "BLOODFS_MAX_INFLIGHT_BYTES", "BLOODFS_MAX_CONNS"],
  "exitCodes": ["0", "1", "2", "3", "4", "5"],
  "dataFormatMax": 1,
  "mcpTools": [],
  "unsupportedOperations": ["ACLs", "tagging", "versioning", "lifecycle", "encryption", "website", "logging", "notification", "replication", "object-lock", "policy", "publicAccessBlock", "ownershipControls", "restore", "select", "attributes", "torrent", "analytics", "metrics", "inventory", "accelerate", "requestPayment", "session", "renameObject"],
  "features": ["sigv4-header", "sigv4-presign", "aws-chunked", "checksums-crc32", "checksums-crc32c", "checksums-crc64nvme", "checksums-sha1", "checksums-sha256", "cors", "virtual-host-localhost", "multipart", "conditional-writes", "range"],
  "limits": {
    "maxKeyBytes": 1024, "maxListKeys": 1000, "maxPartNumber": 10000,
    "minPartSizeBytes": 5242880, "presignMaxExpiresSeconds": 604800,
    "s3MetadataBytes": 2048, "r2MetadataBytes": 8192, "maxBodyBytesDefault": 67108864,
    "maxInflightBytesDefault": 268435456, "maxConnsDefault": 1024
  },
  "jsonSchemas": {"version": "bloodfs.version/v1", "doctor": "bloodfs.doctor/v1", "contract": "bloodfs.contract/v1", "log": "bloodfs.log/v1"},
  "logFields": ["seq", "time", "requestId", "method", "path", "status", "bytesSent", "durationMs", "errorCode"],
  "formats": ["s3", "r2"]
}
```

- Check `operations` before issuing a call: an operation not listed is unsupported
  and returns `501 NotImplemented`. `mcpTools` is empty in 0.1.0 (MCP is planned).

## `bloodfs migrate --json`

```json
{"schema":"bloodfs.migrate/v1","version":"0.1.0","dataDirState":"ok","changed":false,"exitCode":0}
```

- Fields: `schema`, `version`, `dataDirState`, `changed` (whether anything was
  migrated), `exitCode` (mirrors the process exit code). Future versions add
  `backup`/`steps`.
- `migrate --check` is read-only: exit `0` when up to date, `1` when migration is
  required, `3` when data is too new, `4` when locked, `5` when blocked.
- `migrate` without `--check` applies pending migrations offline; it exits `3` on
  too-new data and `4` if a server holds the lock. In 0.1.0 only format 1 exists,
  so `migrate` reports `changed:false`.
- Do not run `migrate` while a server is running on the data directory.

## `serve --log-format json`

`serve` does not take `--json`; use `--log-format json` (or
`BLOODFS_LOG_FORMAT=json`) for NDJSON logs on stdout. Each event includes the
contract fields `seq`, `time`, `requestId`, `method`, `path`, `status`,
`bytesSent`, `durationMs`, `errorCode` (plus `schema: "bloodfs.log/v1"`).
Secrets, `Authorization` values, and presigned signatures are never logged.
