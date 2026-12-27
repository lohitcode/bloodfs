# 03 — S3 / Cloudflare R2 Protocol Parity Reference (for BloodFS)

Research date: 2026-12-27. **Local-only research** (no network requests were made). Every claim below carries an evidence tag:

| Tag | Meaning |
|---|---|
| `[MODEL]` | Extracted from AWS CLI v2.40.3's bundled botocore S3 service model: `/opt/homebrew/Cellar/awscli/2.40.3_1/libexec/lib/python3.15/site-packages/awscli/botocore/data/s3/2006-03-01/service-2.json` (and `paginators-1.json`, `waiters-2.json`, `endpoint-rule-set-1.json`). Key paths given like `operations.PutObject.http`. |
| `[CODE]` | Read from bundled botocore / awscli Python source at `/opt/homebrew/Cellar/awscli/2.40.3_1/libexec/lib/python3.15/site-packages/awscli/botocore/*.py`, `.../awscli/customizations/s3/*.py`, `.../awscli/s3transfer/*.py`. |
| `[CAPTURE]` | Observed by running the real `/opt/homebrew/bin/aws` (v2.40.3) against a loopback capture server (`_scripts/capture_server.py`, 127.0.0.1 only) with fake credentials. Raw logs in `_scripts/cap/*.jsonl`. |
| `[UNVERIFIED]` | Memory / AWS-or-R2-or-ceph documentation knowledge not verifiable offline. A URL to check later is always given. |

**Toolchain under test** `[CAPTURE]`: `aws-cli/2.40.3 Python/3.15.2 Darwin/27.3.0 source/arm64`; bundled botocore `2.0.0dev155` (vendored as `awscli.botocore`, import-hooked as `botocore` by `awscli/__init__.py`); `s3transfer 0.5.1` (vendored); `awscrt 0.38.1`; user-agent shows `CRTS3NativeClient/1.5.2` for `aws s3 cp/ls`.

**How to read this**: Sections 1–5 are the S3 (`s3` profile) contract BloodFS must implement. Section 6 is the `r2` profile delta table (all rows `[UNVERIFIED]` except where they restate the botocore model). Section 7 maps ceph/s3-tests (all `[UNVERIFIED]`). Section 8 is the pitfall list.

---

## 0. Executive summary of what breaks emulators with this exact CLI

1. `aws s3 cp` (and `aws s3 sync/ls/rm`) does **not** use the pure-Python botocore path on macOS arm64: it auto-selects the CRT native client (`CRTS3NativeClient/1.5.2`) and, unless overridden, sets `ChecksumAlgorithm=CRC64NVME` on every upload `[CAPTURE]` `[CODE s3transfer/manager.py:517-523, s3transfer/utils.py:823-827]`.
2. Every `PutObject`/`UploadPart` from `aws s3 cp` arrives as **`Content-Encoding: aws-chunked`**, `x-amz-content-sha256: STREAMING-UNSIGNED-PAYLOAD-TRAILER`, `x-amz-trailer: x-amz-checksum-crc64nvme`, `x-amz-decoded-content-length: N`, terminating in a trailer `x-amz-checksum-crc64nvme:<base64>` — with `Content-Length: <encoded length>` (CRT client, even over plain HTTP) or `Transfer-Encoding: chunked` (pure-Python client over HTTPS) `[CAPTURE]`.
3. Default `request_checksum_calculation` and `response_checksum_validation` are both **`when_supported`** `[CODE configprovider.py:165-176]`; the default algorithm constant is **`CRC64NVME`** `[CODE httpchecksum.py:42]` (not CRC32 as in 2025-era botocore). Pure-Python overloads add `x-amz-sdk-checksum-algorithm: CRC64NVME` + `x-amz-checksum-crc64nvme` header on HTTP, or an unsigned trailer over HTTPS `[CAPTURE]`.
4. Every `GetObject`/`HeadObject` from this CLI sends **`x-amz-checksum-mode: ENABLED`** automatically, and both clients **validate** any `x-amz-checksum-*` response header they get back and fail downloads on mismatch `[CAPTURE]` `[CODE handlers.py:1228-1240, httpchecksum.py:523-585, s3transfer/checksums.py:38-48]`. A checksum you return must be *correct*, or you must omit it; never return placeholder checksums.
5. A 200 response whose XML root element is `<Error>` (CompleteMultipartUpload late failure) is treated as HTTP 500 for retry `[CODE handlers.py:119-134, 1183-1196]`; error XML must use a bare `<Error>` root (no `xmlns`) or botocore will not recognize the body `[CODE parsers.py:1415-1476]`.
6. Custom `--endpoint-url` defaults to **path-style** unless `s3.addressing_style=virtual`; virtual style with a custom endpoint becomes `http://<bucket>.<host>:<port>/<key>` (bucket gets prepended to host *including port*) `[CODE args.py:684-691]` `[CAPTURE presign]`.
7. Paths are **not** normalized: keys with leading `/`, `//`, `./`, `../` reach the server byte-for-byte after percent-encoding with safe set `/~` `[CAPTURE]`. Any router/framework that cleans URL paths will corrupt keys.

---

## 1. Operation inventory (from `service-2.json`, 116 operations total)

Model metadata `[MODEL metadata]`: `apiVersion=2006-03-01`, `protocol=rest-xml`, `endpointPrefix=s3`, `signatureVersion=s3`, `auth=[aws.auth#sigv4]`, `checksumFormat=md5`.

### 1.1 Must-have surface (BloodFS core)

Notation: `{B}` = bucket, `{K+}` = greedy key (percent-encoded, `/` kept). All XML responses use namespace `xmlns="http://s3.amazonaws.com/doc/2006-03-01/"` on the root (botocore ignores it on success; see §8 for `<Error>`). Response headers `x-amz-request-id`, `x-amz-id-2` and `Date` are always sent (see §4).

#### Buckets

| Operation | HTTP / path / query | Success | Request essentials (`[MODEL]` input members) | Response essentials (`[MODEL]` output / XML) | Errors |
|---|---|---|---|---|---|
| `ListBuckets` | `GET /` (query: `max-buckets`, `continuation-token`, `prefix`, `bucket-region`) | 200 XML | none required | `ListAllMyBucketsResult` → `Owner{ID,DisplayName}`, `Buckets/Bucket{Name,CreationDate[ISO8601],BucketRegion?,BucketArn?}`, `ContinuationToken?`, `Prefix?` | none modeled (403 AccessDenied) |
| `CreateBucket` | `PUT /{B}` | **200** (not 201) | Body optional `CreateBucketConfiguration{LocationConstraint}`; headers `x-amz-acl`, `x-amz-grant-*`, `x-amz-bucket-object-lock-enabled`, `x-amz-object-ownership` | Header `Location:` — `/bucket` for us-east-1/regional-namespace, `http://bucket.s3.amazonaws.com/` for other regions `[MODEL CreateBucketOutput.Location doc]`; optional `x-amz-bucket-arn` | modeled: `BucketAlreadyExists`(409), `BucketAlreadyOwnedByYou`(409; us-east-1 legacy returns 200 & resets ACLs `[MODEL Error doc]`); `InvalidBucketName`(400), `InvalidLocationConstraint`(400), `TooManyBuckets`(400) `[MODEL Error doc]` |
| `HeadBucket` | `HEAD /{B}` | 200, empty body | `x-amz-expected-bucket-owner?` | Headers: `x-amz-bucket-region`, `x-amz-bucket-arn?`, `x-amz-bucket-location-type?`, `x-amz-bucket-location-name?`, `x-amz-access-point-alias?` | `NoSuchBucket` 404 (empty body), 403 (no access), 301/307 wrong region `[UNVERIFIED]` |
| `DeleteBucket` | `DELETE /{B}` | **204** | `x-amz-expected-bucket-owner?` | empty | `BucketNotEmpty` 409, `NoSuchBucket` 404 |
| `GetBucketLocation` | `GET /{B}?location` | 200 XML | — | `<LocationConstraint xmlns="…">region</LocationConstraint>`; **empty element for us-east-1** (botocore sets `LocationConstraint=None` `[CODE handlers.py:537-551]`); R2 returns `auto` `[UNVERIFIED]` | `NoSuchBucket` 404 |
| `GetBucketVersioning` | `GET /{B}?versioning` | 200 XML | — | `<VersioningConfiguration xmlns="…"/>` (empty when never enabled) or `<Status>Enabled\|Suspended</Status>` | `NoSuchBucket` 404 |
| `PutBucketVersioning` | `PUT /{B}?versioning` | 200 | Checksum required by SDK `[MODEL httpChecksum.requestChecksumRequired=true]`; body `VersioningConfiguration{Status,MFADelete}` | empty | `IllegalVersioningConfigurationException` 400 `[MODEL Error doc]` |

#### Objects

| Operation | HTTP / path / query | Success | Request essentials | Response essentials | Errors |
|---|---|---|---|---|---|
| `PutObject` | `PUT /{B}/{K+}` | 200 | Body; `Content-Length`; `Content-Type`; `Content-MD5?`; `x-amz-sdk-checksum-algorithm?`; `x-amz-checksum-{crc32,crc32c,crc64nvme,sha1,sha256,sha512,md5,xxhash64,xxhash3,xxhash128}?`; `x-amz-meta-*`; `Cache-Control`, `Content-Disposition`, `Content-Encoding`, `Content-Language`, `Expires`; `x-amz-tagging?`; **conditional**: `If-Match?`, `If-None-Match?` (only `*` documented); storage class/ACL/SSE/object-lock headers (see §1.3) | Headers: `ETag: "<md5hex>"` (quoted), echo of `x-amz-checksum-<alg>`, `x-amz-checksum-type: FULL_OBJECT?`, `x-amz-version-id?`, `x-amz-expiration?`; no body | `InvalidRequest`(400, conditional/lock misuse), `BadDigest`(400), `InvalidDigest`(400), `MetadataTooLarge`(400), `KeyTooLongError`(400), `EntityTooLarge`(400), `PreconditionFailed`(412), `ConditionalRequestConflict`(409) `[MODEL PutObjectRequest.IfMatch/IfNoneMatch docs]`, `NoSuchBucket`(404) |
| `GetObject` | `GET /{B}/{K+}` | 200 (206 for Range) | Headers: `Range?`, `If-Match?`, `If-None-Match?`, `If-Modified-Since?`, `If-Unmodified-Since?`, `x-amz-checksum-mode?` (SDK auto-sends `ENABLED`); query: `versionId?`, `partNumber?`, `response-cache-control`, `response-content-disposition`, `response-content-encoding`, `response-content-language`, `response-content-type`, `response-expires` | Headers: `Content-Length`, `Content-Type`, `ETag`, `Last-Modified` (RFC 822 GMT), `Accept-Ranges: bytes`, `Content-Range?`, `x-amz-meta-*`, `x-amz-mp-parts-count?`, `x-amz-tagging-count?`, `x-amz-checksum-<alg>` + `x-amz-checksum-type` **only when `x-amz-checksum-mode: ENABLED`** `[UNVERIFIED behavior; model GetObjectOutput members include all checksum headers]`; overrides from `response-*` queries | `NoSuchKey` 404, `InvalidObjectState` 403, `InvalidRange` 416, `PreconditionFailed` 412, `NotModified` 304 `[UNVERIFIED status]` |
| `HeadObject` | `HEAD /{B}/{K+}` | 200, **empty body** | Same conditional/range/`partNumber`/`versionId` headers as GetObject, no response overrides? (model includes `response-*` query members for HeadObject too `[MODEL HeadObjectRequest]`) | Same headers as GetObject **including `Content-Length` = object (or range) size**; no body | 404 (`NoSuchKey`/`NoSuchBucket` in headers only, empty body), 304, 412, 416 `[UNVERIFIED statuses]` |
| `DeleteObject` | `DELETE /{B}/{K+}` | **204**, always idempotent | `versionId?`; `If-Match?` (accepts `*`), `x-amz-if-match-last-modified-time?`, `x-amz-if-match-size?` (directory buckets only) `[MODEL docs]` | empty; `x-amz-delete-marker?` etc. for versioned | `PreconditionFailed` 412 on If-Match mismatch `[MODEL doc]`; NoSuchBucket 404 `[UNVERIFIED]` |
| `DeleteObjects` | `POST /{B}?delete` | 200 XML | **Checksum required by SDK** (`httpChecksumRequired=true` → SDK sends `x-amz-checksum-crc64nvme` + `x-amz-sdk-checksum-algorithm` `[CAPTURE]`; real S3 also accepts `Content-MD5`); body `<Delete xmlns="…"><Object><Key>..</Key>[<VersionId>]</Object>…<Quiet>true\|false</Quiet></Delete>` (botocore adds `<Quiet>false</Quiet>` when bool given; `\r`/`\n` in keys escaped as `&#xD;`/`&#xA;` `[CODE handlers.py:103-117]`) | `<DeleteResult xmlns="…">` → `Deleted{Key,VersionId?,DeleteMarker?,DeleteMarkerVersionId?}` (omitted when `Quiet=true`) and `Error{Key,VersionId?,Code,Message}` per key | per-key errors are **inside 200**; malformed XML → `MalformedXML` 400; `MissingContentMD5`/`InvalidRequest` if checksum absent `[UNVERIFIED code]` |
| `CopyObject` | `PUT /{B}/{K+}` (no query) | 200 XML (`CopyObjectResult{ETag,LastModified,Checksum*}`) | Required `x-amz-copy-source` (URL-encoded `bucket/key` or `/bucket/key`, optional `?versionId=`); `x-amz-metadata-directive: COPY\|REPLACE` (default COPY); `x-amz-tagging-directive: COPY\|REPLACE`; `x-amz-copy-source-if-{match,none-match,modified-since,unmodified-since}`; `If-Match?`/`If-None-Match?` (**destination** preconditions, new 2025 members `[MODEL CopyObjectRequest]`); metadata/Content-Type/etc. when REPLACE; `x-amz-checksum-algorithm?` | 200 with XML body **even after a late failure** is possible in real S3 (`<Error>` inside 200) `[CODE handlers.py:1183-1196]`; headers `x-amz-copy-source-version-id?`, `x-amz-version-id?` | `InvalidRequest`(400) for same-key copy without REPLACE `[UNVERIFIED]`, `PreconditionFailed`(412) for copy-source conditions `[UNVERIFIED]`, `NoSuchKey`(404) |

#### Listing

| Operation | HTTP / path / query | Success | Request query/headers (`[MODEL]`) | Response XML (`[MODEL]` shapes) | Notes |
|---|---|---|---|---|---|
| `ListObjectsV2` (must) | `GET /{B}?list-type=2` | 200 | `list-type=2`, `prefix`, `delimiter`, `max-keys` (default 1000, cap 1000), `continuation-token`, `start-after`, `encoding-type=url`, `fetch-owner=true`, header `x-amz-optional-object-attributes?` | `ListBucketResult`: `Name`, `Prefix`, `KeyCount`, `MaxKeys`, `Delimiter?`, `IsTruncated`, `Contents*` (`Key,LastModified,ETag,Size,StorageClass,Owner?,ChecksumAlgorithm*?,ChecksumType?`), `CommonPrefixes*` (`Prefix`), `EncodingType?`, `ContinuationToken?`, `NextContinuationToken?`, `StartAfter?` | botocore **always adds `encoding-type=url`** unless caller set one `[CODE handlers.py:748-754]` `[CAPTURE]`; it URL-decodes the listed fields client-side `[CODE handlers.py:773-784]` |
| `ListObjects` (v1) | `GET /{B}` (no `list-type`) | 200 | `prefix`, `delimiter`, `marker`, `max-keys`, `encoding-type=url` | `ListBucketResult`: `Name`, `Prefix`, `Marker`, `NextMarker?` (only when `delimiter` given), `MaxKeys`, `Delimiter?`, `IsTruncated`, `Contents*`, `CommonPrefixes*` | Status: still modeled, 116-op model; real S3 marks it "legacy" but supported `[UNVERIFIED doc note]`. Botocore paginator: `NextMarker \|\| Contents[-1].Key` `[MODEL paginators-1.json]`. **R2 does not support v1** `[UNVERIFIED]` → r2 profile 501 |
| `ListObjectVersions` (optional / 501) | `GET /{B}?versions` | 200 | `key-marker`, `version-id-marker`, `prefix`, `delimiter`, `max-keys`, `encoding-type` | `ListVersionsResult`: `Versions/Version`, `DeleteMarkers/DeleteMarker`, `NextKeyMarker`, `NextVersionIdMarker`, … | Only if versioning is ever implemented |
| `ListMultipartUploads` (must) | `GET /{B}?uploads` | 200 | `prefix`, `delimiter`, `key-marker`, `upload-id-marker`, `max-uploads` (1..1000), `encoding-type` | `ListMultipartUploadsResult`: `Bucket`, `KeyMarker`, `UploadIdMarker`, `NextKeyMarker`, `NextUploadIdMarker`, `Delimiter?`, `Prefix?`, `MaxUploads`, `IsTruncated`, `Upload*{Key,UploadId,Initiator{ID,DisplayName},Owner{ID,DisplayName},StorageClass,Initiated,ChecksumAlgorithm?,ChecksumType?}`, `CommonPrefixes*` | `Upload` element name from `MultipartUploadList` (flattened, shape `MultipartUpload`) |
| `ListParts` (must) | `GET /{B}/{K+}?uploadId=…` | 200 | `uploadId` (required), `max-parts`, `part-number-marker` | `ListPartsResult`: `Bucket`, `Key`, `UploadId`, `PartNumberMarker`, `NextPartNumberMarker`, `MaxParts`, `IsTruncated`, `Part*{PartNumber,LastModified,ETag,Size,Checksum*?}`, `Initiator`, `Owner`, `StorageClass`, `ChecksumAlgorithm?`, `ChecksumType?` | `NoSuchUpload` 404 `[UNVERIFIED: not in modeled errors list]` |

#### Multipart

| Operation | HTTP / path / query | Success | Request essentials | Response essentials | Errors |
|---|---|---|---|---|---|
| `CreateMultipartUpload` | `POST /{B}/{K+}?uploads` | 200 XML | Headers: `Content-Type`, `Cache-Control`, `Content-Disposition`, `Content-Encoding`, `Content-Language`, `Expires`, `x-amz-meta-*`, `x-amz-tagging`, `x-amz-storage-class`, `x-amz-checksum-algorithm` (**note: header is `x-amz-checksum-algorithm`, not `x-amz-sdk-…`** `[MODEL CreateMultipartUploadRequest.ChecksumAlgorithm]`), `x-amz-checksum-type: FULL_OBJECT\|COMPOSITE?`, ACL/SSE/object-lock headers | `InitiateMultipartUploadResult`: `Bucket`, `Key`, `UploadId`; headers echo `x-amz-checksum-algorithm?`, `x-amz-checksum-type?` | `NoSuchBucket` 404 |
| `UploadPart` | `PUT /{B}/{K+}?partNumber=N&uploadId=U` | 200 | `partNumber` 1..10000 `[MODEL UploadPartRequest.PartNumber doc]`; `Content-Length`; `Content-MD5?`; `x-amz-sdk-checksum-algorithm?`; `x-amz-checksum-*?` (SDK auto-adds CRC64NVME when `when_supported`) | Header `ETag: "<md5 of part>"`, echo `x-amz-checksum-<alg>` | `NoSuchUpload` 404 `[UNVERIFIED]`, `InvalidArgument` 400 bad part number `[UNVERIFIED]` |
| `UploadPartCopy` | `PUT /{B}/{K+}?partNumber=N&uploadId=U` with `x-amz-copy-source` | 200 XML | `x-amz-copy-source` (required), `x-amz-copy-source-range: bytes=first-last`, `x-amz-copy-source-if-*` | `CopyPartResult{ETag,LastModified,Checksum*}`; header `x-amz-copy-source-version-id?` | `NoSuchUpload`, `InvalidRange`/`InvalidArgument` `[UNVERIFIED]` |
| `CompleteMultipartUpload` | `POST /{B}/{K+}?uploadId=U` | 200 XML | Body `<CompleteMultipartUpload xmlns="…"><Part><ETag>…</ETag><PartNumber>1</PartNumber>[<Checksum…>]</Part>…</CompleteMultipartUpload>` (model member name `MultipartUpload`, root element **`CompleteMultipartUpload`** `[MODEL shapes.CompletedMultipartUpload + captured CRT body]`); headers `x-amz-checksum-{alg}?` (full-object checksum), `x-amz-checksum-type?`, `x-amz-mp-object-size?`, `If-Match?`, `If-None-Match?` | `CompleteMultipartUploadResult`: `Location` (URL of new object), `Bucket`, `Key`, `ETag` (`"<md5-of-md5s>-N"`), `Checksum<alg>?`, `ChecksumType?`; headers `x-amz-version-id?` | **No modeled errors**; real S3 returns 200 + `<Error>` body for late failures (`InvalidPart`, `InvalidPartOrder`, `EntityTooSmall`, …) `[CODE handlers.py:1183-1196]`. During processing it may send whitespace keep-alive bytes `[UNVERIFIED]` |
| `AbortMultipartUpload` | `DELETE /{B}/{K+}?uploadId=U` | **204** | `uploadId` | empty | modeled `NoSuchUpload` 404 |

#### CORS (bucket subresource + preflight)

| Operation | HTTP / path / query | Success | Request | Response | Errors |
|---|---|---|---|---|---|
| `PutBucketCors` | `PUT /{B}?cors` | 200 | Checksum required by SDK `[MODEL]` `[CAPTURE]`; body `<CORSConfiguration xmlns="…"><CORSRule>[<ID>]</ID><AllowedOrigin>…</AllowedOrigin>+<AllowedMethod>GET\|PUT\|POST\|DELETE\|HEAD</AllowedMethod>+[<AllowedHeader>…</AllowedHeader>+][<ExposeHeader>…</ExposeHeader>+][<MaxAgeSeconds>n</MaxAgeSeconds>]</CORSRule>+</CORSConfiguration>` (`AllowedOrigins`, `AllowedMethods` required; `CORSRules` required) `[MODEL shapes.CORSRule]` | empty | `MalformedXML` 400 |
| `GetBucketCors` | `GET /{B}?cors` | 200 XML | — | `<CORSConfiguration><CORSRule>…` same shape | `NoSuchCORSConfiguration` 404 `[UNVERIFIED code — not listed in model Error doc]` |
| `DeleteBucketCors` | `DELETE /{B}?cors` | **204** | — | empty | — |
| Preflight (not a modeled operation) | `OPTIONS /{B}[/{K+}]` | 200 (or 403) | `Origin` (required), `Access-Control-Request-Method` (required), `Access-Control-Request-Headers?` | `Access-Control-Allow-Origin`, `Access-Control-Allow-Methods`, `Access-Control-Allow-Headers?`, `Access-Control-Expose-Headers?`, `Access-Control-Max-Age?`, `Access-Control-Allow-Credentials: true` only with explicit origin, `Vary: Origin, Access-Control-Request-Headers, Access-Control-Request-Method` | 403 `AccessForbidden` ("CORSResponse: This CORS request is not allowed…") `[UNVERIFIED]` |

#### Tagging (secondary but cheap; in model, requestChecksumRequired=true on PUT)

| Operation | HTTP | Success | Shape |
|---|---|---|---|
| `PutObjectTagging` | `PUT /{B}/{K+}?tagging` | 200 | Body `<Tagging xmlns="…"><TagSet><Tag><Key>k</Key><Value>v</Value></Tag>…</TagSet></Tagging>`; SDK sends CRC64NVME header `[MODEL]` |
| `GetObjectTagging` | `GET /{B}/{K+}?tagging` | 200 XML | `<Tagging><TagSet><Tag>…`; `x-amz-version-id?` |
| `DeleteObjectTagging` | `DELETE /{B}/{K+}?tagging` | 204 | empty |
| `PutBucketTagging` / `GetBucketTagging` / `DeleteBucketTagging` | `PUT\|GET\|DELETE /{B}?tagging` | 200 / 200 / 204 | Same `Tagging` shape |

### 1.2 Remaining modeled operations (candidates for `501 NotImplemented` in both profiles)

All of these exist in the 116-entry model (`[MODEL operations.*]`). Recommended BloodFS behavior for the first release: recognize the route, require valid SigV4, and return `501 NotImplemented` XML (unless noted "accept-trivial"). R2's documented behavior is similar for most (see §6).

| Family | Operations (verb + `?subresource` / path) |
|---|---|
| Bucket ACL / object ACL | `GetBucketAcl`, `PutBucketAcl` (`GET\|PUT /{B}?acl`), `GetObjectAcl`, `PutObjectAcl` (`GET\|PUT /{B}/{K+}?acl`) |
| Bucket policy | `GetBucketPolicy`, `PutBucketPolicy`, `DeleteBucketPolicy` (`?policy`), `GetBucketPolicyStatus` (`?policyStatus`) |
| Lifecycle | `GetBucketLifecycle`, `PutBucketLifecycle`, `GetBucketLifecycleConfiguration`, `PutBucketLifecycleConfiguration`, `DeleteBucketLifecycle` (`?lifecycle`) — R2 *does* support LC config `[UNVERIFIED]` |
| Encryption | `GetBucketEncryption`, `PutBucketEncryption`, `DeleteBucketEncryption` (`?encryption`), `UpdateObjectEncryption` (`PUT /{B}/{K+}?encryption`, 2025 op) |
| Website | `GetBucketWebsite`, `PutBucketWebsite`, `DeleteBucketWebsite` (`?website`) |
| Logging | `GetBucketLogging`, `PutBucketLogging` (`?logging`) |
| Notification | `GetBucketNotification`, `GetBucketNotificationConfiguration`, `PutBucketNotification`, `PutBucketNotificationConfiguration` (`?notification`) |
| Replication | `GetBucketReplication`, `PutBucketReplication`, `DeleteBucketReplication` (`?replication`) |
| Request payment | `GetBucketRequestPayment`, `PutBucketRequestPayment` (`?requestPayment`) |
| Accelerate | `GetBucketAccelerateConfiguration`, `PutBucketAccelerateConfiguration` (`?accelerate`) |
| Object Lock | `GetObjectLockConfiguration`, `PutObjectLockConfiguration` (`?object-lock`), `GetObjectRetention`, `PutObjectRetention` (`?retention`), `GetObjectLegalHold`, `PutObjectLegalHold` (`?legal-hold`) |
| Ownership controls | `GetBucketOwnershipControls`, `PutBucketOwnershipControls`, `DeleteBucketOwnershipControls` (`?ownershipControls`) |
| Public access block | `GetPublicAccessBlock`, `PutPublicAccessBlock`, `DeletePublicAccessBlock` (`?publicAccessBlock`) |
| Analytics | `GetBucketAnalyticsConfiguration`, `PutBucketAnalyticsConfiguration`, `DeleteBucketAnalyticsConfiguration`, `ListBucketAnalyticsConfigurations` (`?analytics`, `?id=`) |
| Metrics | `GetBucketMetricsConfiguration`, `PutBucketMetricsConfiguration`, `DeleteBucketMetricsConfiguration`, `ListBucketMetricsConfigurations` (`?metrics`) |
| Inventory | `GetBucketInventoryConfiguration`, `PutBucketInventoryConfiguration`, `DeleteBucketInventoryConfiguration`, `ListBucketInventoryConfigurations` (`?inventory`) |
| Intelligent-tiering | `GetBucketIntelligentTieringConfiguration`, `PutBucketIntelligentTieringConfiguration`, `DeleteBucketIntelligentTieringConfiguration`, `ListBucketIntelligentTieringConfigurations` (`?intelligent-tiering`) |
| Torrent / Restore / Select / Attributes | `GetObjectTorrent` (`GET /{B}/{K+}?torrent`), `RestoreObject` (`POST /{B}/{K+}?restore`), `SelectObjectContent` (`POST /{B}/{K+}?select&select-type=2`), `GetObjectAttributes` (`GET /{B}/{K+}?attributes`) |
| S3 Express / directory buckets | `CreateSession` (`GET /{B}?session`), `ListDirectoryBuckets` (`GET /`), `WriteGetObjectResponse` (`POST /WriteGetObjectResponse`) |
| New 2025+ model additions (safe to reject) | `RenameObject` (`PUT /{B}/{K+}?renameObject`), annotations: `PutObjectAnnotation`, `GetObjectAnnotation`, `DeleteObjectAnnotation`, `ListObjectAnnotations`; ABAC: `GetBucketAbac`, `PutBucketAbac`; metadata tables: `CreateBucketMetadataConfiguration`, `GetBucketMetadataConfiguration`, `DeleteBucketMetadataConfiguration`, `CreateBucketMetadataTableConfiguration`, `GetBucketMetadataTableConfiguration`, `DeleteBucketMetadataTableConfiguration`, `UpdateBucketMetadata{Annotation,Inventory,Journal}TableConfiguration` |

Model facts worth knowing even if rejected: `PutBucketLifecycle*`, `PutBucketPolicy`, `PutBucketTagging`, `PutBucketNotification*`, `PutBucketLogging`, `PutBucketWebsite`, `PutBucketReplication`, `PutBucketRequestPayment`, `PutBucketOwnershipControls`, `PutPublicAccessBlock`, `PutObjectAcl`, `PutBucketAcl`, `PutObjectLegalHold/Retention`, `PutObjectLockConfiguration` all carry `httpChecksum.requestChecksumRequired=true` and `requestAlgorithmMember=ChecksumAlgorithm` → the SDK will attach `x-amz-sdk-checksum-algorithm` + `x-amz-checksum-crc64nvme` (or `Content-MD5` if user passes it) `[MODEL operations.*.httpChecksum]`. Only `GetObject` (and new `GetObjectAnnotation`) carry `requestValidationModeMember=ChecksumMode` with `responseAlgorithms=[CRC64NVME, CRC32, CRC32C, SHA256, SHA1, SHA512, MD5, XXHASH64, XXHASH3, XXHASH128]` `[MODEL]`.

### 1.3 Unsupported-header policy candidates (put on the todo list for the team)

| Request header / param | Real S3 | `s3` profile recommendation | `r2` profile (R2 behavior `[UNVERIFIED]`) |
|---|---|---|---|
| `x-amz-acl`, `x-amz-grant-*` | Applies canned ACL / grants | Accept `private` (no-op) or 501; reject others 501 `NotImplemented` | R2 rejects ACLs (400/501?) `[UNVERIFIED]` |
| `x-amz-storage-class` | Stores class | Accept `STANDARD` (no-op); ignore/accept other values? (501 or store string) | R2 supports `STANDARD` only; others → 400/501 `[UNVERIFIED]` |
| `x-amz-server-side-encryption*` (SSE-S3/KMS/C), `x-amz-server-side-encryption-customer-*` | Encrypts | Return 501 `NotImplemented` when SSE-C/KMS headers present; SSE-S3 `AES256` could be accepted no-op and echoed or rejected | R2: SSE-C not supported; `AES256` maybe ignored `[UNVERIFIED]` |
| `x-amz-object-lock-*`, `x-amz-bucket-object-lock-enabled` | Object Lock | 501 `NotImplemented` | not supported `[UNVERIFIED]` |
| `x-amz-website-redirect-location` | Stores redirect | Accept & store, or 501 | not supported `[UNVERIFIED]` |
| `x-amz-request-payer` | `requester` billing | Ignore/accept | not supported `[UNVERIFIED]` |
| `x-amz-expected-bucket-owner` | 403 if mismatch | If configured with account id, compare; else ignore | R2 ignores/unsupported `[UNVERIFIED]` |
| `x-amz-bucket-namespace`, `x-amz-object-ownership` (CreateBucket) | account-regional / ownership | Ignore or 501 | unsupported `[UNVERIFIED]` |


---

## 2. Modern SDK behavior that breaks emulators (verified on AWS CLI v2.40.3 / botocore 2.0.0dev155)

### 2.1 Defaults (config + constants)

| Setting | Default | Env / config | Source |
|---|---|---|---|
| `request_checksum_calculation` | **`when_supported`** | `AWS_REQUEST_CHECKSUM_CALCULATION`; other value `when_required` | `[CODE configprovider.py:165-170]` |
| `response_checksum_validation` | **`when_supported`** | `AWS_RESPONSE_CHECKSUM_VALIDATION`; other value `when_required` | `[CODE configprovider.py:171-176]` |
| `DEFAULT_CHECKSUM_ALGORITHM` | **`CRC64NVME`** | — (older 2025 botocore used `CRC32`; do not hardcode CRC32) | `[CODE httpchecksum.py:42]` |
| Supported algorithms | `crc64nvme, crc32c, crc32, sha1, sha256, sha512, xxhash64, xxhash3, xxhash128` | — | `[CODE httpchecksum.py:588-601]` |
| Response validation priority | `xxhash128, xxhash3, crc64nvme, xxhash64, crc32c, crc32, sha1, sha256, sha512` (`md5` is **not** in this priority list even though it is in the model's `responseAlgorithms`) | — | `[CODE httpchecksum.py:602-612]` |
| `s3.payload_signing_enabled` | `None` (auto) | profile `s3 = { payload_signing_enabled = true/false }` | `[CODE configprovider.py:219-224, auth.py:497-536]` |
| `s3.addressing_style` | `None` → **path-style whenever `endpoint_url` is set**, virtual otherwise | profile `s3 = { addressing_style = path\|virtual\|auto }` | `[CODE args.py:684-691]` |
| `s3.signature_version` | `s3v4` (model `signatureVersion=s3` is legacy) | — | `[CODE handlers.py:186-196]` `[MODEL metadata.auth]` |

Model-level checksum annotations (`operations.<Op>.httpChecksum`) `[MODEL]`:

| Operation | `requestAlgorithmMember` (header the SDK writes) | `requestChecksumRequired` | `requestValidationModeMember` |
|---|---|---|---|
| `PutObject` | `ChecksumAlgorithm` → `x-amz-sdk-checksum-algorithm` | false | — |
| `UploadPart` | `ChecksumAlgorithm` → `x-amz-sdk-checksum-algorithm` | false | — |
| `DeleteObjects` | `ChecksumAlgorithm` → `x-amz-sdk-checksum-algorithm` | **true** | — |
| `PutBucketCors`, `PutBucketVersioning`, `PutBucketTagging`, `PutObjectTagging`, `PutBucketAcl`, `PutObjectAcl`, `PutBucketPolicy`, `PutBucketLifecycle*`, `PutBucketEncryption`, `PutBucketWebsite`, `PutBucketLogging`, `PutBucketNotification*`, `PutBucketReplication`, `PutBucketRequestPayment`, `PutBucketOwnershipControls`, `PutPublicAccessBlock`, `PutObjectLockConfiguration`, `PutObjectRetention`, `PutObjectLegalHold`, `UpdateObjectEncryption`, metadata-table PUT/POSTs | `ChecksumAlgorithm` | **true** | — |
| `CreateMultipartUpload` | *(none — caller header is `x-amz-checksum-algorithm`, not `x-amz-sdk-…`)* | false | — |
| `UploadPartCopy`, `CopyObject`, `CompleteMultipartUpload` | *(none)* | false | — |
| `GetObject` (and new `GetObjectAnnotation`) | — | — | `ChecksumMode` → `x-amz-checksum-mode` |

### 2.2 Request checksum resolution algorithm (`[CODE httpchecksum.py:304-371]`, `[CAPTURE]`)

```
if request already has any x-amz-checksum-* header: return            # caller-supplied wins
if op has requestAlgorithmMember and caller passed ChecksumAlgorithm:
        use caller's algorithm (must be in supported list, lowercased)
elif requestChecksumRequired or (op has requestAlgorithmMember and request_checksum_calculation == "when_supported"):
        if presigned request: return                                   # never auto-checksum presigns
        algorithm = "CRC64NVME"
        remember header to set: <locationName of requestAlgorithmMember> = "CRC64NVME"
else: return
location = "header"
if op.has_streaming_input and request URL scheme == "https" and signature_version != "s3":
        location = "trailer"      # unsigned trailer over TLS only
```

Consequences that matter:

* **Non-streaming bodies** (`DeleteObjects`, `PutBucketCors`, …) always get a **header** checksum (`x-amz-checksum-crc64nvme`) plus `x-amz-sdk-checksum-algorithm: CRC64NVME` — not `Content-MD5` — even over HTTPS `[CAPTURE]`.
* **Streaming bodies** (`PutObject`, `UploadPart`): HTTP endpoint → header checksum `x-amz-checksum-crc64nvme` + `x-amz-sdk-checksum-algorithm: CRC64NVME`; HTTPS endpoint → **trailer** (`Content-Encoding: aws-chunked`, `X-Amz-Trailer: x-amz-checksum-crc64nvme`, `X-Amz-Decoded-Content-Length`, `x-amz-content-sha256: STREAMING-UNSIGNED-PAYLOAD-TRAILER`) `[CAPTURE]`.
* `CreateMultipartUpload` gets **nothing** from a plain Python client; `aws s3 cp` (s3transfer) forces `ChecksumAlgorithm=CRC64NVME` so the request carries `x-amz-checksum-algorithm: CRC64NVME` `[CAPTURE]`.
* s3transfer (all `aws s3 cp/sync/rm` uploads and copies) calls `set_default_checksum_algorithm()` whenever `request_checksum_calculation == "when_supported"` → `extra_args.setdefault("ChecksumAlgorithm", "CRC64NVME")` `[CODE s3transfer/manager.py:519-524, s3transfer/utils.py:823-827]`. If a user passes a full-object arg (`ChecksumCRC32`, `ChecksumCRC64NVME`, …) s3transfer sets `ChecksumType=FULL_OBJECT` for multipart `[CODE s3transfer/upload.py:674-680, constants.py:29-39]`.
* `httpChecksumRequired` is also satisfied by `Content-MD5` if the caller sets it (any checksum header short-circuits auto-calculation) `[CODE httpchecksum.py:310-312]`.
* `AWS_REQUEST_CHECKSUM_CALCULATION=when_required` disables all of the above (except caller-specified) — a likely CI workaround users will try against BloodFS; support both modes.

### 2.3 What `aws s3 cp` actually sends (raw capture, CLI 2.40.3, macOS arm64, CRT native client)

**(a) `aws s3 cp small.txt s3://mybucket/dir/small.txt --endpoint-url http://127.0.0.1:18765`** `[CAPTURE cap/http-crt.jsonl #0]`

```
PUT /mybucket/dir/small.txt HTTP/1.1
Content-Type: text/plain
Content-Encoding: aws-chunked
x-amz-trailer: x-amz-checksum-crc64nvme
x-amz-decoded-content-length: 56
Content-Length: 106
X-Amz-Date: 20261227T165345Z
x-amz-content-sha256: STREAMING-UNSIGNED-PAYLOAD-TRAILER
Authorization: AWS4-HMAC-SHA256 Credential=AKIA…/20261227/us-east-1/s3/aws4_request,
  SignedHeaders=amz-sdk-invocation-id;amz-sdk-request;content-encoding;content-length;content-type;host;
                x-amz-content-sha256;x-amz-date;x-amz-decoded-content-length;x-amz-trailer, Signature=…
body (106 bytes):
38\r\nhello-bloodfs\nhello-bloodfs\nhello-bloodfs\nhello-bloodfs\n\r\n0\r\nx-amz-checksum-crc64nvme:gc/wETs+wzc=\r\n\r\n
```

Notes: no `Expect: 100-continue`; `Content-Length` is the **encoded** length; a single chunk is the whole decoded body (bigger objects use 1 MiB inner chunks, e.g. part of 8 MiB → `800000\r\n<data>\r\n`); the checksum `gc/wETs+wzc=` is confirmed correct CRC-64/NVME (check value for `123456789` = `0xae8b14860a799888`); signed headers include `content-length`, `x-amz-decoded-content-length`, `x-amz-trailer`, `content-encoding`.

**(b) `aws s3 cp big9m.bin s3://mybucket/big.bin` (9 MiB, default 8 MiB threshold/chunk) → 2 parts** `[CAPTURE]`

| Request | Notable headers / body |
|---|---|
| `POST /mybucket/big.bin?uploads` | `x-amz-checksum-algorithm: CRC64NVME`, `Content-Type: application/octet-stream`, `Content-Length: 0`, `x-amz-content-sha256: UNSIGNED-PAYLOAD` |
| `PUT /mybucket/big.bin?partNumber=2&uploadId=UPLOAD123` | `Content-Encoding: aws-chunked`, `x-amz-trailer: x-amz-checksum-crc64nvme`, `x-amz-decoded-content-length: 1048576`, `Content-Length: 1048630` (encoded), `STREAMING-UNSIGNED-PAYLOAD-TRAILER`, body `100000\r\n…\r\n0\r\nx-amz-checksum-crc64nvme:dEcBJmtAORI=\r\n\r\n` |
| `PUT …?partNumber=1&uploadId=UPLOAD123` | same shape, decoded length 8388608, encoded 8388662 |
| `POST /mybucket/big.bin?uploadId=UPLOAD123` | `x-amz-mp-object-size: 9437184`, `Content-Length: 487`, `x-amz-content-sha256: UNSIGNED-PAYLOAD`, body XML: `<CompleteMultipartUpload xmlns="…"><Part><ETag>0000…</ETag> <PartNumber>1</PartNumber> <ChecksumCRC64NVME>s99OXS86NTo=</ChecksumCRC64NVME></Part>…</CompleteMultipartUpload>` |

Two subtle facts: (1) the CRT client wrote **ETags without surrounding quotes** into the Complete XML even though the server returned `"000…0"`; (2) no top-level `x-amz-checksum-type` / `x-amz-checksum-crc64nvme` header was sent, only per-part XML checksums. Accept both.

**(c) `aws s3 cp s3://mybucket/dir/small.txt out`** `[CAPTURE]`

```
HEAD /mybucket/dir/small.txt     x-amz-checksum-mode: ENABLED   X-Amz-Content-SHA256: e3b0c44…b855
GET  /mybucket/dir/small.txt     x-amz-checksum-mode: enabled   x-amz-content-sha256: UNSIGNED-PAYLOAD
```

**(d) `aws s3 ls s3://mybucket`** `[CAPTURE]`

```
GET /mybucket?list-type=2&prefix=&delimiter=%2F&encoding-type=url
```
(`encoding-type=url` is auto-added by botocore, also inside presigned URLs `[CAPTURE]`.)

**(e) Pure-Python path (`aws s3api …`) over plain HTTP** `[CAPTURE cap/http.jsonl]`

```
PUT /mybucket/s3api/obj.txt                       # put-object --body small.txt
Expect: 100-continue
x-amz-checksum-crc64nvme: gc/wETs+wzc=
x-amz-sdk-checksum-algorithm: CRC64NVME
X-Amz-Content-SHA256: 97de042c… (real sha256 of the 56-byte body, because http)
Content-Length: 56
SignedHeaders=host;x-amz-checksum-crc64nvme;x-amz-content-sha256;x-amz-date;x-amz-sdk-checksum-algorithm

POST /mybucket?delete        # delete-objects
x-amz-checksum-crc64nvme: 3hJ/7R482AY=
x-amz-sdk-checksum-algorithm: CRC64NVME
X-Amz-Content-SHA256: 61fde6… (sha256 of XML body)

PUT /mybucket?cors           # put-bucket-cors: same two headers + real body sha256
PUT /mybucket                # create-bucket: X-Amz-Content-SHA256: e3b0c44… (empty), Content-Length: 0
GET /mybucket?list-type=2&encoding-type=url
GET /mybucket/s3api/obj.txt  # get-object: x-amz-checksum-mode: ENABLED
```

**(f) Pure-Python path over HTTPS (self-signed, `AWS_CA_BUNDLE`) — nested chunking** `[CAPTURE cap/cap-tls.jsonl]`

```
PUT /mybucket/tls/obj.txt
Expect: 100-continue
Transfer-Encoding: chunked
Content-Encoding: aws-chunked
X-Amz-Trailer: x-amz-checksum-crc64nvme
X-Amz-Decoded-Content-Length: 56
x-amz-sdk-checksum-algorithm: CRC64NVME
X-Amz-Content-SHA256: STREAMING-UNSIGNED-PAYLOAD-TRAILER
SignedHeaders=content-encoding;host;x-amz-content-sha256;x-amz-date;x-amz-decoded-content-length;x-amz-sdk-checksum-algorithm;x-amz-trailer
wire body: 6a\r\n  38\r\n<56 bytes>\r\n0\r\nx-amz-checksum-crc64nvme:gc/wETs+wzc=\r\n\r\n  \r\n0\r\n\r\n
```

So the outer HTTP chunking wraps an inner aws-chunked stream. With `--checksum-algorithm SHA256` the same shape is used with `x-amz-checksum-sha256` / `X-Amz-Trailer: x-amz-checksum-sha256`. `aws s3api create-multipart-upload` over HTTPS sends no checksum headers (`X-Amz-Content-SHA256: e3b0c44…`); `aws s3api upload-part` over HTTPS sends the trailer form with `x-amz-sdk-checksum-algorithm: CRC64NVME` `[CAPTURE]`. Note: the CRT `aws s3 cp` client failed TLS negotiation against the local self-signed cert (`AWS_IO_TLS_ERROR_NEGOTIATION_FAILURE`); only `s3api` could be captured over TLS `[CAPTURE]`.

### 2.4 Decoding `aws-chunked` on the server (both outer framings)

1. Framing: either `Transfer-Encoding: chunked` (HTTP layer strips outer chunking; body handed to app is the inner aws-chunked stream) or `Content-Length` = length of the inner aws-chunked stream (CRT). Detect by presence of `aws-chunked` token in `Content-Encoding` (may be a list like `gzip,aws-chunked`; preserve the other encodings as the object's Content-Encoding? Real S3 stores remaining Content-Encoding `[UNVERIFIED]`).
2. Loop: read line `<hex-size>[;chunk-signature=<64hex>]\r\n`, read `size` bytes + `\r\n`, append; on size 0 read trailer lines `name:value\r\n` until blank line (the final `\r\n`). Chunk sizes are case-insensitive hex (`100000`, `800000`, `38`, `0`).
3. Verify decoded byte count == `x-amz-decoded-content-length` (if present). If short → `IncompleteBody` 400 `[MODEL Error doc]`; if extra/garbled → 400 `InvalidRequest` / `IncompleteBody` `[UNVERIFIED]`.
4. Parse trailer(s) named in `x-amz-trailer` (comma-separated list allowed). Verify checksum trailer over decoded payload: on mismatch return 400 `BadDigest` `[UNVERIFIED code choice; model only documents BadDigest for Content-MD5]` or `XAmzContentCRC64Mismatch` (botocore's retry code lists know this `[UNVERIFIED]`).
5. If `x-amz-sdk-checksum-algorithm` / `x-amz-checksum-algorithm` names an algorithm, a matching `x-amz-checksum-<alg>` header **or** `x-amz-trailer` entry must exist; otherwise 400 `InvalidRequest` `[MODEL PutObjectRequest.ChecksumAlgorithm doc]`.
6. Chunk extensions other than `chunk-signature` are rare; tolerate and ignore unknown extensions.

Signed-chunk streaming (`STREAMING-AWS4-HMAC-SHA256-PAYLOAD`, `STREAMING-AWS4-HMAC-SHA256-PAYLOAD-TRAILER`): **not emitted by botocore/CLI v2.40.3** in any capture; other SDKs/CRT stacks may emit them `[UNVERIFIED]`. Chunk format is the same with mandatory `;chunk-signature=<sig>` on every chunk and trailer lines followed by `x-amz-trailer-signature:<sig>` `[UNVERIFIED]` (docs: https://docs.aws.amazon.com/AmazonS3/latest/API/sigv4-streaming.html , https://docs.aws.amazon.com/AmazonS3/latest/API/sigv4-streaming-trailers.html). Plan: accept unsigned variants first; parse (and optionally verify) chunk signatures in a follow-up.

### 2.5 `x-amz-content-sha256` values: who sends what, and what the server must do

| Value | Observed sender / when | Server behavior |
|---|---|---|
| 64-hex SHA-256 of payload | Pure-Python botocore over **http** for any body (PutObject streaming input, XML bodies), empty bodies (`e3b0c442…b855`), and pure-Python non-streaming ops over https | Verify against decoded payload if you want strictness (`XAmzContentSHA256Mismatch` 400 `[UNVERIFIED code]`); minimum: accept if signature matches the literal value in canonical request |
| `UNSIGNED-PAYLOAD` | CRT client GET/HEAD/CreateMPU/CompleteMPU; **all presigned URLs**; pure-Python https when checksum is in header and payload signing auto-disabled (`auth.py:515-536`) | Signature covers the literal string; do not hash body |
| `STREAMING-UNSIGNED-PAYLOAD-TRAILER` | CRT `PutObject`/`UploadPart` (http **and** https); pure-Python https `PutObject`/`UploadPart` with checksum trailer | Signature covers the literal string; body is aws-chunked; verify trailer checksum |
| `STREAMING-AWS4-HMAC-SHA256-PAYLOAD` / `…-TRAILER` | Not observed from this CLI | Phase 2; see §3.6 |

### 2.6 Multipart + checksum semantics BloodFS must implement

* `CreateMultipartUpload` may carry `x-amz-checksum-algorithm` (note: header name!) and `x-amz-checksum-type: FULL_OBJECT|COMPOSITE`; remember both on the upload; echo them in the Initiate XML headers and in `ListParts` (`ChecksumAlgorithm`, `ChecksumType`) / `ListMultipartUploads` (`Upload.ChecksumAlgorithm`, `Upload.ChecksumType`) `[MODEL]`.
* `UploadPart` may carry `x-amz-checksum-<alg>` header, trailer, or `Content-MD5`; store each part's checksum (return it in the UploadPart response header, in `ListParts` `Part.Checksum*`, and require/validate matching `<Checksum…>` in Complete XML when present). If a part checksum mismatches the bytes → 400 `BadDigest` `[UNVERIFIED]`.
* `CompleteMultipartUpload` may carry top-level `x-amz-checksum-<alg>` (full-object expected checksum, classic s3transfer path) and/or `x-amz-checksum-type` (mismatch with Create's type → `BadDigest` `[MODEL CompleteMultipartUploadRequest.ChecksumType doc]`), and `x-amz-mp-object-size` (mismatch with actual assembled size → 400 `InvalidRequest` `[MODEL MpuObjectSize doc]`). Per-part `<Checksum…>` elements come inside the XML (CRT path) `[CAPTURE]`.
* Object-level checksum: for CRC32/CRC32C/CRC64NVME, `FULL_OBJECT` = CRC of the whole concatenated object (combinable from part CRCs via `awscrt.checksums.combine_crc*`, not CRC-of-CRCs). `COMPOSITE` = checksum over concatenated per-part checksum **digests** (binary), and the returned header value is `<base64>-<N>` (e.g. `abcdef==-2`) `[UNVERIFIED details; botocore httpchecksum.py:537-541 + s3transfer/checksums.py:38-48 confirm the "-N" + FULL_OBJECT/COMPOSITE conventions on the client side]`.
* What the client will accept on download: botocore skips validation when header contains `-`; s3transfer validates full-object CRC only when `ChecksumType == FULL_OBJECT` and one of `ChecksumCRC32/CRC32C/CRC64NVME` present `[CODE]`. Recommended BloodFS default: CRC32/CRC32C/CRC64NVME multipart → `FULL_OBJECT`; SHA*/XXHASH* requested without explicit type → `COMPOSITE` with `-N`; verify against real S3/R2 when online.

### 2.7 Response checksum validation (what the server must return on GET/HEAD)

* Default `response_checksum_validation=when_supported` makes botocore inject `ChecksumMode=ENABLED` on **every** GetObject `[CODE handlers.py:1228-1240]`; CRT `aws s3 cp` also sends it on the preceding HEAD `[CAPTURE]`. boto3/botocore ≥1.36 do the same; non-botocore clients (curl, AWS SDK for Go/JS/Java, raw HTTP) send `x-amz-checksum-mode: ENABLED` only if they choose to. Real S3 returns checksum response headers on GET/HEAD **only when ChecksumMode=ENABLED** `[UNVERIFIED — confirm online]`. BloodFS: gate checksum response headers on that header (case-insensitive), and mirror in `HeadObject` since `HeadObjectOutput` models checksum headers `[MODEL]`.
* Which header: botocore scans, in priority order, the headers present: `x-amz-checksum-xxhash128`, `-xxhash3`, `-crc64nvme`, `-xxhash64`, `-crc32c`, `-crc32`, `-sha1`, `-sha256`, `-sha512` (first match wins); `x-amz-checksum-type` is parsed into `ChecksumType` `[CODE httpchecksum.py:523-561]` `[MODEL GetObjectOutput]`. If none is returned, validation is skipped silently (log only) — safe fallback, but then `aws s3 cp` integrity checking is off.
* If a checksum header is returned with a plain base64 value, the client recomputes over the **whole response body** (streaming wrapper) and raises on mismatch; for ranged GETs, body is only the range — so either omit checksum headers on 206 responses or ensure it still matches the returned bytes `[UNVERIFIED what real S3 does for Range; recommendation: omit on 206]`.
* Captured negative tests: `aws s3 cp` → `download failed: … AWS_ERROR_S3_RESPONSE_CHECKSUM_MISMATCH: response checksum header does not match calculated checksum`; `aws s3api get-object` → `aws: [ERROR]: Expected checksum 7MxdlSSyR/U= did not match calculated checksum: gc/wETs+wzc=`; value `nc/…=`-style with `-2` suffix + `ChecksumType: COMPOSITE` → download succeeds with no validation `[CAPTURE]`.
* For multipart objects served with `ChecksumType: FULL_OBJECT` + CRC32/CRC32C/CRC64NVME: CRT/s3transfer combines part CRCs from per-part GETs (`x-amz-mp-parts-count` needed for ranged/multipart downloads) and compares `[CODE s3transfer/checksums.py:53-117]`. If BloodFS returns FULL_OBJECT checksum, it must also return correct `x-amz-mp-parts-count` on HEAD/GET (and support `partNumber=N` GETs with per-part `Content-Range` and per-part checksums) or multipart downloads may fail validation.

### 2.8 Content-MD5 and `Expect: 100-continue`

* `Content-MD5`: base64 of the 16-byte MD5 digest. Malformed/not base64/wrong length → 400 `InvalidDigest`; digest mismatch → 400 `BadDigest` `[MODEL shapes.Error Code doc]`. If supplied, the SDK suppresses its automatic flexible checksum `[CODE httpchecksum.py:310-312]`. ETag is still MD5 of content.
* `Expect: 100-continue`: botocore adds it for any PUT/POST whose Body is file-like (`hasattr(body,'read')`) `[CODE handlers.py:314-323]`; observed on Python-path put-object / upload-part (HTTP and HTTPS), absent from CRT `aws s3 cp` `[CAPTURE]`. Server must send `HTTP/1.1 100 Continue` before reading the body (Go `net/http` does this automatically when the handler reads Body; if you reject early — e.g. bad signature — respond with the final status and `Connection: close` without sending 100).


---

## 3. Signature Version 4 (SigV4) — what BloodFS must verify

### 3.1 Header-based auth anatomy `[CODE auth.py:221-540]` `[CAPTURE]`

```
Authorization: AWS4-HMAC-SHA256 Credential=<AKID>/<YYYYMMDD>/<region>/<service>/aws4_request, SignedHeaders=<h1;h2;…>, Signature=<64 lowercase hex>
X-Amz-Date: 20260101T000000Z                 # or Date: Thu, 01 Jan 2026 00:00:00 GMT (SDK deletes X-Amz-Date if Date present)
X-Amz-Content-SHA256: <payload hash literal>  # S3SigV4Auth always sets this header
X-Amz-Security-Token: <session token>         # when credentials have one (must be signed)
```

* The credential scope is `<date>/<region>/<service>/aws4_request`; for the S3 port **service must be `s3`** and date must equal the first 8 chars of `X-Amz-Date`.
* Signed headers observed from this CLI: `host`, `x-amz-date`, `x-amz-content-sha256`, `x-amz-checksum-mode`, `content-type`, `content-length` (CRT only), `content-encoding`, `x-amz-decoded-content-length`, `x-amz-trailer`, `x-amz-sdk-checksum-algorithm`, `x-amz-checksum-crc64nvme`, `x-amz-checksum-algorithm`, `x-amz-mp-object-size`, `x-amz-copy-source` etc.; plus CRT's own `amz-sdk-invocation-id;amz-sdk-request`.

### 3.2 Canonical request construction `[CODE auth.py:243-387]`

```
CanonicalRequest =
  HTTPMethod + "\n" +
  CanonicalURI + "\n" +
  CanonicalQueryString + "\n" +
  CanonicalHeaders + "\n" +          # ends with trailing "\n" (so there is a blank line)
  SignedHeaders + "\n" +
  HashedPayload

StringToSign =
  "AWS4-HMAC-SHA256\n" + X-Amz-Date + "\n" + <date>/<region>/<service>/aws4_request + "\n" + hex(SHA256(CanonicalRequest))

SigningKey = HMAC( HMAC( HMAC( HMAC("AWS4"+secret, date), region), service), "aws4_request")
Signature  = hex( HMAC(SigningKey, StringToSign) )
```

| Component | Rule (botocore S3 path) | Emulator gotcha |
|---|---|---|
| CanonicalURI | `S3SigV4Auth._normalize_url_path` returns the path **exactly as sent** (already URI-encoded once, safe `/~`) `[CODE auth.py:538-540, serialize.py:794-811]`. No dot-segment normalization, no decoding, no double-encoding. | Use the raw request-target path (before any framework cleaning / percent-decoding). For virtual-hosted bucket ops the path is `/` (observed in presigned virtual-host URLs `[CAPTURE]`). Empty path → `/`. |
| CanonicalQueryString | All query params sorted by **encoded** name then encoded value; `k=v` joined by `&`; RFC3986 encoding with safe `-_.~` (space → `%20`, `/` → `%2F` in values, `~` not encoded) `[CODE auth.py:269-299, utils.py:721-780]`. For presigned URLs, `X-Amz-Signature` is excluded; all other `X-Amz-*` params included. | Don't decode then re-encode with `urlencode` (`+` for spaces breaks). Keep duplicate keys sorted by value. Empty-valued params (`?uploads`, `?delete`) serialize as `uploads=`. |
| CanonicalHeaders | Lowercase header names, sorted, trimmed, internal whitespace runs collapsed to one space; duplicate values joined with `,`; each line `name:value\n` `[CODE auth.py:301-323]`. | HTTP/2 or Go canonicalization differences: use the exact values you received (after trimming), names lowercased. |
| `host` | Lowercased hostname; default port (`:80`/`:443`) omitted, non-default port kept (`localhost:9000`, `127.0.0.1:18765`); IPv6 bracketed `[CODE auth.py:77-93]`. | Verify `host` from the `Host` header (Go `r.Host`), including port exactly as the client signed it. Reverse proxies that rewrite `Host` break signatures. |
| SignedHeaders | Sorted lowercase names joined by `;`. Botocore never signs: `connection, expect, keep-alive, proxy-*, te, trailer, transfer-encoding, upgrade, user-agent, x-amzn-trace-id` `[CODE auth.py:60-72]`. | Recompute using the request's `SignedHeaders` list, not a fixed list. Real S3 requires all `x-amz-*` headers present (except `x-amz-content-sha256`? in practice it is signed) to be listed; unsigned `x-amz-*` → 403 `SignatureDoesNotMatch` ("There were headers present in the request which were not signed") `[UNVERIFIED]`. |
| HashedPayload | If `x-amz-content-sha256` header is present, its literal value is used; otherwise `payload(request)`: `STREAMING-UNSIGNED-PAYLOAD-TRAILER` if checksum-in-trailer, `UNSIGNED-PAYLOAD` if payload signing disabled, `SHA256(body)` hex for bytes / seekable body, `e3b0c442…b855` for empty `[CODE auth.py:329-383, 489-496]`. | Never hash the aws-chunked wire body for `STREAMING-*` or `UNSIGNED-PAYLOAD`. |

### 3.3 Presigned URLs (query-string auth) `[CODE auth.py:713-817]` `[CAPTURE]`

```
http://localhost:9000/mybucket/dir/hello%20world.txt
  ?<operation params, e.g. response-content-disposition=attachment%3B%20filename%3D%22x%20y.txt&response-content-type=text%2Fplain>
  &X-Amz-Algorithm=AWS4-HMAC-SHA256
  &X-Amz-Credential=AKIA…%2F20260101%2Fus-east-1%2Fs3%2Faws4_request
  &X-Amz-Date=20260101T000000Z
  &X-Amz-Expires=900
  &X-Amz-SignedHeaders=host
  [&X-Amz-Security-Token=…]
  &X-Amz-Signature=4b2ea433…
```

* Payload hash in canonical request is always literal **`UNSIGNED-PAYLOAD`** `[CODE auth.py:812-817]`; no `x-amz-content-sha256` header is required from the caller. Signed headers is normally just `host` (so presigned PUT does not sign Content-Type or checksum headers).
* `X-Amz-Expires` is seconds; S3 maximum is 604800 (7 days, SigV4 limit); botocore default 3600 `[CODE auth.py:714]`, max not enforced client-side `[UNVERIFIED max, docs https://docs.aws.amazon.com/AmazonS3/latest/API/sigv4-query-string-auth.html]`. Expired → 403 `AccessDenied` (message "Request has expired") `[UNVERIFIED]`; invalid/too-large Expires → 400 `AuthorizationQueryParametersError` `[UNVERIFIED code]`. R2 max expiry `[UNVERIFIED, see §6]`.
* Operation params must precede `X-Amz-*` params when the SDK builds the URL, but the **server must not depend on order** (canonicalization sorts). `encoding-type=url` and other botocore defaults are injected into presigned URLs too `[CAPTURE]`.
* If a presigned request also carries `x-amz-*` headers they are unsigned unless listed; server must ignore unsigned `x-amz-*` headers for presigned auth (do not reject). Real S3 rejects signed-header mismatch only.
* Presigned POST (`POST /{bucket}` multipart/form-data with `policy`, `x-amz-signature`, `x-amz-credential`, `x-amz-algorithm`, `x-amz-date`, `file`): separate feature, **out of scope** for v1 (return 501 or 400 `InvalidRequest`); botocore can generate them (`S3SigV4PostAuth` `[CODE auth.py:820-865]`) but `aws s3` never uses it.

### 3.4 Clock skew, region, errors

| Condition | Status / Code | Notes |
|---|---|---|
| `X-Amz-Date` skew beyond allowed window | 403 `RequestTimeTooSkewed` ("The difference between the request time and the server's time is too large.") `[MODEL Error doc: 403]` | Real S3 window is 15 minutes `[UNVERIFIED — https://docs.aws.amazon.com/AmazonS3/latest/API/ErrorResponses.html]`. Make it configurable for tests; include `<ServerTime>` in XML `[UNVERIFIED]`. |
| Expired presigned URL / old `Date` | 403 `AccessDenied` ("Request has expired") / `RequestExpired` `[UNVERIFIED]` | `RequestExpired` is not in the model's 87-code list; `AccessDenied` is. Prefer `AccessDenied` 403. |
| Malformed `Authorization` header, bad scope, wrong service, wrong region (strict mode) | 400 `AuthorizationHeaderMalformed` `[MODEL Error doc]` | Wrong region in real S3 includes `<Region>expected</Region>` + header `x-amz-bucket-region`; botocore's `S3RegionRedirectorv2` auto-retries with that region `[CODE utils.py:1577-1760]`. Recommended for local dev: accept any region in `s3` profile unless `--strict-region`; R2 expects `auto`. |
| Unknown access key | 403 `InvalidAccessKeyId` `[MODEL]` | |
| Signature mismatch (canonical request differs, wrong secret, tampered header) | 403 `SignatureDoesNotMatch` `[MODEL]` | Real S3 includes `<AWSAccessKeyId>`, `<StringToSign>`, `<SignatureProvided>`, `<StringToSignBytes>`, `<CanonicalRequest>`, `<CanonicalRequestBytes>` in debug mode `[UNVERIFIED]`. Optional for BloodFS (nice with `--debug-auth`). |
| Missing auth on a private resource | 403 `AccessDenied` `[MODEL]` | `AccessDenied` (not 401); no `WWW-Authenticate` header. |
| Bad/expired session token | 400 `InvalidToken` / `ExpiredToken` / `TokenRefreshRequired` `[MODEL Error doc]` | Only relevant if BloodFS supports STS-style tokens; otherwise ignore `X-Amz-Security-Token` or validate as opaque. |
| Legacy SigV2 (`Authorization: AWS AK:sig`, `?AWSAccessKeyId=&Signature=&Expires=`) | 400 `InvalidRequest` ("Please use AWS4-HMAC-SHA256") `[MODEL Error doc has this exact InvalidRequest text]` | Reject. |
| `execute-api` / other signing names | 403 `SignatureDoesNotMatch` (service in scope ≠ `s3`) or 400 `AuthorizationHeaderMalformed` | Only `s3` is valid on the S3 port. Generic SigV4 for other services normalizes the path (`.`, `..`, double-encoding) unlike S3 `[CODE auth.py:385-387 vs 538-540]` — if BloodFS ever fronts another service, it needs the generic canonicalizer. |

### 3.5 Streaming chunk signatures (`STREAMING-AWS4-HMAC-SHA256-PAYLOAD[-TRAILER]`) — phase 2 `[UNVERIFIED]`

Not emitted by this CLI. From AWS docs (https://docs.aws.amazon.com/AmazonS3/latest/API/sigv4-streaming.html, https://docs.aws.amazon.com/AmazonS3/latest/API/sigv4-streaming-trailers.html):

* Seed signature = the normal header signature; each chunk carries `;chunk-signature=<sig>`.
* Chunk string-to-sign: `AWS4-HMAC-SHA256-PAYLOAD\n<amz-date>\n<scope>\n<previous-signature>\n<sha256("")>\n<sha256(chunk-bytes)>`; final 0-byte chunk signs the empty hash.
* Trailer variant: after the 0 chunk and trailer lines, a `x-amz-trailer-signature:<sig>` line where the trailer signature signs `AWS4-HMAC-SHA256-TRAILER\n<amz-date>\n<scope>\n<previous-signature>\n<sha256(canonicalized-trailers)>`.

### 3.6 Deterministic SigV4 test vectors (generated locally, cross-checked against bundled botocore)

Credentials: `AKIAIOSFODNN7EXAMPLE` / `wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY` (AWS documentation sample credentials), region `us-east-1`, service `s3`, timestamp `20260101T000000Z`. Generator: `_scripts/sigv4_vectors.py` (standalone, 60 lines). V1 and V3 were confirmed to produce byte-identical signatures when replayed through botocore's `S3SigV4Auth` / `S3SigV4QueryAuth` with a frozen clock `[CAPTURE]`.

**V1 — header auth, GET with Range, signed empty payload** (signature matches botocore):

```
GET /mybucket/dir/hello%20world.txt HTTP/1.1
Host: localhost:9000
Range: bytes=0-9
X-Amz-Date: 20260101T000000Z
X-Amz-Content-SHA256: e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855

CanonicalRequest:
GET
/mybucket/dir/hello%20world.txt

host:localhost:9000
range:bytes=0-9
x-amz-content-sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855
x-amz-date:20260101T000000Z

host;range;x-amz-content-sha256;x-amz-date
e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855

SHA256(CanonicalRequest): 15733aa724aa99f30ca5c31660d76b92df5d8dbc3cbaf0794edd1ca6ea729f85
Signature: fbf4db923e3bbc9fec69cd7f792a1e184ac80b5538c09e6ba81ea17ae4294159
Authorization: AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20260101/us-east-1/s3/aws4_request, SignedHeaders=host;range;x-amz-content-sha256;x-amz-date, Signature=fbf4db923e3bbc9fec69cd7f792a1e184ac80b5538c09e6ba81ea17ae4294159
```

**V2 — same request with `X-Amz-Content-SHA256: UNSIGNED-PAYLOAD`** → SHA256(CanonicalRequest) `8e662ad289a1278167013ef142729cdf5b4ef178d0c1acfd0bcfdbe5b82a30f2`, signature `468fb4590a03f0c2de5c622ac56e77a7c3079ce90f07d27ed5dda1e16c15db85` (payload line is the literal `UNSIGNED-PAYLOAD`).

**V3 — presigned GET** (matches botocore `S3SigV4QueryAuth`):

```
GET
/mybucket/dir/hello%20world.txt
X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=AKIAIOSFODNN7EXAMPLE%2F20260101%2Fus-east-1%2Fs3%2Faws4_request&X-Amz-Date=20260101T000000Z&X-Amz-Expires=900&X-Amz-SignedHeaders=host
host:localhost:9000

host
UNSIGNED-PAYLOAD
=> Signature 4b2ea43365d3807d5511b4e2024bb31bb778498b2ed2458d3c2cf1f5e6404736
URL: http://localhost:9000/mybucket/dir/hello%20world.txt?X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=AKIAIOSFODNN7EXAMPLE%2F20260101%2Fus-east-1%2Fs3%2Faws4_request&X-Amz-Date=20260101T000000Z&X-Amz-Expires=900&X-Amz-SignedHeaders=host&X-Amz-Signature=4b2ea43365d3807d5511b4e2024bb31bb778498b2ed2458d3c2cf1f5e6404736
```

**V4 — query canonicalization** `GET /mybucket?list-type=2&prefix=a%20b%2F&encoding-type=url` (Host `localhost:9000`, `X-Amz-Date: 20260101T000000Z`, `X-Amz-Content-SHA256: e3b0…b855`) → canonical query string `encoding-type=url&list-type=2&prefix=a%20b%2F`, signature `51a67d820d37e0c979dcb0ae1858f81850f7cc154f0c40ea382d514f3f717583`.

Additional external vectors to add once online `[UNVERIFIED]`:
* AWS SigV4 test suite: https://github.com/aws/aws-sig-v4-test-suite (`get-vanilla`, `get-vanilla-query-order-key-case`, `post-x-www-form-urlencoded`, …; credentials `AKIDEXAMPLE` / `wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY`, region `us-east-1`, service `service` — generic SigV4, not S3). Note generic SigV4 double-encodes/normalizes paths for some cases — do not apply those cases to the S3 path canonicalizer.
* S3 doc examples: https://docs.aws.amazon.com/AmazonS3/latest/API/sig-v4-header-based-auth.html (GET Object, PUT Object, GET Bucket Lifecycle) and https://docs.aws.amazon.com/AmazonS3/latest/API/sigv4-query-string-auth.html (presigned GET). Exact signature hex values are not verifiable offline.

---

## 4. Error model

### 4.1 XML envelope `[CODE parsers.py:1415-1476]` `[UNVERIFIED real S3 field set]`

```xml
<?xml version="1.0" encoding="UTF-8"?>
<Error>
  <Code>NoSuchKey</Code>
  <Message>The specified key does not exist.</Message>
  <Resource>/mybucket/dir/missing.txt</Resource>
  <RequestId>4442587FB7D0A2F9</RequestId>
  <HostId>host-id-base64-or-opaque</HostId>
  <!-- optional, error-dependent: <BucketName>, <Key>, <Region>, <Condition>, <ArgumentName>, <ArgumentValue>, <Endpoint> -->
</Error>
```

* **No `xmlns` on `<Error>`.** botocore checks `root.tag == 'Error'` on the ElementTree-parsed body; a default namespace makes the tag `{…}Error` and breaks error-code extraction (it then reports `Code: ''` / falls back to HTTP-status parsing) `[CODE parsers.py:1449-1456 + _parse_xml_string_to_dom]`. Error bodies observed from real S3 never carry a namespace `[UNVERIFIED]`.
* botocore reads `RequestId`/`HostId` from headers for `ResponseMetadata` and pops the XML duplicates `[CODE parsers.py:1460-1466]`; other fields (e.g. `Key`, `BucketName`, `Resource`) remain available under `Error`.
* If body is empty or unparseable (e.g., HEAD), botocore synthesizes `Code = str(status_code)`, `Message = http.client.responses[status]` and takes `RequestId`/`HostId` from `x-amz-request-id` / `x-amz-id-2` `[CODE parsers.py:1442-1455]`. HEAD responses therefore **must** carry those headers, since they have no body.
* `Content-Type: application/xml` (real S3 sends `application/xml`); `Content-Length` set; no chunked TE needed.

### 4.2 Status / code mapping

Codes with an HTTP status in the model's own `shapes.Error.members.Code.documentation` `[MODEL]` (primary):
`AccessDenied` 403, `AccountProblem` 403, `AllAccessDisabled` 403, `AuthorizationHeaderMalformed` 400, `BadDigest` 400, `BucketAlreadyExists` 409, `BucketNotEmpty` 409, `CredentialsNotSupported` 400, `EntityTooSmall` 400, `EntityTooLarge` 400, `ExpiredToken` 400, `IllegalVersioningConfigurationException` 400, `IncompleteBody` 400, `InternalError` 500, `InvalidAccessKeyId` 403, `InvalidArgument` 400, `InvalidBucketName` 400, `InvalidBucketState` 409, `InvalidDigest` 400, `InvalidEncryptionAlgorithmError` 400, `InvalidLocationConstraint` 400, `InvalidObjectState` 403, `InvalidPart` 400, `InvalidPartOrder` 400, `InvalidPayer` 403, `InvalidRange` 416, `InvalidRequest` 400, `InvalidSecurity` 403, `InvalidStorageClass` 400, `InvalidToken` 400, `InvalidURI` 400, `KeyTooLongError` 400, `MalformedACLError` 400, `MalformedPOSTRequest` 400, `MalformedXML` 400, `MaxMessageLengthExceeded` 400, `MetadataTooLarge` 400, `MethodNotAllowed` 405, `MissingContentLength` 411, `MissingRequestBodyError` 400, `NoSuchBucket` 404, `NoSuchBucketPolicy` 404, `NoSuchKey` 404, `NoSuchLifecycleConfiguration` 404, `NoSuchUpload` 404, `NotImplemented` 501, `OperationAborted` 409, `PermanentRedirect` 301, `PreconditionFailed` 412, `Redirect` 307, `RequestIsNotMultiPartContent` 400, `RequestTimeout` 400, `RequestTimeTooSkewed` 403, `RequestTorrentOfBucketError` 400, `ServiceUnavailable` 503, `SignatureDoesNotMatch` 403, `SlowDown` 503, `TemporaryRedirect` 307, `TokenRefreshRequired` 400, `TooManyBuckets` 400, `UnexpectedContent` 400. `BucketAlreadyOwnedByYou` 409 (documented in the same block: all regions except us-east-1; us-east-1 legacy returns 200 and resets ACLs).

Additional codes used by BloodFS (not in the model's doc block; status from memory, `[UNVERIFIED]` each — verify at https://docs.aws.amazon.com/AmazonS3/latest/API/ErrorResponses.html):

| Code | HTTP | When BloodFS returns it |
|---|---|---|
| `NoSuchKey` | 404 | GET/HEAD/DELETE (object missing: GET/HEAD 404; DELETE 204 idempotent) |
| `NoSuchUpload` | 404 | UploadPart, ListParts, Complete, Abort on unknown/aborted/completed uploadId `[MODEL modeled on AbortMultipartUpload + UploadPartCopy?]` |
| `NoSuchBucket` | 404 | any bucket-scoped op on missing bucket |
| `NoSuchCORSConfiguration` | 404 | GetBucketCors when none set `[UNVERIFIED code]` |
| `BucketAlreadyOwnedByYou` / `BucketAlreadyExists` | 409 | CreateBucket existing (s3 profile). R2: 409 `BucketAlreadyExists`? `[UNVERIFIED]` |
| `BucketNotEmpty` | 409 | DeleteBucket with objects (and, recommendation, in-progress MPUs) |
| `InvalidBucketName` | 400 | CreateBucket/any op with illegal bucket name |
| `InvalidArgument` | 400 | bad `partNumber`/`max-keys`/`max-parts`/negative values, invalid `x-amz-copy-source-range`, invalid continuation-token `[UNVERIFIED per-case codes]` |
| `InvalidPart` | 400 | Complete MPU: missing part or ETag mismatch |
| `InvalidPartOrder` | 400 | Complete MPU: part numbers not strictly ascending |
| `EntityTooSmall` | 400 | Complete MPU: non-last part < 5 MiB |
| `MalformedXML` | 400 | Complete MPU, DeleteObjects, PutBucketCors, PutBucketVersioning, PutObjectTagging body not well-formed / schema-invalid |
| `PreconditionFailed` | 412 | If-Match/If-Unmodified-Since/If-None-Match on PUT; copy-source conditions; conditional delete |
| `ConditionalRequestConflict` | 409 | concurrent conditional write conflict `[MODEL PutObjectRequest docs]` |
| `NotModified` | 304 | GET/HEAD If-None-Match match or If-Modified-Since not modified — **no error XML body**, empty body, still include `ETag` (+ `Last-Modified`?) `[UNVERIFIED]` |
| `InvalidRange` | 416 | unsatisfiable Range; include `Content-Range: bytes */<size>` `[UNVERIFIED header]` |
| `NotImplemented` | 501 | recognized subresource/header not implemented: "A header you provided implies functionality that is not implemented" `[MODEL]` |
| `InternalError` | 500 | unexpected panic/IO error (include request id; SDK retries) |
| `MethodNotAllowed` | 405 | known path, unsupported method (e.g. `POST /bucket/key` without `?uploads`/`?uploadId`/`?delete`/`?restore`/`?select`) — check `Allow` header `[UNVERIFIED]` |
| `SlowDown` | 503 | throttling (SDK retries with backoff) |
| `ServiceUnavailable` | 503 | temporary overload / shutdown |
| `InvalidRequest` | 400 | generic bad request; missing required checksum on DeleteObjects (real S3: "Content-MD5 OR x-amz-checksum-* header is required"), MpuObjectSize mismatch `[MODEL doc]`, x-amz-sdk-checksum-algorithm without matching checksum `[MODEL doc]` |
| `XAmzContentSHA256Mismatch` | 400 | header SHA-256 does not match body `[UNVERIFIED code; used by AWS]` |
| `BadDigest` / `InvalidDigest` | 400 | checksum/Content-MD5 mismatch / malformed `[MODEL doc covers Content-MD5; flexible-checksum mismatch code assumed BadDigest — verify]` |
| `AccessDenied` | 403 | bad/expired presign, anonymous to private bucket, wrong credentials |
| `AuthorizationQueryParametersError` | 400 | bad `X-Amz-Expires` (≤0, >604800, non-numeric) or missing `X-Amz-Credential` etc. `[UNVERIFIED code]` |

### 4.3 Body rules

| Response | Body | Notes |
|---|---|---|
| Any `HEAD` (success or error) | **empty** | Include `Content-Length` (object size for 200/206; 0 or omitted for errors; Go `net/http` will not send a body for HEAD), `ETag`, checksums-if-asked, `x-amz-request-id`, `x-amz-id-2`. Errors surface to botocore as `Code="404"`/`"403"`/`"412"` string unless it maps modeled errors by status `[CODE parsers.py:1442-1455]`. |
| 204 (`DeleteObject`, `DeleteBucket`, `AbortMultipartUpload`, `DeleteBucketCors`, `DeleteObjectTagging`, …) | empty, no `Content-Length` required | `DeleteObject` is 204 even when key absent. |
| 304 | empty | Do not send error XML. |
| 200 XML ops | XML with namespace | `Content-Type: application/xml`. |
| 200 `CopyObject` / `CompleteMultipartUpload` | XML result, **but** server may have already sent `200 OK` headers and then hit an error → write `<Error>…</Error>` as body `[CODE handlers.py:1183-1196]` | Botocore converts 200 + `<Error>` root to 500 and retries the whole request `[CODE]`. For BloodFS: validate everything you can before sending the status line; if a late failure is unavoidable, emit whitespace then `<Error>`? (Real S3 sends `<Error>` body; whitespace keep-alive before the final XML is documented for CompleteMultipartUpload `[UNVERIFIED]`) |

### 4.4 Request IDs and headers

* Every response: `x-amz-request-id: <opaque, ideally 16 uppercase hex>` and `x-amz-id-2: <opaque host id>`; echo the same request id in the `<RequestId>` XML element of error bodies (and `HostId` in `<HostId>`). `Date` header in IMF-fixdate; `Server: AmazonS3` optional (R2 uses `cloudflare`? `[UNVERIFIED]`).
* AWS trace header `x-amzn-RequestId` is not used by S3. `x-amz-request-id` value should be unique per request and logged.

---

## 5. Semantics and edge cases for the target surface

### 5.1 Bucket naming `[UNVERIFIED — rules from AWS docs https://docs.aws.amazon.com/AmazonS3/latest/userguide/bucketnamingrules.html; botocore client-side regex CODE handlers.py:250-260 VALID_BUCKET]`

* 3–63 characters; only lowercase ASCII letters `a-z`, digits `0-9`, dots `.`, hyphens `-`; must begin and end with a letter or digit; no two adjacent periods; not formatted as an IPv4 address; must not start with `xn--`, must not end with `-s3alias`, `--ol-s3`, `--x-s3`, `--table-s3` (newer suffixes). Dots allowed (virtual-host TLS caveat).
* Botocore validates bucket names client-side with `VALID_BUCKET` regex before sending (so `InvalidBucketName` tests need raw HTTP or non-AWS SDKs) `[CODE handlers.py:250-260]`; server still must enforce and return 400 `InvalidBucketName`.
* Path-style makes any bucket name addressable on localhost; virtual-hosted style requires DNS-compatible names (`aws.isVirtualHostableS3Bucket(bucket, false)` in endpoint rules: no dots? Actually dots allowed with `allowSubDomains=false`? botocore forces path style for non-DNS-compliant buckets) `[MODEL endpoint-rule-set-1.json]`.
* Reserved names: `sthree-`, `amzn-s3-demo-` prefixes; uppercase rejected; bucket namespace in real S3 is global across accounts — BloodFS is single-tenant/per-instance, so `BucketAlreadyExists` only for cross-account semantics we don't have; emulate `BucketAlreadyOwnedByYou` 409 for `s3` profile (except optional `--us-east-1-legacy-create` returning 200), R2 returns 409 `BucketAlreadyExists`? `[UNVERIFIED]`.

### 5.2 Key naming and URL encoding `[CAPTURE]` `[UNVERIFIED limits]`

* Keys: any UTF-8 byte sequence, 1–1024 bytes (after UTF-8 encoding); over-long → 400 `KeyTooLongError` `[MODEL Error doc]` (botocore sends it; server must reject). UTF-8 is required (not arbitrary binary).
* Botocore encodes the key with `percent_encode(key, safe="/~")` → unreserved `A-Za-z0-9-._~` and `/` pass through; everything else is `%XX` uppercase hex. Captured: `a b/c+d/ü/%20/x` → `a%20b/c%2Bd/%C3%BC/%2520/x`; `q?x=1&y=2` → `q%3Fx%3D1%26y%3D2`; `tilde~star*paren(1)` → `tilde~star%2Aparen%281%29`; `quote'apos` → `quote%27apos`.
* `/leading` → path `/mybucket//leading`; `a//b` → `/mybucket/a//b`; `dir/` → `/mybucket/dir/`; `./dot/../seg` → `/mybucket/./dot/../seg` — **all sent verbatim, no normalization by the SDK** `[CAPTURE]`. Server must decode each path segment's percent-escapes once, treat `/` as separator, never collapse empty segments, never resolve `.`/`..`, and keep trailing slash. Empty key is not a valid object key: `PUT /bucket/` (trailing slash only) is bucket-level, not key `""`; `GET /bucket/` on path-style is a bucket-level listing, whereas key `""` is unaddressable (fine).
* Keys with `+` must not be decoded as space (use raw path percent-decoding, not `application/x-www-form-urlencoded`).
* Characters to avoid in real S3 (still storable, but XML control chars need `encoding-type=url` in listings): U+0000–U+001F, U+007F–U+009F, U+FFFE, U+FFFF, surrogate range, U+FFFD `[UNVERIFIED]`. Store them; list with `encoding-type=url` so XML stays well-formed.
* Duplicate slashes, leading slash, trailing slash, `.`/`..` segments must all be distinct keys (`a//b` ≠ `a/b`, `a/./b` ≠ `a/b`).
* In `CopySource` / `x-amz-copy-source`, botocore percent-encodes with safe `-._~/` and keeps `/`; both `/bucket/key` and `bucket/key` forms are produced/accepted `[CODE handlers.py:378-430]`; decode once, split on first `/` (after stripping optional leading `/`), then optional `?versionId=`. Keys containing `?` are encoded `%3F`, so the only literal `?` is the versionId separator.

### 5.3 Addressing styles `[CODE args.py:684-691]` `[MODEL endpoint-rule-set-1.json]` `[CAPTURE presign]`

| Client config | URL shape |
|---|---|
| `endpoint_url=http://localhost:9000`, no `s3.addressing_style` (default) | **Path-style**: `http://localhost:9000/<bucket>/<key>` (bucket URI-encoded as a path segment per rules `uriEncode(Bucket)`; keys as above) |
| `endpoint_url` + `s3.addressing_style=virtual` (bucket DNS-compatible) | `http://<bucket>.<endpoint-host>:<port>/<key>`; bucket-level ops use path `/` → `http://<bucket>.localhost:9000/?list-type=2…` |
| `endpoint_url` + `s3.addressing_style=virtual` (bucket NOT DNS-compatible, e.g. uppercase/underscores) | falls back to path-style? Rules require `aws.isVirtualHostableS3Bucket(Bucket, false)` for that branch; `force_path_style` false → later branches handle non-virtual buckets as path-style with `Endpoint` `[MODEL rules]` (verify) |
| `s3.addressing_style=path` | always path-style |
| AWS default endpoint (no `endpoint_url`) | virtual-hosted (`https://<bucket>.s3.<region>.amazonaws.com/<key>`) |

* BloodFS must support **both** styles on the same port. Detection: if `Host` (without port) is exactly a configured endpoint domain/`localhost`/IP → path-style, bucket = first path segment; if `Host` is `<bucket>.<suffix>` where `<suffix>` is a configured base domain (e.g. `localhost`, `bloodfs.local`, `s3.localhost`) → virtual-hosted, bucket = leftmost label, key = full path minus leading `/`. `Host: bucket.localhost:9000` and `Host: bucket.127.0.0.1:9000` (the latter only resolves if wildcard DNS exists — `*.localhost` usually resolves to 127.0.0.1 on modern macOS/Linux) `[UNVERIFIED OS resolver behavior]`.
* Bucket names containing dots in virtual-hosted style are ambiguous (`a.b.localhost`) → longest-suffix match against configured domains; otherwise treat whole host as bucket `[UNVERIFIED real S3 rule: TLS wildcard fails, HTTP works]`.
* ListBuckets (`GET /`) is only meaningful path-style on the base host; on a virtual host `GET /` is ListObjectsV2 for that bucket.
* Request signature `host` includes port exactly as client connected.

### 5.4 Region and `LocationConstraint` behavior `[MODEL CreateBucketRequest docs]` `[CODE handlers.py:537-551]` `[UNVERIFIED R2]`

* BloodFS should have a configurable region (default `us-east-1` for `s3` profile; `auto` for `r2`).
* `CreateBucket`: body may be empty or `<CreateBucketConfiguration><LocationConstraint>…</LocationConstraint></CreateBucketConfiguration>`. For us-east-1 the body is **empty**; for other regions `LocationConstraint=<region>` is required. Evidence: `aws s3 mb` (high-level) sets `LocationConstraint = client region` only when region != `us-east-1`, with the source comment *"Sending LocationConstraint with value us-east-1 results in an error."* `[CODE customizations/s3/subcommands.py:1291-1298]`. `aws s3api create-bucket` has no such customization in this CLI (`customizations/` has no createbucket hook) → it sends whatever `--create-bucket-configuration` says, empty otherwise. Real S3 rejects `<LocationConstraint>us-east-1</LocationConstraint>` with 400 `InvalidLocationConstraint` `[UNVERIFIED — strongly implied by the comment above]`. R2: region is `auto`; with `--region auto`, `aws s3 mb`/`s3api create-bucket --create-bucket-configuration LocationConstraint=auto` sends `auto`; whether R2 accepts empty/`us-east-1` `[UNVERIFIED]`.
* `GetBucketLocation`: `<LocationConstraint xmlns="…">` empty for us-east-1 (botocore → `None`), otherwise region string; R2 returns `auto`. For an emulator: consider accepting any LocationConstraint when permissive, or enforce configured region and return `InvalidLocationConstraint` 400.
* `HeadBucket` should return `x-amz-bucket-region: <region>` (botocore uses it for redirects/region cache) `[CODE utils.py:1743-1755]`.
* SigV4 credential-scope region: SDK signs with client's configured region (default `us-east-1` if none). With custom `--endpoint-url`, botocore does not auto-redirect unless the server returns 400 `AuthorizationHeaderMalformed`+`Region` or 301 with `x-amz-bucket-region`. Recommendation for dev friendliness: accept any region in the `s3` profile (document it), optionally strict flag; `r2` profile accept `auto` and `us-east-1` (alias) `[UNVERIFIED R2 aliasing]`.

### 5.5 PUT / overwrite / ETag / metadata `[MODEL PutObject*]` `[CAPTURE]` `[UNVERIFIED limits]`

* PUT is unconditional overwrite by default; replaces data, user metadata, content headers, tags (tags reset if `x-amz-tagging` absent), and checksum. ETag for single-part `PUT` = `"<lowercase md5 hex>"` (quoted). Multipart object ETag = `"<md5 hex of concatenated binary part md5s>-<part count>"` (quoted; e.g. `"d41d8cd98f00b204e9800998ecf8427e-2"`). CopyObject/UploadPartCopy single result ETag = MD5 of new object bytes (copy of multipart source becomes single-part object with plain MD5 ETag) `[MODEL CopyObjectRequest.CopySource doc: "the object copy will be a single part object"]`.
* Conditional create (`If-None-Match: *`) → 201? **No: 200** on success, 412 `PreconditionFailed` if key exists; `If-Match: <etag>` → 200 or 412 if ETag differs/missing (missing object with If-Match → 404 NoSuchKey? or 412? Real S3 returns 404 for `If-Match` on non-existent key? `[UNVERIFIED — test against AWS; docs: If-Match on missing key returns 404 NoSuchKey in some SDK docs, 412 in others]`; S3 user guide table says If-Match on missing object → 404 `NoSuchKey`, If-None-Match `*` on existing → 412, on missing → 200 `[UNVERIFIED https://docs.aws.amazon.com/AmazonS3/latest/userguide/conditional-requests.html]`). Concurrent conflict → 409 `ConditionalRequestConflict` `[MODEL]`.
* `If-None-Match` on PutObject accepts only `*` (value `*` documented; other values likely 400/501 `InvalidArgument`/`NotImplemented` `[UNVERIFIED]`). `If-Match` accepts ETag string (quotes optional? real S3 accepts `"etag"`; docs say "Expects the ETag value as a string"; accept with or without quotes; `*` matches any existing object `[UNVERIFIED for PUT If-Match: docs on DeleteObject say `*` accepted; for PUT not stated]`).
* `Content-Type` default when request omits it: real S3 stores `binary/octet-stream`; botocore/CRT sends `application/octet-stream` for `aws s3 cp` of unknown-type files `[CAPTURE]`. If missing, store `binary/octet-stream` `[UNVERIFIED]`.
* User metadata: `x-amz-meta-<name>`; names stored/returned lowercase; values preserved byte-for-byte; total user metadata ≤ 2 KB (sum of UTF-8 bytes of name+value, excluding the `x-amz-meta-` prefix) `[UNVERIFIED limits; MetadataTooLarge 400 is MODEL]`. Botocore rejects non-ASCII metadata client-side `[CODE handlers.py:573-602]`; server may accept raw bytes or reject non-ASCII `[UNVERIFIED S3 behaves: REST requires US-ASCII]`.
* Response headers to echo: `ETag`, `x-amz-checksum-<alg>`, `x-amz-checksum-type`, `x-amz-version-id` (omit if unversioned; some clients treat `null` as a version, SDKs usually accept absence `[UNVERIFIED — real S3 unversioned buckets return no x-amz-version-id]`), `x-amz-expiration` (omit), `Content-Length: 0` (no body).
* Zero-byte objects are allowed; ETag = MD5 of empty = `"d41d8cd98f00b204e9800998ecf8427e"`; checksum of empty = base64 of CRC of empty (CRC32 `AAAAAA==`, CRC32C `AAAAAA==`, CRC64NVME `AAAAAAAAAAA=`).

### 5.6 GET/HEAD conditional headers — evaluation order `[UNVERIFIED — RFC 7232 §6 + AWS docs https://docs.aws.amazon.com/AmazonS3/latest/API/API_GetObject.html]`

| Step | Header | Result |
|---|---|---|
| 1 | `If-Match` present | If ETag does **not** match (strong compare; `*` matches any existing) → **412 PreconditionFailed** (GET/HEAD error XML body for GET, empty for HEAD) |
| 2 | `If-Unmodified-Since` present (and `If-Match` absent) | If object `Last-Modified` > date → **412**; invalid date → ignore header |
| 3 | `If-None-Match` present | If ETag **matches** (weak compare; `*` matches any existing) → **304 Not Modified** for GET/HEAD (empty body, include `ETag`, `Last-Modified`, `x-amz-request-id`, `x-amz-id-2`). Evaluated even if `If-Modified-Since` also present, and takes precedence. |
| 4 | `If-Modified-Since` present (and `If-None-Match` absent) | If not modified since date (Last-Modified ≤ date) → **304**; invalid date → ignore |
| 5 | otherwise | 200 (or 206 for Range) |

Precedence summary (AWS doc wording, `[UNVERIFIED]`): If-Match wins over If-Unmodified-Since; If-None-Match wins over If-Modified-Since. Conditional failures on missing objects: 404 NoSuchKey regardless of If-None-Match (a missing object never returns 304/412 except `If-Match: *`? → 404). `If-Range` is not supported by S3 (ignore). Only GET/HEAD honor the date conditionals.

### 5.7 Conditional writes on Delete / Complete / Copy

* `DeleteObject`: `If-Match: <etag>` (or `*`) → delete only if current ETag matches, else 412 `PreconditionFailed` `[MODEL DeleteObjectRequest.IfMatch doc]`; `x-amz-if-match-last-modified-time` / `x-amz-if-match-size` are directory-bucket only (501/ignore in BloodFS) `[MODEL docs]`; deleting a missing key with If-Match: real S3 returns 204 `[UNVERIFIED — docs for If-MatchLastModifiedTime say "if object doesn't exist returns 204"]`.
* `CompleteMultipartUpload`: `If-Match` / `If-None-Match: *` apply to the **destination key** at completion time; failure → 412 (409 on concurrent conflict) `[MODEL docs]`; the multipart upload remains usable after a 412 so the client can retry completion `[UNVERIFIED]`.
* `CopyObject`: `If-Match` / `If-None-Match` apply to the **destination** object (new 2025 model members); `x-amz-copy-source-if-*` apply to the **source** (failure → 412 `PreconditionFailed`; a 412 copy-source failure on CopyObject historically returns 412; CopyObject can also fail after 200 with `<Error>` body if sent late) `[MODEL CopyObjectRequest docs]` `[UNVERIFIED codes]`.
* `DeleteObjects` entries carry optional `ETag`, `LastModifiedTime`, `Size` in the model (directory buckets only); ignore or reject for general buckets `[MODEL ObjectIdentifier docs]`.

### 5.8 Range requests `[UNVERIFIED — https://docs.aws.amazon.com/AmazonS3/latest/API/API_GetObject.html]` `[MODEL GetObject*]`

* Only `bytes=` units. Supported forms: `bytes=first-last`, `bytes=first-` (to end), `bytes=-suffix` (last N bytes).
* 200 responses include `Accept-Ranges: bytes`.
* Valid range → **206 Partial Content**, `Content-Length: last-first+1`, `Content-Range: bytes first-last/size`, body slice; ETag/Last-Modified/Content-Type as full object; `x-amz-mp-parts-count` when object is multipart `[MODEL]`.
* `first >= size`, `-0`, or range on zero-byte object → **416 InvalidRange** with header `Content-Range: bytes */<size>` and error XML body (GET) — botocore exposes `Content-Range` via `ResponseMetadata.HTTPHeaders` only on error; include it anyway. `last >= size` → clamp `last = size-1`.
* Malformed `Range` header (not `bytes=`, non-numeric) → real S3 ignores the header and returns 200 full object? or 416? `[UNVERIFIED]`; recommendation: ignore unparsable Range → 200.
* Multiple ranges (`bytes=0-1,4-5`): S3 does not support multiple ranges; it returns the **entire object with 200** (ignoring Range) `[UNVERIFIED — verify online; some emulators return 416 or 206 multipart/byteranges]`. Recommendation: ignore and return 200.
* `partNumber=N` on GET/HEAD returns the Nth part as a range of the object with `x-amz-mp-parts-count` and per-part checksum `[UNVERIFIED exact headers]` — required only if multipart downloads with FULL_OBJECT checksums are validated by CRT/s3transfer (§2.7).

### 5.9 DeleteObject / DeleteObjects `[MODEL Delete*, CAPTURE]` `[UNVERIFIED some codes]`

* `DeleteObject`: always 204 when bucket exists and key absent or present; only errors: 404 NoSuchBucket, 403, 412 when `If-Match` fails. No body. (Versioning not supported → no delete markers.)
* `DeleteObjects`: `POST /{B}?delete`; body `<Delete xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Object><Key>…</Key></Object>…[<Quiet>true</Quiet>]</Delete>`; SDK sends `x-amz-checksum-crc64nvme` + `x-amz-sdk-checksum-algorithm: CRC64NVME` (must require either `Content-MD5` or a checksum header → else 400 `InvalidRequest`; real S3 message "Content-MD5 OR x-amz-checksum-* header is required for this request" `[UNVERIFIED message]`). Botocore escapes `\r`/`\n` as `&#xD;`/`&#xA;` anywhere in the body `[CODE handlers.py:103-117]`, so unescape XML entities normally (XML parser does).
* Max 1000 keys per request `[UNVERIFIED limit; S3 documented]`; empty `<Delete>` with no objects → `MalformedXML` 400 `[UNVERIFIED]`; malformed XML → `MalformedXML` 400; unknown top-level elements → `MalformedXML`.
* Response 200 `<DeleteResult xmlns="…">`: unless `Quiet=true`, one `<Deleted><Key>k</Key></Deleted>` per requested key **in request order** (even if the key did not exist — deletion is idempotent and reported as deleted); per-key failures as `<Error><Key>…</Key><Code>…</Code><Message>…</Message></Error>`. When `Quiet=true`, omit `<Deleted>` entries (only errors returned). Duplicate keys in one request are each processed/reported. Key order is preserved for both Deleted and Error lists (`Errors` modeled as list).

### 5.10 DeleteBucket emptiness `[UNVERIFIED]`

* 409 `BucketNotEmpty` if the bucket still contains **any** current object, including zero-byte objects, `dir/`-style marker keys, and (recommended) **any in-progress multipart upload**. Real S3 docs: "All objects (including all object versions and delete markers) … must be deleted"; in-progress multipart uploads also block deletion ("you must abort all in-progress multipart uploads") — verify at https://docs.aws.amazon.com/AmazonS3/latest/API/API_DeleteBucket.html. Aborted/completed uploads leave no residue in BloodFS.
* `NoSuchBucket` 404 if absent (real S3 returns 404 NoSuchBucket). Success 204.
* `HeadBucket` should not report empty state.

### 5.11 CopyObject `[MODEL CopyObject* handlers]` `[UNVERIFIED codes/edge behavior]`

* Request: `PUT /{dstB}/{dstK}` with `x-amz-copy-source` header; source value formats `bucket/key`, `/bucket/key`, with optional `?versionId=` (encoded). SDK percent-encodes with safe `-._~/` `[CODE]`. Server: strip optional leading `/`, split first `/`, percent-decode key once, strip optional `?versionId=`.
* Metadata: default `x-amz-metadata-directive: COPY` copies user metadata (`x-amz-meta-*`), `Content-Type`, `Cache-Control`, `Content-Disposition`, `Content-Encoding`, `Content-Language`, `Expires` from source; any of those headers supplied without REPLACE are ignored. `REPLACE` replaces metadata and content headers from the request (absent headers reset to defaults, not copied). Tagging: `x-amz-tagging-directive` COPY (default) or REPLACE (`x-amz-tagging` header URL-encoded `k1=v1&k2=v2`). `x-amz-website-redirect-location` is never copied `[MODEL MetadataDirective doc]`.
* Same-key copy (`src == dst`): allowed **only** with `x-amz-metadata-directive: REPLACE` (updates metadata/headers/class in place; data unchanged; ETag unchanged); without REPLACE → 400 `InvalidRequest` ("This copy request is illegal because it is trying to copy an object to itself without changing the object's metadata, storage class, website redirect location or encryption attributes.") `[UNVERIFIED exact message/status; verify]`. With REPLACE on self, checksum may be dropped unless `x-amz-checksum-algorithm` given `[UNVERIFIED]`.
* Source conditions: `x-amz-copy-source-if-match`, `-if-none-match`, `-if-modified-since`, `-if-unmodified-since`; precedence same as GET conditionals; failure → 412 `PreconditionFailed` `[UNVERIFIED: real S3 returns 412 for all these failures on copy]`. Source missing → 404 `NoSuchKey`. Destination bucket missing → 404 `NoSuchBucket`.
* Success: 200 XML `<CopyObjectResult xmlns="…"><ETag>"…"</ETag><LastModified>2026-01-01T00:00:00.000Z</LastModified>[<ChecksumCRC64NVME>…</ChecksumCRC64NVME><ChecksumType>FULL_OBJECT</ChecksumType>]</CopyObjectResult>` (ETag in XML is quoted `[UNVERIFIED quotes in XML — real S3 CopyObjectResult ETag includes quotes; botocore doesn't care]`; CompleteMultipartUploadResult ETag also quoted). ETag of destination = MD5 of data (single-part result even if source was multipart) `[MODEL doc]`.
* Late failure: real S3 may send `200 OK` then `<Error>` body (client treats as 500 and retries) `[CODE handlers.py:1183-1196]`; avoid by validating first.
* Max source size 5 GB for CopyObject; larger requires UploadPartCopy `[MODEL CopyObject doc]`. `x-amz-copy-source-range: bytes=first-last` on UploadPartCopy; part size limits apply at Complete (non-last parts ≥ 5 MiB) `[UNVERIFIED]`.

### 5.12 ListObjectsV2 / ListObjects v1 `[MODEL]` `[CODE handlers.py:748-820]` `[UNVERIFIED pagination details]`

* Ordering: lexicographic by key in UTF-8 **binary** order (byte-wise) for both objects and common prefixes; `Contents` and `CommonPrefixes` are separately sorted and each counts toward `max-keys` (a rolled-up prefix counts as 1).
* `max-keys`: default 1000; values >1000 are clamped to 1000 (no error); negative/NaN → 400 `InvalidArgument`; `max-keys=0` returns empty `Contents`/`CommonPrefixes` with `IsTruncated=false` (or true if more?) `[UNVERIFIED]`.
* `delimiter`: any string (often `/`); for keys after `prefix`, find first occurrence of `delimiter` in `key[len(prefix):]`; if found → group under `commonPrefix = key[:len(prefix)+idx+len(delimiter)]`, deduplicate, never also emit in `Contents`; else emit key in `Contents`. Keys equal to a common prefix itself (e.g. key `a/` with prefix "" delimiter "/" and key `a/` exists) → `a/` appears as `CommonPrefixes` entry (rolled up), not in Contents? Real S3: a zero-byte key `a/` with delimiter `/` and prefix empty is rolled into CommonPrefix `a/` (not listed in Contents) `[UNVERIFIED — MinIO/S3 behavior: key equal to common prefix is rolled up]`. With `prefix=a/`, key `a/` itself is listed in Contents (remainder empty has no delimiter).
* `start-after` (V2): start strictly after this key (lexicographically); response echoes `<StartAfter>`; ignored when `continuation-token` present. `ContinuationToken`/`NextContinuationToken`: opaque strings; server encodes last key (or (prefix, delimiter, last key)) in base64url/HMAC; invalid token → 400 `InvalidArgument` ("The continuation token provided is incorrect") `[UNVERIFIED]`; response echoes `<ContinuationToken>` when sent, and sets `<NextContinuationToken>` only when `IsTruncated=true`; `KeyCount` = number of `Contents` + `CommonPrefixes` entries in this response `[MODEL KeyCount doc]`.
* `encoding-type=url`: request must echo `<EncodingType>url</EncodingType>`; URL-encode `Delimiter`, `Prefix`, `Key`, `StartAfter` (V2; plus `ContinuationToken`? model says ContinuationToken is not encoded; real S3 does NOT encode NextContinuationToken/ContinuationToken), `Marker`, `NextMarker`, `CommonPrefixes/Prefix` in the response; botocore auto-adds `encoding-type=url` and decodes client-side `[CODE handlers.py:773-806]`. Encoding uses URL percent-encoding like keys (`/` encoded as `%2F`? Real S3 encodes `/` in `Key` as `%2F`? No — S3's url encoding leaves `/` unencoded in key names? `[UNVERIFIED — AWS docs example: test_file(3).png → test_file%283%29.png; for slash it typically stays '/'? botocore's unquote_str decodes either way; verify]`). Use RFC 3986 percent-encoding of everything except unreserved (`A-Za-z0-9-_.~`) — botocore decodes identically, other SDKs too `[UNVERIFIED for SDKs that don't decode]`.
* `fetch-owner=true`: include `<Owner><ID>…</ID><DisplayName>…</DisplayName></Owner>` in each `Contents`; default omit (ListObjects v1 always includes Owner). V2 response fields: `Name`, `Prefix`, `KeyCount`, `MaxKeys`, `Delimiter?`, `IsTruncated`, `Contents?`, `CommonPrefixes?`, `EncodingType?`, `ContinuationToken?`, `NextContinuationToken?`, `StartAfter?`.
* V1: `marker` = start after key; `NextMarker` only when `delimiter` present (value = last key or last common prefix returned, suitable as next `marker`); without delimiter clients use last `Contents[-1].Key` (`paginators-1.json`). V1 always includes `Owner` in `Contents`; `EncodingType` same.
* Botocore timestamps: `LastModified` ISO-8601 with milliseconds `2026-01-01T00:00:00.000Z`; `CreationDate` same.
* Empty bucket → 200 with `KeyCount=0`, `IsTruncated=false`, no `Contents`; missing bucket → 404 `NoSuchBucket`.

### 5.13 Multipart upload rules `[MODEL]` `[UNVERIFIED limits]`

| Rule | Value |
|---|---|
| Part numbers | integers 1..10000 `[MODEL UploadPartRequest.PartNumber doc]`; out of range → 400 `InvalidArgument` `[UNVERIFIED]` |
| Part size | 5 MiB (5,242,880 bytes) minimum for every part **except the last**; verified at Complete → 400 `EntityTooSmall` `[MODEL Error doc; threshold UNVERIFIED docs]`. Part max 5 GiB. No minimum enforced at UploadPart time. |
| Max parts | 10,000; max object 5 TiB; max single PUT 5 GiB `[UNVERIFIED docs: https://docs.aws.amazon.com/AmazonS3/latest/userguide/qfacts.html]` |
| Re-upload part | uploading same part number again overwrites that part and its checksum |
| UploadPart response | 200, header `ETag: "<md5hex of part>"`, echo `x-amz-checksum-*` |
| UploadId | opaque string; unknown/aborted/completed → 404 `NoSuchUpload` |
| Complete request | XML `<CompleteMultipartUpload xmlns="…"><Part><ETag>…</ETag><PartNumber>N</PartNumber>[<Checksum…>]</Part>…</CompleteMultipartUpload>`; part list must be strictly ascending (`InvalidPartOrder` 400), each part must exist and ETag must match uploaded part's ETag ignoring surrounding quotes (`InvalidPart` 400), at least 1 part (empty list → `MalformedXML` 400 `[UNVERIFIED]`); parts not listed are discarded; duplicate part numbers → `InvalidPartOrder` |
| Complete success | 200 XML `<CompleteMultipartUploadResult xmlns="…"><Location>http://host/bucket/key</Location><Bucket>…</Bucket><Key>…</Key><ETag>"…-N"</ETag>[<Checksum…>][<ChecksumType>]</CompleteMultipartUploadResult>`; `Location` is a URL of the new object (use request scheme/host + path-style URL; R2 returns `https://<account>.r2.cloudflarestorage.com/<bucket>/<key>`? `[UNVERIFIED]`) |
| Complete late failure | 200 already sent then `<Error>` body (client → 500 + retry). Validate parts/ETags/sizes before writing the status line; BloodFS can therefore always return a proper 4xx and never needs the 200+error quirk (the quirk is only mandatory if reproducing real S3 exactly; clients handle both) |
| Abort | 204; subsequent UploadPart/Complete/ListParts/Abort → 404 `NoSuchUpload`? (real S3: abort of nonexistent upload → 404 NoSuchUpload) `[UNVERIFIED for repeat abort]`; aborted parts' storage freed; ListMultipartUploads no longer shows it |
| ListParts | `uploadId` required; `max-parts` default 1000 (max 1000); `part-number-marker` returns parts with number > marker; `IsTruncated`, `NextPartNumberMarker`; missing upload → 404 `NoSuchUpload`; parts sorted ascending; `ETag` values quoted; `StorageClass: STANDARD`; `Initiator`/`Owner` required in XML `[UNVERIFIED whether optional]` |
| ListMultipartUploads | `max-uploads` default/max 1000; sort by key ascending then upload initiation time (uploadId-marker only valid with key-marker; `upload-id-marker` alone ignored `[UNVERIFIED]`); `NextKeyMarker`/`NextUploadIdMarker` when truncated; supports `prefix`, `delimiter` (CommonPrefixes: in-progress uploads' keys rolled up — AWS docs note directory buckets include in-progress uploads in CommonPrefixes on ListObjectsV2; general buckets: ListMultipartUploads delimiter groups upload keys `[UNVERIFIED details]`); `encoding-type=url` encodes `Key`, `Prefix`, `Delimiter`, `KeyMarker`, `NextKeyMarker` `[UNVERIFIED]` |
| Zero-byte complete | 1 part of 0 bytes allowed (last part exception) → ETag `"d41d8cd98f00b204e9800998ecf8427e-1"` `[UNVERIFIED]` |
| CreateMultipartUpload response | 200 XML `InitiateMultipartUploadResult{Bucket,Key,UploadId}` (+ checksum headers if any) — note `CreateMultipartUpload` uses rc 200, not 201 |

### 5.14 CORS semantics `[UNVERIFIED — https://docs.aws.amazon.com/AmazonS3/latest/userguide/ManageCorsUsing.html , https://docs.aws.amazon.com/AmazonS3/latest/API/API_PutBucketCors.html]` `[MODEL CORS shapes]`

* Stored config: up to 100 rules per bucket (`MalformedXML`/`InvalidRequest` beyond `[UNVERIFIED]`); each rule: `AllowedMethods` non-empty subset of `GET, PUT, POST, DELETE, HEAD` (case-sensitive; anything else → `MalformedXML`/`InvalidRequest`), `AllowedOrigins` non-empty (at most one `*` wildcard allowed in an origin, e.g. `http://*.example.com`), `AllowedHeaders` (each at most one `*`), `ExposeHeaders`, `MaxAgeSeconds`, optional `ID`.
* OPTIONS preflight: request has `Origin` + `Access-Control-Request-Method` (+ optional `Access-Control-Request-Headers` comma list). Find first rule (in order) matching: origin matches an `AllowedOrigin` (exact or single `*` wildcard); method in `AllowedMethods`; every requested header matches an `AllowedHeader` (case-insensitive, `*` matches all). On match: 200 with `Access-Control-Allow-Origin` (echo `Origin` if rule origin has `*`? Real S3 echoes the request Origin? For `*` rule S3 returns `*`? `[UNVERIFIED — commonly S3 returns the literal allowed origin (`*`) and only sends Allow-Credentials when a specific origin matches]`), `Access-Control-Allow-Methods` (the allowed methods, comma-joined), `Access-Control-Allow-Headers` (the requested headers echoed, comma-joined, lowercased), `Access-Control-Expose-Headers` (if configured), `Access-Control-Max-Age` (if configured), `Vary: Origin, Access-Control-Request-Headers, Access-Control-Request-Method`, `Allow: GET, PUT, POST, DELETE, HEAD`? (S3 also returns `Allow`? `[UNVERIFIED]`).
* No `Origin` header on OPTIONS → 400 `InvalidRequest` / `BadRequest` `[UNVERIFIED — S3: 400 Bad Request "Insufficient information. Origin request header needed."]`. No `Access-Control-Request-Method` → 400 `InvalidRequest` ("Access-Control-Request-Method request header needed") `[UNVERIFIED]`. OPTIONS on nonexistent bucket → 404 NoSuchBucket? `[UNVERIFIED]`. No matching rule / no CORS config → 403 `AccessForbidden` with message `CORSResponse: This CORS request is not allowed. This is usually because the evalution of Origin, request method / Access-Control-Request-Method or Access-Control-Request-Headers are not whitelisted by the resource's CORS spec.` (note AWS's actual typo "evalution" is reproduced in many implementations `[UNVERIFIED]`).
* Actual (non-OPTIONS) requests with `Origin`: if a rule matches (origin + method; for presigned/query-GET method is GET), add `Access-Control-Allow-Origin`, `Access-Control-Expose-Headers` (from rule), `Access-Control-Allow-Credentials: true` (when explicit origin echo), `Vary: Origin, Access-Control-Request-Headers, Access-Control-Request-Method` to the normal response (including errors and 206/304) `[UNVERIFIED exact S3 behavior: S3 adds CORS headers to GET/PUT/HEAD/DELETE/POST responses when Origin matches]`. If no rule matches, process the request normally **without** CORS headers (browsers block); do not fail with 403 for actual requests (only preflight fails) `[UNVERIFIED]`.
* `Access-Control-Allow-Credentials: true` only when the matched allowed origin is not `*` (echoes the specific Origin) `[UNVERIFIED]`.
* R2 CORS: configured via S3 `PutBucketCors` (also dashboard/API); applies to S3 API responses with `Origin` `[UNVERIFIED, §6]`.


---

## 6. Cloudflare R2 compatibility deltas (`r2` profile) — **ALL R2 FACTS `[UNVERIFIED]` (memory only)**

Nothing in this section could be checked offline. Sources to verify when online:
* S3 API compatibility matrix: https://developers.cloudflare.com/r2/api/s3/api/
* Presigned URLs: https://developers.cloudflare.com/r2/api/s3/presigned-urls/
* R2 limits: https://developers.cloudflare.com/r2/platform/limits/
* CORS: https://developers.cloudflare.com/r2/buckets/cors/
* S3 extensions (custom headers, checksums): https://developers.cloudflare.com/r2/api/s3/extensions/ and https://developers.cloudflare.com/r2/api/s3/api/ (checksums section)
* Consistency: https://developers.cloudflare.com/r2/how-r2-works/ (strong consistency)

### 6.1 Feature / behavior delta table

| # | Behavior | `s3` profile (BloodFS default) | `r2` profile (proposed) | Real R2 behavior per memory `[UNVERIFIED]` |
|---|---|---|---|---|
| 1 | Region name | configurable, default `us-east-1` | `auto` | `auto` is R2's region; SigV4 scope expected `auto`; `us-east-1`/empty commonly accepted as alias because many SDKs default to it — **verify** |
| 2 | Endpoint / bucket addressing | path-style + virtual-hosted on one port | same; R2 URLs are virtual-hosted (`https://<bucket>.<account>.r2.cloudflarestorage.com`) or path-style via `https://<account>.r2.cloudflarestorage.com/<bucket>` | Both styles work; SDKs with `endpoint_url=https://<acct>.r2.cloudflarestorage.com` default to path-style (botocore rule) |
| 3 | `CreateBucket` body | empty for us-east-1; `LocationConstraint=<region>` otherwise | require/accept `LocationConstraint: auto` (and empty/`us-east-1` alias) | `aws s3api create-bucket --region auto` sends `<CreateBucketConfiguration><LocationConstraint>auto</LocationConstraint></CreateBucketConfiguration>`; R2 docs show region `auto`. Legacy `us-east-1` signers generally work — verify |
| 4 | `CreateBucket` re-create existing | 409 `BucketAlreadyOwnedByYou` (us-east-1 legacy 200 optional) | 409 (R2 has no cross-account namespace per account, code may be `BucketAlreadyExists` or `BucketAlreadyOwnedByYou`) | verify which code |
| 5 | `CreateBucket` `Location` header | `/bucket` or global URL | return `/bucket` | R2 likely returns `/bucket` for all creates — verify |
| 6 | `GetBucketLocation` | empty (us-east-1) or region | `auto` | R2 returns `<LocationConstraint>auto</LocationConstraint>` |
| 7 | `ListBuckets` | full S3 XML incl. Owner; pagination params `max-buckets`, `continuation-token`, `prefix`, `bucket-region` | accept but ignore pagination params? return all buckets (cap?) | R2 lists all buckets in account; pagination/prefix/bucket-region params almost certainly unsupported; `Owner` may be absent/dummy — verify |
| 8 | Bucket naming | S3 rules (dots allowed, 3–63) | lowercase letters/digits/hyphens, 3–63, start/end alphanumeric, **no dots/underscores** (memory) | verify |
| 9 | `HeadBucket` | 200 + `x-amz-bucket-region` | 200/404; include `x-amz-bucket-region: auto` | R2 supports HeadBucket; header presence verify |
| 10 | `DeleteBucket` non-empty | 409 `BucketNotEmpty`; in-progress MPUs block | same | verify whether in-progress MPUs block on R2 |
| 11 | `ListObjects` (v1) | supported | **501 `NotImplemented`** (candidate) | R2 docs list ListObjectsV2 as supported; v1 not supported (many R2 clients must use V2) — verify |
| 12 | `ListObjectsV2` | full semantics | same, but `fetch-owner`, `start-after`, `optional-object-attributes` may be ignored; `encoding-type=url` supported; `max-keys` 1000 | R2 supports V2 with prefix/delimiter/continuation-token/max-keys/start-after; verify the rest |
| 13 | Versioning (`Get/PutBucketVersioning`, `ListObjectVersions`, `versionId`) | optional stub (`GetBucketVersioning` → empty config; `PutBucketVersioning` → 200 no-op or 501) | 501 `NotImplemented` for PutBucketVersioning; `GetBucketVersioning` may return empty config or 501 | R2 has no versioning; historically returned 200 with empty config for GetBucketVersioning? verify |
| 14 | ACLs (`x-amz-acl`, `x-amz-grant-*`, `?acl`) | accept `private` or 501; `?acl` ops 501 | reject ACL headers → 501 `NotImplemented` (or 400); `?acl` ops 501 | R2 does not support ACLs; `PutObject` with `x-amz-acl: public-read` was historically ignored or errored — verify exact status |
| 15 | `x-amz-expected-bucket-owner`, `x-amz-source-expected-bucket-owner` | compare if configured, else ignore | ignore or reject | R2 has no AWS account IDs; likely ignored or unsupported — verify |
| 16 | Object Lock / retention / legal hold, `x-amz-bucket-object-lock-enabled` | 501 | 501 | unsupported |
| 17 | Ownership controls, PublicAccessBlock, Policy, Website, Logging, Notification, Replication, RequestPayment, Accelerate, Analytics, Metrics, Inventory, IntelligentTiering, Torrent, Restore, Select, WriteGetObjectResponse, S3 Express (`CreateSession`, `ListDirectoryBuckets`), 2025 ops (annotations, metadata tables, RenameObject, ABAC) | 501 | 501 | unsupported on R2 (R2 has its own dashboard/API for public access, custom domains, replication, event notifications, lifecycle) — verify each; R2's S3 error for these: likely 501 `NotImplemented`, but some are 400 `InvalidRequest`/`UnsupportedOperation` — verify |
| 18 | Lifecycle (`Put/Get/DeleteBucketLifecycleConfiguration`) | 501 (v1 release) | supported (small rule schema: expiry days/date, prefix/filter; no transitions; abort-incomplete-multipart) | R2 supports object expiry lifecycle rules via S3 API (`PutBucketLifecycleConfiguration`, `GetBucketLifecycleConfiguration`, `DeleteBucketLifecycle`); deprecated `PutBucketLifecycle` not — verify scope |
| 19 | CORS (`Put/Get/DeleteBucketCors`, OPTIONS) | supported | supported | R2 supports bucket CORS via S3 API + dashboard; rules apply to S3 API and public buckets; max 100 rules? verify; preflight failure status/code verify |
| 20 | Tagging (object & bucket) | supported (cheap) | 501 (candidate) or supported | Object tagging was historically unsupported on R2; check current matrix — verify |
| 21 | `PutObject`/`UploadPart` checksum algorithms | all 10 model algorithms accepted (CRC64NVME default) | accept CRC32, CRC32C, SHA1, SHA256, CRC64NVME?; reject unknown/unsupported with 400 `InvalidRequest` / 501 `NotImplemented` | Critical: R2 historically supported CRC32/CRC32C/SHA1/SHA256 and **not** CRC64NVME; AWS CLI v2.40.3 defaults to CRC64NVME → `aws s3 cp` may fail unless `AWS_REQUEST_CHECKSUM_CALCULATION=when_required` or `--checksum-algorithm CRC32`. Must verify R2's current checksum list and whether CRC64NVME/full-object/XXHASH are accepted |
| 22 | `aws-chunked` trailers (`STREAMING-UNSIGNED-PAYLOAD-TRAILER`, `x-amz-trailer`) | supported | supported | R2 must accept what current AWS SDKs send by default (otherwise every modern SDK breaks); verify which framing variants work (`Transfer-Encoding: chunked` vs encoded Content-Length; CRT vs Python) |
| 23 | Response checksum validation (`x-amz-checksum-mode: ENABLED`, GET/HEAD checksum headers) | return stored checksum + type when requested | return stored checksum when stored (FULL_OBJECT CRC32/CRC32C/CRC64NVME or COMPOSITE `-N`) | R2 returns checksums on GetObject/HeadObject when ChecksumMode enabled? verify; if R2 returns none, SDK silently skips |
| 24 | Conditional writes (`If-None-Match: *`, `If-Match` on PutObject/CompleteMultipartUpload/CopyObject/DeleteObject) | supported | supported | R2 added conditional PutObject (`If-None-Match`/`If-Match`) — verify availability & whether `If-Match` supported on Complete/Delete too |
| 25 | Conditional GET/HEAD (`If-Match`, `If-None-Match`, `If-Modified-Since`, `If-Unmodified-Since`, 304/412) | supported | supported | R2 supports standard conditional GET; verify 304/412 details |
| 26 | Range GET | 206/416, Accept-Ranges | same | supported |
| 27 | CopyObject / UploadPartCopy | supported; 5 GiB source limit for single CopyObject | supported | R2 supports CopyObject (same-bucket & cross-bucket in same account?) and UploadPartCopy; multi-part copy? verify; cross-account copy requires permissions — verify |
| 28 | Multipart limits | 5 MiB min non-last part, 10,000 parts, 5 GiB/part, 5 TiB object | same | R2: 5 MiB min except last (some parts historically had to be equal size? verify), 10,000 parts, 5 GiB part max, 5 TiB max object; single PUT limit 5 GiB? verify at https://developers.cloudflare.com/r2/platform/limits/ |
| 29 | Max object size | 5 TiB (multipart), 5 GiB single PUT | 5 TiB | R2: 5 TiB max object; single upload max 5 GiB (S3 API) or 315 MB (Workers API) — verify |
| 30 | Presigned URLs | SigV4 query, max 604800 s | SigV4 query, max 7 days (604800 s) | R2 supports presigned GET/PUT/HEAD/DELETE via SigV4 query; max expiry 7 days (604800 s); expiry beyond → error — verify exact error code |
| 31 | `x-amz-request-id` / error envelope | always present; S3 XML `<Error>` no xmlns | present; R2 XML errors (`<Code>`, `<Message>`, `<RequestId>`?) | R2 returns S3-compatible XML errors with `x-amz-request-id`; body may contain `<RequestId>` only; verify |
| 32 | Error codes for missing resources | NoSuchBucket/NoSuchKey 404, NoSuchUpload 404 | same | verify (some R2 versions returned 404 with empty/mismatched codes) |
| 33 | `DeleteObjects` | requires checksum (SDK sends CRC64NVME); Quiet + per-key errors | same; if R2 doesn't accept CRC64NVME header from SDK, CLI fails → users set `when_required` | verify |
| 34 | Consistency | strong (single node) | n/a | R2 is strongly consistent (read-after-write, list-after-write) |
| 35 | Extra R2-only extensions | not implemented (ignore) | ignore unknown `cf-*` headers / `x-amz-meta-*` fine | R2 reads `cf-r2-location` (location hint) on CreateBucket, `cf-r2-jurisdiction`? and returns `cf-ray` etc. — verify at extensions URL |
| 36 | SigV4 region validation | accept any or strict | accept `auto`, `us-east-1`, empty alias | R2 checks region in credential scope? Historically accepted `auto` only; some clients (older boto3) sign with `us-east-1` and succeed → likely alias — verify |
| 37 | Bucket region in listings/errors | `x-amz-bucket-region` | `auto` | verify |
| 38 | Default Content-Type when absent | `binary/octet-stream` | `application/octet-stream`? | verify (minor) |

### 6.2 Practical guidance for BloodFS

* Implement a single binary with a profile switch: `--profile s3` (strict S3 semantics + optional relaxations) and `--profile r2` (auto region, no ListObjects v1, no ACL/versioning/etc., restricted checksum set if verification confirms R2 lacks CRC64NVME). Profiles must be test axes in the parity suite (same test, different expected status/code).
* **Highest-risk R2 unknowns to verify first**: (a) CRC64NVME acceptance (drives whether `aws s3 cp` works against R2 at all with v2.40.3 defaults); (b) accepted checksum header/trailer variants; (c) unsupported-feature error status (501 vs 400 vs 405) and XML code; (d) ListObjects v1 support; (e) conditional PUT support; (f) lifecycle/tagging support status; (g) presigned max expiry + error code; (h) response checksum headers on GET/HEAD; (i) CreateBucket `LocationConstraint` accepted values (`auto`, `us-east-1`, empty).

---

## 7. ceph/s3-tests mapping — **ALL `[UNVERIFIED]` (repo not available locally)**

Source to clone when online: https://github.com/ceph/s3-tests (pytest-based; formerly nose). Config sample: https://github.com/ceph/s3-tests/blob/master/s3tests.conf.SAMPLE . Main test module: `s3tests_boto3/functional/test_s3.py` (exact filenames/function names must be confirmed against the pinned commit).

### 7.1 How it is configured / run (memory)

* Copy `s3tests.conf.SAMPLE` → `s3tests.conf`; `[DEFAULT]` has `host`, `port`, `is_secure` (`true|false`), `access_key`, `secret_key`, plus `[fixtures]` (`bucket prefix`, `bucket name`, …) and per-user sections (`[s3 main]`, `[s3 alt]`, `[s3 tenant]`, `[iam]`, …). Multi-user sections are needed for ACL/policy/tenant tests (out of BloodFS scope); single-credential bucket/object/multipart/CORS tests mostly need `[DEFAULT]` + `[fixtures]`.
* Run: `S3TEST_CONF=/path/s3tests.conf pytest -v s3tests_boto3/functional/test_s3.py -k "<expr>"` (older docs: `tox -e py3 -- ...`; env `S3_USE_SIGV4=1` forces SigV4 in old boto2-era tests). Custom pytest marks like `fails_on_rgw`, `fails_on_aws`, `fails_on_dbstore` mark known deviations; deselect with `-m "not fails_on_rgw"` or ignore.
* Tests create/delete buckets under the configured prefix; point `host`/`port` at BloodFS with `is_secure=false` for plain HTTP (or `true` with `AWS_CA_BUNDLE`-equivalent).

### 7.2 Test-group → BloodFS surface mapping

| s3-tests group (function-name prefix, memory) | Surface | BloodFS target | Notes |
|---|---|---|---|
| `test_bucket_create*`, `test_bucket_create_naming_*`, `test_bucket_create_special_key_names` | CreateBucket, bucket naming | P0 (naming tests needing raw invalid names may rely on boto client-side validation being absent — s3-tests uses boto3 which validates? some tests use raw `requests`/`http`) | invalid names expect 400 `InvalidBucketName` |
| `test_bucket_list_*` (`_empty`, `_maxkeys*`, `_marker*`, `_delimiter*`, `_prefix*`, `_encoding*`, …) | ListObjects **v1** | P1 (`s3` profile); 501 on `r2` profile | v1 marker pagination, delimiter rollups, encoding-type |
| `test_bucket_listv2_*` (`_empty`, `_maxkeys*`, `_continuationtoken*`, `_startafter*`, `_fetchowner*`, `_delimiter*`, `_prefix*`, `_encoding*`, `_both_continuationtoken_and_startafter`?) | ListObjectsV2 | **P0** | KeyCount, NextContinuationToken, start-after vs token, owner |
| `test_bucket_head*`, `test_bucket_delete*`, `test_bucket_location*`/`test_get_bucket_location` | HeadBucket, DeleteBucket, GetBucketLocation | P0 | BucketNotEmpty, LocationConstraint |
| `test_object_write*`, `test_object_read*` | PutObject/GetObject incl. zero-byte, overwrite, metadata, content-type, large-ish bodies | **P0** | |
| `test_object_head*` | HeadObject (200/404/304/412, Content-Length, ETag, metadata) | **P0** | empty body on errors |
| `test_object_delete*`, `test_multi_object_delete*`, `test_multi_objectv2_delete*`, `test_multi_object_delete_key_limit*` | DeleteObject, DeleteObjects, Quiet, per-key errors, 1000-key limit | **P0** | SDK now sends CRC64NVME checksum, not MD5 — verify test still passes with new botocore |
| `test_object_copy*`, `test_object_copy_to_itself*`, `test_object_copy_*condition*`? | CopyObject (metadata COPY/REPLACE, self-copy, copy-source conditions, URL-encoded keys, >5GB? skipped) | **P0** | `test_object_copy_to_itself` expects 400 `InvalidRequest`; `test_object_copy_to_itself_with_metadata` expects success |
| `test_object_range*` (`test_object_range`, `test_object_range_wo_size`?, …) | Range GET (first-last, open-ended, suffix; invalid → 416) | **P0** | |
| `test_object_write_if_none_match*`, `test_object_conditional*`, `test_object_if_*`? | Conditional PUT/GET (If-None-Match `*`, If-Match, GET If-Match/If-None-Match) | P1 (newer tests; names vary) | added in recent s3-tests for conditional writes |
| `test_object_metadata*`? / `test_headers*`? | Metadata size limit (2KB), `x-amz-meta-*` case | P1 | verify actual names |
| `test_object_tagging*`, `test_bucket_tagging*`? | Tagging | P1 (`s3` profile), 501 `r2` | |
| `test_cors_preflight*`, `test_cors_*` | Put/Get/DeleteBucketCors + OPTIONS | **P0** | AllowedOrigin/Header wildcards, MaxAge, expose headers, disallowed → 403 |
| `test_multipart_upload*` (`test_multipart_upload`, `_small`?, `_multiple_sizes`, `_empty`, `_resend_part`, `_overwrite_existing_object`, `_size_too_small`, `_incorrect_etag`, `_old`?, …) | CreateMultipartUpload, UploadPart, Complete | **P0** | `size_too_small` → EntityTooSmall; `incorrect_etag` → InvalidPart |
| `test_multipart_copy*` (`_small`, `_using_sse`(out), `_too_small`, `_versioned`(out), …) | UploadPartCopy | P1 | skip SSE/versioned variants |
| `test_abort_multipart_upload*` | AbortMultipartUpload (+ NoSuchUpload 404) | **P0** | |
| `test_list_multipart_uploads*` (`_empty`, `_prefix`, `_delimiter`, `_max_uploads`, `_upload_id_marker`, `_key_marker`, `_encoding_type`?, …) | ListMultipartUploads | P1 | pagination markers, CommonPrefixes |
| `test_list_parts*` (`_empty`?, `_maxparts`, `_marker`, `_invalid_upload_id`?, `_truncated`?, …) | ListParts | **P0**/P1 | |
| `test_presigned*` / `test_signed*`? | Presigned URL GET/PUT (SigV4 query) | P1 (if present in suite; many presign tests are boto3-only local checks) | |
| Out of scope — expect failures / deselect | `test_bucket_acl*`, `test_object_acl*`, `test_bucket_policy*`, `test_bucket_versioning*`, `test_versioned_*`, `test_bucket_lifecycle*`, `test_bucket_website*`, `test_bucket_notification*`, `test_bucket_logging*`, `test_bucket_replication*`, `test_bucket_request_payment*`, `test_encryption*`/`*_sse*`, `test_object_lock*`, `test_bucket_ownership*`, `test_bucket_public_access*`, `test_bucket_analytics*`/`metrics`/`inventory`/`intelligent_tiering`, `test_iam*`, `test_tenant*`, `test_sts*` | — | ACL/user tests need `s3 alt` credentials; BloodFS single-credential profile will fail them |

Suggested first-pass selector (verify against the pinned test list):

```bash
S3TEST_CONF=./s3tests.conf pytest -v s3tests_boto3/functional/test_s3.py \
  -k "(bucket_listv2 or bucket_list_ or bucket_create or bucket_head or bucket_delete or bucket_location \
       or object_write or object_read or object_head or object_delete or multi_object or object_copy \
       or object_range or multipart or list_parts or cors) \
      and not (acl or policy or versioning or versioned or lifecycle or website or notification or logging \
       or replication or request_payment or sse or encryption or lock or ownership or public_access \
       or analytics or metrics or inventory or tiering or iam or tenant or sts)"
```

Note: AWS CLI v2.40.3/botocore's new default checksums (CRC64NVME) and `encoding-type=url` behavior apply to s3-tests' boto3 only if the tester's boto3 is equally new — pin the boto3/botocore version used for parity runs and record it (recommend testing with both a 2024-era botocore and the 2.40.3-era bundled one to cover header-vs-trailer checksum paths). `[UNVERIFIED]`

---

## 8. Top 25 emulator pitfalls (BloodFS checklist)

| # | Pitfall | Symptom | Fix / rule |
|---|---|---|---|
| 1 | **Addressing style**: only path-style or only virtual-hosted implemented; `Host` with port mishandled | SDK presigns/`aws s3` calls hit `bucket.localhost:9000` and 404/NoSuchBucket | Parse `Host` without port; if host is base domain → path-style (`/bucket/key`); if `*.<base-domain>` → virtual-hosted (bucket = leftmost label, key = path after `/`). Bucket-level ops on virtual host arrive as `/` or `/?list-type=2…` `[CAPTURE]` |
| 2 | **Router/framework normalizes paths** (Go `ServeMux`/`http.ServeFile`, Express, Flask `strict_slashes`, reverse proxies collapse `//`, resolve `.`/`..`, strip trailing `/`) | Keys `//a`, `./a`, `a/../b`, `dir/` land under wrong key; `%2F` double-decoded | Route on raw `RequestURI` path; disable path cleaning (`UseRawPath`, `UnescapePathValues=false` in Go, or custom router). Decode percent-escapes **once** per segment; never merge empty segments; keep leading/trailing `/` |
| 3 | **Canonical URI/query re-encoding** for SigV4 | `SignatureDoesNotMatch` for keys with spaces/Unicode/`+` or for `?prefix=a%20b` | Canonical URI = raw path exactly as sent (S3 rules: no normalization, no double-encode). Canonical query: sort encoded pairs, RFC3986 (`%20` not `+`), exclude `X-Amz-Signature`. `+` in path is literal plus |
| 4 | **Trusting a rewritten `Host`** (proxy, `X-Forwarded-Host`) | signatures fail when behind proxy or when client signed `localhost:9000` | Sign/verify against the `Host` header exactly as received (lowercased host + non-default port); document no Host rewriting |
| 5 | **XML namespace on `<Error>`** (copy-pasting the success `xmlns`) | botocore reports blank/odd errors, loses Code/Message; retries misclassified | Success XML: include `xmlns="http://s3.amazonaws.com/doc/2006-03-01/"`; error XML: bare `<Error>` with no `xmlns` `[CODE parsers.py:1449-1456]` |
| 6 | **Wrong XML element names / nesting** (`<Contents><Object>…` instead of repeated `<Contents>`, `<Buckets><Bucket>`, missing `CompleteMultipartUploadResult`/`InitiateMultipartUploadResult`/`CopyObjectResult` wrappers, `<Part>` vs `<CompletedPart>`) | SDK parses 0 keys/parts or throws KeyError on `UploadId`/`ETag` | Use exact member names: repeated `Contents`, `CommonPrefixes/Prefix`, `Buckets/Bucket`, `Part/PartNumber\|ETag\|…`, `Upload/UploadId\|Key\|Initiated\|Initiator\|Owner\|StorageClass`, `Deleted/Key`, `Error/Key\|Code\|Message`, `TagSet/Tag/Key\|Value`; roots `ListBucketResult`, `ListAllMyBucketsResult`, `LocationConstraint`, `VersioningConfiguration`, `CORSConfiguration`, `InitiateMultipartUploadResult`, `CompleteMultipartUploadResult`, `ListPartsResult`, `ListMultipartUploadsResult`, `CopyObjectResult`, `DeleteResult`, `Tagging` |
| 7 | **`Content-Length` vs `Transfer-Encoding` vs aws-chunked** | body truncated, object size wrong (includes chunk headers), 411 from server, or SDK hangs on 100-continue | `Content-Length` on `Content-Encoding: aws-chunked` = encoded length (CRT); `Transfer-Encoding: chunked` wraps aws-chunked (Python HTTPS). Decode inner chunking, use `x-amz-decoded-content-length` as expected object size; require CL or TE on PUT/POST (411 `MissingContentLength`) |
| 8 | **HEAD and 304 bodies / Content-Length** | `aws s3 cp` fails digesting body, or HEAD shows size 0 | HEAD: no body ever, but send `Content-Length` = object/range size and all GET headers; errors on HEAD: status + `x-amz-request-id`/`x-amz-id-2` only. 304: empty body, no Content-Length of body, include ETag/Last-Modified |
| 9 | **ETag quoting** | `InvalidPart` because XML ETag `"abc"` vs stored `abc`, or conditional If-Match fails | Always **return** ETag quoted (`"…"`) in headers and XML; **accept** quoted, unquoted, or `W/`-less values in `CompleteMultipartUpload` XML, `If-Match`, `If-None-Match`, `x-amz-copy-source-if-match` (CRT sends unquoted ETags in Complete XML `[CAPTURE]`) |
| 10 | **Date formats** | `Last-Modified`/`CreationDate` parse failures or wrong sort | Headers: IMF-fixdate `Thu, 01 Jan 2026 00:00:00 GMT` (never RFC3339 in headers). XML: ISO-8601 `2026-01-01T00:00:00.000Z` (milliseconds). `Expires` stored header is legacy format string |
| 11 | **200-with-`<Error>` and XML result bodies on Copy/Complete** | client reports 500 and retries forever, or sees missing ETag | `CopyObject`/`CompleteMultipartUpload` return 200 **with XML body**; validate fully before writing status; if forced late error, emit `<Error>` root (botocore maps 200+`<Error>` to 500 retry `[CODE]`). Never return empty 200 for these |
| 12 | **User metadata handling** | metadata lost, wrong case, `x-amz-meta-` echoed on unrelated requests, MetadataTooLarge not enforced | Store `x-amz-meta-*` with lowercased names, byte-exact values; return only on GET/HEAD (and copy COPY); enforce 2 KB sum → 400 `MetadataTooLarge`; on overwrite/PUT without metadata, reset (no merge); on Copy REPLACE, replace and reset absent content headers |
| 13 | **Presigned response-header overrides ignored or not signed** | browser downloads with wrong filename/content-type from presigned GET | Apply `response-content-disposition`, `response-content-type`, `response-cache-control`, `response-content-encoding`, `response-content-language`, `response-expires` query params on GET/HEAD; they are part of canonical query (signed); percent-decode once |
| 14 | **Fake/misplaced checksum response headers** | CRT/s3transfer downloads fail with `AWS_ERROR_S3_RESPONSE_CHECKSUM_MISMATCH` or botocore `Expected checksum … did not match` | Return stored `x-amz-checksum-<alg>` + `x-amz-checksum-type` on GET/HEAD only when `x-amz-checksum-mode: ENABLED`; exact base64 (CRC32/CRC32C 4 bytes, CRC64NVME 8 bytes, SHA1 20, SHA256 32, SHA512 64, XXHASH64 8, XXHASH3 8, XXHASH128 16); composite values append `-<N>`; omit on 206 and when unsure |
| 15 | **Broken aws-chunked parser** | object stores `"38\r\nhello…"` or trailer checksum ignored | Parse inner chunks: `<hex>[;ext]\r\n<data>\r\n` … `0\r\n<trailer-name>:<value>\r\n\r\n`; handle `Content-Encoding: gzip,aws-chunked`; verify decoded length and trailer checksum; ignore `;chunk-signature=` if accepting signed chunks |
| 16 | **Requiring payload SHA-256 for all requests** | SDK uploads fail with 400 `XAmzContentSHA256Mismatch` or signature mismatch on `UNSIGNED-PAYLOAD` | Accept `UNSIGNED-PAYLOAD`, `STREAMING-UNSIGNED-PAYLOAD-TRAILER`, and hex digests; canonical request uses the literal header value; only verify hex when you can hash decoded payload |
| 17 | **`Expect: 100-continue` mishandled** | Python `aws s3api put-object` stalls or gets 400 before body | Send `HTTP/1.1 100 Continue` before reading body (automatic in Go/BaseHTTPRequestHandler); if rejecting early (auth failure), respond final status with `Connection: close` and don't wait for the body |
| 18 | **DeleteObjects quirks** | `MissingContentMD5`/400 from your server or lost deletions/quiet errors | Require checksum (`Content-MD5` or `x-amz-checksum-*`; SDK sends CRC64NVME header); accept XML-escaped `\r`/`\n` (`&#xD;`/`&#xA;`) and `&amp;` keys; cap 1000 keys; report per-key `Deleted` (unless `Quiet=true`) and `Error` inside 200; unknown keys count as deleted; preserve request order; malformed XML → 400 `MalformedXML` |
| 19 | **DeleteBucket emptiness / idempotent delete wrong** | bucket deleted with data inside, or 404 on deleting missing key | `DeleteObject` always 204 if bucket exists (and absent key), 404 only if bucket missing; `DeleteBucket` → 409 `BucketNotEmpty` if any key exists (zero-byte, `dir/` markers) or any in-progress MPU; 204 on empty |
| 20 | **Multipart validation missing or too strict** | `aws s3 cp` of >8 MiB fails, or EntityTooSmall/InvalidPart not detected | Parts 1..10000; ≥5 MiB for all but last (at Complete → 400 `EntityTooSmall`); ETag match per part (`InvalidPart`), strictly increasing part numbers (`InvalidPartOrder`); unknown uploadId → 404 `NoSuchUpload`; accept both top-level checksum headers and per-part `<Checksum…>`; `x-amz-mp-object-size` mismatch → 400 `InvalidRequest`; ETag `"md5-of-md5s-N"` |
| 21 | **Range responses wrong headers/status** | video players/downloaders corrupt data or loop | 206 with `Content-Range: bytes first-last/size`, `Content-Length` = range length, `Accept-Ranges: bytes`; clamp end; first ≥ size / `-0` → 416 `InvalidRange` + `Content-Range: bytes */size`; no checksum headers on 206; multiple ranges → 200 full object (recommended) |
| 22 | **Conditional status confusion (304 vs 412 vs 404)** | caches re-download or clients overwrite | GET/HEAD: If-Match fail → 412; If-Unmodified-Since fail → 412; If-None-Match match → 304; If-Modified-Since not modified → 304; If-Match beats If-Unmodified-Since, If-None-Match beats If-Modified-Since; missing object → 404. PUT: `If-None-Match: *` exists → 412; `If-Match` mismatch → 412; concurrent conflict → 409 `ConditionalRequestConflict` |
| 23 | **No clock-skew/presign expiry policy** | presigned URLs never expire or always fail; tests flaky across timezones | Compare UTC `X-Amz-Date`/`Date` against server clock with ±15 min window → 403 `RequestTimeTooSkewed`; presigned expiry from `X-Amz-Date` + `X-Amz-Expires` (≤604800) → 403 `AccessDenied` when expired; make window injectable for tests |
| 24 | **Missing request IDs / wrong error status pairing** | hard to debug; SDK retry/classification wrong | Every response: `x-amz-request-id` + `x-amz-id-2`; error XML includes `<RequestId>`/`<HostId>`/`<Resource>`; use exact statuses (404 NoSuchBucket/NoSuchKey/NoSuchUpload, 409 BucketNotEmpty/BucketAlreadyOwnedByYou/BucketAlreadyExists, 400 InvalidBucketName/InvalidArgument/InvalidPart/InvalidPartOrder/EntityTooSmall/MalformedXML, 412 PreconditionFailed, 416 InvalidRange, 405 MethodNotAllowed, 501 NotImplemented, 500 InternalError, 503 SlowDown); `Location` header on CreateBucket (200) |
| 25 | **ListObjectsV2 pagination/counting bugs** | SDK paginators loop forever or skip keys | `max-keys` default/clamp 1000; `KeyCount` = `len(Contents)+len(CommonPrefixes)`; each rolled-up CommonPrefix counts as 1 toward max-keys and is never in Contents; `IsTruncated` + `NextContinuationToken` only when more remain; opaque token should encode delimiter/prefix state and be validated (400 `InvalidArgument` when garbage); `start-after` ignored when token present; `fetch-owner` default false; always honor/echo `encoding-type=url`; V1 `NextMarker` only when delimiter given, else clients use last key |

Honorable mentions (test them too): `CreateBucket` must return **200** (not 201) with `Location`; `CreateMultipartUpload` returns 200 with `InitiateMultipartUploadResult` root; `ListBuckets` on a virtual host is not a thing; `ListObjects` v1 must still work in `s3` profile; `x-amz-version-id` should be omitted (not `"null"`) on unversioned buckets; `Content-Type` default `binary/octet-stream`; `HEAD` bucket on missing bucket = 404 no body; OPTIONS without `Origin`/`Access-Control-Request-Method` = 400 not 403.

---

## 9. Open items to verify when online (priority order)

| # | Question | URL |
|---|---|---|
| 1 | R2 accepted checksum algorithms incl. CRC64NVME; header vs trailer support | https://developers.cloudflare.com/r2/api/s3/api/ , https://developers.cloudflare.com/r2/api/s3/extensions/ |
| 2 | R2 error status/code for unsupported features & operations (501 vs 400) | https://developers.cloudflare.com/r2/api/s3/api/ |
| 3 | R2 ListObjects v1, conditional PUT, tagging, lifecycle, GetObjectAttributes, checksums on GET | https://developers.cloudflare.com/r2/api/s3/api/ |
| 4 | R2 limits (part size, max object, single PUT, presigned expiry max, CORS rules) | https://developers.cloudflare.com/r2/platform/limits/ , https://developers.cloudflare.com/r2/api/s3/presigned-urls/ |
| 5 | R2 `CreateBucket` LocationConstraint/region aliasing & `GetBucketLocation` output | https://developers.cloudflare.com/r2/api/s3/api/ |
| 6 | S3 error statuses/codes not in model's 87-code list (NoSuchCORSConfiguration, ConditionalRequestConflict, AuthorizationQueryParametersError, XAmzContentSHA256Mismatch, flexible-checksum mismatch code) | https://docs.aws.amazon.com/AmazonS3/latest/API/ErrorResponses.html |
| 7 | S3 conditional-write matrix (If-Match on missing key 404 vs 412; If-None-Match on PUT/Complete; copy-source condition statuses; same-key copy without REPLACE) | https://docs.aws.amazon.com/AmazonS3/latest/userguide/conditional-requests.html , https://docs.aws.amazon.com/AmazonS3/latest/API/API_CopyObject.html |
| 8 | S3 checksum semantics for multipart (FULL_OBJECT defaults per algorithm, composite `-N`, GET with `x-amz-checksum-mode` only, Range + checksum) | https://docs.aws.amazon.com/AmazonS3/latest/userguide/checking-object-integrity.html |
| 9 | S3 limits (multipart 5 MiB, 10,000 parts, 5 TiB, 5 GiB copy/PUT, metadata 2 KB, 1000 DeleteObjects keys, 100 CORS rules, 10 tags) | https://docs.aws.amazon.com/AmazonS3/latest/userguide/qfacts.html , https://docs.aws.amazon.com/AmazonS3/latest/userguide/UsingMetadata.html |
| 10 | CORS preflight failure code/message, headers on actual responses, wildcard/credentials rules | https://docs.aws.amazon.com/AmazonS3/latest/userguide/ManageCorsUsing.html , https://docs.aws.amazon.com/AmazonS3/latest/API/API_PutBucketCors.html |
| 11 | Multi-range GET behavior (expected 200 full object), suffix range edge cases, 416 `Content-Range` header | https://docs.aws.amazon.com/AmazonS3/latest/API/API_GetObject.html |
| 12 | `DeleteBucket` with in-progress multipart uploads → BucketNotEmpty? | https://docs.aws.amazon.com/AmazonS3/latest/API/API_DeleteBucket.html |
| 13 | Signed chunk streaming formats (`STREAMING-AWS4-HMAC-SHA256-PAYLOAD[-TRAILER]`, trailer signature) | https://docs.aws.amazon.com/AmazonS3/latest/API/sigv4-streaming.html , https://docs.aws.amazon.com/AmazonS3/latest/API/sigv4-streaming-trailers.html |
| 14 | SigV4 official test vectors & S3 doc signature examples | https://github.com/aws/aws-sig-v4-test-suite , https://docs.aws.amazon.com/AmazonS3/latest/API/sig-v4-header-based-auth.html , https://docs.aws.amazon.com/AmazonS3/latest/API/sigv4-query-string-auth.html |
| 15 | ceph/s3-tests layout, config keys, exact test names & marks | https://github.com/ceph/s3-tests , https://github.com/ceph/s3-tests/blob/master/s3tests.conf.SAMPLE |

### Recommended parity test matrix (for the team's test plan)

* **Tier 0 (protocol plumbing)**: SigV4 header auth V1/V2/V3/V4 vectors; bad signature/invalid key/skew/expired presign; path-style & virtual-hosted (`*.localhost`) for GET/PUT/HEAD/List; raw keys (`//`, leading `/`, `./`, `../`, trailing `/`, space, `+`, Unicode, `%`); HeadBucket/CreateBucket/DeleteBucket; GET/HEAD 404/304/412/416.
* **Tier 1 (CLI round-trips, both HTTP and HTTPS, Python path and CRT path)**: `aws s3 cp` small file up/down; 9 MiB multipart up/down; `aws s3 sync`; `aws s3 ls` with prefixes/delimiters and >1000 keys; `aws s3 rm --recursive`; `aws s3api put-object --checksum-algorithm {CRC32,CRC32C,CRC64NVME,SHA1,SHA256,SHA512}` with body file and stdin; `get-object` with good/bad/composite checksum responses; `delete-objects --quiet`; `copy-object` (metadata COPY/REPLACE, same-key REPLACE, encoded copy-source); `upload-part-copy`.
* **Tier 2 (semantics)**: multipart error cases (EntityTooSmall, InvalidPart, InvalidPartOrder, empty complete, re-upload part, abort, complete-twice); ListObjectsV2 (delimiter/prefix/max-keys=0/1/1000/2000, KeyCount, start-after vs token, fetch-owner, encoding-type on weird keys); ListObjects v1 marker/NextMarker; ListMultipartUploads/ListParts pagination; tag round-trips; CORS matrix (origins/methods/headers/wildcards/MaxAge/ExposeHeaders/403); conditional matrix.
* **Tier 3 (profiles/deltas)**: same tests run against `s3` and `r2` profiles for region `auto`, GetBucketLocation, unsupported ops → 501, ListObjects v1, checksum set, presign limits.
* **Tier 4 (s3-tests scoped subset)** per §7 selector, with pinned boto3/botocore versions (old + 2.40.3-era).

Artifacts produced by this research (all inside the research directory): `_scripts/capture_server.py` (loopback capture server), `_scripts/sigv4_vectors.py` (standalone SigV4 + vectors), `_scripts/cap/*.jsonl` (raw captured requests), `_scripts/ops_dump.txt` / `ops_dump` helpers (model extraction).
