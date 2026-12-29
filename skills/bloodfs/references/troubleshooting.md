# BloodFS Troubleshooting

Symptom → likely cause → fix. Full S3/R2 differences: `docs/COMPATIBILITY.md`;
known unsupported items are listed in `references/operations.md`.

## Authentication and signing

| Symptom | Likely cause | Fix |
|---|---|---|
| `403 SignatureDoesNotMatch` | Wrong secret key; region mismatch (`auto` vs `us-east-1`); request signed for virtual-host while sent path-style (or vice versa); modified headers/proxy | Verify `BLOODFS_SECRET_KEY` matches the client; set client region to `us-east-1` (s3) or `auto` (r2); force path-style (`aws configure set default.s3.addressing_style path`; boto3 `Config(s3={"addressing_style": "path"})`); ensure no proxy rewrites headers |
| `403 InvalidAccessKeyId` | Client access key differs from server | Use configured `BLOODFS_ACCESS_KEY` (default `bloodfs`; README Compose example uses `test`) |
| `403 RequestTimeTooSkewed` | Clock differs more than 900 s (default) | Sync system clock; or start with `--clock-skew-seconds` / `BLOODFS_CLOCK_SKEW_SECONDS` |
| `400 AuthorizationHeaderMalformed` | Missing/malformed `Authorization` header, or missing `X-Amz-Date`/`x-amz-date` | Use a compliant SigV4 client; check `AWS_DEFAULT_REGION` is set |
| `403 AccessDenied` on a presigned URL (`s3`) | URL expired or signature mismatch | Regenerate the URL; check expiry and credentials |
| `403 ExpiredRequest` (`r2`) | Presigned URL expired | Regenerate with longer expiry (max 604,800 s) |
| `403` with browser CORS errors | Bucket CORS not configured for the origin | `PutBucketCors` with allowed origin/methods/headers; `OPTIONS` preflight is supported |

## Buckets and objects

| Symptom | Likely cause | Fix |
|---|---|---|
| `404 NoSuchBucket` | Bucket not created in this data dir / fresh volume | `aws --endpoint-url http://127.0.0.1:9000 s3 mb s3://name` or set `BLOODFS_BUCKETS=a,b` at startup |
| `404 NoSuchKey` | Wrong key, wrong bucket, or URL-encoding issue (`+`, spaces, non-ASCII) | Use SDK/CLI path-style; URL-encode keys; keys are byte-exact (no NFC normalization) |
| `400` on bucket create | Invalid bucket name per S3 naming rules | Use lowercase letters, digits, dots, hyphens; 3–63 chars |
| `400` checksum/digest mismatch | Wrong `Content-MD5` or `x-amz-checksum-*`, or body modified in transit | Let the SDK compute checksums; disable a stale/mismatched checksum header; re-upload |
| Request fails around 64 MiB | Body exceeds `--max-body-bytes` (64 MiB default) | Use multipart upload, or raise `BLOODFS_MAX_BODY_BYTES` |
| `503 SlowDown` (`Retry-After: 1`) | Concurrent uploads exceed `--max-inflight-bytes` (256 MiB default, shared across ports `9000` and `9001`; `aws-chunked` reserves `2×`) | Retry with backoff, lower upload concurrency, or raise `BLOODFS_MAX_INFLIGHT_BYTES` (e.g. `2147483648` for 2 GiB) |
| `413 EntityTooLarge` before upload finishes | `Content-Length` exceeds `--max-body-bytes` (rejected pre-body) | Use multipart upload or raise `BLOODFS_MAX_BODY_BYTES` |
| `501 NotImplemented` | Operation/subresource not implemented (ACL, policy, versioning, tagging, SSE, object lock, `UploadPartCopy`, ...) or R2-rejected header | Do not retry; see `references/operations.md`; remove unsupported header/operation |
| `411`/`400` with `aws-chunked` | Client sends a body framing BloodFS rejects | Use a supported client (AWS CLI 2.40.3 works); avoid signed chunk trailers that are not `STREAMING-UNSIGNED-PAYLOAD-TRAILER` |
| Copy fails from another account/URL | Only server-side `CopyObject` within BloodFS is supported; `UploadPartCopy` absent | Download + upload, or use single `CopyObject` for whole objects |
| Partial/missing bytes with multi-range GET | Multi-range `Range` is ignored | Request a single range or the whole object |
| Multipart upload not listed under a prefix | `ListMultipartUploads` delimiter grouping absent | List with `prefix` and paginate; abort stale uploads with `AbortMultipartUpload` |

## Server, CLI, and exit codes

| Symptom | Likely cause | Fix |
|---|---|---|
| `connection refused` | Server not running, wrong host/port, or container bound elsewhere | Start `bloodfs serve`; check `--port`/`BLOODFS_PORT`; publish `-p 127.0.0.1:9000:9000`; inside Compose use `http://bloodfs:9000` |
| `address already in use` | Another process owns the port | Pick `--port` or stop the other process |
| `403 AccessDenied` on `/` or `/_health` | Not an error: port 9000 is S3-only; health paths are bucket/key paths | Use S3 calls; there is no health endpoint on 9000 |
| Exit `2` | Unknown command/flag, invalid env value (`BLOODFS_PORT=abc`, bad `BLOODFS_PROFILE`) | Check `bloodfs help`; fix value; names are case-sensitive |
| Exit `3` | Data directory written by a newer BloodFS (`too-new`) | Upgrade BloodFS forward; never downgrade; no writes were made |
| Exit `4` | Data directory locked by a running server or `migrate` | Stop the other process; never run two servers on one data dir |
| Exit `5` | Migration needed but `--no-migrate`/`BLOODFS_AUTO_MIGRATE=0`, migration failed, or not a BloodFS data dir | Re-run without `--no-migrate`; verify `--data-dir`; run `doctor --json` |
| `command not found: bloodfs` | Binary not on PATH (Docker image entrypoint is `/bloodfs`) | Call `./bloodfs` or `/bloodfs`, or use `docker run --rm ghcr.io/lohitcode/bloodfs:latest ...` |
| `status` / `logs` command not found | Planned for 0.2, absent in 0.1.0 | Use `doctor --json`, `version --json`, and server logs |
| Web console on 9001 unreachable | Console disabled (`--no-ui` / `BLOODFS_UI=off`), port 9001 already in use (server logs a warning and continues), or you are in a container without `-p 127.0.0.1:9001:9001` | Start without `--no-ui`, free the port, or publish 9001; agents should keep using port 9000 |
| Unexpected old data in tests | Reused Docker volume or old `BLOODFS_DATA_DIR` | Remove the test volume or use `--data-dir memory`/fresh temp dir; restart cleanly |

## Docker and CI

| Symptom | Likely cause | Fix |
|---|---|---|
| Image pull denied / not found | `ghcr.io/lohitcode/bloodfs:dev` is published by CI on `main`; release tags are `0.1`, `0.1.0`, `latest` | Use a published tag, or build locally: `docker build -t bloodfs:dev .` |
| Container exits immediately, logs show exit `3` | Downgraded image tag on a newer data volume | Upgrade forward to the version that wrote the data, or restore a backup (see `references/upgrading.md`) |
| Container restarts in a loop | Exit `3`, `4`, or `5` under `restart: unless-stopped` | Read `docker compose logs bloodfs`; fix cause before restarting |
| Data disappears after `docker run --rm` without a volume | No `/data` volume mounted | Mount `-v bloodfs-data:/data` (or `--rm` is fine for ephemeral tests) |
| Permission denied writing `/data` | Bind mount owned by another UID; container runs as nonroot (65532) | Use a named volume, or `chown -R 65532:65532` the bind mount |
| `docker run IMAGE version` fails oddly | Image entrypoint is `/bloodfs`; arguments are subcommands | `docker run --rm IMAGE version` |
| `aws-chunked` upload fails with AWS CLI | Very old AWS CLI or non-CRT client sending different framing | Upgrade AWS CLI (2.40.3 verified) or disable chunked/checksum mode in the client |
| Health probe fails | No shell/curl in the distroless image | Use a Kubernetes exec probe: `["/bloodfs", "doctor"]` (exit 0 = ok) |

## Diagnosis commands

```sh
bloodfs version --json
bloodfs doctor --json
bloodfs contract --json
bloodfs migrate --check --json     # read-only; never run `migrate` while a server is running
# server logs: start with --log-format json for NDJSON request logs
# per-request stage timings: start with BLOODFS_PROFILE_OPS=1
```

Working official AWS SDK setups (Go, Python, JS, Java, Rust, C++) live in
`examples/sdk/`. Full CLI and S3/R2 contract tests live on the standalone `tests`
branch (`https://github.com/lohitcode/bloodfs/tree/tests`).
