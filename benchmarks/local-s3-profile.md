# Competitive profile: `shyim/local-s3`

**Research date:** 2026-12-27. **Target:** <https://github.com/shyim/local-s3> (MIT). **Latest release/image:** v0.2.0, published 2026-12-09. **Source reviewed:** `main` at `0488515` (2026-12-10); v0.2.0 image `42b279f` (2026-12-09). The post-v0.2.0 merge added GoReleaser/SBOM/release tooling and a `-version` flag, so release-pipeline details below are marked as main-only where relevant.

## 1. What it is

`local-s3` is a small, single-binary, filesystem-backed S3-compatible server for local development and CI, written in Go. It ships a built-in web UI and health endpoint on the S3 port, uses path-style routing, and configures accounts/buckets through environment variables. Runtime dependencies are compiled in; there is no database, cluster, or config file.

**README positioning ("Why not MinIO, RustFS, or Garage?"):** the README describes MinIO, RustFS, and Garage as production-grade distributed systems with cluster configuration, distributed metadata, erasure coding, and IAM policy overhead. `local-s3` targets the opposite job: a throwaway endpoint started in seconds with one binary, env vars, pre-created buckets/accounts, and no persistence infrastructure. It explicitly tells users needing durability, replication, or scale to use those systems instead.

**Stated design goals / highlights:** AWS SigV4 auth; path-style `http://localhost:9000/bucket/key`; filesystem storage with no database; env-configured accounts, bucket access, and permissions; UI at `/_ui`; `GET /_healthz`; Docker and native binaries.

## 2. Configuration and storage

### Environment variables and flags

| Setting | Default | Behaviour |
|---|---|---|
| `S3_LISTEN_ADDR` / `-addr` | `:9000` | Listen address; single port serves S3, `/_ui`, and `/_healthz`. |
| `S3_DATA_DIR` / `-data` | `./data` (`/data` in image) | Storage root. |
| `S3_BUCKETS` | none | Comma-separated buckets created at startup (`EnsureBucket`). Invalid startup bucket aborts boot. |
| `S3_ACCOUNT_<NAME>` | none | `<access_key_id>:<secret_access_key>` (split at first `:`). Accounts sorted by name. |
| `S3_ACCOUNT_<NAME>_BUCKETS` | all buckets | Comma-separated bucket allowlist for that account. |
| `S3_ACCOUNT_<NAME>_READONLY` | `false` | Case-insensitive `true` blocks mutating S3 API operations for that account (the UI is not gated). |
| `-version` | prints version and exits | Present on `main`; **not present in the v0.2.0 image** (image predates the flag). |
| `S3_CORS_ALLOWED_ORIGINS` | disabled | Comma list of origins: `*`, exact origins, or single-wildcard patterns (`http://localhost:*`, `https://*.example.com`). |
| `S3_CORS_ALLOWED_METHODS` | `GET,PUT,POST,DELETE,HEAD` | S3 CORS preflight/response methods. |
| `S3_CORS_ALLOWED_HEADERS` | `*` | S3 CORS allowed request headers. |
| `S3_CORS_EXPOSE_HEADERS` | `ETag, Content-Length, Content-Type, Content-Range, Accept-Ranges, Last-Modified`, plus checksum headers | S3 CORS exposed response headers. |
| `S3_CORS_MAX_AGE` | `3600` | Preflight cache seconds. |
| `S3_CORS_ALLOW_CREDENTIALS` | `false` | Sets `Access-Control-Allow-Credentials: true`; echoes matched origin. |

- **No accounts configured ⇒ authentication is disabled and all S3 requests are anonymous.** With one or more accounts, header SigV4 or presigned-query SigV4 is required; read-only and bucket allowlists are enforced in the S3 handler.
- **CORS is server-wide env configuration, not the S3 CORS API.** It applies to S3 endpoints only, never `/_ui`; `OPTIONS` preflight is handled before auth.
- **SigV4 notes (source):** supports Authorization headers and presigned query URLs (`X-Amz-Algorithm`, expiry 1–604800 s). Presigned URLs check expiry against the clock. Header auth parses `X-Amz-Date` and checks credential-scope date consistency, but does **not** enforce clock skew, `s3` service, or a configured region. Any non-empty region/service in the credential scope can verify. Bucket operations are permission-checked; `HeadBucket` always advertises `X-Amz-Bucket-Region: us-east-1`. No session tokens/STS, ACLs, or bucket policies.
- **Startup:** storage.New opens an `os.Root` jail at the data dir and removes/recreates `.uploads`; then startup buckets are ensured and the HTTP server starts. `SIGINT`/`SIGTERM` trigger a 10 s graceful shutdown.

### Persistence layout

Plain files, no sidecars and no database: `<data>/<bucket>/<key>` (object files mode `0600`, bucket dirs `0755`). Uploads stream to `<data>/.uploads/.put-*` then atomically rename into place. Multipart parts live under `<data>/.uploads/multipart/<uploadId>/part-NNNNN`, with upload state held in memory. At restart, `.uploads` is deleted, so **completed objects survive but in-progress multipart uploads do not**. Buckets are directories; creation date is directory mtime.

Object metadata is not stored: `Content-Type` is guessed from the key extension using a fixed 23-entry map (fallback `application/octet-stream`), `Last-Modified` is file mtime, and ETag is MD5 of the file (multipart: MD5 of concatenated part MD5s + `-N`). ETags are cached in memory (10k entries; cache clears when full) and recomputed by reading the whole object on cold Get/Head/List. There is no support for user metadata, tags, ACLs, versioning, object lock, SSE, or storage-class persistence.

## 3. Supported S3 API surface

Implemented routes are explicit in `internal/s3/handler.go`; names match the README table unless noted.

| Area | Implemented | Notes / limits |
|---|---|---|
| Service | `ListBuckets` | `GET /`; account bucket allowlist filters result. |
| Bucket | `CreateBucket`, `DeleteBucket`, `HeadBucket`, `ListObjects` (v1), `ListObjectsV2` | Create is idempotent 200; delete only empty bucket (409 `BucketNotEmpty`); v1/v2 support `prefix`, `delimiter`, `max-keys` (default 1000, no upper clamp), markers, `start-after`, continuation token (base64 key). No `encoding-type`, versions, location, policy, ACL, tagging, lifecycle, CORS API, notification, encryption, website, logging, replication, object-lock, or acceleration routes. |
| Object CRUD | `PutObject`, `GetObject`, `HeadObject`, `DeleteObject`, `CopyObject`, `DeleteObjects` | Copy uses `x-amz-copy-source` and source preconditions; no metadata/tagging directive. DeleteObjects: `POST ?delete`, XML `Quiet`, max 1000 keys, 2 MiB body. Copy/GET/HEAD do not surface custom metadata. |
| Multipart | `CreateMultipartUpload`, `UploadPart`, `UploadPartCopy`, `CompleteMultipartUpload`, `AbortMultipartUpload`, `ListParts`, `ListMultipartUploads` | Full basic lifecycle (1000 uploads / 1000 parts defaults). UploadPartCopy supports `x-amz-copy-source-range`. Per-part ETags checked at completion; ascending order enforced. No multipart checksum aggregation/type handling; upload state is memory-only and lost on restart. |
| Range / conditional | Single byte ranges (`bytes=a-b`, `a-`, `-n`), `If-Match`, `If-Unmodified-Since`, `If-None-Match`, `If-Modified-Since`, `If-Range`, plus copy-source `If-*` | Reads only; no conditional writes (`If-None-Match`/`If-Match` on Put/Delete). Malformed/multi-range Range headers fall back to full `200`. 416 on unsatisfiable valid ranges. |
| Checksums / `aws-chunked` | Decodes `Content-Encoding: aws-chunked` (or `X-Amz-Decoded-Content-Length`); verifies `X-Amz-Trailer` / `x-amz-checksum-*` headers and trailers for `crc32`, `crc32c`, `crc64nvme`, `sha1`, `sha256`; validates decoded length and literal `X-Amz-Content-Sha256`; echoes verified checksum on Put/UploadPart | Chunk signatures/extensions are tolerated, not cryptographically checked. Checksums are **not persisted or returned on GET/HEAD** (even with `x-amz-checksum-mode: ENABLED`); multipart complete does not aggregate them. `Content-MD5` is not validated in source. No compression decoding. |
| Presigned URLs | SigV4 presigned GET/PUT and other methods via query auth | Verified by `VerifyPresignedRequest`; max expiry 604800 s; no bucket policy/ACL gating (account key only). CORS env makes browser presigned PUT/GET work (repo integration test). No presigned POST form policy. |
| Addressing | Path-style only | Parses bucket/key from URL path; ignores `Host`; no virtual-hosted-style or website hosting. HTTP only; no TLS. |
| Keys | UTF-8 path segments, percent-decoded | Rejects empty key, `\`, NUL, empty segments (`a//b`), `.`/`..` segments, or path escaping. No 1024-byte S3 key-length check visible in storage validation. No folder objects/trailing-slash keys. |
| Errors / responses | XML `Error` with `Code` + `Message`; `ETag`, `Content-Type`, `Content-Length`, `Last-Modified`, `Accept-Ranges` on objects | No `x-amz-request-id` / `x-amz-id-2` / host ID, no `Resource` in error XML, no checksum response headers on read, no server-side encryption/version headers. |

**Important gaps / quirks (source + live smoke):**
- **Unrecognised subresources fall through by HTTP method.** Bucket `GET ?location`, `?cors`, `?tagging`, etc. route to `ListObjects` v1; bucket `PUT ?cors` routes to `CreateBucket`; bucket `DELETE ?policy` (if empty) routes to `DeleteBucket`. Object `GET ?tagging`/`?acl` reads the object, `PUT ?tagging` writes the body as object content, `DELETE ?acl` deletes it. This is the main compatibility hazard beyond the documented README surface.
- **Metadata/content-type/checksums don't round-trip.** Live smoke: `put-object --content-type text/x-custom --metadata owner=alice --checksum-algorithm CRC64NVME` returned `ChecksumCRC64NVME`, but subsequent `head-object --checksum-mode ENABLED` returned `ContentType: text/plain` (extension `.txt`), `Metadata: {}`, and no checksum.
- **AWS CLI 2.40.3 `aws s3 cp` works as-is.** Live smoke on arm64: 26-byte single PUT and 20 MiB multipart upload/download both round-tripped byte-identically under default modern CLI checksum/aws-chunked behaviour. This was the subject of closed issue #9 ("Extra Data Included in File?"), fixed in v0.1.4 via PR #10.
- **Maturity history:** 0 open issues, 2 closed. Issue #6 requested `DeleteObjects` (implemented in PR #7, v0.1.2); issue #9 was the chunked-upload bug (PR #10, v0.1.4). No public unfixed issue backlog as of the research date.
- **Code markers:** no TODO/FIXME comments were seen in the reviewed handler, storage, auth, and UI files; missing behaviour is mostly silent fall-through or omitted state rather than annotated TODOs.

## 4. Web UI and health endpoint

Lives on the **same port 9000** as S3. `main.go` registers `GET /_healthz` and UI routes before the S3 catch-all.

| Route | Function |
|---|---|
| `GET /_healthz` | Unauthenticated plain `ok\n`, HTTP 200. Docker healthcheck calls it every 30 s. |
| `GET /_ui` | Bucket list, create-bucket modal, configured-accounts table (name, access key ID, buckets, permissions; never secret key). |
| `GET /_ui/bucket/{bucket}` and `/browse/{path...}` | Object browser with breadcrumbs, folder grouping, pagination (1000 rows/page), size/date columns. |
| `GET /_ui/bucket/{bucket}/object/{key...}` | Download/open object; `http.ServeContent` (range support), `X-Content-Type-Options: nosniff`, `Content-Security-Policy: sandbox`. |
| `POST /_ui/bucket/{bucket}/upload` | Single-file upload into current prefix (32 MiB multipart-form memory threshold). |
| `POST /_ui/bucket/{bucket}/delete` | Delete one object. |
| `POST /_ui/bucket/{bucket}/create-folder` | Creates an empty `folder/.keep` object as a folder marker. |
| `POST /_ui/create-bucket`, `POST /_ui/bucket/{bucket}/delete-bucket` | Create bucket; delete bucket recursively (JS confirm only). |
| `GET /_ui/static/...` | Embedded Tailwind CSS. |

**Security/UX facts:** UI has **no login, no session, no CSRF token, and no account checks**; it calls storage directly, so it can view and mutate all buckets even when S3 accounts are read-only or bucket-scoped. The README says "Bucket overview with configured accounts"; access-key IDs are displayed in clear text. UI is server-rendered templ + Tailwind (light theme only, inline `onclick` modals, no dark mode, no explicit ARIA/keyboard focus management, no multi-file/drag-drop, rename, copy, share, presign, or search). It does not pollute valid S3 bucket names: `_ui` and `_healthz` contain underscores, which `ValidateBucket` rejects, and their routes are reserved before the catch-all.

## 5. Distribution, build, and project health

| Item | Finding (2026-12-27) |
|---|---|
| Container image | `ghcr.io/shyim/local-s3`, OCI index for **linux/amd64 + linux/arm64**. v0.2.0/latest index digest `sha256:18a219cdcccacb64688b169c237eb3df197404079bb695a5c8a1920b3439e45c`. |
| Tags | GHCR shows `latest`, `0.2`, `0.2.0`, `sha-42b279f`, `main`, older `0.1.4`/`0.1`/`0.1.x`/`sha-*`; package page: 17 tagged, 93 untagged versions, ~9.84K total downloads. README's `1.0.0/1.0/1` tags are examples; actual latest is `0.2.x`. |
| Image contents / size | Alpine 3.24.4 + ca-certificates; non-root user `local-s3` (uid 100, gid 101); `/data` volume; entrypoint `local-s3`; `HEALTHCHECK` hits `/_healthz`. arm64 compressed layers ≈ **7.21 MiB (7.56 MB)**; uncompressed image **25,651,042 B (24.5 MiB)**; binary **7,405,728 B (7.1 MiB)**. amd64 compressed ≈ 7.20 MiB. |
| Binary / package claims | README says GitHub Releases provide `.tar.gz`/`.zip` archives, `.deb`/`.rpm`/`.apk` packages, checksums, and SPDX SBOMs. **v0.2.0 has no uploaded binary/package/SBOM assets** (release API `assets: []`; GitHub page shows only auto source archives). The GoReleaser pipeline (GoReleaser v2, `nfpms`, Syft SBOMs, Docker `dockers_v2`, attestations) was merged in PR #11 on 2026-12-10, one day after v0.2.0; no newer tag exists yet. |
| Build/toolchain | Go **1.27.3**; CGO disabled, `-trimpath`, stripped; GoReleaser config builds `linux`/`darwin`/`windows` × `amd64`/`arm64`. Frontend build: Node 26, Tailwind CLI 4.3.5, templ 0.3.1100, then compiled into the Go binary. |
| Dependencies | 7 direct Go modules: `a-h/templ`, `aws-sdk-go-v2`, `config`, `credentials`, `service/s3`, `smithy-go`, `stretchr/testify`; 15 indirect. `package.json` is Tailwind-only (build-time). |
| CI / release | `test.yml` on push/PR: Node 26 + Tailwind, templ, `go vet`, golangci-lint v2.15, `go test -race -count=1 ./...`, `goreleaser check`. `release.yml` on `v*` tags: GoReleaser, Syft, `actions/attest` for checksums and Docker digests. Local Go tests include unit + integration tests (SDK, presign, CORS, multipart, chunked uploads). |
| License | MIT. |
| Repo metrics | Created 2026-03-21; 38 commits; 2 branches; 6 tags; 4 GitHub Releases (v0.1.2 → v0.2.0, 2026-11-19 to 2026-12-09); last push 2026-12-10. 29 stars, 5 forks, 1 watcher, 4 contributors (shyim 35 commits; 3 contributors with 1 each), 0 open issues. |

**Cadence read:** bursty early-stage project: tags/releases clustered 2026-11-19 → 2026-12-09 (v0.1.2, v0.1.3, v0.1.4, v0.2.0), then a release-pipeline merge on Dec 10 and no commits/tags since. The repo was created in March 2026, but most development activity is from Nov–Dec 2026.

## 6. How it compares with BloodFS (fair)

BloodFS column reflects the workspace **0.1.0 code tree + briefed 0.2 roadmap** on 2026-12-27; "planned" means not yet in a shipped image, and Docker/registry numbers are TBD because no BloodFS image was available in this workspace at review time.

| Dimension | `local-s3` v0.2.0 | BloodFS 0.1 / planned 0.2 | Practical read |
|---|---|---|---|
| Language / runtime | Go 1.27.3; static single binary; Alpine image | Blood (workspace toolchain 0.0.24); native app in source tree | local-s3 is shipped and easy to run via Docker; BloodFS runtime/image size is unmeasured here. |
| License | MIT | Apache-2.0 | Both permissive. |
| Compatibility profiles | One behaviour (us-east-1 advertised; no strict S3/R2 policy profiles) | `s3` and `r2` profiles in `core/profile/profile.blood`: region rules (`us-east-1` vs `auto`), R2 expired-presign error, R2-only 501 header rejection, different metadata caps | BloodFS differentiates on R2-specific behaviour; local-s3 is generic S3-ish. |
| Addressing | Path-style only; `Host` ignored | Path-style **and** `<bucket>.localhost` virtual-hosted addressing (`app/src/request.blood`) | BloodFS broader; local-s3 simpler. |
| Auth / accounts | Multiple env accounts, bucket allowlist, read-only flag; anonymous when none configured; no clock-skew/region/service enforcement for header auth | Single `BLOODFS_ACCESS_KEY`/`BLOODFS_SECRET_KEY`; 900 s clock skew, `s3` service and profile-region checks; presigned enforced; no multi-account/STS/ACL found | **local-s3 is stronger today on account/permission ergonomics**; BloodFS is stricter on SigV4 validation. |
| Presigned URLs | SigV4 GET/PUT/other via query; max 7 days; browser flow with env CORS | SigV4 presigned header/query support; max 7 days; profile-specific expired errors | Both cover presigned URLs; BloodFS ties them to profiles. |
| CORS | Server-wide env allowlist on S3 routes only; no S3 CORS API | Bucket-level `Put/Get/DeleteBucketCors`, preflight and response headers (source present) | BloodFS matches the S3 API; local-s3 wins on zero-config simplicity for localhost browser uploads. |
| Multipart | Full lifecycle + UploadPartCopy/ListMultipartUploads; per-part checksums validated; no composite checksum storage; in-flight uploads lost on restart | Full lifecycle in source; tracks part checksums, `FULL_OBJECT`/`COMPOSITE`; metadata persisted in index; min 5 MiB non-final part rule in core rules | Both are credible; local-s3 has a tested shipped implementation, BloodFS targets stricter checksum semantics. |
| Checksums / `aws-chunked` | CRC32/CRC32C/CRC64NVME/SHA1/SHA256 validated on upload and echoed; **not stored/returned on read**; no Content-MD5 check in source | `aws-chunked` decoder with trailers; checksum/model persisted; checksum-mode response headers implemented in source; Content-MD5 validated | Both accept modern SDKs; BloodFS targets read-back parity, local-s3 is write-validated only. |
| Metadata / Content-Type | Extension-inferred Content-Type only; custom headers, user metadata, checksums not persisted; Copy loses them | Object model stores Content-Type, system headers, user metadata, checksums, storage class, part checksums in `index.json` | BloodFS differentiates on round-trip metadata fidelity. |
| Storage layout | Human-readable plain files under `<bucket>/<key>`; `.uploads` staging; no DB | Blobs under `objects/` + in-memory maps mirrored to `index.json`, `format.json`; `memory` mode supported | local-s3 is easier to inspect/edit directly; BloodFS preserves metadata and has a versioned data format. |
| Web UI | Built in now at `/_ui` on port 9000; unauthenticated; upload/download/delete/folders/buckets | **Planned 0.2**, separate port 9001 (`BLOODFS_UI`, `BLOODFS_UI_PORT=9001`); no UI in 0.1 | **local-s3's clearest shipped advantage today.** |
| Health endpoint | `GET /_healthz` on S3 port 9000; plain `ok`; Docker healthcheck | No health route found in reviewed tree; TBD | local-s3 has the simpler single-port readiness story. |
| Contract / parity matrix | README operations table only; no machine-readable contract | `bloodfs contract [--json]` in CLI help; contract/parity docs referenced in comments but not present in reviewed workspace | BloodFS plans a published contract/parity matrix; local-s3 documents operations in README. |
| MCP / agent skill | None | Headless/agent surfaces (MCP, SKILL) briefed as design differentiators; `skills/` empty at review → planned/not yet shipped | Unverified/TBD; no local-s3 equivalent. |
| Distribution | Published multi-arch GHCR image (7.2 MiB compressed); binary/package/SBOM pipeline merged but not yet released | Published image/digest/size TBD at review; planned Docker image for comparison | local-s3 is ahead on distribution today; pin its digest when benchmarking. |
| Maturity / activity | 29★, 5 forks, 4 contributors, 38 commits, 4 releases, CI (vet/lint/race/integration), 0 open issues | Pre-release 0.1 codebase; API/store/wire modules present; not yet publicly released at review | local-s3 is the more mature, externally visible project right now. |

**Honest summary of strengths:**
- **local-s3 today:** small Go binary, simple env-only setup, official multi-arch image, existing UI, healthcheck, multi-account read-only/bucket scoping, plain-files storage, CI with race detector and integration tests, and verified compatibility with modern AWS CLI 2.40.3.
- **BloodFS differentiation (target):** strict `s3` vs `r2` profiles, path + virtual-host addressing, real bucket CORS APIs, persisted metadata/checksums and checksum-mode read-back, UI isolated on port 9001 from a pure S3 port 9000, published contract/parity matrix, Blood-language implementation, and headless/MCP/SKILL agent surfaces. Several of these are source-level or planned rather than shipped, so the public comparison should label status clearly and avoid implying local-s3 doesn't have a UI (it does).

## 7. Benchmark setup recommendations for local-s3

### Fair `docker run` baseline

Use the same bucket names, credentials, data mount, port, CPU/memory limits, log driver, and healthcheck policy for both images. Run on native Linux for final numbers (Docker Desktop VM/volume overhead is not comparable); pin the digest, not `latest`. On arm64 hosts set `--platform linux/arm64`; on x86_64 use `linux/amd64`.

```sh
docker volume rm -f local-s3-bench-data 2>/dev/null || true

docker run -d --name local-s3-bench \
  --platform linux/arm64 \
  --cpus 4 --memory 2g --memory-swap 2g --pids-limit 512 \
  --ulimit nofile=1048576:1048576 \
  --log-driver none --no-healthcheck \
  -p 127.0.0.1:9000:9000 \
  -e S3_ACCOUNT_BENCH=benchkey:benchsecret \
  -e S3_BUCKETS=bench-bucket,bench-bucket-2 \
  -e S3_DATA_DIR=/data \
  -v local-s3-bench-data:/data \
  ghcr.io/shyim/local-s3:0.2.0@sha256:18a219cdcccacb64688b169c237eb3df197404079bb695a5c8a1920b3439e45c

export AWS_ACCESS_KEY_ID=benchkey AWS_SECRET_ACCESS_KEY=benchsecret AWS_DEFAULT_REGION=us-east-1
export AWS_ENDPOINT_URL=http://127.0.0.1:9000
```

- **BloodFS parity:** give BloodFS the same `bench-bucket,bench-bucket-2` buckets, `benchkey`/`benchsecret`, port 9000, `/data` volume, 4 CPU / 2 GiB, `--no-healthcheck`, and disabled request-log driver. On BloodFS set `BLOODFS_BUCKETS=bench-bucket,bench-bucket-2`, `BLOODFS_ACCESS_KEY=benchkey`, `BLOODFS_SECRET_KEY=benchsecret`, `BLOODFS_DATA_DIR=/data`, `BLOODFS_PORT=9000`, `BLOODFS_PROFILE=s3` (assuming its image uses those env names; verify against the final Dockerfile).
- **Named volume vs bind mount:** use named volumes for both or bind mounts for both on Linux ext4. For a host bind mount, local-s3 runs as uid 100/gid 101, so `chown -R 100:101 <dir>` first.
- **`--no-healthcheck`:** local-s3's image probes `/_healthz` every 30 s with `wget`; disabling removes background noise. Measure startup/health separately with a second container without `--no-healthcheck`.
- **Resource limits:** `--cpuset-cpus` can pin cores on bare-metal Linux; it is unreliable on Docker Desktop. Keep `--log-driver none` (or the same driver for both) because local-s3 logs every request at INFO. Test logging/disk pressure separately.
- **CORS:** baseline is disabled. Only if benchmarking browser presigned uploads, add `-e S3_CORS_ALLOWED_ORIGINS=http://localhost:3000`; note BloodFS uses bucket CORS APIs while local-s3 uses env config, so this is a functional comparison, not identical configuration.

### Bucket creation and workload notes

- **local-s3 does not require file-based bucket init.** `S3_BUCKETS` creates buckets at startup, and `CreateBucket` works via S3 API, AWS CLI, and UI. Pre-create `bench-bucket`/`bench-bucket-2` at startup for both implementations so create-bucket isn't inside timed PUT/LIST loops; benchmark `CreateBucket`/`DeleteBucket` as separate ops.
- **Modern AWS CLI 2.40.3:** tested working as-is for `aws s3 cp` single-PUT (26 B) and multipart (20 MiB, 8 MiB parts) with default CRC64NVME/`aws-chunked`; no flags or compatibility shims needed. `aws s3 cp` and `aws s3 ls` work; `aws s3api put-object --checksum-algorithm CRC64NVME` returned `ChecksumCRC64NVME`.
- **Don't score metadata/checksum read-back as a local-s3 pass:** it returns checksum only on write responses and loses custom Content-Type/metadata. Keep the core throughput benchmark data-only (plain `application/octet-stream` keys, no custom metadata), and publish a separate functional parity matrix for metadata/checksum/CORS/bucket-subresource gaps.
- **Keep single PUT bodies ≤64 MiB unless both are raised:** BloodFS 0.1 defaults `BLOODFS_MAX_BODY_BYTES=67108864` and its adapter buffers request bodies in memory; local-s3 streams to disk. For fair throughput tests use 1 KiB, 1 MiB, and 20 MiB objects (20 MiB also exercises multipart), or explicitly raise BloodFS's limit and disclose memory cost.
- **Valid keys only:** avoid `a//b`, trailing `/`, `.`/`..` segments, and backslash; local-s3 rejects them. Avoid UI-created `.keep` markers in S3 benchmarks. Force path-style in SDKs (`UsePathStyle=true`); local-s3 ignores `Host` and has no virtual-host support.
- **Fresh volume per cold run; no restarts mid-multipart:** `.uploads` is wiped at boot and multipart state is in-memory. Restarting invalidates in-flight uploads; completed objects persist.
- **Measure cold and warm reads separately:** local-s3's first `HEAD`/`GET`/`LIST` for an uncached object may read the whole file to compute MD5; subsequent calls hit the 10k-entry ETag cache. Report both cold-cache and warmed runs. Avoid `aws s3api` subresource calls outside the contract tests (fall-through quirk above); no `Content-MD5` validation expected.
- **Suggested matrix:** cold start → `/_healthz`; PUT/GET/HEAD 1 KiB/1 MiB/20 MiB; multipart 20 MiB and 64 MiB; LIST 1k and 10k objects; concurrent clients 16/64; presigned GET; then separate functional checks (CORS, presigned PUT, metadata, checksums, UI, restart persistence). Compare RSS/CPU and p50/p95/p99 rather than only mean throughput.

## 8. Facts table and confidence

| Fact | Value | Confidence |
|---|---|---|
| Latest release / image | v0.2.0; published 2026-12-09; image `latest` = `0.2.0` = `0.2`; index digest `sha256:18a219…e45c` | **VERIFIED** 2026-12-27 — S3, S4, S7, S8 |
| Source state | `main` @ `0488515` (2026-12-10), 38 commits, 6 tags, 4 GitHub releases | **VERIFIED** — S2, S3, S4 |
| Stars / forks / watchers / contributors / open issues | 29 / 5 / 1 / 4 / 0 | **VERIFIED** — S3, S6, S7 |
| License / language / Go version | MIT / Go / `go 1.27.3` | **VERIFIED** — S1, S2 |
| Direct / indirect Go deps | 7 direct / 15 indirect | **VERIFIED** — S2 (`go.mod`) |
| Container platforms | `linux/amd64`, `linux/arm64` (OCI index also has two attestation manifests) | **VERIFIED** — S8 |
| Image size | arm64 compressed ≈ 7,555,177 B (7.21 MiB); uncompressed 25,651,042 B (24.5 MiB); amd64 compressed ≈ 7.20 MiB | **VERIFIED** — S8, S9 |
| Binary inside image | 7,405,728 B (7.1 MiB); no `-version` flag in v0.2.0 | **VERIFIED** — S9 |
| Runtime user / base / healthcheck | uid 100 `local-s3`, Alpine 3.24.4, `wget` `/_healthz` every 30 s | **VERIFIED** — S2, S9 |
| Accounts config | `S3_ACCOUNT_<NAME>=key:secret`, optional `_BUCKETS`, `_READONLY`; multiple accounts; anonymous when none | **VERIFIED** — S1, S2 |
| CORS | Env allowlist only, S3 endpoints only; disabled by default; no S3 CORS API | **VERIFIED** — S1, S2 |
| Persistence | `<data>/<bucket>/<key>` plain files + `.uploads`; `.uploads` wiped on boot; no metadata sidecar | **VERIFIED** — S2, S9 |
| API surface | Operations in section 3; path-style only; bucket/object operations listed in README and `handler.go` | **VERIFIED** — S1, S2 |
| AWS CLI 2.40.3 `aws s3 cp` | Single PUT (26 B) and multipart (20 MiB) round-tripped identically; CRC64NVME/aws-chunked accepted | **VERIFIED** live smoke 2026-12-27 — S9 |
| Metadata/checksum round-trip | Custom Content-Type/metadata lost; verified write checksum not returned on HEAD/GET with checksum mode | **VERIFIED** live smoke + S2 |
| Checksum persistence / multipart aggregation | Not persisted; no composite/full-object checksum handling at CompleteMultipartUpload | **VERIFIED** source read — S2 |
| UI auth / scope | `/_ui` unauthenticated, no CSRF token, bypasses account bucket/read-only restrictions; displays access key IDs | **VERIFIED** source read + live GET — S2, S9 |
| Unknown subresources | Bucket/object `?location`, `?cors`, `?tagging`, `?acl`, etc. fall through to core List/Create/Get/Put/Delete handlers | **VERIFIED** source read — S2 |
| Release assets / SBOM | v0.2.0 has no uploaded binary, package, checksum, or SBOM assets; GoReleaser + Syft + attest pipeline merged in PR #11 after release | **VERIFIED** — S4, S5, S2 |
| CI | `test.yml`: Tailwind/templ, vet, golangci-lint v2.15, `go test -race`, `goreleaser check`; release workflow on `v*` tags | **VERIFIED** — S2 |
| Issue history | 0 open, 2 closed: #6 DeleteObjects → PR #7/v0.1.2; #9 aws-chunked bug → PR #10/v0.1.4 | **VERIFIED** — S4, S6 |
| GHCR package reach | 17 tagged / 93 untagged versions; ~9.84K total downloads | **VERIFIED** — S7 |
| BloodFS source-level capabilities | `s3`/`r2` profiles, path + virtual-host parsing, bucket CORS API, metadata/checksum persistence, checksum-mode headers present in tree | **VERIFIED** local workspace read 2026-12-27 — S10 |
| BloodFS UI 0.2 / MCP / agent skill / published contract | UI on port 9001 planned 0.2; agent/MCP/SKILL and contract/parity docs briefed/planned; no shipped artifacts in reviewed workspace | **UNVERIFIED / PLANNED** — S11, S12 |
| BloodFS Docker image / binary size / performance | No BloodFS image or size data available in workspace at review; TBD before public benchmark | **UNVERIFIED / TBD** — S10 |

## Sources

All URLs accessed 2026-12-27 unless noted.

- **[S1]** Repository and README: <https://github.com/shyim/local-s3> (raw README: <https://raw.githubusercontent.com/shyim/local-s3/main/README.md>)
- **[S2]** Source at `main` (`0488515`): <https://github.com/shyim/local-s3/tree/main> — key raw files: `main.go`, `middleware.go`, `go.mod`, `Dockerfile`, `.goreleaser.yaml`, `.github/workflows/test.yml`, `.github/workflows/release.yml`, `internal/auth/account.go`, `internal/auth/sigv4.go`, `internal/s3/handler.go`, `internal/s3/bucket.go`, `internal/s3/object.go`, `internal/s3/multipart.go`, `internal/s3/chunked.go`, `internal/s3/cors.go`, `internal/s3/range.go`, `internal/s3/xml.go`, `internal/storage/storage.go`, `internal/storage/object.go`, `internal/storage/bucket.go`, `internal/storage/multipart.go`, `internal/storage/errors.go`, `internal/storage/content_type.go`, `internal/ui/handler.go`, `internal/ui/templates.templ`, `integration_test.go` (base URL `https://raw.githubusercontent.com/shyim/local-s3/main/` + path).
- **[S3]** GitHub REST API repo metadata: <https://api.github.com/repos/shyim/local-s3>; tags: <https://api.github.com/repos/shyim/local-s3/tags>; contributors: <https://api.github.com/repos/shyim/local-s3/contributors>; commits: <https://api.github.com/repos/shyim/local-s3/commits>
- **[S4]** Releases API/page: <https://api.github.com/repos/shyim/local-s3/releases> and <https://github.com/shyim/local-s3/releases>
- **[S5]** PR #11 (GoReleaser pipeline, merged 2026-12-10): <https://github.com/shyim/local-s3/pull/11>
- **[S6]** Issues: <https://github.com/shyim/local-s3/issues> (0 open; closed #6 and #9: <https://github.com/shyim/local-s3/issues/6>, <https://github.com/shyim/local-s3/issues/9>)
- **[S7]** GHCR package page / versions: <https://github.com/shyim/local-s3/pkgs/container/local-s3> and <https://github.com/shyim/local-s3/pkgs/container/local-s3/versions>
- **[S8]** Registry metadata: `docker manifest inspect ghcr.io/shyim/local-s3:latest`; `docker manifest inspect --verbose ghcr.io/shyim/local-s3:0.2.0`; `docker buildx imagetools inspect ghcr.io/shyim/local-s3:0.2.0`; `docker pull ghcr.io/shyim/local-s3:0.2.0` (all run 2026-12-27, Docker 29.10.1, arm64).
- **[S9]** Live smoke (2026-12-27, arm64 macOS/arm64 image v0.2.0): temporary container with `S3_ACCOUNT_ADMIN=benchkey:benchsecret`, `S3_BUCKETS=bench-bucket`; AWS CLI 2.40.3; `aws s3 cp` 26 B and 20 MiB, `s3api put-object/head-object`, `s3 presign`, `/_healthz`, `/_ui`, and inspection inside container (`id`, `ls`, `wc -c`). Container removed after tests; pulled image remains local.
- **[S10]** BloodFS workspace snapshot read 2026-12-27: `core/profile/profile.blood`, `core/wire/sigv4.blood`, `app/src/auth.blood`, `app/src/config.blood`, `app/src/request.blood`, `app/src/chunked.blood`, `app/src/api_cors.blood`, `app/src/api_multipart.blood`, `app/src/api_common.blood`, `app/src/api_objects.blood`, `app/src/api_buckets.blood`, `app/src/state.blood`, `app/src/request.blood`, `app/src/dispatch.blood`, `store/store.blood`, `core/domain/model.blood`, `core/version.blood`, `app/package.blood`, `workspace.blood`.
- **[S11]** BloodFS task brief: UI planned 0.2 on port 9001, pure S3 port 9000, MCP/agent skill, published contract/parity matrix.
- **[S12]** `app/src/config.blood` help text: `--no-ui ... (no UI is started in 0.1)`, `BLOODFS_UI_PORT` default 9001, `doctor`/`contract` commands listed.
