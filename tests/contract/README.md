# BloodFS S3/R2 contract test suite

Black-box release gate for the "nothing breaks between BloodFS versions" promise. It starts (or
reuses) a BloodFS server and drives it exclusively over HTTP on the S3/R2 port using the AWS CLI
v2, raw SigV4 requests, and `curl` — no internal APIs, no source access, no boto3, no `jq`.

The same suite is the executable companion to `06-build-decisions.md` / the S3-R2 parity research:
every assertion checks a documented status code, error `Code`, XML shape, header, or byte-level
result, with message text treated as informational only.

## Requirements

- macOS or Linux with bash 3.2+ (also works with bash 4/5)
- `python3` (stdlib only; used for SigV4 raw requests, XML/JSON parsing, checksums)
- `curl`
- AWS CLI v2 — tested with **2.40.3** (`/opt/homebrew/bin/aws` on macOS; auto-detected via `PATH`,
  fallback `/opt/homebrew/bin/aws`, or set `AWS_BIN`)
- `docker` only when testing an image (`BLOODFS_IMAGE`)
- `openssl` not required; `jq` not required

## Quick start

```bash
# 1. Against a built binary (starts fresh servers on free loopback ports)
BLOODFS_BIN=./bloodfs tests/contract/run.sh

# 2. Against a Docker image
BLOODFS_IMAGE=ghcr.io/lohitcode/bloodfs:dev tests/contract/run.sh

# 3. Against an already-running server (no restart, persistence tests skipped)
KEEP=1 BLOODFS_ENDPOINT=http://127.0.0.1:9000 PROFILE=s3 tests/contract/run.sh

# Useful variants
PROFILE=r2  BLOODFS_BIN=./bloodfs tests/contract/run.sh       # one profile only
FILTER=multipart BLOODFS_BIN=./bloodfs tests/contract/run.sh  # substring filter on test id
FILTER=r2/cors   BLOODFS_BIN=./bloodfs tests/contract/run.sh  # profile-scoped filter
TIMING=1 VERBOSE=1 KEEP_TMP=1 BLOODFS_BIN=./bloodfs tests/contract/run.sh
```

Output is one normalized line per test plus a summary:

```
PASS s3/invariants.health_paths_are_s3
FAIL s3/checksums.delete_objects_requires_checksum: DeleteObjects without checksum: expected HTTP 400, got 200 ...
SKIP s3/persistence.format_json_v1: persistence disabled (PERSISTENCE=0)

---- summary ----
profile=both  passed=227  failed=0  skipped=0  total=227  duration=99s
results: /Users/.../tests/contract/out/results.json
```

Exit codes: `0` all passed (skips allowed), `1` at least one test failed or a server failed to
start, `2` configuration/usage error (or `FILTER` matched nothing).

Runtime: ~100 s for both profiles on an Apple Silicon laptop (profiles run concurrently by
default), ~200 s with `PARALLEL=0`. The 9 MiB and 5 MiB uploads are the slowest single tests.

### What `run.sh` does

1. Generates shared random fixtures (5 MiB, 1 MiB, 9 MiB) once per run in a temp dir.
2. Creates unique bucket names per run (`bfs-<runid>-<label>-<random>`) so runs never collide,
   including against a reused `KEEP=1` server.
3. Per profile (s3 and r2 in parallel by default, each with its own server on its own free port):
   - starts a **memory-mode** server (`BLOODFS_DATA_DIR=memory`, `BLOODFS_ACCESS_KEY=test`,
     `BLOODFS_SECRET_KEY=testsecret`, `BLOODFS_PROFILE=<profile>`, `127.0.0.1:<port>`) and runs
     the functional groups;
   - runs the persistence group against a **disk-mode** server: start with temp data dir → write
     data → stop → start again on the same data dir/port → verify data survived;
   - stops every server it started (also on `INT`/`TERM`).
4. Writes `results.json` to `OUT_DIR` and exits non-zero on any failure.

When `KEEP=1`, the suite never starts/stops servers; persistence tests are recorded as `skip`.
With `KEEP=1` and `PROFILE=both`, only `KEEP_PROFILE` (default `s3`, or `BLOODFS_PROFILE`) is run.

## Environment variables

| Variable | Default | Meaning |
|---|---|---|
| `BLOODFS_BIN` | — | Path to the BloodFS binary under test. Preferred source when set. |
| `BLOODFS_IMAGE` | — | Docker image under test (e.g. `bloodfs:test`). Container is started with `serve --no-ui` and mapped to `127.0.0.1:<free port>:9000`. |
| `SERVER_MODE` | `auto` | `auto` (bin if `BLOODFS_BIN`, else docker), `bin`, `docker`. |
| `PROFILE` | `both` | `s3`, `r2`, or `both`. |
| `FILTER` | — | Only run tests whose full id contains this substring (e.g. `s3/listing`, `multipart`, `r2/profiles`). |
| `PARALLEL` | `1` | When `PROFILE=both`, run both profiles concurrently (`1`) or sequentially (`0`). |
| `KEEP` | `0` | `1` reuses a running server at `BLOODFS_ENDPOINT`; never kills it. |
| `BLOODFS_ENDPOINT` | `http://127.0.0.1:9000` | Endpoint used with `KEEP=1`. |
| `KEEP_PROFILE` | `s3` (or `BLOODFS_PROFILE`) | Profile of the kept server when `KEEP=1` and `PROFILE=both`. |
| `PERSISTENCE` | `auto` (`1` unless `KEEP=1`) | Run disk-mode `persistence.*` tests (`1`) or record them as `skip` (`0`). |
| `OUT_DIR` | `tests/contract/out` | Directory for `results.json`. |
| `TIMING` | `0` | `1` prints `TIME <s>s <id>` per test. |
| `VERBOSE` | `0` | `1` prints the captured output of failing tests. |
| `KEEP_TMP` | `0` | `1` keeps the run temp dir (server logs, per-test work dirs) and prints its path. |
| `AWS_BIN` | auto | Path to the AWS CLI v2 binary. |
| `BLOODFS_CONTRACT_ACCESS_KEY` / `BLOODFS_CONTRACT_SECRET_KEY` | `test` / `testsecret` | Credentials passed to the spawned server and clients. |

## `results.json`

```json
{
  "profile": "both",
  "schema": "bloodfs.contract-tests/v1",
  "endpoint": "managed:127.0.0.1",
  "generated_at": "2026-12-27T18:30:00Z",
  "duration_seconds": 99.0,
  "tests": [
    {
      "id": "s3/invariants.error_xml_shape",
      "profile": "s3",
      "group": "invariants",
      "name": "error_xml_shape",
      "status": "pass",
      "detail": ""
    }
  ],
  "summary": { "total": 227, "passed": 227, "failed": 0, "skipped": 0 }
}
```

- `status` is `pass`, `fail`, or `skip`; `detail` is the failure reason (empty otherwise).
- Test ids are always `<profile>/<group>.<name>`.

## Layout

```
tests/contract/
├── run.sh                    # entrypoint: server lifecycle, discovery, runner, results.json
├── lib.sh                    # bash helpers: aws wrappers, raw HTTP, assertions, check, new_bucket
├── lib/
│   ├── raw.py                # raw HTTP client with SigV4 header/presign signing (no path normalization)
│   ├── tool.py               # XML/JSON/header/checksum/date/presign helpers (stdlib only)
│   └── report.py             # raw results log -> results.json
├── tests/
│   ├── invariants.sh         # port 9000 is S3-only, XML errors, request IDs, Date, empty HEAD errors
│   ├── auth.sh               # SigV4 header/presigned auth, skew, expiry, tamper, legacy rejection
│   ├── buckets.sh            # List/Create/Head/DeleteBucket, GetBucketLocation
│   ├── objects.sh            # Put/Get/Head/DeleteObject, metadata, key edge cases, limits
│   ├── sdk.sh                # AWS CLI v2.40.3 CRT + pure-Python paths (cp/ls/sync/rm, checksums)
│   ├── checksums.sh          # SHA256/CRC32/CRC32C/CRC64NVME, Content-MD5, BadDigest, DeleteObjects checksum
│   ├── listing.sh            # ListObjectsV2 + ListObjects v1 semantics
│   ├── range_conditionals.sh # Range 206/416, conditional GET/HEAD/PUT/DELETE
│   ├── copy_delete.sh        # CopyObject + DeleteObjects
│   ├── multipart.sh          # Create/UploadPart/ListParts/Complete/Abort/ListMultipartUploads + errors
│   ├── cors.sh               # Put/Get/DeleteBucketCors, OPTIONS preflight, actual-request CORS headers
│   ├── profiles.sh           # s3 vs r2 policy differences
│   └── persistence.sh        # format.json, restart survival, memory mode leaves no data dir
├── out/                      # results.json (gitignored)
└── README.md
```

## Test count

- 113 test functions are defined. 108 run on both profiles, 3 only on `s3`, 2 only on `r2`.
- Persistence adds 3 tests per profile (`format_json_v1`, `restart_preserves_data`,
  `memory_leaves_no_data_dir`), orchestrated by `run.sh`.
- Totals per invocation: **s3 = 114**, **r2 = 113**, **both = 227**.

## Coverage map (test id ↔ operation)

`[both]` = runs on both profiles; `[s3]` / `[r2]` = profile-scoped by function-name prefix
(`test_profiles__s3_*` / `test_profiles__r2_*`).

### invariants (no proprietary endpoints, error envelope)

| Test id | Operation / probe | Asserts |
|---|---|---|
| `invariants.health_paths_are_s3` | `GET /_health`, `/healthz`, `/minio/health/live`, `/metrics`, `/_ui` (anonymous + signed) | Never 200/HTML/JSON/health payload; 400/403/404 with S3 `<Error>` XML. |
| `invariants.response_headers_on_errors` | 403 anonymous GET, 404 signed GET | `x-amz-request-id` and `x-amz-id-2` are 16 hex, `Date` is IMF-fixdate, ids differ per request. |
| `invariants.error_xml_shape` | GetObject missing key (404), ListBuckets anonymous (403) | Bare `<Error>` root (no `xmlns`), `Code`, non-empty `Message`, `Resource` names path, XML `RequestId` equals header, `Content-Type` XML. |
| `invariants.head_error_empty_body` | HeadObject/HeadBucket missing | 404 with zero-byte body and request-id/Date headers. |
| `invariants.success_xml_namespace` | ListBuckets, GetBucketLocation | Root names + `xmlns="http://s3.amazonaws.com/doc/2006-03-01/"`, XML declaration. |
| `invariants.unsupported_method_405_xml` | `PATCH /bucket`, anonymous form POST | 405 `MethodNotAllowed`; form POST is an XML error (403/400/405/501), never HTML. |

### auth (SigV4 header + presigned query auth)

| Test id | Operation | Asserts |
|---|---|---|
| `auth.no_auth_403` | Anonymous ListBuckets/ListObjects/PutObject/GetObject | 403 `AccessDenied`, no `WWW-Authenticate`, rejected PUT creates nothing. |
| `auth.wrong_secret_403` | Raw signed + AWS CLI with wrong secret | 403 `SignatureDoesNotMatch`. |
| `auth.wrong_access_key_403` | Raw signed + AWS CLI with wrong key id | 403 `InvalidAccessKeyId`. |
| `auth.correct_creds_ok` | AWS CLI `list-buckets`, raw signed ListBuckets | 200, Owner/Buckets present. |
| `auth.unsigned_payload_accepted` | PutObject with `UNSIGNED-PAYLOAD` and literal SHA-256 payload hash | Both accepted, ETag/body roundtrip. |
| `auth.presigned_get_ok` | `aws s3 presign` + `curl` GET | URL has algorithm/credential/signature; GET 200 with body. |
| `auth.presigned_tampered_403` | Presigned GET with flipped signature / changed path | 403 `SignatureDoesNotMatch`. |
| `auth.presigned_expired_403` | Presigned GET `--expires-in 1`, sleep 2 | 403; `AccessDenied` on s3, `ExpiredRequest` on r2 (XML error). |
| `auth.presigned_put_ok` | Presigned PUT (raw signer) + signed GET | 200, ETag, body roundtrip. |
| `auth.presigned_expires_over_max_400` | Presigned with `X-Amz-Expires` 604801 and 0 | 400 `AuthorizationQueryParametersError`. |
| `auth.clock_skew_rejected` | Header-signed request ±30 min | 403 `RequestTimeTooSkewed`. |
| `auth.legacy_and_malformed_auth_rejected` | SigV2 `Authorization: AWS ...`, `Bearer ...` | 400 `InvalidRequest`; 400 `AuthorizationHeaderMalformed`. |

### buckets

| Test id | Operation | Asserts |
|---|---|---|
| `buckets.list_shape_owner` | ListBuckets raw + CLI | Root/`xmlns`, non-empty Owner ID/DisplayName, new bucket listed, `CreationDate` ISO-8601 with millis. |
| `buckets.create_200_location` | CreateBucket (raw; r2 sends `LocationConstraint=auto`) | 200 (not 201), `Location: /<bucket>`, empty body. |
| `buckets.create_cli` | `create-bucket` (s3 plain; r2 `--create-bucket-configuration LocationConstraint=auto`), `head-bucket`, `get-bucket-location` | CLI succeeds, Location `/bucket`, location value (`None` on s3, `auto` on r2). |
| `buckets.create_duplicate_409` | CreateBucket twice (raw + CLI) | 409 `BucketAlreadyOwnedByYou`. |
| `buckets.create_invalid_name_400` | CreateBucket names: too short, uppercase, bad hyphen, double dot, IPv4, underscore, 64 chars | 400 `InvalidBucketName` bare XML. |
| `buckets.head_200` | HeadBucket existing (raw + CLI) | 200, empty body, `x-amz-bucket-region` equals profile region. |
| `buckets.head_missing_404` | HeadBucket missing | 404 empty body + request-id; CLI fails. |
| `buckets.get_location` | GetBucketLocation existing + missing | s3: empty `LocationConstraint`; r2: `auto`; missing bucket 404 `NoSuchBucket`. |
| `buckets.delete_non_empty_409` | DeleteBucket with object, with in-progress MPU, then after cleanup | 409 `BucketNotEmpty`; succeeds (204) once object deleted and upload aborted. |
| `buckets.delete_empty_204` | DeleteObject + DeleteBucket | 204 with empty body and no `Content-Length`; bucket gone; CLI delete again → `NoSuchBucket`. |
| `buckets.delete_missing_404` | DeleteBucket missing | 404 `NoSuchBucket`. |

### objects

| Test id | Operation | Asserts |
|---|---|---|
| `objects.put_get_small_text` | PutObject/GetObject text with Content-Type + `x-amz-meta-*` | ETag = quoted MD5, Content-Length/Type, Last-Modified IMF-fixdate, Accept-Ranges, metadata, no `x-amz-version-id`. |
| `objects.put_get_binary_1mib` | CLI `put-object`/`get-object` 1 MiB random | ETag quoted MD5, HEAD size/ETag, download sha256 matches. |
| `objects.zero_byte` | PutObject empty | ETag `"d41d8cd98f00b204e9800998ecf8427e"`, size 0. |
| `objects.system_metadata_roundtrip` | Put/Get/Head with Cache-Control, Content-Disposition, Content-Encoding, Content-Language, Expires | All five plus Content-Type echoed on GET and HEAD. |
| `objects.head_matches_empty_body` | HeadObject | 200, empty body, Content-Length/ETag/Type/metadata/Last-Modified/Accept-Ranges. |
| `objects.overwrite_replaces_data_and_metadata` | Two PutObjects to same key | New body/ETag/Content-Type/metadata, old metadata cleared. |
| `objects.delete_204_idempotent` | DeleteObject existing, missing, twice | 204 empty body each time; subsequent GET 404 `NoSuchKey`, HEAD 404 empty. |
| `objects.get_missing_key_404` | GetObject/HeadObject missing key (raw + CLI) | 404 `NoSuchKey` (CLI decodes it), Resource names key, HEAD empty. |
| `objects.missing_bucket_404` | Get/Put/DeleteObject and ListObjectsV2 on missing bucket | 404 `NoSuchBucket`. |
| `objects.special_keys` | Keys with spaces, Unicode, `a/b/c`, `a+b`, `a//b`, `a/b`, `dir/`, punctuation | Put/Get roundtrip byte-exact; literal `+` path resolves to `a+b`; `a//b` ≠ `a/b`; `dir/` preserved. |
| `objects.leading_slash_key_distinct` | Keys `/leading` vs `leading` | Distinct objects; no path normalization. |
| `objects.dot_segments_preserved` | Keys `a/./b`, `a/../b`, `a/b` | Distinct objects; no dot-segment normalization. |
| `objects.key_length_limits` | 1024-byte key and 1025-byte key | 1024 OK; 1025 → 400 `KeyTooLongError`. |
| `objects.metadata_limit` | Large `x-amz-meta-*` values | s3: 2100 B → 400 `MetadataTooLarge`; r2: 2100 B accepted, 8200 B → 400 `MetadataTooLarge`. |
| `objects.content_type_default` | PutObject without Content-Type | Default is `binary/octet-stream` or `application/octet-stream`. |

### sdk (modern AWS CLI v2.40.3 paths)

| Test id | Operation | Asserts |
|---|---|---|
| `sdk.crt_cp_small_roundtrip` | `aws s3 cp` 1 KiB up/down (CRT `aws-chunked` + CRC64NVME trailer) | Size 1024 decoded, ETag MD5 of decoded bytes, trailer checksum recorded (HEAD with ChecksumMode), download sha256 matches. |
| `sdk.crt_cp_multipart_9mib` | `aws s3 cp` 9 MiB up/down (8 MiB + 1 MiB parts, conditional complete, checksum-mode downloads) | Multipart ETag `-2`, size 9437184, `x-amz-mp-parts-count: 2`, `head-object --checksum-mode ENABLED` returns full-object CRC64NVME + `FULL_OBJECT`, download sha256 matches. |
| `sdk.cli_ls` | `aws s3 ls` root, prefix, `--recursive`, nested prefix | Expected files and `PRE` entries listed. |
| `sdk.cli_sync` | `aws s3 sync` directory up and down | Three files (incl. nested) listed and downloaded byte-identically. |
| `sdk.cli_rm` | `aws s3 rm` single key + `--recursive` prefix | Keys deleted, unrelated key remains. |
| `sdk.s3api_put_get_checksum_enabled` | `put-object` (file body, Expect: 100-continue, header checksum), `get-object --checksum-mode ENABLED`, `head-object --checksum-mode ENABLED` | ETag, CRC64NVME checksum returned/validated, body sha256, ContentType, Metadata, ContentLength. |
| `sdk.cp_stdin` | `aws s3 cp - s3://…` stdin stream | Object created with exact bytes and MD5 ETag. |

### checksums

| Test id | Operation | Asserts |
|---|---|---|
| `checksums.put_sha256`, `put_crc32`, `put_crc32c`, `put_crc64nvme` | `put-object --checksum-algorithm <ALG>` + raw HEAD + `get-object --checksum-mode ENABLED` | Returned checksum equals independently computed value, ETag = quoted MD5, HEAD returns `x-amz-checksum-<alg>` + `x-amz-checksum-type: FULL_OBJECT`, CLI GET validates checksum. |
| `checksums.wrong_content_md5_bad_digest` | PutObject with wrong / correct `Content-MD5` | 400 `BadDigest` (nothing stored); correct accepted with MD5 ETag. |
| `checksums.malformed_content_md5_invalid_digest` | Non-base64 and wrong-length `Content-MD5` | 400 `InvalidDigest`. |
| `checksums.wrong_checksum_header_bad_digest` | Wrong `x-amz-checksum-crc32` / `-sha256`, wrong CRC32 with sdk algorithm, mismatched sdk/header algorithm | 400 `BadDigest` (×3); 400 `InvalidRequest` for mismatched pair; nothing stored. |
| `checksums.delete_objects_requires_checksum` | `POST ?delete` without checksum/MD5, then with CRC32 | 400 (`InvalidRequest`/`MissingContentMD5`/`InvalidDigest`); checksummed request 200 and deletes. |
| `checksums.checksum_mode_gating` | GET/HEAD with and without `x-amz-checksum-mode: ENABLED`; ranged GET with mode | Checksum headers only when enabled and not on 206. |

### listing

| Test id | Operation | Asserts |
|---|---|---|
| `listing.v2_basic_shape` | ListObjectsV2 raw + CLI `--no-paginate` | Root/`xmlns`, Name, Prefix, KeyCount, MaxKeys=1000, IsTruncated=false, no NextContinuationToken, Contents sorted, ETag/Size/LastModified/StorageClass, Owner omitted. |
| `listing.v2_prefix` | `prefix=dir1/`, CLI `--prefix dir2/` | Prefix echoed, KeyCount and keys filtered. |
| `listing.v2_delimiter` | `delimiter=/` and `prefix=dir1/&delimiter=/` | Rolled-up `CommonPrefixes` deduped/ordered, never also in Contents, KeyCount = Contents + CommonPrefixes. |
| `listing.v2_pagination` | `max-keys=3` + `continuation-token` loop | 4 pages, max 3 entries each, KeyCount = Contents, token echoed, NextContinuationToken only when truncated, no duplicates/misses vs sorted seed. |
| `listing.v2_start_after` | `start-after=dir1/b.txt` | StartAfter echoed, strictly greater keys, first = `dir1/c.txt`. |
| `listing.v2_max_keys_zero` | `max-keys=0` | KeyCount 0, MaxKeys 0, no Contents/CommonPrefixes, IsTruncated false, no token. |
| `listing.v2_fetch_owner` | `fetch-owner=true` vs absent | Owner ID/DisplayName per Contents only when requested. |
| `listing.v2_encoding_url` | Space/Unicode/`+` keys with `encoding-type=url`, encoded prefix/delimiter, CLI auto-decode | Keys/Prefix/CommonPrefixes percent-encoded in raw XML, decode to originals, CLI returns original keys. |
| `listing.v1_marker_delimiter` | ListObjects v1 raw + CLI (`--marker`, `--delimiter`, `--prefix`), pagination with/without delimiter | Root/`xmlns`, Name/Marker/MaxKeys/IsTruncated, Owner always present, marker exclusive, NextMarker drives delimiter pages, no dupes/misses. |

### range (Range GET/HEAD + conditional requests)

| Test id | Operation | Asserts |
|---|---|---|
| `range.get_basic_forms` | `Range: bytes=0-4`, `5-`, `-3`, `20-100`, `-1000`; HEAD Range | 206, bodies, `Content-Range`, `Content-Length`, `Accept-Ranges`, ETag; HEAD 206 empty body. |
| `range.invalid_range_416` | `bytes=100-`, `-0`, `10-5`, range on zero-byte object, HEAD invalid | 416 `InvalidRange` + `Content-Range: bytes */<size>`; HEAD 416 empty body. |
| `range.multi_range_returns_full` | `bytes=0-1,4-5`, `items=0-3` | 200 full object, 26 bytes, no Content-Range. |
| `range.get_if_match` | GET/HEAD `If-Match` match, mismatch, `*`; If-Match vs stale If-Unmodified-Since | 200 / 412 `PreconditionFailed` (HEAD empty); If-Match wins. |
| `range.get_if_none_match_304` | GET/HEAD `If-None-Match` match, `*`, non-match; vs future If-Modified-Since | 304 empty with ETag; non-match 200; If-None-Match wins. |
| `range.get_date_conditionals` | `If-Modified-Since` equal/past, `If-Unmodified-Since` equal/future/past (GET + HEAD) | 304 / 200 / 200 / 412; HEAD 304/412 empty. |
| `range.put_if_none_match_star` | `put-object --if-none-match '*'` twice (CLI), raw PUT `If-None-Match: *` existing/missing | First 200, second 412 `PreconditionFailed`, object unchanged; raw existing 412, new key 200. |
| `range.put_if_match` | Raw PUT `If-Match` current/stale/`*`, missing key | 200 with new ETag; 412 leaves object intact; missing key 412 and nothing created. |
| `range.delete_if_match` | DELETE `If-Match` mismatch / match | 412 preserves object; 204 deletes. |

### copy

| Test id | Operation | Asserts |
|---|---|---|
| `copy.same_bucket_copy_default` | CopyObject same bucket, default COPY | 200 `CopyObjectResult` XML (`xmlns`, ETag, LastModified), dest body/ETag/Content-Type/Cache-Control/metadata copied. |
| `copy.cross_bucket_replace_metadata` | CopyObject cross bucket `REPLACE`, CLI copy default COPY | REPLACE sets new Content-Type/Cache-Control/metadata, drops old metadata; CLI COPY preserves source metadata. |
| `copy.copy_source_if_match_412` | `x-amz-copy-source-if-match` mismatch/match | 412 `PreconditionFailed` and no dest; match 200. |
| `copy.missing_dest_bucket_404` | Copy to missing bucket | 404 `NoSuchBucket`. |
| `copy.missing_source_404` | Copy from missing key | 404 `NoSuchKey`. |
| `copy.self_copy_without_replace_400` | Self-copy without directive; with `REPLACE` | 400 `InvalidRequest`; REPLACE updates metadata/Content-Type, keeps data/ETag. |
| `copy.encoded_copy_source` | Copy of `dir/hello world-ü.txt` via CLI and percent-encoded raw header | 200 and body matches. |

### delete (DeleteObjects)

| Test id | Operation | Asserts |
|---|---|---|
| `delete.objects_batch_xml` | `POST ?delete` (4 keys incl. missing, Quiet=false, CRC32 header) | 200 `DeleteResult` XML, 4 `Deleted` entries in request order, no `Error`, objects gone. |
| `delete.objects_quiet_true` | Quiet=true raw + CLI | No `Deleted` entries; objects gone. |
| `delete.objects_missing_key_reported_deleted` | CLI `delete-objects` for missing key | Reported in `Deleted`, no `Errors`. |
| `delete.objects_malformed_xml_400` | Unclosed XML, wrong root, empty `<Delete>` (valid CRC32) | 400 `MalformedXML`. |

### multipart

| Test id | Operation | Asserts |
|---|---|---|
| `multipart.upload_complete_get` | CLI `create-multipart-upload --checksum-algorithm CRC64NVME`; `upload-part` 5 MiB + 1 MiB; `list-parts`; `complete-multipart-upload` with JSON parts file; raw GET/HEAD; GET `?partNumber=1/2` | UploadId/Bucket/Key, part ETags + CRC64NVME, ListParts XML/CLI, ETag `md5(md5s)-2`, full-object CRC64NVME + `FULL_OBJECT`, Content-Length 6291456, `x-amz-mp-parts-count: 2`, body sha256, part ranges/checksums, upload gone after complete. |
| `multipart.single_small_part_ok` | Raw single small part + raw complete XML | 200 `CompleteMultipartUploadResult` XML, ETag `-1`, Content-Type/metadata carried from create, `x-amz-mp-parts-count: 1`. |
| `multipart.abort_flow` | Create → upload part → abort; repeat operations on aborted id; delete bucket | 204 empty; UploadPart/ListParts/Complete/Abort → 404 `NoSuchUpload`; upload not listed, no object; bucket deletable. |
| `multipart.list_uploads` | Two uploads, ListMultipartUploads raw + prefix + `max-uploads=1` pagination + CLI | 200 XML shape (Upload Key/UploadId/Initiated ISO-8601/StorageClass STANDARD/Initiator/Owner), prefix filter, NextKeyMarker/NextUploadIdMarker pagination covers both, CLI view. |
| `multipart.error_invalid_part_order` | Complete with parts `[2,1]` | 400 `InvalidPartOrder`. |
| `multipart.error_invalid_part_etag` | Complete with wrong ETag; with unuploaded part number | 400 `InvalidPart`; no object created. |
| `multipart.error_entity_too_small` | Two 1 KiB parts `[1,2]` with correct ETags | 400 `EntityTooSmall`; no object created. |
| `multipart.error_no_such_upload` | UploadPart/ListParts/Complete/Abort with unknown id | 404 `NoSuchUpload` each. |
| `multipart.complete_empty_400` | Complete with empty part list | 400 `MalformedXML`. |

### cors

| Test id | Operation | Asserts |
|---|---|---|
| `cors.put_get_config` | `put-bucket-cors` (JSON file) + `get-bucket-cors` + raw `GET ?cors` | Rule roundtrip: AllowedOrigins `*`, 5 AllowedMethods, AllowedHeaders `*`, ExposeHeaders ETag, MaxAgeSeconds 3000; root/`xmlns`. |
| `cors.preflight_allowed` | Anonymous `OPTIONS` with Origin + ACRM PUT + ACRH `content-type` | 200, Allow-Origin, Allow-Methods contains PUT, Allow-Headers echoes `content-type`, Expose-Headers ETag, Max-Age 3000, Vary Origin, request-id. |
| `cors.preflight_disallowed_403` | Strict rule: bad origin, bad method, bad header, allowed control, missing Origin | 403 `AccessForbidden` (with Vary) for disallowed; allowed echoes origin + `Allow-Credentials: true`; OPTIONS without Origin → 400 XML. |
| `cors.actual_request_headers` | Actual GET/PUT with allowed/disallowed/absent Origin; wildcard rule | Allowed origin gets Allow-Origin/Credentials/Expose/Vary; disallowed/absent get none and request still succeeds; wildcard rule returns `*` or origin. |
| `cors.delete_then_get_404` | DeleteBucketCors, GetBucketCors, preflight, delete again | 204 empty; 404 `NoSuchCORSConfiguration` (raw + CLI); preflight 403 `AccessForbidden`; delete idempotent 204. |
| `cors.put_malformed_xml_400` | Unclosed XML, invalid method `PATCH`, missing AllowedOrigin, empty rules (valid CRC32) | 400 `MalformedXML` each; config not stored. |

### profiles

| Test id | Scope | Asserts |
|---|---|---|
| `profiles.acl_private_accepted` | s3 | `x-amz-acl: private` accepted on PutObject and CreateBucket. |
| `profiles.acl_public_read_501` | s3 | `x-amz-acl: public-read` and `x-amz-grant-read` → 501 `NotImplemented`; nothing stored. |
| `profiles.region_wrong_400` | s3 | `us-east-1` accepted; `eu-west-1` / `ap-southeast-2` → 400 `AuthorizationHeaderMalformed`. |
| `profiles.acl_rejected_501` | r2 | `x-amz-acl: private`, `public-read`, `x-amz-grant-read` on PutObject/CreateBucket → 501 `NotImplemented`. |
| `profiles.region_aliases` | r2 | `auto` and `us-east-1` accepted, `eu-west-1` → 400 `AuthorizationHeaderMalformed`; presigned GET with region `auto` works. |
| `profiles.sse_headers_rejected_501` | both | SSE-S3, SSE-KMS, SSE-C headers on PutObject → 501 `NotImplemented`; nothing stored. |
| `profiles.object_lock_headers_rejected_501` | both | `x-amz-object-lock-*` and `x-amz-bucket-object-lock-enabled` → 501 `NotImplemented`. |
| `profiles.unsupported_subresources_501` | both | `?versioning`, `?tagging`, `?policy`, `?acl`, `?lifecycle`, `?encryption`, object `?acl`, object `?tagging` → 501 `NotImplemented`; CLI decodes `NotImplemented` for versioning/tagging/policy/object-acl. |
| `profiles.expected_bucket_owner` | both | s3 tolerates `x-amz-expected-bucket-owner` (200); r2 returns 501 on HEAD (empty body). |

### persistence (orchestrated by `run.sh`; skipped with `KEEP=1` or `PERSISTENCE=0`)

| Test id | Operation | Asserts |
|---|---|---|
| `persistence.format_json_v1` | Disk-mode server start; inspect `<data-dir>/format.json`; seed bucket, text object (metadata/system headers), 64 KiB SHA256-checksummed object, CORS config | `format.json` has `format_version == 1`, `product == "bloodfs"`, non-empty `created_with`; objects payload dir exists; expectations saved outside data dir. |
| `persistence.restart_preserves_data` | Stop server, restart on same data dir and port, verify | Bucket listed, text object body/ETag/Content-Type/Cache-Control/metadata, binary size/ETag/SHA256/body sha256, listing KeyCount/keys, CORS config all survive. |
| `persistence.memory_leaves_no_data_dir` | Binary server started with `BLOODFS_DATA_DIR=memory` and isolated `HOME` | Default `$HOME/.local/share/bloodfs` is never created. |

## s3 vs r2 differences asserted

| Area | `s3` profile | `r2` profile |
|---|---|---|
| Region in SigV4 scope | `us-east-1` only (other regions → 400 `AuthorizationHeaderMalformed`) | `auto` or `us-east-1` alias; others → 400 `AuthorizationHeaderMalformed` |
| Default region (`REGION` for CLI/raw) | `us-east-1` | `auto` |
| CreateBucket | Plain (empty body) | `LocationConstraint=auto` |
| GetBucketLocation | Empty `<LocationConstraint>` (`None` in CLI JSON) | `auto` |
| Expired presigned URL error | 403 `AccessDenied` | 403 `ExpiredRequest` |
| `x-amz-acl` | `private` accepted (no-op); other values / grant headers → 501 `NotImplemented` | Any `x-amz-acl` / `x-amz-grant-*` → 501 `NotImplemented` |
| `x-amz-expected-bucket-owner` | Tolerated (ignored) | 501 `NotImplemented` |
| User metadata limit | 2048 bytes → 400 `MetadataTooLarge` | 8192 bytes → 400 `MetadataTooLarge` (2100 B accepted) |
| SSE / object-lock / unsupported subresources | 501 `NotImplemented` | 501 `NotImplemented` |
| ListObjects v1, CORS, checksums, multipart, conditional writes, presigned auth | Supported per S3 | Same API surface in BloodFS 0.1 (R2 policy differs only where listed above) |

Notes:
- ETag, error `Code`, HTTP status, XML element names and header names are contract; `<Message>`
  text is never asserted verbatim.
- `DeleteObjects` is required to carry `Content-MD5` or a flexible checksum; the raw test sends
  no checksum and expects 400, while the AWS CLI path is covered because the CLI adds CRC64NVME
  automatically.
- `AWS_CONFIG_FILE` / `AWS_SHARED_CREDENTIALS_FILE` are pinned to `/dev/null` and
  `AWS_MAX_ATTEMPTS=1` in the AWS wrapper so user CLI config cannot change checksum defaults or
  slow failures with retries.

## How to add tests

1. Add a function to the matching `tests/<group>.sh` (or a new file sourced from `run.sh`):
   ```bash
   test_objects__my_new_case() {
     local b; b="$(new_bucket mycase)"          # creates bucket, prints unique name
     raw_object PUT "$b" "k.txt" "" --data "hello" --header "Content-Type: text/plain"
     expect_status 200 "PUT k.txt"
     assert_header "etag" "\"$(py_get md5-hex "hello")\"" "ETag"
     raw_object GET "$b" "k.txt" ""
     expect_s3_error 404 NoSuchKey "missing sibling"   # status + bare XML + Code
   }
   ```
   - Naming: `test_<group>__<name>` → id `<profile>/<group>.<name>`.
   - Profile scoping: prefix `<name>` with `s3_` or `r2_` → runs only on that profile and the
     prefix is stripped from the test id.
   - Add new groups to `TEST_GROUPS` in `run.sh` (persistence-style tests that need server
     restarts are orchestrated explicitly in `run.sh`).
2. Inside a test, `set -e` is active and `set +u`; cwd is a fresh temp dir (`$TEST_TMP`) removed
   after the test unless `KEEP_TMP=1`.
3. Helpers available from `lib.sh`:
   - Raw HTTP (signed by default; keys percent-encoded once): `raw_req --method … --path … --query … --header … --data … [--no-auth] [--payload-hash UNSIGNED-PAYLOAD] [--presign GET|PUT|HEAD|DELETE --expires N] [--region R] [--amz-date …]`; sets `STATUS`, `HDRS`, `BODY`.
     Shortcuts: `raw_bucket METHOD BUCKET QUERY [opts]`, `raw_object METHOD BUCKET KEY QUERY [opts]`.
   - Assertions: `expect_status`, `expect_s3_error <status> <code>`, `expect_error_code`, `expect_error_code_any`, `assert_eq`, `assert_ne`, `assert_contains`, `assert_not_contains`, `assert_match`, `assert_header`, `assert_header_present`, `assert_header_absent`, `assert_header_matches`, `assert_header_contains_ci`, `assert_same_file`, `assert_file_sha256`.
   - AWS CLI: `aws_s3 <s3api args>`, `aws_s3_high <s3 args>`, `aws_with AK SK REGION …`, `expect_cli_ok -- cmd…`, `expect_cli_code Code -- cmd…`, `cli_json 'Dotted.Path'` (reads the last CLI stdout), `presign_get bucket key [expires]`, `http_get url outfile`.
   - Python helpers (`py_get`): `xml-root`, `xml-ns`, `xml-text FILE TAG`, `xml-texts`, `xml-child-texts FILE PARENT CHILD`, `xml-count`, `xml-child-count`, `json-get`, `error-summary`, `b64`, `md5-hex`, `md5-hex-file`, `checksum ALG FILE file`, `multipart-etag`, `quote-key`, `quote`, `unquote`, `http-date-shift`, `now-amz-date`, `presign-tamper`, `head-file`, `repeat`, `rand-bytes`, `sha256-file`, `sha256-concat`, `concat-files`, `size-file`, `free-port`.
   - Failure: call `__fail "reason"` (aborts the test, reason lands in `detail`/`FAIL` line).
4. Ad-hoc command checks: `check <id> <cmd...>` runs a command, records `PASS`/`FAIL <id>: reason` through the same result log, and prints clean output.
5. Sanity-check syntax without running: `for f in tests/contract/run.sh tests/contract/lib.sh tests/contract/tests/*.sh; do bash -n "$f"; done` and
   `python3 -m py_compile tests/contract/lib/*.py`.

## Troubleshooting

- Re-run one test: `FILTER=s3/multipart.upload_complete_get BLOODFS_BIN=./bloodfs tests/contract/run.sh`.
- Keep artifacts/logs: `KEEP_TMP=1 VERBOSE=1 …` prints the temp dir path containing
  `server-<profile>-memory.log`, `server-<profile>-disk1.log`, `server-<profile>-disk2.log`, and
  per-test `.out`/`.fail` files.
- `run.sh: FILTER '…' matched no tests` → check the exact id (ids always start with `<profile>/`).
- Docker tests: the image is invoked as `<image> serve --no-ui` with `BLOODFS_PROFILE`,
  `BLOODFS_ACCESS_KEY`, `BLOODFS_SECRET_KEY` env, port `9000` mapped to a loopback host port, and
  `/data` mounted from a temp dir for the persistence group.
