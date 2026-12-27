# BloodFS Supported Operations (0.1.0)

Source of truth: `docs/COMPATIBILITY.md` in the repository and `bloodfs contract
--json` from the running binary. S3 and R2 profiles implement the same operation set
with different policy (region, metadata limit, header handling, error codes).

## Operations

### Service and bucket

| Operation | s3 | r2 | Notes |
|---|---|---|---|
| ListBuckets | yes | yes | |
| CreateBucket | yes | yes | `200` + `Location`; r2 maps empty/`us-east-1` LocationConstraint to `auto` |
| HeadBucket | yes | yes | |
| DeleteBucket | yes | yes | `204`; `409` if not empty |
| GetBucketLocation | yes | yes | `s3`: configured region; `r2`: `auto` |

### Objects

| Operation | s3 | r2 | Notes |
|---|---|---|---|
| PutObject | yes | yes | Body capped by `--max-body-bytes` (64 MiB default); checksums verified; r2 rejects `x-amz-acl`; s3 accepts `x-amz-acl: private` as a no-op |
| GetObject | yes | yes | Single `Range`, `partNumber` (multipart), conditional headers, `response-*` overrides; multi-range ignored |
| HeadObject | yes | yes | Conditional HEAD; checksums with `x-amz-checksum-mode: ENABLED` |
| DeleteObject | yes | yes | `204`, idempotent, `If-Match` |
| DeleteObjects | yes | yes | Checksum verified on body |
| CopyObject | yes | yes | `COPY`/`REPLACE` metadata; source and destination conditions |
| UploadPartCopy | no | no | Returns `501 NotImplemented` |

### Listing

| Operation | s3 | r2 | Notes |
|---|---|---|---|
| ListObjectsV2 | yes | yes | `prefix`, `delimiter`, `max-keys` ≤ 1000, `continuation-token`, `start-after`, `encoding-type=url`, `fetch-owner` |
| ListObjects (v1) | yes | yes | `marker`, `NextMarker` |
| ListMultipartUploads | partial | partial | `prefix` + pagination; `delimiter` grouping not implemented |

### Multipart

| Operation | s3 | r2 | Notes |
|---|---|---|---|
| CreateMultipartUpload | yes | yes | |
| UploadPart | yes | yes | Part checksums verified; body capped by `--max-body-bytes` |
| ListParts | yes | yes | Per-part checksums, `x-amz-mp-parts-count` |
| CompleteMultipartUpload | yes | yes | Full-object CRC64NVME/CRC32/CRC32C; composite SHA1/SHA256 |
| AbortMultipartUpload | yes | yes | |

### CORS

| Operation | s3 | r2 | Notes |
|---|---|---|---|
| PutBucketCors | yes | yes | Body checksum verified |
| GetBucketCors | yes | yes | |
| DeleteBucketCors | yes | yes | |
| OPTIONS preflight + `Access-Control-*` | yes | yes | Driven by bucket CORS config |

### Auth, framing, checksums

- SigV4 header auth and presigned query auth (1–604,800 s) on both profiles.
- `UNSIGNED-PAYLOAD` and `Content-Encoding: aws-chunked` with
  `STREAMING-UNSIGNED-PAYLOAD-TRAILER` bodies (AWS CLI 2.40.3 CRT client). Trailers
  parsed; chunk signatures tolerated, **not verified**.
- `Content-MD5` and `x-amz-checksum-{crc32,crc32c,crc64nvme,sha1,sha256}` verified
  from headers or trailers on PutObject, UploadPart, DeleteObjects, PutBucketCors.
- Checksum headers on GET/HEAD only with `x-amz-checksum-mode: ENABLED` and never on
  `206` responses. Multipart: full-object CRC64NVME/CRC32/CRC32C, composite
  (`<base64>-N`) SHA1/SHA256, per-part checksums in ListParts.

## Unsupported (both profiles → `501 NotImplemented`)

Bucket ACLs (except s3 `private` no-op), bucket policies, versioning, tagging,
lifecycle, encryption/SSE, website, logging, notification, replication, object lock,
torrent, restore, Select, object attributes, grants, and any subresource not listed
above. No bucket or object versioning; overwrites replace objects.

## Limits and defaults

- Request body: 64 MiB (`--max-body-bytes` / `BLOODFS_MAX_BODY_BYTES`, 67108864).
- Head: 16,384 bytes; headers: 64 (`--max-head-bytes`, `--max-headers`).
- Key ≤ 1,024 UTF-8 bytes; list page ≤ 1,000 keys.
- Presigned expiry 1–604,800 s; clock skew window 900 s default.
- User metadata: 2,048 bytes (`s3`) / 8,192 bytes (`r2`).
- Idle timeout 60 s; graceful drain 5 s.
- Large S3/R2 quotas (GiB/TiB sizes, 10,000 parts) are service targets, not verified
  under load in 0.1.0; the 64 MiB body cap applies first unless raised.

## Behavioral notes

- Errors: XML `<Error>` with `Code`, `Message`, `Resource`, `RequestId`; success XML
  carries `xmlns="http://s3.amazonaws.com/doc/2006-03-01/"`.
- Every response has `x-amz-request-id` and `x-amz-id-2` (16 hex chars) plus `Date`.
- Expired presign: `403 AccessDenied` on `s3`, `403 ExpiredRequest` on `r2`.
- `sigv4` clock errors: `403 RequestTimeTooSkewed`; malformed auth header:
  `400 AuthorizationHeaderMalformed`.
- Keys are stored byte-exact; R2 NFC normalization is not implemented.
- Conditional writes are atomic only within the single server process.
- No TLS; HTTP only. Port 9000 is S3/R2 only — no health/admin endpoints.
