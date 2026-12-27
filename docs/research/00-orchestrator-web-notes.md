# Orchestrator web-verification notes (via Browse/Chrome, 2026-12-27)

All facts below were read from live Cloudflare R2 docs on 2026-12-27 (markdown endpoints).

## R2 S3 API compatibility (https://developers.cloudflare.com/r2/api/s3/api/, "Last updated Nov 10, 2026")

- Region: R2 region is `auto`. Empty value and `us-east-1` alias to `auto`. Same for `LocationConstraint` in `CreateBucket`.
- Checksum types supported in R2:
  - `CRC64NVME`: FULL_OBJECT yes, COMPOSITE no.
  - `CRC32`, `CRC32C`, `SHA1`, `SHA256`: FULL_OBJECT no, COMPOSITE yes.
- Bucket-level implemented: ListBuckets, HeadBucket, CreateBucket, DeleteBucket, DeleteBucketCors, GetBucketCors, GetBucketLifecycleConfiguration, GetBucketLocation, GetBucketEncryption, PutBucketCors, PutBucketLifecycleConfiguration.
- Bucket-level NOT implemented (45+ ops): ACLs, Analytics, Inventory, Logging, Metrics, Notification, OwnershipControls, Policy, PolicyStatus, Replication, RequestPayment, Tagging, Versioning, Website, ObjectLock, PublicAccessBlock, Accelerate, IntelligentTiering, PutBucketEncryption, PutBucketLifecycle (v1), etc.
- Feature flags NOT implemented on implemented bucket ops: `x-amz-acl`, `x-amz-grant-*` (CreateBucket); `x-amz-bucket-object-lock-enabled` (CreateBucket); `x-amz-expected-bucket-owner` (all listed bucket ops); checksum headers on PutBucketCors / PutBucketLifecycleConfiguration.
- Implemented object-level ops (per page): HeadObject, ListObjects (v1), ListObjectsV2, GetObject, PutObject, DeleteObject, DeleteObjects, ListMultipartUploads, CreateMultipartUpload, CompleteMultipartUpload, AbortMultipartUpload, CopyObject, UploadPart, UploadPartCopy, ListParts.
- Unimplemented object-level ops visible: GetObjectTagging, DeleteObjectTagging (4 rows in table; full list needs recheck if needed).
- PutObject: conditional ops (If-Match, If-Modified-Since, If-None-Match, If-Unmodified-Since) supported; system metadata (Content-Type, Cache-Control, Content-Disposition, Content-Encoding, Content-Language, Expires, Content-MD5) supported; storage class STANDARD/STANDARD_IA; SSE-C supported; `x-amz-website-redirect-location` no; SSE (KMS etc.) no; tagging no; object lock no; ACL/grants no; expected-bucket-owner no; request-payer no.
- HeadObject/GetObject: conditional ops supported; Range + partNumber supported (page says Range has no effect in HeadObject); SSE-C supported; request-payer/expected-owner no.
- ListObjectsV2: list-type, continuation-token, delimiter, encoding-type, fetch-owner, max-keys, prefix, start-after; request-payer/expected-owner no.
- ListObjects v1: delimiter, encoding-type, marker, max-keys, prefix.
- UploadPart: Content-MD5; SSE-C; note "Uploading to the same part number replaces the previous part. If a subsequent upload to the same part fails, the original part is lost and must be re-uploaded."
- CopyObject: `x-amz-metadata-directive`; system metadata; copy-source conditions (`x-amz-copy-source-if-*`); storage class; SSE-C; no ACL/website/SSE/tagging/object-lock/expected-owner/`x-amz-checksum-algorithm`.
- UploadPartCopy: x-amz-copy-source required; Range (`x-amz-copy-source-range`); SSE-C; no copy-source conditions; no request-payer/expected-owner.
- DeleteObjects: XML batch, supports Quiet, per-key errors; no MFA/object-lock/request-payer/expected-owner.
- CompleteMultipartUpload conditional ops: If-Match, If-Modified-Since, If-None-Match, If-Unmodified-Since supported (atomic, see conditional ops page). CreateMultipartUpload accepts conditionals but API page says "Conditional headers on CreateMultipartUpload are not retained with the upload and are not re-evaluated at completion."

## R2 conditional operations (https://developers.cloudflare.com/r2/api/s3/conditional-operations/)

- Supported on: CreateMultipartUpload, CompleteMultipartUpload, CopyObject (R2-specific headers `cf-copy-destination-if-match`, `cf-copy-destination-if-none-match`, `cf-copy-destination-if-modified-since`, `cf-copy-destination-if-unmodified-since`), PutObject.
- Header semantics: If-Match (`*` or ETag list; fails if key missing); If-None-Match (`*` or ETag list; succeeds if key missing); If-Modified-Since (succeeds if last modified after date; fails if missing); If-Unmodified-Since (succeeds if not modified after date; succeeds if missing).
- ETags double-quoted, comma-separated. If-Match strong comparison (weak ETags never match); If-None-Match weak comparison. Dates HTTP-date, 1-second precision.
- Precedence: If-None-Match present & passes -> If-Modified-Since ignored; If-Match present & passes -> If-Unmodified-Since ignored. If key does not exist, If-Modified-Since always fails.
- Atomicity: condition evaluated atomically at commit, competing conditional writes serialized; concurrent `If-None-Match: *` -> exactly one succeeds, others 412 PreconditionFailed.

## R2 limits (https://developers.cloudflare.com/r2/platform/limits/, dateModified 2026-12-15)

- Object key length: 1,024 bytes.
- Object metadata size: 8,192 bytes (R2) [S3 is 2,048 bytes — profile delta note].
- Max object size: 4.995 TiB (5 TiB minus 5 GiB); single-part max 4.995 GiB; max upload parts: 10,000.
- 1,000,000 buckets/account default.
- Concurrent writes to same key: 1/sec; higher rate -> 429 rate limited.
- Multipart part size: 5 MiB – 5 GiB per part (https://developers.cloudflare.com/r2/objects/upload-objects/).

## R2 presigned URLs (https://developers.cloudflare.com/r2/api/s3/presigned-urls/)

- Expiry: 1 second to 7 days (604,800 seconds).
- Expired presigned URLs return `403` `ExpiredRequest` (R2-specific code), and R2 does not include CORS response headers on expired presigned URL responses.

## R2 CORS (https://developers.cloudflare.com/r2/buckets/cors/)

- Presigned URL browser flows still require a bucket CORS policy allowing origin/methods GET, PUT, HEAD, DELETE and headers.

## R2 Unicode interoperability (https://developers.cloudflare.com/r2/reference/unicode-interoperability/, 2026-04-21)

- R2 NFC-normalizes key names before storing by default (`Héllo` and `Héllo` are the same object). Listing returns the last uploaded encoding for display.
- R2 and Linux are case-sensitive; Windows/macOS filesystems are not.
