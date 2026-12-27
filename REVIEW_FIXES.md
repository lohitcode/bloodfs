# BloodFS Engineering Audit & Fix Tickets (`REVIEW_FIXES.md`)

**Audited commit:** `1554062` (`main`) · **Version:** `0.1.0` · **Blood toolchain:** `0.0.24` · **Data format:** `1`  
**Local verification baseline:**
- `blood --frozen check` → `ok: check`
- `blood lint` → `ok: 0 lint findings`
- `blood --frozen test` → `72 passed, 0 failed`
- `scripts/gen-notices.sh --check && scripts/check-spdx.sh` → `ok (64 files)`
- `tests/cli/run.sh` → `15 passed, 0 failed`
- `tests/contract/run.sh` (local macOS) → `227 passed, 0 failed` (`s3` + `r2`)
- GitHub Actions `ci` rerun on `macos-15` → `225 passed, 2 failed` (`s3/listing.v2_encoding_url`, `r2/listing.v2_encoding_url`: `seed uni-ü.txt: expected HTTP 200, got 000` — caused by missing `LC_ALL=C` in `tests/contract/lib.sh:enc_key()`)

> **Important architecture note:** BloodFS does **not** use `pkg/bsqlite`. `store/store.blood` keeps all metadata in in-memory `Map`s and re-serializes the entire state to `<root>/index.json` on every mutation. Any Blood `std` or `pkg` signature that could not be confirmed from workspace sources is flagged `[VERIFY-API]`.

---

## Summary & Verdict

BloodFS has strong foundations: strict `:9000` / `:9001` port isolation, `OPTIONS` CORS preflight strictly before SigV4, correct core SigV4 vector math and single-encoded S3 URIs, exact CRC-32/CRC-32C/CRC-64NVME and raw-binary multipart ETag math, SHA-256-hashed object blob paths (zero key traversal), XXE-free XML tokenization, zero-`innerHTML` Web UI with strict CSP, and 227 passing local contract tests.

However, it is **not yet safe against crashes, hostile inputs, or full S3/R2 edge-case parity**.

### Top 5 Highest-Risk Issues
1. **BF-001 (P0) — CRLF injection / HTTP response splitting via `response-*` query overrides:** `app/src/api_objects.blood:101-116` decodes `%0d%0a` via `core.query_get` and `app/src/response.blood:75` emits header values verbatim. Allows arbitrary header injection / response splitting on signed or presigned GETs.
2. **BF-002 (P0) — Non-atomic disk writes + silent total metadata wipe on corrupt `index.json`:** `store/store.blood` writes `index.json`, `format.json`, and all blobs directly with `std.sys.Fs.write()` (no temp file, no `fsync`, no `rename`, contradicting its own comments), and `store.open()` swallows `index.json` read/decode errors and silently initializes an empty store that overwrites everything on the next write.
3. **BF-003 (P0) — In-place blob overwrite skew + `drop_upload`/`delete_object` ordering bugs:** `blob_slot_object` uses `sha256(key)` with no generation ID and overwrites before `index.json` commits; `drop_upload` deletes `.part` files *before* persisting (ignoring errors); `delete_object` ignores `persist` failure and then deletes the blob (dangling metadata → 500 forever).
4. **BF-004 (P0) — `ListObjectsV2` pagination drops keys and can infinite-loop:** `core/domain/listing.blood:71,84` sets `next_cursor = prefix_successor(cp)` (e.g. `"dir0"`) but treats `cursor` as exclusive (`!(key > cursor)`), silently dropping any object named `"dir0"`. Worse, `prefix_successor` falls back to `prefix.clone()` when byte increment produces invalid UTF-8 (`0xBF`/`0x7F`), causing infinite pagination loops on keys like `"aÿx"` or `"\x7f"` delimiters.
5. **BF-005 (P0) — Plaintext `secretKey` leaked on unauthenticated `:9001/api/state` with Host check bypassed under `0.0.0.0` (Docker default) + `Dockerfile` glibc mismatch:** `Dockerfile` builds on `ubuntu:24.04` (glibc 2.39), copies the dynamically linked binary into `distroless/cc-debian12:nonroot` (glibc 2.36), and sets `BLOODFS_HOST=0.0.0.0` with UI enabled by default, where `ui_host_allowed` returns `true` for any/empty `Host` and `/api/state` returns plaintext `secretKey`.

### Audit Checklist Coverage Matrix

| # | Checklist Area | Verdict | Primary Tickets |
|---|---|---|---|
| 1 | Strict Port Isolation (`:9000` S3-only, `:9001` UI/diagnostics) | **PASS** (config/doc drift only) | BF-014, BF-019 |
| 2 | S3 / R2 Parity & Profiles (`auto`, `LocationConstraint`, R2 501s, XML error codes) | **PARTIAL** | BF-009, BF-010, BF-015, BF-016 |
| 3 | SigV4, Checksums & CORS (URI enc, query sort, `aws-chunked`, flexible checksums, presign/`Host`/`BLOODFS_PUBLIC_ENDPOINT`, `OPTIONS` before auth) | **PARTIAL** | BF-001, BF-011, BF-012, BF-013, BF-017, BF-018 |
| 4 | Storage & Crash Consistency (ETag math, atomic write vs `index.json`, `MemFs` vs disk, `ListObjectsV2`, 0-byte & `/` markers) | **FAIL (P0)** | BF-002, BF-003, BF-004, BF-007, BF-008 |
| 5 | Web UI (`:9001`) & Observability (SigV4 diff, log filters, multipart table/abort, preview drawer, snippets/presign, preview-as-key, themes, a11y, ring buffer) | **PARTIAL** | BF-005, BF-020..BF-028, BF-031..BF-035 |
| 6 | Docker Build, Platform & CI | **PARTIAL** | BF-006, BF-029, BF-030, BF-036..BF-038 |

---

## Prioritized Fix Tickets

### P0 — Blocker / Wire-Breakage / Data-Loss / Security

#### BF-001
- **Severity:** `P0`
- **File(s) & Function(s):**
  - `app/src/api_objects.blood:101-116` (`apply_response_overrides`)
  - `app/src/response.blood:70-76` (`write_response`)
- **What is wrong:** `core.query_get` percent-decodes `%0d%0a` into `\r\n`, and `apply_response_overrides` copies the decoded value directly into response headers (`response-content-type`, `response-content-disposition`, `response-cache-control`, etc.). `write_response` emits `"${h.name}: ${h.value}\r\n"` with zero CR/LF filtering, enabling HTTP header injection / response splitting on any signed or presigned GET URL.
- **Exact fix spec:**
  1. In `apply_response_overrides`, inspect every decoded override value before calling `set_resp_header`; if it contains `\r`, `\n`, or `\0` (`0x0d`, `0x0a`, `0x00`), immediately return `err_resp(core.err_invalid_argument("Response header override contains control characters"), req)` (HTTP `400`, XML `<Code>InvalidArgument</Code>`).
  2. In `write_response` (defense in depth), reject/strip `\r` and `\n` from every `h.value` and drop any `h.name` containing non-token characters or `:`.
- **Verification command / test:**
  ```sh
  # Signed/presigned GET with CRLF in response-content-type must return 400 InvalidArgument and MUST NOT emit X-Injected
  curl -i -s "http://127.0.0.1:9000/test-bucket/hello.txt?response-content-type=text%2Fplain%0d%0aX-Injected%3A%201&...presign..."
  ```
  Expect HTTP `400`, `<Code>InvalidArgument</Code>`, and no `X-Injected` header in raw response bytes.

#### BF-002
- **Severity:** `P0`
- **File(s) & Function(s):**
  - `store/store.blood:41-70` (`open`)
  - `store/store.blood:76-86` (`persist`)
  - `store/store.blood:101-115` (`blob_write`)
- **What is wrong:** Comments claim `"atomic write on every mutation"`, but `open()` (`format.json`), `persist()` (`index.json`), and `blob_write()` all call `std.sys.Fs.write()` directly — no temp file, no `fsync`, no `rename`, no parent directory `fsync`. Worse, `store.open()` catches and ignores all `read_text`/`json.decode` errors on `index.json`, silently returning an empty `Store` so the next mutation overwrites and destroys all metadata. `open()` also ignores `format.json` validation (`product == "bloodfs"`, `format_version <= core.DATA_FORMAT_VERSION`) and `make_dir_all` failures.
- **Exact fix spec:**
  1. Add `write_file_atomic(path: str, bytes: Vec<u8>) -> bool needs { std.sys.Fs }`:
     - Write payload to sibling temp file `"${path}.tmp.${pid}.${seq}"`.
     - Flush and `fsync` the temp file descriptor `[VERIFY-API: std.sys.Fs fsync/rename/dir-fsync/open-flag APIs]`.
     - Atomically rename temp file over `path`.
     - `fsync` parent directory.
     - On any error, best-effort unlink temp file and return `false`.
  2. Replace all direct `std.sys.Fs.write(...)` calls in `open()` (`format.json`), `persist()` (`index.json`), and `blob_write()` with `write_file_atomic`.
  3. On `store.open()`:
     - Validate `format.json` if present: fail if unreadable, corrupt JSON, `product != "bloodfs"`, or `format_version > core.DATA_FORMAT_VERSION`.
     - Propagate `make_dir_all(root)` and `format.json` write errors.
     - Distinguish `index.json` **not found** (fresh empty store, ok) from **read/decode error** (return error; never start empty over an unreadable/corrupt `index.json`).
     - Sweep leftover `*.tmp.*` files on open `[VERIFY-API: std.sys.Fs read_dir API]`.
- **Verification command / test:**
  1. Unit test in `store/store_tests.blood`: write truncated JSON `"{bad"` to `<root>/index.json`, call `store.open(dir)` → must return error, NOT empty store.
  2. Write `format.json` with `"format_version": 99` or `"product": "other"` → `store.open(dir)` must refuse.
  3. Kill/restart persistence test: confirm `index.json` is intact and zero `*.tmp.*` files remain after `put_object` / `delete_object`.

#### BF-003
- **Severity:** `P0`
- **File(s) & Function(s):**
  - `store/store.blood:90-99` (`blob_slot_object`, `blob_slot_part`)
  - `store/store.blood:146-150` (`create_bucket`)
  - `store/store.blood:172-180` (`delete_bucket`)
  - `store/store.blood:198-221` (`set_bucket_cors`, `delete_bucket_cors`)
  - `store/store.blood:230-251` (`put_object`, `delete_object`)
  - `store/store.blood:283-348` (`create_upload`, `put_part`, `drop_upload`)
  - `app/src/api_buckets.blood:48` (`op_create_bucket`)
- **What is wrong:**
  1. **In-place overwrite skew:** `blob_slot_object` uses `sha256(key)` with no generation ID and `blob_slot_part` uses `part-${part_number}.part`. Both overwrite existing bytes *before* `index.json` commits. A crash/failure between blob write and `persist()` leaves old metadata pointing at new/truncated bytes.
  2. **RAM/disk divergence on `persist()` failure:** Every mutating method updates `s.buckets` / `s.objects` / `s.uploads` *before* calling `persist(s)`. `delete_bucket` returns `1` on `persist()` failure (conflating I/O error with `NoSuchBucket` 404). `op_create_bucket` ignores `bool` return and sends HTTP 200.
  3. **Dangerous delete ordering:** `delete_object` removes RAM entry, ignores `persist()` failure, and deletes the blob (dangling metadata → HTTP 500 on GET after restart). `drop_upload` deletes `.part` files *first* (ignoring errors), then ignores `persist()` failure (dangling upload metadata → `CompleteMultipartUpload` returns 500 forever).
  4. **`create_upload` lacks checks:** Does not verify `bucket_exists` or reject duplicate `upload_id` (leaks old parts).
- **Exact fix spec:**
  1. Add optional additive `blob_id: str` field to `ObjectMeta` and `PartMeta` (default `""` for backward compatibility with `formatVersion = 1` legacy slots). For new writes, generate an immutable unique `blob_id` so object path becomes `objects/$bucket/$a/$b/${h}-${blob_id}` and part path becomes `uploads/$bucket/$upload_id/part-${part_number}-${blob_id}.part`. On read, if `blob_id.is_empty()` use the legacy path.
  2. **Write ordering (`put_object`, `put_part`):** write new immutable blob atomically → persist updated `index.json` atomically → update RAM map → best-effort delete superseded old blob. (On `persist()` failure, unlink new blob, leave RAM untouched, return `false`.)
  3. **Delete ordering (`delete_object`, `drop_upload`):** persist `index.json` *first* without the entry (revert/abort and return `false` on failure) → commit RAM removal → best-effort delete blob(s) and remove empty upload directory `[VERIFY-API: std.sys.Fs.remove_dir]`.
  4. Return distinct status code (e.g., `3` = I/O error) from `delete_bucket` when `persist()` fails instead of `1`. Check `store.create_bucket` return value in `app/src/api_buckets.blood:48` and return HTTP `500 InternalError` on `false`.
  5. In `create_upload`, check `bucket_exists(s, bucket)` and reject duplicate `upload_id`.
- **Verification command / test:**
  1. Unit tests in `store/store_tests.blood`: simulate overwrite failure, verify old `ObjectMeta` still reads old bytes verbatim.
  2. Test `delete_object` and `drop_upload` remove blobs from disk and keep metadata/bytes consistent on reopen.
  3. Run `BLOODFS_BIN="$PWD/bloodfs" bash tests/contract/run.sh --group multipart` and `--group persistence`.

#### BF-004
- **Severity:** `P0`
- **File(s) & Function(s):**
  - `core/domain/listing.blood:28-43` (`prefix_successor`)
  - `core/domain/listing.blood:71, 84, 96` (`list_objects`)
  - `core/domain/domain_tests.blood:108, 116-117`
- **What is wrong:**
  1. **Silent key drop:** When truncating after emitting `CommonPrefix` `cp` (e.g. `"dir/"`), `list_objects` sets `next_cursor = prefix_successor("dir/")` (`"dir0"`). On the next page, line 71 checks `!(key > cursor)` (exclusive), so any object literally named `"dir0"` (or `"a0"` after `"a/"`, `"20260"` after `"2026/"`) is **silently dropped**.
  2. **Infinite pagination loop on UTF-8 `0xBF`/`0x7F`:** `prefix_successor` increments a byte (`bytes[cut] + 1`). When `bytes[cut]` is `0xBF` (e.g. `ÿ`, `¿`, every 64th codepoint) or `0x7F` (DEL), the resulting byte (`0xC0`/`0x80`) is **invalid UTF-8**, so `out.to_str() ?? prefix.clone()` returns `prefix`. For keys like `["aÿx"]` with `delimiter="ÿ"`, Page 2 emits `"aÿ"` again forever.
  3. **Misleading contract:** Line 96 returns non-empty `next_cursor` even when `is_truncated == false` (contradicting its docstring), locked in by `domain_tests.blood:108`.
- **Exact fix spec:**
  1. Either represent the cursor with an explicit `inclusive: bool` flag (or tagged enum: `AfterKey(str)` vs `AtOrAfterPrefix(str)` / raw byte successor), so a `CommonPrefix` continuation checks `key_bytes >= cursor_bytes` (inclusive) while `start-after` and regular key continuations check `key_bytes > cursor_bytes` (exclusive).
  2. Never convert raw incremented byte slices back through `to_str() ?? prefix.clone()`. Compare raw UTF-8 bytes directly (or compute the next valid Unicode scalar value skipping `U+D800..=U+DFFF`, returning `Option<str>` with `None` only when all codepoints are `U+10FFFF`).
  3. Return `next_cursor: ""` when `!is_truncated`, and update `domain_tests.blood:108` and fix the bogus `all_ff` test at lines `116-117`.
  4. `[VERIFY-API]` Confirm `rest.find(delimiter)` returns a **byte offset** (not char index) and `str > str` compares unsigned UTF-8 byte order.
- **Verification command / test:**
  Add unit tests in `core/domain/domain_tests.blood` for:
  - Keys `["dir/1", "dir/2", "dir0"]`, `delimiter="/"`, `max_keys=1` → Page 1 returns `CommonPrefixes: ["dir/"]`, Page 2 returns `Contents: ["dir0"]` (never dropped).
  - Keys `["aÿ1", "aÿ2", "b"]`, `delimiter="ÿ"`, `max_keys=1` → terminates in 2 pages with `["aÿ"]`, `["b"]`.
  - Final page (`is_truncated == false`) has `next_cursor == ""`.

#### BF-005
- **Severity:** `P0` (under Docker default `BLOODFS_HOST=0.0.0.0`) / `P1` (loopback)
- **File(s) & Function(s):**
  - `app/src/ui.blood:100-101, 474-475` (`ui_state`)
  - `app/src/ui.blood:350-355` (`ui_host_allowed`)
  - `app/src/ui.blood:361-368` (`ui_same_origin`)
  - `Dockerfile:76-82`
- **What is wrong:**
  1. `GET /api/state` returns plaintext `secretKey: cfg.secret_key.clone()` with no authentication.
  2. When `cfg.host == "0.0.0.0"` (the **default in `Dockerfile`**), `ui_host_allowed` returns `true` for **every** `Host` header (including empty `Host` and DNS-rebinding domains). Anyone reaching `:9001` via `docker run -p 9001:9001` or DNS rebinding immediately reads `secretKey` and has full CRUD access.
  3. `ui_same_origin` allows mutating `POST`/`PUT`/`DELETE` requests when `Origin` is omitted or `Sec-Fetch-Site: same-site` (e.g. another localhost port), requires no CSRF token/header, and hardcodes `http://`.
- **Exact fix spec:**
  1. Return `secretKeyMasked` (e.g. `"••••••••"` + `secretKeyIsDefault: bool` + `hasSecretKey: true`) from `GET /api/state` by default. Gate plaintext reveal behind an explicit `POST /api/credentials/reveal` requiring CSRF protection. *(Coordinate with `ui_tests.blood` / JS `keys` tab.)*
  2. Generate a random per-process CSRF token at startup `[VERIFY-API: Blood std CSPRNG API — do NOT use timestamps]`, inject `<meta name="bloodfs-csrf" content="...">` into `GET /`, and require header `X-BloodFS-CSRF: <token>` on all mutating `/api/*` requests (`POST`/`PUT`/`DELETE`/`PATCH`).
  3. In `ui_same_origin`: reject both `Sec-Fetch-Site: cross-site` and `same-site` (allow only `same-origin` or `none`). Accept matching `http://` or `https://` when `Origin` is present.
  4. In `ui_host_allowed`: refuse empty `Host` unconditionally; when `cfg.host == "0.0.0.0"`, check an optional `BLOODFS_UI_ALLOWED_HOSTS` allowlist (defaulting to loopback names when unset, or documenting explicitly when opened). Consider `BLOODFS_UI=off` default or separate `BLOODFS_UI_HOST=127.0.0.1` in `Dockerfile`.
  5. Add `Cross-Origin-Resource-Policy: same-origin` and `Cross-Origin-Opener-Policy: same-origin` in `write_ui_response`.
- **Verification command / test:**
  ```sh
  curl -s http://127.0.0.1:9001/api/state | grep -v '"secretKey":"bloodfs-dev-secret"'
  curl -i -s -X POST http://127.0.0.1:9001/api/buckets -H "Content-Type: application/json" -d '{"name":"csrf-test"}'
  # Expect 403 without X-BloodFS-CSRF header
  curl -i -s -H "Host: evil.example:9001" http://127.0.0.1:9001/api/state
  # Expect 403
  ```

#### BF-006
- **Severity:** `P0` (release portability)
- **File(s) & Function(s):**
  - `Dockerfile:12, 54, 84, 88-90`
- **What is wrong:** `Dockerfile` builds on `ubuntu:24.04` (glibc **2.39**) and copies the dynamically linked `/out/bloodfs` into `gcr.io/distroless/cc-debian12:nonroot` (glibc **2.36**). Any symbol versioned `GLIBC_2.37`/`2.38`/`2.39` emitted by Clang 18 against Ubuntu 24.04 headers crashes at container startup. Secondary hygiene issues: unverified `curl | sh` for `install.sh`, non-numeric `USER nonroot:nonroot`, inaccurate comment claiming `bloodfs doctor` is read-only (it writes `.bloodfs-doctor-<pid>.tmp`).
- **Exact fix spec:**
  1. Match builder and runtime glibc: either build on `debian:bookworm-slim` (glibc 2.36, install Clang 16+/18 from Debian/LLVM) OR switch runtime to a glibc ≥ 2.39 base image.
  2. Add a build-time verification gate right after building `/out/bloodfs`:
     ```sh
     objdump -T /out/bloodfs | grep -oE 'GLIBC_[0-9.]+' | sort -Vu | tail -n1
     ldd /out/bloodfs
     ```
     Assert max required `GLIBC_` ≤ runtime glibc version and only `libc`/`libm`/`libpthread`/`libdl`/`ld-linux` appear.
  3. Pin `install.sh` by SHA-256 (or immutable commit SHA) instead of fetching from mutable tag `v${BLOOD_VERSION}`.
  4. Change `USER nonroot:nonroot` to `USER 65532:65532` and update the inaccurate `HEALTHCHECK` comment (note `doctor` creates/removes a temp probe file in `/data`).
  5. Add `.env`, `.env.*`, `*.pem`, `*.key`, `*.p12`, `*.pfx` to `.dockerignore`.
- **Verification command / test:**
  ```sh
  docker build -t bloodfs:audit .
  docker run --rm --entrypoint /bloodfs bloodfs:audit version --json
  ```
  Plus inspect builder max `GLIBC_` symbol version ≤ runtime container glibc version.

---

### P1 — Parity / Durability / Protocol / UI-Critical

#### BF-007 — `multipart_etag` silently drops invalid part MD5s while keeping original part count
- **Severity:** `P1`
- **File(s) & Function(s):** `core/domain/etag.blood:8-16` (`multipart_etag`)
- **What is wrong:** Core binary-MD5 math is correct, but malformed/quoted/wrong-length hex strings are silently ignored (`catch { _ => [] }`) while `part_md5_hex.len()` is still appended (producing e.g. `d41d8cd98f00b204e9800998ecf8427e-2`). Empty input returns `...-0`.
- **Exact fix spec:** Change return type to `Result<str, S3Error>` (or `Option<str>`). Reject empty `part_md5_hex` and fail if any element does not decode via `std.enc.hex_decode_vec` `[VERIFY-API: case sensitivity]` to exactly 16 raw bytes.
- **Verification command / test:** Add unit tests in `core/domain/domain_tests.blood` asserting hardcoded MD5 output for 1-part and 2-part inputs, and rejection of `[]`, `["badhex"]`, and `["\"d41d8cd98f00b204e9800998ecf8427e\""]`.

#### BF-008 — Unvalidated `bucket` and `upload_id` interpolated into `store` paths & composite keys
- **Severity:** `P1`
- **File(s) & Function(s):** `store/store.blood:73-74, 90-99, 146-150, 283-287` (`object_id`, `upload_id`, `blob_slot_object`, `blob_slot_part`, `create_bucket`, `create_upload`)
- **What is wrong:** Object `key` is SHA-256-hashed (safe), but `bucket` and `upload_id` are interpolated raw into disk paths and map keys (`"$bucket/$key"`). Tampered `index.json` or any future caller bypassing `core.valid_bucket_name` can traverse outside `s.root` or cause cross-bucket key collisions.
- **Exact fix spec:** Add `valid_segment(s: str) -> bool` (non-empty, forbids `/`, `\`, `\0`, `.`, `..`; validate buckets with `core.valid_bucket_name` and `upload_id` as `[0-9a-fA-F-]+`). Enforce in `create_bucket`, `create_upload`, `blob_slot_object`, `blob_slot_part`, and when loading `index.json` in `store.open()`.
- **Verification command / test:** Unit test in `store/store_tests.blood`: confirm `create_bucket(s, "../evil", 0)` and `create_upload` with `upload_id = "../../x"` are rejected.

#### BF-009 — `evaluate_copy_source_conditions` uses AND semantics instead of RFC 9110 precedence
- **Severity:** `P1`
- **File(s) & Function(s):** `core/domain/conditions.blood:73-80` (`evaluate_copy_source_conditions`)
- **What is wrong:** Evaluates all four `x-amz-copy-source-if-*` headers with AND semantics. Per RFC 9110 §13.2.2 and AWS S3, when `if-match` is present and matches, `if-unmodified-since` must be ignored; when `if-none-match` is present and does not match, `if-modified-since` must be ignored.
- **Exact fix spec:** Replace the four independent `if` blocks with `if if_match ... else if if_unmodified_since ...` and `if if_none_match ... else if if_modified_since ...`, matching `evaluate_read_conditions`.
- **Verification command / test:** Unit test in `core/domain/domain_tests.blood`: `if_match = Some("\"etag\"")` + stale `if_unmodified_since` → must return `true` (HTTP `200`, not `412`).

#### BF-010 — `region_accepted` accepts empty region strings in both `s3` and `r2`
- **Severity:** `P1`
- **File(s) & Function(s):** `core/profile/profile.blood:49-58` (`region_accepted`)
- **What is wrong:** Both `.S3` and `.R2` branches include `|| u.is_empty()`, accepting `AKIA/20260101//s3/aws4_request` with an empty credential scope region. Also `(u == "us-east-1" && want == "us-east-1")` is redundant.
- **Exact fix spec:** Remove `|| u.is_empty()` from both branches and remove the redundant `us-east-1` clause.
- **Verification command / test:** Add unit tests for `region_accepted` in `core/profile/` or `domain_tests.blood`: `region_accepted(.S3, "us-east-1", "") == false`, `region_accepted(.R2, "auto", "") == false`, `region_accepted(.R2, "auto", "auto") == true`, `region_accepted(.R2, "auto", "us-east-1") == true`.

#### BF-011 — `canonical_query_string` skips RFC 3986 normalization and misses encoded `X-Amz-Signature`
- **Severity:** `P1`
- **File(s) & Function(s):** `core/wire/sigv4.blood:116-142` (`canonical_query_string`)
- **What is wrong:** Uses raw query keys/values verbatim without RFC 3986 single-encoding normalization (unencoded `/`, lowercase `%2f`, encoded unreserved `%41`/`%7e` cause `SignatureDoesNotMatch` against strict SDKs). Also compares raw `name == "X-Amz-Signature"`, while `query_get` decodes names — so `X-Amz%2DSignature=...` is parsed as a signature yet *included* in the canonical query string.
- **Exact fix spec:** Normalize each query pair by decoding valid `%XX` escapes and re-encoding with `percent_encode(..., true)` (uppercase `%XX`, unreserved untouched). Exclude when the *decoded* name equals `"X-Amz-Signature"`. `[VERIFY-API]` Confirm `Vec<(str, str)>.sort()` sorts unsigned bytewise by `(name, value)`.
- **Verification command / test:** Add vectors in `core/wire/sigv4_tests.blood` covering unencoded `/`, lowercase `%2f`, `%7e` → `~`, duplicate keys sorted by value, and `X-Amz%2DSignature`.

#### BF-012 — `parse_authorization` and `parse_presign_query` accept malformed/duplicate SigV4 fields; presign skips credential-date match
- **Severity:** `P1`
- **File(s) & Function(s):**
  - `core/wire/sigv4.blood:50-112` (`parse_authorization`, `parse_presign_query`, `split_credential`)
  - `app/src/auth.blood:48-80` (`authenticate_header`, `authenticate_presign`)
- **What is wrong:**
  1. `parse_authorization` concatenates duplicate `Credential=`/`SignedHeaders=`/`Signature=` directives, doesn't require whitespace after `AWS4-HMAC-SHA256`, ignores unknown directives, and doesn't validate `date.len() == 8`, non-empty credential fields, hex-only signature, or sorted unique `signed_headers`.
  2. `parse_presign_query` skips `g.len() == 64`/hex validation, allows duplicate `X-Amz-*` query params (first wins), skips `amz_date[0..8] == date`, and doesn't model `X-Amz-Security-Token`.
  3. `authenticate_presign` never checks `p.date != p.amz_date[0..8]` (unlike `authenticate_header:40`).
  4. `authenticate_header` accepts *any* non-64-byte `x-amz-content-sha256` literal without verifying payload SHA-256 or allowlisting `UNSIGNED-PAYLOAD` / `STREAMING-*`, and uses `!=` instead of `core.constant_time_eq`.
- **Exact fix spec:**
  1. Require `' '` or `'\t'` after `SIGV4_ALGORITHM`; track each directive with `Option<str>`, failing on duplicates or unknown keys.
  2. Validate non-empty `ak`/`region`/`service`, `date` = 8 ASCII digits, `signature` = 64 ASCII hex chars, `signed_headers` non-empty/no empty segments/sorted unique.
  3. In `parse_presign_query`, reject duplicate `X-Amz-*` keys, enforce 64-hex signature, validate `1 <= X-Amz-Expires <= 604800` as strict ASCII digits `[VERIFY-API: parse_u64 rejecting +/_]`, validate `amz_date` via `parse_amz_date`, and enforce `amz_date[0..8] == date` (and in `authenticate_presign`).
  4. Add constants & `classify_payload_hash` for `UNSIGNED-PAYLOAD`, `STREAMING-AWS4-HMAC-SHA256-PAYLOAD`, `STREAMING-AWS4-HMAC-SHA256-PAYLOAD-TRAILER`, `STREAMING-UNSIGNED-PAYLOAD-TRAILER`; reject unknown values with `400 InvalidArgument` / `XAmzContentSHA256Mismatch`; compare 64-hex digest via `core.constant_time_eq`.
- **Verification command / test:** Add negative cases in `core/wire/sigv4_tests.blood` and run `tests/contract/run.sh --group auth`.

#### BF-013 — `aws-chunked`, `x-amz-decoded-content-length`, and flexible checksum verification gaps
- **Severity:** `P1`
- **File(s) & Function(s):**
  - `app/src/api_common.blood:102-149` (`extract_checksum`, `verify_checksum`)
  - `app/src/api_multipart.blood:259-265, 307-315` (`op_complete_multipart_upload`)
  - `app/src/chunked.blood:55-96` (`decode_aws_chunked`)
  - `app/src/request.blood:91-106` (`parse_request`)
- **What is wrong:**
  1. `extract_checksum` loops and overwrites `alg`/`value`, verifying only the *last* `x-amz-checksum-*` header/trailer.
  2. Empty `x-amz-checksum-crc32: ` bypasses verification; unknown `x-amz-sdk-checksum-algorithm` is silently ignored; mismatch error always says `"Content-MD5"`.
  3. `op_complete_multipart_upload` ignores explicit `x-amz-checksum-type: COMPOSITE` for CRC32/CRC32C, skips verifying `xml_cs` against part bytes if `UploadPart` omitted a checksum, and doesn't assert `UploadPart` algorithm matches `up.checksum_algorithm`.
  4. Malformed `x-amz-decoded-content-length: abc` falls back to `0` (passes on empty body). `decode_aws_chunked` ignores trailing bytes after final `\r\n` (`pos != n`) and malformed trailer lines without `:`. `parse_request` calls `copy_slice(raw_body)` even when chunked (3× peak RAM).
- **Exact fix spec:**
  1. Verify **all** recognized `x-amz-checksum-*` headers/trailers; reject empty values and unknown `x-amz-sdk-checksum-algorithm` with `400 InvalidRequest`/`InvalidArgument`; format error message with the actual algorithm name.
  2. Enforce `checksum_algorithm` and `checksum_type` (`COMPOSITE` vs `FULL_OBJECT`) consistency across `CreateMultipartUpload`, `UploadPart`, and `CompleteMultipartUpload`.
  3. Fail `decode_ok = false` on unparseable `x-amz-decoded-content-length`; require `pos == n` and valid `name:value` trailer lines in `decode_aws_chunked` `[VERIFY-API: invalid UTF-8 trailer bytes]`; only call `copy_slice(raw_body)` when `!was_chunked`.
- **Verification command / test:** Send PUT with invalid `x-amz-decoded-content-length: abc`, dual checksum headers (one bad), empty `x-amz-checksum-crc32: `, and trailing garbage after `aws-chunked` `0\r\n\r\n` → all must return `400`. Run `tests/contract/run.sh --group checksums`.

#### BF-014 — `BLOODFS_PUBLIC_ENDPOINT` missing & IPv6 `Host` port stripping broken
- **Severity:** `P1`
- **File(s) & Function(s):**
  - `app/src/request.blood:50-66` (`clean_host`, `parse_request`)
  - `app/src/config.blood`
  - `app/src/api_multipart.blood:331` (`CompleteMultipartUpload` `<Location>`)
- **What is wrong:** `BLOODFS_PUBLIC_ENDPOINT` is not implemented anywhere (0 references in repo). Only `*.localhost` virtual-hosted routing works; custom local domains (e.g. `bucket.s3.local:9000`) are parsed as path-style. Also `clean_host` skips port stripping for bracketed IPv6 hosts (`[::1]:9000`). `<Location>` hardcodes `http://$host/$bucket/$key`.
- **Exact fix spec:**
  1. Add optional `BLOODFS_PUBLIC_ENDPOINT` / `--public-endpoint` (validate scheme `http`/`https`, host, optional port; no path/query).
  2. In `clean_host`, strip `:port` after closing `]` for bracketed IPv6 hosts (`[::1]:9000` → `[::1]`).
  3. Match virtual-host bucket prefix against both `.localhost` and `.<public_endpoint_host>` when configured. Use `BLOODFS_PUBLIC_ENDPOINT` for `CompleteMultipartUpload` `<Location>` and `ui_presign` default host.
- **Verification command / test:** Start with `BLOODFS_PUBLIC_ENDPOINT=http://s3.local:9000`, send `GET /key` with `Host: mybucket.s3.local:9000` → resolves bucket `mybucket`, key `key`. Unit test `clean_host("[::1]:9000") == "[::1]"`.

#### BF-015 — `?versionId=` silently ignored, object-level bucket subresources fall through, `PUT ?partNumber=` without `uploadId` runs `PutObject`
- **Severity:** `P1`
- **File(s) & Function(s):**
  - `app/src/dispatch.blood:8-21, 72-104` (`unsupported_subresource`, `route`)
  - `app/src/api_objects.blood:288-295` (`parse_copy_source`)
- **What is wrong:**
  1. `versionId` is not rejected in `unsupported_subresource` or `parse_copy_source`; requests operate silently on latest version.
  2. Object-level `?cors`, `?location`, `?delete`, `?list-type=2` fall through (`GET /b/k?cors` returns the object body).
  3. `PUT /b/k?partNumber=1` without `uploadId` silently executes `op_put_object`.
- **Exact fix spec:** Return `501 NotImplemented` for non-empty `versionId` (including in `x-amz-copy-source`). Return `400 InvalidArgument` / `405 MethodNotAllowed` for bucket-only subresources on object paths and for `PUT ?partNumber=` without `uploadId`.
- **Verification command / test:** `GET /b/k?versionId=v1` → `501 NotImplemented`; `PUT /b/k?partNumber=1` → `400 InvalidArgument`; `GET /b/k?cors` → `400` or `405`.

#### BF-016 — Unbounded in-memory multipart assembly (OOM), multipart metadata limit bypass, 0-byte `GET ?partNumber=` underflow, `op_delete_objects` missing 1000-key cap, `op_copy_object` self-copy bug
- **Severity:** `P1`
- **File(s) & Function(s):**
  - `app/src/api_multipart.blood:66-79` (`op_create_multipart_upload`), `293-315` (`op_complete_multipart_upload`)
  - `app/src/api_objects.blood:153-163` (`op_get_object`), `267-279` (`op_delete_objects`), `316` (`op_copy_object`)
- **What is wrong:**
  1. `op_complete_multipart_upload` sums `p.size` without overflow or cap check and calls `Bytes.with_capacity(total)` (OOM DoS with multiple 64 MiB parts).
  2. `op_create_multipart_upload` never checks `user_meta_size > core.max_metadata_bytes(cfg.profile)` (unlike `PutObject`/`CopyObject`).
  3. `op_get_object?partNumber=N` computes `start + plen - 1`, underflowing `u64` when the sole/final part is 0 bytes.
  4. `op_delete_objects` accepts unlimited `<Object>` entries (S3 caps at 1,000) and checks exact `"true"` for `Quiet`.
  5. `op_copy_object:316` rejects self-copy when `directive != "replace"` even when `x-amz-storage-class` changed.
- **Exact fix spec:** Guard `total` against overflow and `> core.MAX_SINGLE_PUT` (return `400 EntityTooLarge`); add `max_metadata_bytes` check in `op_create_multipart_upload` (pass `cfg` from `dispatch.blood:77`); handle `plen == 0` in `op_get_object` without subtracting 1 (return `416 InvalidRange` or empty `200` matching S3); cap `op_delete_objects` at `1000` keys and trim/lowercase `Quiet`; permit self-copy when requested storage class differs from `src_meta.storage_class`.
- **Verification command / test:** Create multipart with 3 KiB `x-amz-meta-*` on `s3` → `400 MetadataTooLarge`; `GET ?partNumber=1` on a 0-byte 1-part multipart upload → no crash/underflow; `DeleteObjects` with 1,001 keys → `400 MalformedXML`/`InvalidArgument`.

#### BF-017 — `apply_cors` skipped on auth/header errors & `origin_is_wildcard_only` order-dependent
- **Severity:** `P1`
- **File(s) & Function(s):**
  - `app/src/dispatch.blood:123-132` (`dispatch`)
  - `app/src/api_cors.blood:177-183` (`origin_is_wildcard_only`)
- **What is wrong:** `dispatch` returns early on `authenticate` (403) and `check_header_policy` (501) without calling `apply_cors`, hiding real S3 errors behind browser CORS errors. `origin_is_wildcard_only` returns on the first matching origin, so `["*", "https://a.com"]` vs `["https://a.com", "*"]` differ on `Access-Control-Allow-Credentials`.
- **Exact fix spec:** Wrap auth and header-policy error responses in `apply_cors(st, req, move r)` when `!req.bucket.is_empty()`. Update `origin_is_wildcard_only` to scan all matching origins and return `false` if any non-`*` origin matches.
- **Verification command / test:** Trigger a 403 `SignatureDoesNotMatch` on a bucket with CORS config and `Origin: https://a.com` → response includes `Access-Control-Allow-Origin`.

#### BF-018 — `percent_decode` wipes invalid UTF-8 to `""`, `parse_amz_date`/`parse_http_date` accept impossible dates, `xml_parse` ignores trailing tokens & namespace prefixes
- **Severity:** `P1`
- **File(s) & Function(s):**
  - `core/wire/uri.blood:45-63` (`percent_decode`)
  - `core/wire/dates.blood:195-246` (`parse_http_date`, `parse_hms`, `parse_amz_date`)
  - `core/wire/xml.blood:47-54, 82-88, 113-124` (`xml_tokens`, `parse_node`, `xml_parse`)
- **What is wrong:**
  1. `percent_decode` uses `out.to_str() ?? ""` — `/bucket/%FF` silently becomes `""`.
  2. `parse_amz_date` accepts `20260230T000000Z`, non-leap `20250229`, signed years, and unconditional `second == 60`. `parse_hms` returns `(0,0,0)` on malformed times and accepts `99:99:99`; `parse_http_date` skips `days_in_month`, weekday validation, year bounds, and RFC 850.
  3. `xml_parse` discards trailing tokens (`let _ = next`), accepting `<Delete/><Garbage/>`. `xml_tokens` compares only `token.local`, accepting `<s3:Delete></other:Delete>`.
- **Exact fix spec:** Add `percent_decode_checked(s: str) -> Option<str>` returning `None` on invalid UTF-8 (return `400 InvalidURI`/`InvalidArgument`). Validate strict ASCII digits, `days_in_month(year, month)` (Gregorian leap rule), `h <= 23`, `m <= 59`, `sec <= 59`, `year` in `1970..=9999`, and weekday token (plus optional RFC 850 parser). In `xml_parse`, require `next == toks.len()`; match start/end tags by `qname` (`token.qualified`) while storing `local` on `XmlNode.name`.
- **Verification command / test:** Add negative tests in `uri_tests.blood`, `dates_tests.blood`, and `xml_tests.blood` (`%FF`, `20250229T000000Z`, `99:99:99`, `<Delete/><Extra/>`, `<a:Delete></b:Delete>`).

#### BF-019 — `config.blood` / `commands.blood` / `main.blood` validation, `--no-ui` help drift, and JSON log corruption
- **Severity:** `P1`
- **File(s) & Function(s):**
  - `app/src/config.blood:82-95, 116-123, 131-133, 166-217` (`resolve_config`, `apply_flag`, `HELP_TEXT`)
  - `platform/src/server.blood:55-61` (`listen`)
  - `app/src/main.blood:134-147, 164` (`serve_run`)
  - `app/src/commands.blood:353-358, 466-469` (`contract_doc`, `cmd_doctor`)
- **What is wrong:**
  1. `BLOODFS_HOST` is never validated on env load; unrecognized values silently bind loopback in `platform.listen`.
  2. Unknown `--name=value` flags are silently ignored (`apply_flag` lacks an `else` branch); `resolve_config` doesn't `break` on first error.
  3. `port`/`ui_port` call `.to_u16()` without checking `1..=65535` `[VERIFY-API]`; no `--ui-port` flag; `ui_port == port` unchecked; `BLOODFS_UI=OFF`/`false`/`0` leaves UI enabled; `--check` ignored on non-`migrate` commands.
  4. `main.blood:135` hand-interpolates startup JSON (un-escaped `data_dir`); warnings and `stopped` print plain text even under `--log-format=json`.
  5. `HELP_TEXT` still says `"no UI is started in 0.1"`; `contract_doc().envVars` omits `BLOODFS_UI` and `BLOODFS_UI_PORT`; `doctor` does not probe `ui_port` when `cfg.ui` is true.
- **Exact fix spec:** Share validation helpers across env vars and CLI flags (host allowlist, `1..=65535` port range, `ui_port != port`, case-insensitive `BLOODFS_UI` booleans, add `--ui-port`, reject `--max-body-bytes 0`, reject `--check` outside `migrate`, add `else` for unknown `--name=value`). Serialize startup/warning/stopped JSON via `@derive(std.Json)` structs. Update `HELP_TEXT`, `contract_doc().envVars` (additive-only; update `commands_tests.blood:224`), and add `ui-port` probe in `cmd_doctor`.
- **Verification command / test:** `BLOODFS_HOST=bad ./bloodfs doctor` exits non-zero; `./bloodfs --prot=9001` exits `2`; `BLOODFS_UI=off ./bloodfs serve` leaves `:9001` closed; `--log-format=json` with quotes in `--data-dir` outputs valid JSONL.

#### BF-020 — `platform/src/server.blood` `serve_until_cancelled` wakeup/drain, FD ownership & error swallowing
- **Severity:** `P1`
- **File(s) & Function(s):**
  - `platform/src/server.blood:78-125` (`serve_service`, `serve_until_cancelled`)
  - `app/src/main.blood:102, 164` (`close_quiet`)
- **What is wrong:** `serve_until_cancelled` (port `:9001`) calls `reactor.wait_until(ms, .None)?` with no wakeup/deadline and ignores `drain_ms`, risking `SIGTERM` hangs until Docker sends `SIGKILL`. Both loops swallow errors with `catch { _ => false }`. Both `reactor.close_sockets` and `main.blood` may close listener FDs (`double-close` hazard). `check_head` unconditionally returns `true` (64 MiB full-body buffering on unauthenticated/bad-host requests).
- **Exact fix spec:** Pass a bounded deadline (e.g. `Some(ms + 200)`) or wakeup source to `wait_until` `[VERIFY-API: wait_until & Task.cancel semantics]`, drain up to `options.drain_ms`, log fatal reactor errors instead of silent `false`, verify single-owner listener FD close `[VERIFY-API: Reactor.close_sockets]`, and reject obviously invalid `Host`/`Content-Length` in `check_head`.
- **Verification command / test:** Start `bloodfs serve` with UI enabled, send `SIGTERM`, confirm exit code `0` in < 2s with no hanging port `9001`.

#### BF-021 — Web UI (`:9001`): SigV4 diff drawer on 403 (`MISSING`)
- **Severity:** `P1`
- **File(s) & Function(s):**
  - `app/src/auth.blood:53-57, 76-78` (`authenticate_header`, `authenticate_presign`)
  - `app/src/state.blood` (add **separate** `sigv4Diags` ring — do NOT modify stdout `LogEntry`!)
  - `app/src/server.blood:52-72` (`handle_locked`)
  - `app/src/ui.blood` (add `GET /api/sigv4-diff?requestId=<hex>`)
  - `app/src/ui_pages.blood`, `app/src/ui_assets.blood:1895-1906` (`logRow`)
- **What is wrong:** On `403 SignatureDoesNotMatch`, `auth.blood` discards `canonicalRequest`, `stringToSign`, `expected`, and `provided`. The UI has no SigV4 diagnostic drawer or API endpoint. *(Per `schemas/log-entry.v1.schema.json:5`, stdout `LogEntry` MUST NEVER contain query strings, credentials, or signatures.)*
- **Exact fix spec:**
  1. Add a separate bounded in-memory ring `sigv4Diags: Vec<SigV4Diag>` (`SIGV4_DIAG_CAPACITY = 100`, never persisted, never sent to stdout, never holds `secret_key`) on `ServerState`.
  2. Add `authenticate_with_diag(...) -> (Option<core.S3Error>, Option<SigV4Diag>)` recording `requestId`, `mode`, `accessKeyMatched`, `region`, `expectedRegion`, `amzDate`, `scope`, `signedHeaders`, `payloadHash`, `canonicalQuery`, `canonicalRequest`, `stringToSign`, `expectedSignature`, `providedSignature`, `reason`.
  3. Serve `GET /api/sigv4-diff?requestId=<16-hex>` on `:9001` (`Cache-Control: no-store`, `ui_plain_csp()`, `404` if evicted). Expose `hasDiag: bool` only in a UI-only wrapper `UiLogEntry` returned by `/api/logs`.
  4. In `ui_pages.blood`, add `<dialog class="obj-dialog" id="sigv4-dialog" aria-labelledby="sigv4-dialog-title">` showing summary, side-by-side Provided vs Expected signature (first differing char highlighted), `<pre class="code-block">` for `CanonicalRequest` and `StringToSign`, signed headers, and canonical query. Render strictly via `textContent`/`el()`.
  5. In `logRow()`, when `e.status === 403 && e.hasDiag`, render `<button type="button" class="link-action link-action-sm danger">Inspect SigV4</button>`.
- **Verification command / test:** Send a signed request with wrong secret key → click `Inspect SigV4` on `:9001` → modal shows exact `CanonicalRequest`, `StringToSign`, provided vs expected hex; confirm stdout `--log-format=json` still contains zero query strings/signatures.

#### BF-022 — Web UI (`:9001`): Live Request Log filters (`MISSING`)
- **Severity:** `P1`
- **File(s) & Function(s):**
  - `app/src/ui_pages.blood:490-528` (`#panel-logs`)
  - `app/src/ui_assets.blood:612-640, 1866-1988` (`applyLogData`, `pollLogs`)
  - `app/src/ui.blood:1022-1046` (`ui_logs`)
- **What is wrong:** `#panel-logs` has no filter controls. Because `LogEntry.path` omits query strings, the UI cannot even identify `Multipart` (`?uploads`, `?uploadId=`, `?partNumber=`) from `LogEntry.path` alone.
- **Exact fix spec:**
  1. In a UI-only wrapper `UiLogEntry` returned by `/api/logs` (keeping stdout `LogEntry` schema-pure!), add `bucket: str`, `op: str`, `category: str` (`"cors"|"multipart"|"bucket"|"object"|"service"|"other"`).
  2. Add a toolbar in `#panel-logs` with `role="group" aria-label="Filter log entries"` buttons (`aria-pressed`): `All`, `Errors` (`status >= 400`), `CORS / OPTIONS` (`method === 'OPTIONS'`), `Multipart` (`category === 'multipart'`), `Bucket` (`category === 'bucket'`), plus `<select id="log-bucket-filter">` populated from `state.buckets` + seen buckets.
  3. Filter client-side over the 1,000-row buffer (`state.logFilter`, `state.logBucket`) so switching filters is instant with no extra server requests; display `"Showing X of Y buffered rows"`.
- **Verification command / test:** Trigger bucket create, OPTIONS preflight, multipart init, and a 404 → verify each filter isolates exactly its matching rows on `:9001`.

#### BF-023 — Web UI (`:9001`): In-Flight Multipart Uploads table with Abort button (`MISSING`)
- **Severity:** `P1`
- **File(s) & Function(s):**
  - `app/src/ui.blood:410-457` (add `GET /api/uploads`, `DELETE /api/uploads`)
  - `app/src/ui_pages.blood` (`[3] Bucket Settings` / `[1] Buckets & Objects`)
  - `app/src/ui_assets.blood`
  - `store/store.blood:295-302, 339-348` (`list_uploads`, `drop_upload` — already exist!)
- **What is wrong:** No UI route or table lists or aborts in-flight multipart uploads, even though `BucketNotEmpty` (409) error text tells users to abort multipart uploads first.
- **Exact fix spec:**
  1. Add `GET /api/uploads?bucket=<name>` (all buckets if omitted) returning `{ uploads: [{ bucket, key, uploadId, initiated, initiatedEpoch, partCount, totalBytes, storageClass, checksumAlgorithm }] }`.
  2. Add `DELETE /api/uploads?bucket=<name>&key=<key>&uploadId=<id>` (CSRF-protected per BF-005 — never GET!), returning `200 { ok: true, aborted: true }` or `404 NoSuchUpload`. Calls `store.drop_upload` (which per BF-003 commits `index.json` before deleting `.part` files and empty upload dir).
  3. Add semantic table (`<caption class="sr-only">`, `<th scope="col">`): `Key`, `Upload ID` (truncated + `title`), `Initiated`, `Parts`, `Staged bytes`, `Actions` (`Abort` using `armConfirm` + `aria-label="Abort upload <key>"`). On `409 BucketNotEmpty`, link straight to this section.
- **Verification command / test:** Start an upload via `aws s3api create-multipart-upload`, confirm it appears in `:9001` with part count & bytes, click `Abort` → `Confirm abort`, confirm `list-multipart-uploads` returns empty and bucket can now be deleted.

#### BF-024 — Web UI (`:9001`): Hardcoded `127.0.0.1` in `ui_presign` & profile-unaware snippets (`s3` vs `r2`)
- **Severity:** `P1`
- **File(s) & Function(s):**
  - `app/src/ui.blood:1098` (`ui_presign`)
  - `app/src/ui_assets.blood:1422-1518` (`buildSnippets`)
- **What is wrong:** `ui_presign` hardcodes `let host: str = "127.0.0.1:${cfg.port}"` instead of using `ui_endpoint_host(cfg)` or `BLOODFS_PUBLIC_ENDPOINT`. `buildSnippets` generates identical snippets for `s3` and `r2` (missing `--create-bucket-configuration LocationConstraint=auto` and R2 behavioral notes), and omits `shq(...)` quoting around `'s3://' + bucket + '/' + sampleKey` (injection/breakage if prefix has spaces or quotes).
- **Exact fix spec:**
  1. In `ui_presign`, default `host` to `"${ui_endpoint_host(cfg.clone())}:${cfg.port}"` (or `BLOODFS_PUBLIC_ENDPOINT` host:port if set). Accept optional validated `host` query param (`[A-Za-z0-9._:\[\]-]+` only) and add a `"Public / signing host"` input to `#presign-form`.
  2. Branch `buildSnippets` on `info.profile === 'r2'`: use `--create-bucket-configuration LocationConstraint=auto` for R2 `create-bucket`, add profile badge + profile-specific notes (R2 `region: "auto"`, no ACLs/expected-bucket-owner, `ExpiredRequest`, 8192 B metadata limit).
  3. Wrap `'s3://' + bucket + '/' + sampleKey` and `'s3://' + bucket` in `shq(...)`.
  4. Add a one-click `"Presign"` button on object rows that switches to tab `[2]` and pre-fills bucket/key.
- **Verification command / test:** Start with `--profile r2`, inspect `:9001` Keys & Snippets tab → shows `r2`, `region: "auto"`, `LocationConstraint=auto`, quoted shell paths, and presigned URL host matches configured/entered host.

#### BF-025 — Missing live `:9001` E2E, `--no-ui`, lock exit-4, and log-schema test coverage
- **Severity:** `P1`
- **File(s) & Function(s):** `tests/contract/run.sh:212,224,237`, `tests/cli/run.sh`, `app/src/ui_tests.blood`, `app/src/app_tests.blood`
- **What is wrong:** `tests/contract/run.sh` always passes `--no-ui`; neither suite verifies port `9001` is actually closed under `--no-ui`/`BLOODFS_UI=off`, tests live `:9001` HTTP handlers, validates `--log-format=json` against `schemas/log-entry.v1.schema.json`, tests data-dir lock exit `4`, or unit-tests `authenticate`/`dispatch`/`api_*.blood`.
- **Exact fix spec:** Add CLI tests for `serve --no-ui` (port `9001` refused), `BLOODFS_UI=off`, data-dir lock exit `4`, `serve` `too-new` exit `3`, and `--log-format=json` schema validation. Add live `:9001` smoke tests (CSP, nosniff, X-Frame-Options, CSRF 403, Host 403, `/api/uploads`, `/api/sigv4-diff`). Add unit tests for `auth.blood` and `dispatch.blood`.
- **Verification command / test:** `BLOODFS_BIN="$PWD/bloodfs" bash tests/cli/run.sh` and `blood --frozen test`.

#### BF-026 — `parse_range` RFC 9110 edge-case bugs & `etag_list_matches` permissive parsing
- **Severity:** `P1`
- **File(s) & Function(s):**
  - `core/domain/range.blood:15-43` (`parse_range`)
  - `core/domain/conditions.blood:14-31` (`is_weak`, `etag_list_matches`)
  - `core/domain/validation.blood:59-67` (`unquote_etag`)
- **What is wrong:** `parse_range` checks `size == 0` before syntax validation (malformed `Range` on 0-byte object returns `416` instead of `200`), maps invalid/overflow suffixes (`-abc`, `-99999999999999999999999`) to `416` instead of `200`/clamped `206`, trims internal whitespace (`0 - 4`), and matches `"bytes="` case-sensitively. `etag_list_matches` accepts unquoted ETags, lowercase `w/`, splits inside quotes, and matches empty `W/` against `""`.
- **Exact fix spec:** Validate strict `1*DIGIT` grammar and case-insensitive `bytes=` before `if size == 0`; clamp overflowing suffix/`end` to full object (`206`); return `.Full` (`200`) for syntactically invalid ranges. Require quoted entity-tags (`"..."` or uppercase `W/"..."`) in `etag_list_matches`, parse commas outside quotes, and reject weak `etag` when `strong == true`. `[VERIFY-API]` Confirm `parse_u64` rejects `+5`.
- **Verification command / test:** Add unit tests in `core/domain/domain_tests.blood` covering 0-byte + `"bytes=abc"`, `"bytes=-99999999999999999999999"`, `"Bytes=0-4"`, `"bytes=0 - 4"`, unquoted `If-Match: abc`, and lowercase `w/"abc"`.

#### BF-027 — `tests/contract/lib.sh` `enc_key()` fails on macOS UTF-8 collation (`uni-ü.txt` → HTTP 000)
- **Severity:** `P1` (caused 2/227 CI failure on `macos-15`)
- **File(s) & Function(s):** `tests/contract/lib.sh:49-56` (`enc_key`)
- **What is wrong:** `case "$k" in *[!A-Za-z0-9._/~-]*)` runs without `LC_ALL=C`. Under macOS UTF-8 collation, `ü` matches `[A-Za-z]`, skipping `quote-key` and passing raw UTF-8 to `raw.py` → `UnicodeEncodeError` → HTTP `000`.
- **Exact fix spec:** Set `LC_ALL=C` inside `enc_key()` before evaluating the `case` pattern (e.g. `local LC_ALL=C`).
- **Verification command / test:** `LC_ALL=en_US.UTF-8 bash -c 'source tests/contract/lib.sh; LIB=tests/contract/lib; enc_key "uni-ü.txt"'` → must output `uni-%C3%BC.txt`.

---

### P2 — Polish / DX / Performance / Minor Gaps

| ID | Severity | File(s) & Function(s) | What is wrong | Exact fix spec | Verification |
|---|---|---|---|---|---|
| **BF-028** | `P2` | `app/src/state.blood:46-51` (`push_log`), `app/src/util.blood:111-118` (`log_safe`) | `st.logs.slice(1, st.logs.len())` copies 999 entries on *every* request at cap while holding global mutex; `path` is uncapped (16 KiB × 1000 ≈ 16 MiB); `log_safe` misses `\x1b`/control chars. | Replace with O(1) fixed-size circular index (`logHead: u64` overwrite in place `[VERIFY-API: Vec index write]`); cap `entry.path` at 512 bytes; replace bytes `< 0x20 \|\| == 0x7f` in `log_safe`. | Push 5,000 log entries in unit test; verify cap=1,000, ordering, and `\x1b` escaped. |
| **BF-029** | `P2` | `app/src/ui_assets.blood:1294,1318,1329-1361`, `app/src/ui.blood:627-629` | Preview drawer doesn't render `data.headers` (`Cache-Control`, `Content-Disposition`, etc.); image preview allows any `image/*` except SVG; catch handler misses bucket check; lacks Copy ETag/Key & Presign buttons. | Allowlist raster MIMEs (`png`, `jpeg`, `gif`, `webp`, `avif`, `bmp`, `x-icon`); render `data.headers`; check `bucket` in catch; add Copy ETag/Key & Presign buttons. | Open object dialog with custom `Cache-Control` and `image/tiff` (no `<img>` tag). |
| **BF-030** | `P2` | `app/src/ui_pages.blood:157-163,190-200`, `app/src/ui_assets.blood:885-937` | "Preview as key" banner lacks an Exit/Reset button and persistent topline badge; `anonText()` not profile-aware for `ExpiredRequest` (`r2`). | Add `#anon-reset` button inside `#anon-banner`, sticky `"PREVIEW: ANON"` pill (`body.is-preview-anon`), label `"Simulated — no real request sent"`, profile-aware error code. | Toggle preview mode, scroll, switch tabs, click Exit preview. |
| **BF-031** | `P2` | `app/src/ui_pages.blood:102-119,475,551`, `app/src/ui_assets.blood:96,528,710-728,1221,1825-1840,1926` | 404 page ignores `localStorage['bloodfs.theme']`; light `--danger` on `--fill-strong` is `4.37:1` (<4.5:1 AA); `:focus-visible` is `1px`; `armConfirm` silent to screen readers; `cors-delete` duplicates `armConfirm`; `log-live` announces every 1s poll; mixed `aria-live`/`role="alert"` on `#toasts`; focus drops to `<body>` after deleting open object. | Darken light `--danger` to `#b71c1c` (or avoid `--fill-strong` pairing); bump `:focus-visible` to `2px`; reuse `armConfirm` + polite announce; throttle `log-live` to 10s; split `#toasts-status`/`#toasts-alert`; move focus to `#objects-refresh` on delete; add `role="region"` on `#delete-bucket-confirm`; add `--backdrop` token. | Keyboard-only tab audit + contrast check (`>= 4.5:1` all pairs). |
| **BF-032** | `P2` | `app/src/ui.blood:755-768` (`ui_clean_content_type`), `ui_tests.blood:326` | Stripping `\r\n` concatenates `"text/plain\r\nX-Injected: 1"` into `"text/plainX-Injected: 1"`. | Truncate at first `\r` or `\n` (update `ui_tests.blood:326` intentionally). | `ui_tests.blood` passes with `"text/plain"`. |
| **BF-033** | `P2` | `app/src/server.blood:23-32,49,54,63,71`, `app/src/api_objects.blood:142-151` | `parse_request` runs inside global mutex; `HEAD` logs full object size as `bytesSent`; `op_get_object` reads whole blob for `HEAD`/small `Range`; `durationMs` uses `wall_ns()`; `extract_error_code` re-parses error XML. | Parse outside mutex; set `bytesSent = 0` on `HEAD`; avoid reading blob bytes on `HEAD`; use monotonic clock; return error code alongside `Resp`. | `HEAD` on 1 MiB object logs `bytesSent: 0`. |
| **BF-034** | `P2` | `core/domain/validation.blood:9-47`, `core/domain/range.blood:17`, `core/profile/profile.blood:94-119`, `core/domain/model.blood:50`, `app/src/api_common.blood:28-44` | Bucket names allow `foo.-bar`/`foo-.bar`; `model.blood:50` says `x-amz-website-redirect-location` is stored while `profile.blood:115` rejects it with `501`; `x-amz-copy-source-server-side-encryption-customer-*`, `x-amz-version-id`, `x-amz-object-ownership` missing from R2/BloodFS 501 list; `s3` ignores `x-amz-expected-bucket-owner`/`x-amz-request-payer`. | Reject `-` adjacent to `.` in `valid_bucket_name`; align `model.blood:50` comment; add missing R2/BloodFS `501` header checks; document or enforce `s3` `expected-bucket-owner`. | Unit tests in `domain_tests.blood` + `tests/contract/run.sh --group profiles`. |
| **BF-035** | `P2` | `core/wire/xml.blood:55-62`, `core/wire/crypto.blood:93-105`, `core/wire/headers.blood:14-36,53`, `core/wire/sigv4.blood:168-182,221-225` | Leading UTF-8 BOM rejected; whitespace-only text between comments dropped; `.NeedMore` breaks instead of failing; `crc64nvme_update` is bit-by-bit (slow on multi-GiB); `headers.blood` silently wipes non-UTF-8 to `""`; `canonical_request` doesn't default `""` to `"/"`; `signatures_match` accepts uppercase hex. | Strip leading `\u{FEFF}`; return `.None` on `.NeedMore`; optional 256-entry table for CRC-64/NVME; default empty URI to `"/"`; decide strict lowercase hex for SigV4. | Unit tests in `core/wire/*_tests.blood`. |
| **BF-036** | `P2` | `store/package.blood:8`, `store/store.blood:13-19,188-196,253-278`, `platform/src/server.blood:28-31` | Unused `.Clock` cap in `store/package.blood`; misleading `bucket_object_count` docstring; all `Store` fields `pub`; O(N) `list_entries` scan; `span_text` converts invalid UTF-8 request headers/target to `""` instead of `400`; `store_tests.blood` tests "disk" only on `MemFs`. | Drop `.Clock`; fix docstring; return `400 Bad Request` on invalid UTF-8 in `span_text`; add real temp-dir disk tests. | `blood lint && blood --frozen test`. |
| **BF-037** | `P2` | `docker-compose.yml`, `scripts/check-spdx.sh:47`, `scripts/gen-notices.sh:85-87,104,116,125-126,147-148`, `app/src/api_multipart.blood:177,277`, `app/src/api_cors.blood:35`, `app/src/api_buckets.blood:35-38,141-145` | `docker-compose.yml` lacks `cap_drop: [ALL]`, `no-new-privileges`, `read_only: true`; `check-spdx.sh` substring match allows `Apache-2.0 OR GPL-3.0`; `gen-notices.sh` misses `zmij`, double-counts `$failures`, weak `package.lock` grep; `api_multipart:177` relies on bool interpolation `[VERIFY-API]`; `x-amz-mp-object-size` parses invalid as `0`; `MaxAgeSeconds` wraps `.to_i64()`; `ListObjects` v1 always emits `NextMarker` when truncated; `model_tests.blood:25-26` `?? f` can vacuously pass. | Harden `docker-compose.yml`; anchor SPDX grep EOL; fix `gen-notices.sh`; explicit `if truncated { "true" } else { "false" }`; validate `x-amz-mp-object-size` & `MaxAgeSeconds`; remove `?? f` fallback in `model_tests.blood`. | `bash scripts/gen-notices.sh --check && bash scripts/check-spdx.sh`. |
| **BF-038** | `P2` | `app/src/main.blood:48-64,145`, `app/src/auth.blood:35`, `app/src/commands.blood:187-193`, dead code across `app/src/` | Lock comment says `<dir>/.bloodfs.lock`, code passes `"${dir}/bloodfs"` `[VERIFY-API]`; default-creds warning uses `&&` instead of `\|\|`; `data_dir_too_new` treats corrupt `format.json` as `false`; dead helpers (`append_delete_result`, `unused_marker`, `not_implemented`, `resp_no_content_or_ok`, `empty_handled`, `resp_text`). | Align lock path comment; warn if *either* default cred is active; fail `serve` on unreadable/corrupt `format.json`; prune dead helpers. | `tests/cli/run.sh` + `blood lint`. |

---

## End-to-End Verification Checklist

Run against a fresh build after applying fixes.

### 1. Blood Toolchain & Repo Checks
```sh
blood --frozen check
blood lint
blood --frozen test
bash scripts/gen-notices.sh --check
bash scripts/check-spdx.sh
BLOODFS_BIN="$PWD/bloodfs" bash tests/cli/run.sh
BLOODFS_BIN="$PWD/bloodfs" bash tests/contract/run.sh
```
**Expected:** All exit `0`; `0` lint findings; `72+` unit tests pass; `15+` CLI tests pass; `227+` contract tests pass across `s3` and `r2`.

### 2. Docker Build & Runtime Isolation
```sh
docker build -t bloodfs:verify .
# Check nonroot UID and glibc compatibility:
docker run --rm --entrypoint /bloodfs bloodfs:verify version --json
# Start loopback-bound container:
docker run -d --name bfs-verify -p 127.0.0.1:9000:9000 -p 127.0.0.1:9001:9001 \
  -e BLOODFS_PROFILE=s3 -e BLOODFS_ACCESS_KEY=testak -e BLOODFS_SECRET_KEY=testsk123 bloodfs:verify
# Confirm :9000 has NO proprietary routes (must return S3 403/404 XML, never JSON/HTML):
curl -i -s http://127.0.0.1:9000/healthz
curl -i -s http://127.0.0.1:9000/_ui
curl -i -s http://127.0.0.1:9000/api/state
# Confirm :9001 serves UI with security headers:
curl -I -s http://127.0.0.1:9001/ | grep -iE 'content-security-policy|x-frame-options|x-content-type-options|referrer-policy|cross-origin'
docker stop bfs-verify && docker rm bfs-verify
```
**Expected:** `:9000/healthz`, `/_ui`, `/api/state` return bare `<Error>` XML (`403`/`404`, never `200`). `:9001/` returns `200` with strict CSP, `X-Frame-Options: DENY`, `X-Content-Type-Options: nosniff`. `docker stop` exits `0` in `< 2s`.

### 3. AWS CLI Matrix (`s3` and `r2`)
```sh
export AWS_ACCESS_KEY_ID=testak AWS_SECRET_ACCESS_KEY=testsk123 AWS_DEFAULT_REGION=us-east-1
EP="http://127.0.0.1:9000"

# Bucket CRUD + error codes
aws --endpoint-url "$EP" s3api create-bucket --bucket b1                 # 200
aws --endpoint-url "$EP" s3api head-bucket --bucket b1                   # 200
aws --endpoint-url "$EP" s3api head-bucket --bucket missing              # 404
aws --endpoint-url "$EP" s3api put-object --bucket b1 --key k.txt --body README.md   # 200 + ETag
aws --endpoint-url "$EP" s3api put-object --bucket b1 --key empty --body /dev/null   # 200, Size=0
aws --endpoint-url "$EP" s3api put-object --bucket b1 --key dir/ --body /dev/null    # 200
aws --endpoint-url "$EP" s3api put-object --bucket b1 --key dir/a --body README.md   # 200
aws --endpoint-url "$EP" s3api put-object --bucket b1 --key dir0 --body README.md    # 200 (BF-004 check!)
aws --endpoint-url "$EP" s3api list-objects-v2 --bucket b1 --delimiter / --max-items 1 # dir/ then dir0
aws --endpoint-url "$EP" s3api delete-bucket --bucket b1                 # 409 BucketNotEmpty

# Conditional + flexible checksums
aws --endpoint-url "$EP" s3api put-object --bucket b1 --key cs.bin --body README.md --checksum-algorithm CRC32C # 200
aws --endpoint-url "$EP" s3api get-object --bucket b1 --key cs.bin --checksum-mode ENABLED /tmp/cs.out          # 200 + x-amz-checksum-crc32c

# Multipart (9 MiB -> 2 parts, verify ETag ends with -2)
dd if=/dev/urandom of=/tmp/bfs9m.bin bs=1m count=9
aws --endpoint-url "$EP" s3 cp /tmp/bfs9m.bin s3://b1/big.bin
aws --endpoint-url "$EP" s3api head-object --bucket b1 --key big.bin --query ETag # "<hex>-2"
```
**Expected for `--profile r2` (`AWS_DEFAULT_REGION=auto`):**
- `create-bucket --create-bucket-configuration LocationConstraint=auto` → `200`
- `put-object --acl public-read` → `501 NotImplemented`
- `put-object` with `x-amz-expected-bucket-owner` or `x-amz-grant-read` or `x-amz-object-lock-mode` → `501 NotImplemented`
- `get-object` with expired presigned URL → `403 ExpiredRequest` (vs `403 AccessDenied` on `s3`)
- `?versioning`, `?acl`, `?object-lock`, `?versionId=abc` → `501 NotImplemented`

### 4. Node.js (`@aws-sdk/client-s3`) Verification
```sh
node --input-type=module -e '
import { S3Client, CreateBucketCommand, PutObjectCommand, GetObjectCommand } from "@aws-sdk/client-s3";
import { getSignedUrl } from "@aws-sdk/s3-request-presigner";
const s3 = new S3Client({
  endpoint: "http://127.0.0.1:9000", region: "auto", forcePathStyle: true,
  credentials: { accessKeyId: "testak", secretAccessKey: "testsk123" },
});
await s3.send(new CreateBucketCommand({ Bucket: "nodesdk" }));
await s3.send(new PutObjectCommand({ Bucket: "nodesdk", Key: "a b/c.txt", Body: "hello" }));
const url = await getSignedUrl(s3, new GetObjectCommand({ Bucket: "nodesdk", Key: "a b/c.txt" }), { expiresIn: 60 });
const res = await fetch(url);
console.log("status:", res.status, "body:", await res.text());
'
```
**Expected:** `status: 200 body: hello`. Repeat with `forcePathStyle: false` and `endpoint: "http://localhost:9000"` to verify virtual-hosted `nodesdk.localhost:9000`.

### 5. Python (`boto3`) Verification
```sh
python3 - <<'EOF'
import boto3
from botocore.client import Config
s3 = boto3.client("s3", endpoint_url="http://127.0.0.1:9000",
    aws_access_key_id="testak", aws_secret_access_key="testsk123",
    region_name="us-east-1", config=Config(s3={"addressing_style": "path"}))
s3.create_bucket(Bucket="bototest")
s3.put_object(Bucket="bototest", Key="k.txt", Body=b"hello")
assert s3.get_object(Bucket="bototest", Key="k.txt")["Body"].read() == b"hello"
url = s3.generate_presigned_url("put_object", Params={"Bucket":"bototest","Key":"pre.txt"}, ExpiresIn=60)
import urllib.request
req = urllib.request.Request(url, data=b"presigned-ok", method="PUT")
assert urllib.request.urlopen(req).status == 200
assert s3.get_object(Bucket="bototest", Key="pre.txt")["Body"].read() == b"presigned-ok"
print("boto3 OK")
EOF
```

### 6. Browser CORS Preflight & Presigned Upload Check
```sh
# 1. Put CORS rule allowing http://localhost:3000 PUT/GET
# 2. Unauthenticated OPTIONS preflight MUST return 200 (never 403) before SigV4:
curl -i -s -X OPTIONS "http://127.0.0.1:9000/b1/upload.txt" \
  -H "Origin: http://localhost:3000" \
  -H "Access-Control-Request-Method: PUT" \
  -H "Access-Control-Request-Headers: content-type,x-amz-checksum-crc32"
# 3. Disallowed Origin MUST return 403 AccessForbidden:
curl -i -s -X OPTIONS "http://127.0.0.1:9000/b1/upload.txt" \
  -H "Origin: http://evil.example" \
  -H "Access-Control-Request-Method: PUT"
# 4. Run presigned PUT from browser origin http://localhost:3000 and verify ETag header is exposed.
```

### 7. `ceph/s3-tests` Recommended Subset
Run against `--profile s3` (path-style, `host=127.0.0.1`, `port=9000`):
- `test_bucket_list_empty`, `test_bucket_create_delete`, `test_bucket_delete_nonempty`, `test_bucket_create_naming_bad_*`
- `test_object_write_read`, `test_object_head_zero_bytes`, `test_bucket_list_delimiter_*`, `test_bucket_list_maxkeys_*`, `test_bucket_listv2_continuationtoken_*`
- `test_multipart_upload`, `test_multipart_upload_empty`, `test_multipart_upload_abort`, `test_multipart_upload_size_too_small`
- `test_object_copy_same_bucket`, `test_object_copy_canned_acl` (note: ACLs other than `private` intentionally return `501`)
- `test_get_object_ifmatch_*`, `test_get_object_ifnonematch_*`, `test_object_raw_get_byte_range`
- `test_cors_origin_response`, `test_cors_origin_wildcard`
*(Skip versioning, ACL grants, bucket policy, lifecycle, object lock, SSE-KMS/SSE-C — intentionally `501`.)*

### 8. Web UI (`:9001`) Manual / Automated Checks
- `GET /api/state` does **not** return plaintext `secretKey` by default; `POST` without `X-BloodFS-CSRF` returns `403`.
- Trigger a 403 `SignatureDoesNotMatch` → open **Inspect SigV4** drawer → verify `CanonicalRequest`, `StringToSign`, and highlighted signature diff render safely via `textContent`.
- Live Request Log filters (`All`, `Errors`, `CORS / OPTIONS`, `Multipart`, `Bucket`, bucket selector) switch instantly without polling lag.
- Start a multipart upload → verify it appears in **In-flight multipart uploads** → **Abort** cleans metadata and `.part` files.
- Object preview dialog shows `data.headers`, blocks non-raster `<img>` previews, shows `Copy ETag` / `Copy key` / `Presign`.
- Snippets reflect active profile (`s3` vs `r2`) and quote shell paths.
- Theme switcher (`SYSTEM` / `LIGHT` / `DARK`), keyboard-only navigation, visible `2px` focus rings, `Escape` closes dialogs, active **Preview as key** badge + **Exit preview** reset button.

---

## Do-Not-Touch Guardrails

Do **not** break or regress these already-verified invariants while executing tickets:

1. **Strict `:9000` S3-only surface (`app/src/dispatch.blood`):** Never add `/healthz`, `/_ui`, `/api`, or `/metrics` to port `9000`.
2. **`OPTIONS` preflight strictly before SigV4 (`app/src/dispatch.blood:119-121`, `app/src/auth.blood:9`):** Never move auth before CORS preflight handling.
3. **`schemas/log-entry.v1.schema.json` purity:** Never add query strings, credentials, signatures, `CanonicalRequest`, or `StringToSign` to `LogEntry` or stdout JSON logs. Keep SigV4 diffs (`sigv4Diags`) and UI log categories (`UiLogEntry`) in separate internal UI-only structures.
4. **Bare `<Error>` XML root (no `xmlns`):** Required by AWS SDKs (`core/domain/errors.blood:55-58`). Keep exact canonical HTTP statuses & error codes (including AWS's verbatim `"evalution"` typo).
5. **Single URI encoding for S3 (`core/wire/sigv4.blood:168-182`):** Never double-encode `canonical_uri` (breaks all S3 SDKs and vectors V1–V4).
6. **Preserve non-default ports in canonical `host` (`core/wire/sigv4.blood:146-155`, `core/wire/headers.blood:57-67`):** `bucket.localhost:9000` must keep `:9000` during SigV4 signing; strip port only for bucket routing.
7. **`UNSIGNED-PAYLOAD` in presigned URLs (`core/wire/sigv4.blood:212-218`)** and **no 15-min past-skew rejection on presigned URLs (`app/src/auth.blood:73-74`)**.
8. **Constant-time comparisons (`core/wire/crypto.blood:61-64`, `core/wire/sigv4.blood:221-225`):** Never replace `constant_time_eq` with `==`.
9. **CRC & ETag math (`core/wire/crypto.blood:76-128`, `core/domain/etag.blood:8-16`):** Do not change `CRC64NVME_POLY` (`0x9A6C9329AC4BC9B5`), big-endian packing, or raw 16-byte binary concatenation for multipart ETags.
10. **XXE-free XML & literal CDATA (`core/wire/xml.blood`):** Do not enable DTD/external entity expansion or entity-decode CDATA.
11. **SHA-256 object key hashing (`store/store.blood:90-95`):** Keep key hashing so arbitrary keys can never traverse disk paths; keep `formatVersion = 1` read compatibility for existing legacy object paths.
12. **Web UI offline/CSP invariants (`app/src/ui_assets.blood`, `app/src/ui_pages.blood`, `app/src/ui_tests.blood`):** Do not add CDNs, `url(`, `innerHTML`, `outerHTML`, `eval(`, inline `style=`, or inline `on*=` attributes. Do not edit `THEME_SCRIPT` without updating its pinned SHA-256 hash in `ui_tests.blood`.
13. **Pure Blood / license / architecture boundaries:** Keep `platform/src/server.blood` as the sole module importing `pkg/http`; keep Apache-2.0 SPDX headers; keep Blood version pins (`0.0.24`) synced; do not add `ffi:` blocks or native C sources.
14. **`--no-ui` / `BLOODFS_UI=off` contract:** When disabled, nothing may bind `:9001` and no S3/R2 behavior may depend on UI state.
15. **`bloodfs.*.v1` additive-only JSON contracts:** Never rename or remove existing schema fields; only append additive entries.

---

## Consolidated `[VERIFY-API]` Checklist

Verify these Blood `std` / `pkg` signatures before editing:
- `std.sys.Fs`: atomic rename, `fsync` (file + parent dir), `read_dir` (for temp sweep/GC), `remove_dir` / `remove_dir_all`, `try_lock_path` (`.lock` suffix & `flock` semantics).
- `std.crypto` / CSPRNG: random byte generator for per-process CSRF token; audit status of `std.crypto.{sha256,sha1,md5,HmacSha256,ct_eq}`, `std.hash.{crc32,crc32c}`, `std.enc.{hex_str,hex_decode_vec,base64_str,base64_decode_vec}`.
- `std.num.parse_u64` / `parse_i64` (rejection of `+`, whitespace, `_`); `.to_u16()` / `.to_i64()` wrap vs panic on overflow.
- `str.len` vs `str.len()` (confirm both return UTF-8 byte length), `str.find()` (byte offset vs char index), `str > str` (unsigned bytewise order), `str.trim()` (BOM `U+FEFF`), `str[0..4]` on non-ASCII boundary, `bool` interpolation `"$truncated"`.
- `Vec<(str, str)>.sort()` (unsigned byte order on `(name, value)`), in-place `Vec[idx] = val` mutation, `pair_set(mut pairs: Vec<Pair>, ...)` mutation semantics.
- `pkg/http`: `Reactor.wait_until(ms, .None)` wakeup & `Task.cancel` interruption, `Reactor.close_sockets` listener FD ownership, `Reactor.open(cfg, raw, 10000)` 3rd arg, `Clock.now() / 1_000_000` vs `DateCache.now().ms`, `max_body = 0`, request smuggling (`CL`+`TE`), `Expect: 100-continue`, chunked transfer decoding, slowloris timeouts, per-connection error isolation.
- `blood pkg fetch`: enforcement of `package.lock` `blake3:` hashes.
