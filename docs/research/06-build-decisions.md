# BloodFS build decisions (as implemented in this repo, 2026-12-27)

This file is the source of truth for subagents writing docs, harnesses and tests.

## Repository / identity
- Repo: `github.com/lohitcode/bloodfs` (personal GitHub, handle `lohitcode`). Image: `ghcr.io/lohitcode/bloodfs`.
- Product: "BloodFS — an S3/R2-compatible object-storage emulator for the Blood language". Local dev & CI only.
- Version 0.1.0. Data `formatVersion` 1.
- License: Apache-2.0 for everything (code, docs, SKILL.md, Dockerfile, CI). Copyright holder text:
  "Copyright 2026 BloodFS contributors". Upstream Blood is MIT (Copyright (c) 2026 Anomaly) — notices preserved.
- Contribution model: DCO 1.1 (`Signed-off-by`), no CLA; AI-assisted contributions allowed with human sign-off + provenance.

## Blood workspace (repo root, Blood toolchain 0.0.24 pinned in workspace.blood)
- `core/` (package `core`, `caps: []`, dep `xml` `.Blood`): pure logic — wire (uri, dates, crypto/checksums, xml DOM on pkg/xml, headers, sigv4), domain (model, errors, validation, conditions, range, etag, listing), profile (s3/r2 policy tables).
- `store/` (package `store`, caps `.Fs .Clock`, dep core): storage engine. In-memory `Map`s + `<root>/index.json` atomic write on mutation (via `std.sys.Fs.write`, fsync+rename), payload blobs under `<root>/objects/<bucket>/<h2>/<h2>/<sha256(key)>`, multipart parts under `<root>/uploads/<bucket>/<uploadId>/part-<N>.part`; `<root>/format.json` = `{format_version, product, created_with}`. `root == ""` = memory-only mode (`BLOODFS_DATA_DIR=memory`, blobs in memory, no FS). No bucket/object versioning.
- `platform/` (package `platform`, caps from http, dep `http` `.Blood`): `src/server.blood` adapter. Defines `platform.Handler` service, `BridgeHandler` layer adapting `http.ConnHandler`, `platform.listen(host, port)`, `platform.serve_service(listener, signals, Options) -> bool` (uses `http.SignalCycle`, `Reactor.dispatch_handler_service_sockets`), default Options { max_body 64 MiB, max_head 16384, max_headers 64, idle_ms 60000, drain_ms 5000 }.
- `app/` (package `bloodfs`, entry `bloodfs.main`, caps host): config, request parsing, aws-chunked decoder, auth (SigV4), response writer, S3 API layer, dispatch, CLI, later UI.
- Workspace grants: `http -> schedule .Clock`, `http -> tls .Fs`, `http -> tls.io .Fs .Net`.

## CLI / env contract (0.1.0)
- Commands: `serve` (default), `version`, `doctor`, `contract`, `migrate`, `help`.
- Flags: `--profile s3|r2`, `--host 127.0.0.1|0.0.0.0`, `--port N` (9000), `--data-dir DIR|memory`, `--access-key`, `--secret-key`, `--region`, `--buckets a,b`, `--log-format text|json`, `--max-body-bytes`, `--max-head-bytes`, `--max-headers`, `--clock-skew-seconds`, `--json`, `--no-ui`, `--no-migrate`, `--help`, `--version`; `--name=value` supported.
- Env: `BLOODFS_PROFILE` (s3), `BLOODFS_ACCESS_KEY` (bloodfs), `BLOODFS_SECRET_KEY` (bloodfs-dev-secret), `BLOODFS_REGION` (profile default), `BLOODFS_DATA_DIR` (`~/.local/share/bloodfs`, or `memory`), `BLOODFS_PORT` (9000), `BLOODFS_HOST` (127.0.0.1), `BLOODFS_BUCKETS`, `BLOODFS_LOG_FORMAT` (text), `BLOODFS_MAX_BODY_BYTES` (67108864), `BLOODFS_MAX_HEAD_BYTES` (16384), `BLOODFS_MAX_HEADERS` (64), `BLOODFS_CLOCK_SKEW_SECONDS` (900), `BLOODFS_AUTO_MIGRATE` (1), `BLOODFS_UI` (off in 0.1 unless enabled), `BLOODFS_UI_PORT` (9001).
- Exit codes: 0 ok, 1 failed, 2 usage/config, 3 data too new, 4 data locked, 5 migration blocked.
- Port 9000 serves ONLY standard S3/R2 API (no proprietary endpoints). Optional UI is on 9001.
- Docker defaults (planned): image `ghcr.io/lohitcode/bloodfs:dev`, BLOODFS_HOST=0.0.0.0, BLOODFS_DATA_DIR=/data, volume /data, port 9000, non-root, glibc base.

## S3 API surface implemented in 0.1
- Addressing: path-style `/{bucket}/{key}` plus `<bucket>.localhost` virtual-host.
- Buckets: ListBuckets, CreateBucket (200 + Location), HeadBucket, DeleteBucket (204/409), GetBucketLocation.
- Objects: PutObject, GetObject (Range, partNumber for multipart, conditional GET/HEAD, response-* overrides), HeadObject, DeleteObject (204 idempotent, If-Match), DeleteObjects, CopyObject (COPY/REPLACE metadata, source conditions, dest conditions).
- Listing: ListObjectsV2 (prefix, delimiter, max-keys<=1000, continuation-token, start-after, encoding-type=url, fetch-owner), ListObjects v1 (marker, NextMarker).
- Multipart: CreateMultipartUpload, UploadPart, ListParts, CompleteMultipartUpload, AbortMultipartUpload, ListMultipartUploads (prefix + pagination). UploadPartCopy may be absent.
- CORS: PutBucketCors, GetBucketCors, DeleteBucketCors, OPTIONS preflight, Access-Control-* on actual requests.
- Auth: SigV4 header auth + presigned query auth (1..604800s). X-Amz-Date + x-amz-date required; clock skew 900s default; access key check; 403 SignatureDoesNotMatch / InvalidAccessKeyId / AccessDenied; 400 AuthorizationHeaderMalformed; 403 RequestTimeTooSkewed.
- aws-chunked decoding: `Content-Encoding: aws-chunked` + `STREAMING-UNSIGNED-PAYLOAD-TRAILER` bodies from AWS CLI 2.40.3 CRT client; trailers parsed (`x-amz-checksum-crc64nvme` etc.); chunk signatures tolerated, not verified.
- Checksums: verifies Content-MD5, x-amz-checksum-{crc32,crc32c,crc64nvme,sha1,sha256} header or trailer on PutObject/UploadPart/DeleteObjects/PutBucketCors; computes CRC32/CRC32C (std.hash), CRC64NVME (own impl, check value 0xAE8B14860A799888), SHA1/SHA256/MD5; records checksum + type on objects; returns x-amz-checksum-* + x-amz-checksum-type on GET/HEAD only when `x-amz-checksum-mode: ENABLED` and not 206; multipart: full-object CRC64NVME/CRC32/CRC32C, composite SHA1/SHA256 (`<base64>-N`); per-part checksums in ListParts, x-amz-mp-parts-count.
- Profiles: s3 default region us-east-1, metadata limit 2048; r2 region `auto` (empty/us-east-1 alias), metadata limit 8192, GetBucketLocation returns auto, rejects R2-unimplemented headers with 501 NotImplemented, expired presigned -> 403 ExpiredRequest. s3: x-amz-acl private accepted no-op, others 501; SSE/object-lock/tagging/website/grants -> 501 NotImplemented in both.
- Unsupported subresources/ops (acl, policy, versioning, tagging, lifecycle, encryption, website, logging, notification, replication, object-lock, torrent, restore, select, attributes, ...) -> 501 NotImplemented XML.
- Error XML: bare `<Error>` root (no xmlns) with Code, Message, Resource, RequestId; success XML has xmlns `http://s3.amazonaws.com/doc/2006-03-01/`; x-amz-request-id + x-amz-id-2 (16 hex) on every response; Date from pkg/http.

## Storage model fields (core/domain/model.blood)
ObjectMeta { bucket, key, size, etag (hex, no quotes; multipart `<md5>-N`), content_type, last_modified, headers[], user_meta[], checksums[] (alg name -> base64), checksum_type, storage_class, part_count, part_sizes[], part_checksums[] }.
UploadMeta { upload_id, bucket, key, initiated, content_type, headers, user_meta, checksum_algorithm, checksum_type, storage_class, parts[] }.

## UI (planned, built by UI subagent; port 9001, off with --no-ui)
- SSR HTML in Blood (pkg/html / manual), sections: Buckets & Objects, Keys & Snippets, Bucket Settings, Live Request Log; "Preview as key"; dark/light/system theme; WCAG AA a11y; live log via polling or SSE; reads shared server state.
- Status API under 9001 is internal (not contract).

## Comparison benchmark (vs shyim/local-s3, both as Docker images)
- Scenarios: image size, cold start time, idle RSS/CPU, RSS under load, PUT/GET throughput small (1 KiB) & large (8 MiB, 64 MiB), multipart, concurrency, listings, UI existence/responsiveness, presigned URLs, CORS preflight, R2 profile, feature matrix, s3-tests subset. Output: benchmarks/ scripts + benchmarks/RESULTS.md + docs/COMPARISON.md for GitHub.
