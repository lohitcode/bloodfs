# Changelog

All notable changes to BloodFS are documented in this file.

The format is based on [Keep a Changelog 1.1.0](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning 2.0.0](https://semver.org/spec/v2.0.0.html).
Within 0.x, the public contract (S3/R2 wire API, CLI commands/flags/exit codes, env vars,
Docker usage, data format) stays compatible across releases.

## [0.2.0] - 2026-12-29

### Added

- Added the aggregate in-flight upload cap `--max-inflight-bytes` /
  `BLOODFS_MAX_INFLIGHT_BYTES` (default 256 MiB, shared across the S3 and web UI
  listeners); excess concurrent uploads are rejected pre-body with `503 SlowDown`
  and `Retry-After: 1`.
- Added a 64 KiB direct-to-disk streaming spooler for `PUT` and `UploadPart`:
  bodies are decoded, hashed and written incrementally to a temp file before
  verification and atomic rename.
- Added a 64 KiB disk-to-disk `CopyObject` path in disk mode so copies stream
  between files without loading the full object into memory.
- Added `BLOODFS_PROFILE_OPS=1` for per-request parse/auth/checksum/route/blob/meta
  timing lines.

### Changed

- Requests carrying both `Transfer-Encoding` and `Content-Length` are rejected with
  HTTP `400` per RFC 9112.
- **Performance & local resource usage:** metadata mutations now append O(1) framed
  records to a CRC32C-checked `index.wal` (replayed on startup with torn-tail
  recovery, compacted into `index.json` at 500 entries / 2 MiB and on clean
  shutdown) instead of rewriting the full index on every PUT/DELETE.
- Added `--durability strict|ordered|relaxed` / `BLOODFS_DURABILITY` (default
  `ordered`: `fdatasync` / `F_BARRIERFSYNC`; `strict`: `fsync` / `F_FULLFSYNC`;
  `relaxed`: atomic rename only for throwaway CI runs). `bloodfs doctor` and the
  startup log report the active mode.
- Removed redundant payload copies on PUT/GET/CopyObject/UploadPart, made Range and
  `partNumber` GETs read only the requested range, assembled completed multipart
  objects part-by-part into one staging file, pre-sized large HTTP response buffers,
  and switched CRC64NVME to a 256-entry lookup table.

### Upgrade notes

- Data format remains `1` and the compatibility line remains `0.1`; no data
  migration is required.
- **Blood toolchain:** `0.0.24`
- **Data format:** `1`
- **Contract changes:** additive only (`--max-inflight-bytes`,
  `BLOODFS_MAX_INFLIGHT_BYTES`, and the `maxInflightBytesDefault` / `maxConnsDefault`
  fields in `bloodfs contract --json`); existing commands, flags, environment
  variables and exit codes are unchanged.

## [0.1.0] - 2026-12-27

First release: BloodFS — an S3/R2-compatible object-storage emulator for the Blood
language, for local development and CI only.

### Added

- **S3/R2 API on port 9000** (standard S3/R2 API only; path-style `/{bucket}/{key}` and
  `<bucket>.localhost` virtual-host addressing):
  - Buckets: `ListBuckets`, `CreateBucket`, `HeadBucket`, `DeleteBucket`,
    `GetBucketLocation`.
  - Objects: `PutObject`, `GetObject` (single `Range`, `partNumber`, conditional
    GET/HEAD, `response-*` overrides), `HeadObject`, `DeleteObject` (idempotent 204,
    `If-Match`), `DeleteObjects`, `CopyObject` (`COPY`/`REPLACE` metadata, source and
    destination conditions).
  - Listing: `ListObjectsV2` (prefix, delimiter, max-keys ≤ 1000, continuation-token,
    start-after, `encoding-type=url`, fetch-owner) and `ListObjects` v1 (marker,
    `NextMarker`).
  - Multipart: `CreateMultipartUpload`, `UploadPart`, `ListParts`,
    `CompleteMultipartUpload`, `AbortMultipartUpload`, `ListMultipartUploads` (prefix
    and pagination).
  - CORS: `PutBucketCors`, `GetBucketCors`, `DeleteBucketCors`, `OPTIONS` preflight,
    and `Access-Control-*` headers on actual requests.
  - Unsupported operations and subresources (ACL, policy, tagging, versioning,
    lifecycle, encryption, website, logging, notification, replication, object-lock,
    etc.) return XML `501 NotImplemented`.
- **SigV4 authentication**: header auth and presigned query auth (1–604,800 s), clock
  skew window (900 s default), access-key check, profile-specific errors
  (`SignatureDoesNotMatch`, `InvalidAccessKeyId`, `AccessDenied`,
  `AuthorizationHeaderMalformed`, `RequestTimeTooSkewed`; `ExpiredRequest` on the `r2`
  profile).
- **aws-chunked decoding**: `Content-Encoding: aws-chunked` with
  `STREAMING-UNSIGNED-PAYLOAD-TRAILER` bodies and trailers as sent by the AWS CLI
  2.40.3 CRT client; chunk signatures are tolerated but not verified.
- **Checksums**: verifies `Content-MD5` and
  `x-amz-checksum-{crc32,crc32c,crc64nvme,sha1,sha256}` headers or trailers on
  PutObject, UploadPart, DeleteObjects, and PutBucketCors; computes CRC32, CRC32C,
  CRC64NVME (own implementation, check value `0xAE8B14860A799888`), SHA1, SHA256, and
  MD5; records checksum and checksum type; returns `x-amz-checksum-*` and
  `x-amz-checksum-type` on GET/HEAD only with `x-amz-checksum-mode: ENABLED` and not on
  206 responses; supports full-object and composite multipart checksums and per-part
  checksums in ListParts.
- **Profiles**: `s3` (default region `us-east-1`, 2,048-byte user metadata limit) and
  `r2` (region `auto` with empty/`us-east-1` aliases, `GetBucketLocation` returns
  `auto`, 8,192-byte user metadata limit, `501 NotImplemented` for R2-unimplemented
  headers).
- **Storage**: in-memory index persisted to `<data>/index.json` with atomic
  write-on-mutation; raw payload blobs at `objects/<bucket>/<h2>/<h2>/<sha256(key)>`;
  multipart parts at `uploads/<bucket>/<uploadId>/part-<N>.part`; `format.json` with
  `format_version` 1; ephemeral `memory` mode via `BLOODFS_DATA_DIR=memory`. A data
  directory written by a newer BloodFS (`formatVersion` > supported) is refused with
  exit code `3` and zero writes; a per-directory flock (`.bloodfs.lock`) makes a second
  server on the same data directory exit `4`.
- **Web console (port 9001, on by default)**: server-rendered HTML in Blood (no CDN, no
  JS build step) on its own loopback listener with four sections — **Buckets &
  Objects** (browse/upload/download/delete, text preview, create bucket/object),
  **Keys & Snippets** (endpoint and credentials, copyable AWS CLI/SDK snippets, SigV4
  presigned-URL generator), **Bucket Settings** (profile/region, CORS editor, delete
  bucket) and **Live Request Log** (polling the bounded in-memory ring; pause/resume,
  counters) — plus a **Preview as key** selector, adaptive dark/light/system theme
  persisted without flash, keyboard navigation and AA contrast. Disable with `--no-ui`
  or `BLOODFS_UI=off`; `BLOODFS_UI_PORT` changes the port. The console is an internal
  admin surface (not part of the contract) and never serves on port 9000.
- **CLI**: `serve` (default), `version`, `doctor`, `contract`, `migrate`, `help`;
  documented flags (`--profile`, `--host`, `--port`, `--data-dir`, `--access-key`,
  `--secret-key`, `--region`, `--buckets`, `--log-format`, `--max-body-bytes`,
  `--max-head-bytes`, `--max-headers`, `--clock-skew-seconds`, `--json`, `--no-ui`,
  `--no-migrate`, `--help`, `--version`) and `BLOODFS_*` environment variables; exit
  codes `0` ok, `1` failed, `2` usage/config, `3` data too new, `4` data locked,
  `5` migration blocked.
- **Container**: multi-stage `Dockerfile` pinned to Blood `0.0.24`, distroless nonroot
  glibc runtime (`/data` volume, non-root UID 65532, ports 9000/9001), OCI labels, license
  files in `/licenses/`, agent skill in `/usr/share/bloodfs/skill/`,
  `docker-compose.yml`; CI-published `ghcr.io/lohitcode/bloodfs:dev` and release tags.
- **Tests, benchmarks, and docs**: unit/contract tests (`tests/`), local-s3 comparison
  benchmark suite (`benchmarks/`), documentation under `docs/` (architecture,
  compatibility, versioning, upgrading, clean-room, release), and the agent skill at
  `skills/bloodfs/`.
- **Governance and licensing**: MIT `LICENSE`, `THIRD-PARTY-NOTICES.md`, `UNICODE-LICENSE.txt`, and CI workflows (`ci`, `docker`, `release`, `blood-canary`).

### Security

- Local-development/CI-only posture: loopback bind by default, no TLS listener, public
  development default credentials, and unaudited Blood cryptography. No warranty.

### Upgrade notes

- Initial release: no upgrade path exists from earlier versions. Data format `1`; no
  migration is required or possible.
- **Blood toolchain:** `0.0.24`
- **Data format:** `1`
- **Contract changes:** initial contract (no prior contract to diff against).

[0.2.0]: https://github.com/lohitcode/bloodfs/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/lohitcode/bloodfs/releases/tag/v0.1.0
