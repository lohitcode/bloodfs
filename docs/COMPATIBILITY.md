# S3 / R2 Compatibility (BloodFS 0.1.0)

BloodFS implements a documented subset of the AWS S3 API and the Cloudflare R2
S3-compatible API for local development and CI. "Compatible" in this document means
**API-compatible for the listed operations** — not certified, endorsed, or complete.
Anything not listed as supported here is not a compatibility claim.

- **Profiles:** `s3` (default) and `r2` select policy tables (region defaults, metadata
  limits, header handling, error codes). They do not fork the API.
- **Addressing:** path-style `/{bucket}/{key}` plus `<bucket>.localhost` virtual-host
  addressing. No other virtual-host domains or wildcard DNS.
- **Port 9000** serves only the S3/R2 API; there are no proprietary endpoints.
- **Unsupported operations and subresources** return HTTP `501` with an S3 `<Error>`
  body (`Code` `NotImplemented`), never HTML and never a silent success.
- Status values: **Yes** = implemented; **Partial** = implemented with limits noted;
  **No** = not implemented (`501` unless noted). Items marked *unverified* are not
  covered by automated tests yet.

## Operations

| Operation | s3 | r2 | Notes |
|---|---|---|---|
| **Service / bucket** | | | |
| `ListBuckets` | Yes | Yes | |
| `CreateBucket` | Yes | Yes | Returns `200` with `Location`; R2 maps empty/`us-east-1` LocationConstraint to `auto` |
| `HeadBucket` | Yes | Yes | |
| `DeleteBucket` | Yes | Yes | `204` on success, `409` when not empty |
| `GetBucketLocation` | Yes | Yes | `s3`: configured region (default `us-east-1`); `r2`: `auto` |
| **Objects** | | | |
| `PutObject` | Partial | Partial | Request body bounded by `--max-body-bytes` (64 MiB default); checksums verified; ACL headers: `s3` accepts `x-amz-acl: private` as a no-op and rejects others, `r2` rejects ACL/grant headers |
| `GetObject` | Partial | Partial | Single `Range`, `partNumber` for multipart objects, conditional GET, `response-*` overrides; multi-range requests are not supported (see below) |
| `HeadObject` | Yes | Yes | Conditional HEAD; checksum headers with `x-amz-checksum-mode: ENABLED` (not on 206) |
| `DeleteObject` | Yes | Yes | `204`, idempotent, `If-Match` supported |
| `DeleteObjects` | Yes | Yes | Checksum verification applied to the request body |
| `CopyObject` | Yes | Yes | `COPY`/`REPLACE` metadata directives, source and destination conditions |
| `UploadPartCopy` | No | No | Absent in 0.1.0 |
| **Listing** | | | |
| `ListObjectsV2` | Yes | Yes | `prefix`, `delimiter`, `max-keys` ≤ 1000, `continuation-token`, `start-after`, `encoding-type=url`, `fetch-owner` |
| `ListObjects` (v1) | Yes | Yes | `marker`, `NextMarker` |
| `ListMultipartUploads` | Partial | Partial | `prefix` and pagination; `delimiter` grouping not implemented |
| **Multipart** | | | |
| `CreateMultipartUpload` | Yes | Yes | |
| `UploadPart` | Yes | Yes | Per-part checksums verified and recorded; part body bounded by `--max-body-bytes` |
| `ListParts` | Yes | Yes | Per-part checksums, `x-amz-mp-parts-count` |
| `CompleteMultipartUpload` | Yes | Yes | Full-object checksums for CRC64NVME/CRC32/CRC32C; composite (`<base64>-N`) for SHA1/SHA256 |
| `AbortMultipartUpload` | Yes | Yes | |
| **CORS** | | | |
| `PutBucketCors` | Yes | Yes | Request-body checksum verified |
| `GetBucketCors` | Yes | Yes | |
| `DeleteBucketCors` | Yes | Yes | |
| `OPTIONS` preflight + `Access-Control-*` | Yes | Yes | Headers added on actual requests from matching bucket CORS config |
| **Auth and body framing** | | | |
| SigV4 header auth | Yes | Yes | `X-Amz-Date` / `x-amz-date` required; clock skew 900 s default |
| Presigned query auth | Yes | Yes | Validity 1–604,800 s; expired → `403 AccessDenied` (`s3`) / `403 ExpiredRequest` (`r2`) |
| `UNSIGNED-PAYLOAD` | Yes | Yes | |
| `aws-chunked` bodies | Yes | Yes | `Content-Encoding: aws-chunked` with `STREAMING-UNSIGNED-PAYLOAD-TRAILER` (as sent by AWS CLI 2.40.3 CRT); trailers parsed; chunk signatures tolerated, **not verified** |
| **Checksums** | | | |
| `Content-MD5` | Yes | Yes | Verified on PutObject, UploadPart, DeleteObjects, PutBucketCors |
| `x-amz-checksum-crc32`, `-crc32c`, `-crc64nvme`, `-sha1`, `-sha256` | Yes | Yes | Verified from header or trailer; computed on upload; returned on GET/HEAD only with `x-amz-checksum-mode: ENABLED` and never on 206 |
| Multipart checksums | Yes | Yes | Full-object CRC64NVME/CRC32/CRC32C; composite SHA1/SHA256; per-part checksums |

### Explicitly not implemented (both profiles, `501 NotImplemented`)

Bucket ACLs (except the `s3` `private` no-op), bucket policies, versioning, tagging,
lifecycle, encryption/SSE, website, logging, notification, replication, object lock,
torrent, restore, Select, object attributes, grants, and other subresources not listed
above. No bucket or object versioning exists; overwrites replace the stored object.

## Limits

| Limit | Value | Notes |
|---|---|---|
| Key length | 1,024 UTF-8 bytes | S3 naming rules; invalid names are rejected, never silently normalized |
| List page size | 1,000 keys maximum | `max-keys` above 1,000 is capped |
| Presigned URL expiry | 1–604,800 s (7 days) | |
| Clock skew | ±900 s default | `--clock-skew-seconds` / `BLOODFS_CLOCK_SKEW_SECONDS` |
| User metadata | 2,048 bytes (`s3`) / 8,192 bytes (`r2`) | Profile-dependent |
| Buffered request body | 67,108,864 bytes (64 MiB) default | `--max-body-bytes` / `BLOODFS_MAX_BODY_BYTES`; applies per request (single PUT or each UploadPart) |
| Aggregate in-flight uploads | 268,435,456 bytes (256 MiB) default | `--max-inflight-bytes` / `BLOODFS_MAX_INFLIGHT_BYTES`; shared across S3 and UI listeners; excess uploads return `503 SlowDown` before buffering (`aws-chunked` reserves 2× for decoding) |
| Concurrent HTTP connections | 1,024 per listener | `--max-conns` / `BLOODFS_MAX_CONNS` |
| Upload read-progress stall timeout | 15 s | Stalled uploads close early instead of holding buffered memory for the full 60 s `idle_ms` |
| Request head / headers | 16,384 bytes / 64 headers | `--max-head-bytes`, `--max-headers` |
| Idle timeout / drain | 60 s / 5 s | Platform server defaults |
| Durability mode | `ordered` (`fdatasync` / `F_BARRIERFSYNC`) | `--durability strict\|ordered\|relaxed`, `BLOODFS_DURABILITY` (`strict` = `fsync`/`F_FULLFSYNC`; `relaxed` = atomic rename only) |
| S3/R2 service quotas (5 GiB single PUT, 5 GiB part, 10,000 parts, 5 MiB minimum part, 5 TiB object) | *unverified* | Documented S3/R2 service limits; 0.1.0 has not been load-tested at these sizes, and the 64 MiB body cap applies first unless raised |

## Known differences from AWS S3 and Cloudflare R2

1. **aws-chunked signatures are not verified.** Chunked bodies are decoded and
   trailers are applied, but per-chunk SigV4 signatures are tolerated without
   validation. Do not treat streaming-upload signature checks as a security boundary.
2. **Multi-range `Range` headers are ignored.** Only a single byte range or
   `partNumber` read is supported; multiple ranges are not combined into
   `multipart/byteranges`.
3. **`ListMultipartUploads` delimiter is not grouped.** Prefix filtering and
   pagination work; `delimiter`/`CommonPrefixes` grouping is not implemented.
4. **No versioning, ACLs, tagging, SSE, object lock, lifecycle, policy, website,
   logging, notification, replication, or Select.** These return `501 NotImplemented`
   (with the limited `s3` ACL `private` exception above).
5. **`UploadPartCopy` is absent.** Multipart uploads require uploading each part's
   bytes with `UploadPart`; server-side part copy is not available.
6. **Bodies are buffered with a 64 MiB per-request default cap and a 256 MiB aggregate cap.**
   Single-request payloads larger than `--max-body-bytes` are rejected (`413 EntityTooLarge`
   before buffering); concurrent uploads that would exceed `--max-inflight-bytes` are
   rejected with `503 SlowDown` + `Retry-After: 1` before buffering (shared across port 9000
   and the web UI on port 9001; `aws-chunked` reserves 2× to account for decoding). Use
   multipart uploads or raise the flags for larger single requests. Completed multipart
   objects are assembled part-by-part into a staging file rather than held twice in memory.
   **Metadata durability** is a local-dev trade-off selected by `--durability`:
   `ordered` (default) flushes via `fdatasync`/`F_BARRIERFSYNC` and appends to an
   `index.wal` replayed on startup (torn tails are discarded at the last valid CRC32C
   frame); `strict` adds the strongest flush; `relaxed` skips fsync entirely.
7. **Conditional writes are atomic only within one server process.** The server
   handles requests against an in-memory index in a single process and enforces one
   server per data directory; there is no multi-writer or multi-process concurrency
   guarantee.
8. **R2 NFC key normalization is not implemented.** Keys are stored byte-exact in both
   profiles; lookups require the same Unicode normalization form that was written.
9. **R2 rate limits and edge behavior are not emulated.** No per-key write rate
   limiting (`429 SlowDown`), no regional/edge consistency model, no R2-specific
   features (Workers bindings, custom domains, lifecycle rules).
10. **Single credential, no IAM.** One configured access/secret key pair; no users,
    policies, STS, or signature-v4 session tokens. `InvalidAccessKeyId` is returned
    for a wrong access key; `SignatureDoesNotMatch` for a bad signature.
11. **HTTP only.** No TLS listener in 0.x; requests are plain HTTP on the configured
    port.
12. **Virtual-host addressing is limited to `<bucket>.localhost`.** No custom domain
    suffixes or wildcard DNS.
13. **Multipart upload lifecycle.** Multipart uploads do not expire automatically;
    they persist until completed or aborted.
14. **Error message text is not guaranteed to match AWS/R2.** Status codes, error
    codes, and XML element names are the compatibility surface; `<Message>` wording may
    differ.
15. **`x-amz-request-id` format is fixed (16 lowercase hex characters); values are not
    comparable to real S3/R2 request IDs.** `x-amz-id-2` is also 16 hex characters.

## Unverified in 0.1.0

- Behavior with SDKs other than the AWS CLI 2.40.3 CRT client has not been verified in
  this branch's automated checks (contract tests live on the standalone `tests` branch).
- Effective enforcement of the large S3/R2 quotas listed above.
- Date-based conditional headers (`If-Modified-Since`, `If-Unmodified-Since`) and
  `DeleteObjects` quiet-mode details.
- `x-amz-expected-bucket-owner` handling on the `s3` profile (the `r2` profile rejects
  R2-unimplemented headers).
- Full `ListObjects` delimiter/encoding edge cases beyond the tested cases.

## Tested against

- AWS CLI `2.40.3` (CRT client) for uploads including `aws-chunked` trailers.
- Additional suites (raw SigV4 vectors, boto3, AWS SDK for JavaScript, presigned URLs,
  CORS) live on the standalone `tests` branch.

Report missing operations or behavior differences as GitHub issues with the exact
request, expected S3/R2 response, and observed BloodFS response.
