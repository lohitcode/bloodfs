---
name: bloodfs
description: Use BloodFS, a local-dev/CI S3/R2-compatible object-storage emulator on port 9000 written in Blood. Trigger for local S3 or Cloudflare R2 endpoints, buckets/objects/presigned URLs against localhost:9000, the `bloodfs` CLI/server/Docker image, `bloodfs doctor|contract|migrate|version`, S3-compatible CI tests, or BloodFS data-directory/upgrade questions. Not for production storage.
---

# BloodFS

BloodFS is an **S3/R2-compatible object-storage emulator for the Blood language**,
for local development and CI only. One binary/container serves the standard S3/R2 API
on port 9000. Not affiliated with Anomaly, AWS, or Cloudflare.

## When to use

- Run a local S3 (or R2-compatible) endpoint for tests, scripts, or a dev machine.
- Point `aws`, boto3, or other S3 SDKs at `http://127.0.0.1:9000`.
- Check BloodFS health, version, capabilities, or safe upgrade/migration state.

**Not for:** production storage, untrusted networks, editing the data directory, or TLS
termination. The optional human web console on port 9001 (on by default) is not an agent
API — agents use port 9000 and the CLI.

## Connect in 30 seconds

- **Endpoint:** `http://127.0.0.1:9000` (Docker: publish `-p 9000:9000`).
- **Path-style addressing is required** (`http://127.0.0.1:9000/<bucket>/<key>`);
  `<bucket>.localhost` also works. Most SDKs need `forcePathStyle: true`.
- **Default credentials** (public dev values): access key `bloodfs`, secret
  `bloodfs-dev-secret`.
- **Region:** `us-east-1` for profile `s3` (default), `auto` for profile `r2`.
- **Profile:** `BLOODFS_PROFILE=s3|r2`; same operations, different policy table.

```sh
# AWS CLI example (default server creds; r2 profile uses region auto)
export AWS_ACCESS_KEY_ID=bloodfs AWS_SECRET_ACCESS_KEY=bloodfs-dev-secret AWS_DEFAULT_REGION=us-east-1
aws --endpoint-url http://127.0.0.1:9000 s3 mb s3://app-uploads
aws --endpoint-url http://127.0.0.1:9000 s3 cp hello.txt s3://app-uploads/
aws --endpoint-url http://127.0.0.1:9000 s3 ls s3://app-uploads/
```

Ready-to-copy client examples using official AWS SDKs (**Go, Python, JavaScript, Java, Rust, C++**) live in `examples/sdk/` (runnable via `./examples/sdk/run-demos.sh`). End-to-end CLI and S3/R2 contract tests live on the standalone `tests` branch (`https://github.com/lohitcode/bloodfs/tree/tests`).

```python
# boto3 example
import boto3
s3 = boto3.client("s3", endpoint_url="http://127.0.0.1:9000",
                  aws_access_key_id="bloodfs", aws_secret_access_key="bloodfs-dev-secret",
                  region_name="us-east-1")  # "auto" for the r2 profile
s3.put_object(Bucket="app-uploads", Key="hello.txt", Body=b"hello")
```

**Doing data operations:** use only standard S3/R2 calls on port 9000 through the AWS
CLI or a standard SDK. There are no custom verbs or endpoints — `/_health`, `/metrics`,
`/healthz`, `/minio/*` on 9000 are treated as bucket/key paths. Do not call port 9001
(the human web console; internal API) or read data-directory files directly.

## Lifecycle CLI (0.1.0)

| Command | Purpose | `--json` |
|---|---|---|
| `bloodfs serve` (default) | Run the API server in the foreground | — (`--log-format json` for NDJSON logs) |
| `bloodfs version` | Print version, Blood toolchain, data format, data-dir state | yes |
| `bloodfs doctor` | Read-only diagnostics (config, data dir, ports) | yes |
| `bloodfs contract` | Machine-readable capabilities (operations, limits, exit codes, env) | yes |
| `bloodfs migrate [--check]` | Check or apply data-format migrations; offline only | yes |
| `bloodfs help` | Usage | — |

`status` and `logs` are **planned for 0.2** and do not exist in 0.1.0 — do not run
them; use `doctor --json` / `version --json` for state and the server's stderr/stdout
logs. Exit codes: `0` ok, `1` failed, `2` usage/config, `3` data too new, `4` data
locked, `5` migration blocked. JSON details: `references/cli-json.md`.

## Environment variables and flags

| Flag | Env | Default |
|---|---|---|
| `--profile s3\|r2` | `BLOODFS_PROFILE` | `s3` |
| `--host` | `BLOODFS_HOST` | `127.0.0.1` (image: `0.0.0.0`) |
| `--port` | `BLOODFS_PORT` | `9000` |
| `--data-dir DIR\|memory` | `BLOODFS_DATA_DIR` | `~/.local/share/bloodfs` (image: `/data`) |
| `--durability strict\|ordered\|relaxed` | `BLOODFS_DURABILITY` | `ordered` (`strict` = fsync, `relaxed` = no fsync for throwaway CI) |
| `--access-key` | `BLOODFS_ACCESS_KEY` | `bloodfs` |
| `--secret-key` | `BLOODFS_SECRET_KEY` | `bloodfs-dev-secret` |
| `--region` | `BLOODFS_REGION` | profile default |
| `--buckets a,b` | `BLOODFS_BUCKETS` | none (created at startup) |
| `--log-format text\|json` | `BLOODFS_LOG_FORMAT` | `text` |
| `--max-body-bytes` | `BLOODFS_MAX_BODY_BYTES` | `67108864` (64 MiB) |
| `--max-inflight-bytes` | `BLOODFS_MAX_INFLIGHT_BYTES` | `268435456` (256 MiB aggregate cap, shared across `:9000`/`:9001`; `aws-chunked` reserves `2×`) |
| `--max-conns` | `BLOODFS_MAX_CONNS` | `1024` (per listener) |
| `--max-head-bytes` | `BLOODFS_MAX_HEAD_BYTES` | `16384` |
| `--max-headers` | `BLOODFS_MAX_HEADERS` | `64` |
| `--clock-skew-seconds` | `BLOODFS_CLOCK_SKEW_SECONDS` | `900` |
| `--no-migrate` | `BLOODFS_AUTO_MIGRATE=0` | auto-migrate on |
| `--no-ui` | `BLOODFS_UI=off` | UI on at `http://127.0.0.1:9001` (`BLOODFS_UI_PORT` 9001) |
| `--public-endpoint URL` | `BLOODFS_PUBLIC_ENDPOINT` | unset (`http(s)://host[:port]` for virtual-host/Location) |
| — | `BLOODFS_PROFILE_OPS=1` | off (emits per-request stage timings for diagnostics) |

`--name=value` and `--name value` both work. `--json`, `--help`/`-h`,
`--version` are supported.

## Safety rules

- **Never edit, move, or delete files inside the data directory** (`format.json`,
  `index.json`, `index.wal`, `objects/`, `uploads/`). Use S3 calls or `bloodfs migrate`.
- **Never run `bloodfs migrate` while a server is running** on that data dir — it
  exits `4`; stop the server first. Do not start two servers on one data dir.
- **Never downgrade** when `version --json` reports data-dir state `too-new` or
  `serve` exits `3`. Upgrade forward, or restore a backup with the old binary;
  exit-3 runs make zero writes.
- **Do not silently bypass migration blocks.** Exit `5` with `--no-migrate` means a
  migration is required: re-run without it, or inspect `doctor` first.
- **Secrets:** pass credentials via env, never as CLI args in shared logs. Default
  credentials are dev-only; never reuse real keys.
- `doctor`, `version`, and `contract` are read-only and safe while the server runs.
- Prefer `--data-dir memory` for throwaway test runs.

## Profiles and gotchas

| | `s3` | `r2` |
|---|---|---|
| Default region | `us-east-1` | `auto` (`""`/`us-east-1` alias to `auto`) |
| `GetBucketLocation` | configured region | `auto` |
| User metadata limit | 2,048 bytes | 8,192 bytes |
| `x-amz-acl: private` | accepted (no-op) | `501 NotImplemented` |
| Expired presigned URL | `403 AccessDenied` | `403 ExpiredRequest` |

- Unsupported operations/subresources return **`501 NotImplemented` XML** — never
  retry them as if they were transient. Supported list: `references/operations.md`.
- `UploadPartCopy` is absent; multi-range `Range` is ignored; `ListMultipartUploads`
  delimiter grouping is absent; R2 NFC key normalization is not implemented (keys are
  byte-exact); request bodies are capped at `--max-body-bytes` (64 MiB default) —
  use multipart for bigger objects.
- No versioning, ACLs, tagging, SSE, object lock, lifecycle, or policy. No TLS in 0.x.
- `aws-chunked` trailers are parsed, but chunk signatures are not verified.

## MCP tools (planned)

A `bloodfs-mcp` stdio sidecar is **planned, not in 0.1.0**. Do not look for an MCP
binary or tool names in this release; use the CLI and standard S3 SDKs.

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| `403 SignatureDoesNotMatch` | Wrong secret, wrong region, path/v-host mismatch, clock drift | Recheck secret and region (`us-east-1` s3 / `auto` r2); enable path-style; sync clock or raise `--clock-skew-seconds` |
| `403 InvalidAccessKeyId` | Access key mismatch | Use configured `BLOODFS_ACCESS_KEY` (default `bloodfs`) |
| `403 RequestTimeTooSkewed` | Clock skew beyond window (900 s default) | Fix clock, or set `--clock-skew-seconds` |
| `403 ExpiredRequest` / `AccessDenied` on presign | Presigned URL expired (r2 returns `ExpiredRequest`) | Regenerate with a longer expiry (max 604,800 s) |
| `404 NoSuchBucket` | Bucket not created | Create it via S3 (`aws s3 mb`) or set `BLOODFS_BUCKETS` at startup |
| `501 NotImplemented` | Unsupported operation/header | See `references/operations.md`; don't retry |
| Connection refused | Server not running / different port | Start `bloodfs serve`, check `--port` and Docker `-p 9000:9000` |
| Body rejected / too large | Above `--max-body-bytes` (64 MiB) | Use multipart, or raise the env/flag |
| `503 SlowDown` (`Retry-After: 1`) | Concurrent uploads hit `--max-inflight-bytes` (256 MiB default; `aws-chunked` reserves `2×`) | Lower concurrency, retry with backoff, or raise `BLOODFS_MAX_INFLIGHT_BYTES` |
| Exit `2` | Unknown flag/command or invalid value | Check `bloodfs help`, env values |
| Exit `3` | Data written by newer BloodFS | Upgrade forward; never downgrade; zero writes occurred |
| Exit `4` | Data dir locked by running server | Stop it; never run two servers on one dir |
| Exit `5` | Migration needed/blocked or not a data dir | Re-run without `--no-migrate`, check `--data-dir` |
| Stale container/old data | Old volume or `:dev` image cached | `docker compose pull` / remove test volume; check `bloodfs version` |

More: `references/troubleshooting.md`, `references/upgrading.md`.

## References

- `references/cli-json.md` — JSON outputs, schemas, exit codes.
- `references/operations.md` — supported operations and limits.
- `references/upgrading.md` — safe upgrade/migration procedure.
- `references/troubleshooting.md` — detailed symptom → fix table.
