# BloodFS Architecture

BloodFS 0.1.0 is a Blood workspace of four packages with compiler-enforced capability
boundaries. Pure protocol and storage logic cannot reach the host; only thin adapter
and composition packages can.

```text
                  ┌──────────────────────────────────────────────┐
  HTTP :9000      │ app/  (package bloodfs, entry bloodfs.main)  │
  S3/R2 only ───▶ │ config · request parse · SigV4 · aws-chunked │
                  │ S3 API layer · responses · CLI · dispatch    │
                  └───────────────┬──────────────────────────────┘
                                  │ services / function calls
        ┌─────────────────────────┼─────────────────────────┐
        ▼                         ▼                         ▼
  platform/ (adapter)       store/ (caps .Fs .Clock)   core/ (caps: [])
  pkg/http server,          in-memory index,           wire: uri, dates,
  Handler service,          index.json persistence,    crypto, checksums,
  BridgeHandler,            object blobs, multipart    xml, headers, sigv4
  listen/serve_service      staging                    domain: model, errors,
  (the only pkg/http user)  format.json  (dep core)    validation, conditions,
        │                                              range, etag, listing
        ▼                                              profile: s3/r2 tables
  Blood std + pkg/http
```

## Workspace members

| Package | Path | Caps | Purpose |
|---|---|---|---|
| `core` | `core/` | none (pure) | Wire formats and domain rules: URI/encoding, dates, CRC32/CRC32C/CRC64NVME/SHA/MD5 helpers, XML DOM over `pkg/xml`, header parsing, SigV4 canonicalization and signing; object/upload metadata, errors, validation, conditional evaluation, ranges, ETags, listing pagination; `s3`/`r2` policy tables. Depends on Blood `pkg/xml` (`.Blood`). |
| `store` | `store/` | `.Fs`, `.Clock` | Storage engine. In-memory maps for buckets, objects, multipart uploads, and CORS configs, persisted to `<root>/index.json`; raw payload blobs and multipart parts on disk (or in memory when `root == ""`). Defines `ObjectMeta` and `UploadMeta`. |
| `platform` | `platform/` | `.Clock`, `.Fs`, `.Net`, `.Process`, `.Random`, `.Scheduler` | The only package that imports Blood's `pkg/http`. `platform.Handler` service, `BridgeHandler` adapting `http.ConnHandler`, `platform.listen(host, port)`, `platform.serve_service(listener, signals, Options)`. |
| `app` | `app/` | host caps | Package `bloodfs`, entry `bloodfs.main`. Configuration, request parsing, aws-chunked decoding, SigV4 authentication, response writing, the S3 API layer, dispatch, and the CLI. |

Workspace grants in `workspace.blood` delegate capabilities to Blood's `pkg/http`:
`http -> schedule [.Clock]`, `http -> tls [.Fs]`, `http -> tls.io [.Fs, .Net]`. The
`toolchain` field pins Blood `0.0.24`; `package.lock` pins the exact package commits and
tree hashes (`http`, `html`, `schedule`, `tls`, `tls.io`, `xml`).

## Request path

1. `pkg/http` accepts the connection on the API port (9000 by default).
2. `platform.BridgeHandler` adapts the connection to `platform.Handler`; the app
   adapter reads the request line, headers, and body within the configured limits.
3. The app parses the request (path-style `/{bucket}/{key}` or
   `<bucket>.localhost`), and authenticates it: SigV4 `Authorization` header or
   presigned query parameters, with an access-key check, clock-skew check (900 s
   default), and constant-time signature comparison via `std.crypto`.
4. `Content-Encoding: aws-chunked` bodies (as sent by the AWS CLI 2.40.3 CRT client)
   are decoded; trailers such as `x-amz-checksum-*` are parsed. Chunk signatures are
   tolerated but not verified.
5. Declared checksums (`Content-MD5` and `x-amz-checksum-{crc32,crc32c,crc64nvme,sha1,sha256}`)
   are verified; checksum values are computed and recorded on stored objects.
6. The S3 operation is dispatched to the API layer, which uses `core/domain` rules and
   profile policy tables, then reads or mutates `store`.
7. Responses are written as S3 XML (success documents carry
   `xmlns="http://s3.amazonaws.com/doc/2006-03-01/"`; errors use a bare `<Error>` root)
   with `x-amz-request-id`, `x-amz-id-2`, and `Date` on every response.

Unsupported operations and subresources return `501 NotImplemented` XML — never HTML,
never a hang, never a silent success. Mistakes in request input must fail as errors;
the wire layer avoids request-controlled traps (which would terminate the process).

## Storage model

For a filesystem data directory `<root>`:

```text
<root>/
├── format.json          { "format_version": 1, "product": "bloodfs", "created_with": ... }
├── index.json           buckets, objects metadata, uploads, CORS configs (atomic replace)
├── objects/<bucket>/<h2>/<h2>/<sha256(key)>   raw object bytes
└── uploads/<bucket>/<uploadId>/part-<N>.part  multipart parts
```

- `ObjectMeta` records bucket, key, size, ETag (unquoted hex; multipart `<md5>-<N>`),
  content type, last modified, stored headers, user metadata, checksums by algorithm,
  checksum type, storage class, part count, part sizes, and part checksums.
- `UploadMeta` records upload ID, bucket, key, initiation time, content type, headers,
  user metadata, checksum algorithm/type, storage class, and parts.
- Mutations write `index.json` through an atomic replace (`std.sys.Fs.write`, fsync,
  rename) after payload bytes are on disk, so a crash leaves the previous index intact.
  There is no bucket or object versioning.
- `BLOODFS_DATA_DIR=memory` (`root == ""`) keeps metadata and payload bytes in memory
  only; everything is lost on exit.
- One server owns a data directory at a time; a lock guards concurrent
  `serve`/`migrate` access. Conditional writes are atomic within the single server
  process; there is no multi-writer mode.

The data format is forward-only. `format_version` 1 is the only format in 0.1.0;
future format bumps will migrate under a lock with a backup and refuse downgrades with
exit code `3` and zero writes (see `docs/UPGRADING.md`).

## Platform server options

`platform.serve_service` uses `http.SignalCycle` and
`Reactor.dispatch_handler_service_sockets` for graceful shutdown. Default options:
max body 64 MiB, max head 16,384 bytes, max 64 headers, idle timeout 60,000 ms, drain
timeout 5,000 ms. `--max-body-bytes`, `--max-head-bytes`, `--max-headers`, and
`--log-format` adjust the corresponding behavior in the app layer.

## Security model

- Binds `127.0.0.1` by default; `--host 0.0.0.0` (or the image's
  `BLOODFS_HOST=0.0.0.0`) is an explicit opt-in. There is no TLS listener in 0.x.
- One configured access/secret key pair; no IAM, ACL, or policy engine. SigV4 exists
  for client compatibility, not as a hardened authorization boundary.
- The data directory is trusted local state; request data never selects arbitrary
  filesystem paths (payload paths derive from `sha256(key)` and validated bucket
  names).
- Logs redact the secret key and signatures. See `SECURITY.md` for scope.

## What may change vs. what is contract

| May change in any release | Stable contract |
|---|---|
| Internal module layout inside `core`, `store`, `app`; `std`/`pkg` usage (confined to `platform` and `core`'s `pkg/xml` dependency) | Wire API: operations, status/error codes, XML shapes, SigV4 acceptance, limits, profile behavior |
| Index file format and in-memory data structures, except that `format.json` gates compatibility | `format.json` semantics, forward-only upgrade guarantee, downgrade refusal, payload layout identity for format 1 |
| HTTP server internals, worker model, logging text, human-readable CLI output | Ports, "no proprietary endpoints on 9000", exit codes, env vars and defaults, `--json` outputs |
| Web console internals: routes, DOM, `/api/*` shapes, HTML generation, polling vs SSE | UI port 9001, loopback binding, `--no-ui`/`BLOODFS_UI=off` guarantee, "no feature depends on the UI" |
| `status`/`logs` commands and MCP sidecar internals | Planned for a later minor; their public surfaces will follow `docs/VERSIONING.md` |

## Web console (in 0.1.0, port 9001)

The console is a second capability-carrying handler layer, `UiHandler`, in
`app/src/ui.blood` (+ `ui_pages.blood`, `ui_assets.blood`), served by
`platform.serve_until_cancelled` on its own loopback listener. It shares the same
`Shared<Mutex<ServerState>>` as `S3Handler`, so it reads and writes through the exact same
`store` calls as the S3 data plane and the Live Request Log polls the same 1,000-entry
in-memory ring. `main.blood` forks the console task inside a scoped `PoolTasks` task and
cancels/joins it when the S3 server drains on SIGINT/SIGTERM. If port 9001 cannot be bound
the console is skipped with a warning and S3 keeps serving; `--no-ui`/`BLOODFS_UI=off`
never starts it. Endpoints (internal, unversioned): `GET /` (single-page HTML shell +
inline CSS/JS assets), `GET /api/state`, `/api/buckets`, `/api/objects`, `/api/object`,
`/api/cors`, `/api/logs?since=N`, `/api/presign`, plus same-origin POST/PUT/DELETE
handlers for buckets, objects and CORS. The console is an unauthenticated admin surface
for local development: it binds loopback only, sends `no-referrer`, restricts Host to
loopback names, and checks same-origin on mutating requests.

## Planned (not in 0.1.0)

- `status` and `logs` CLI commands and a loopback control channel.
- `bloodfs-mcp` stdio sidecar exposing a small set of S3-backed tools.
- Staged metadata migrations with automatic backups when a future `format_version`
  is introduced.

These are roadmap items, not current behavior; nothing on port 9000 or in the 0.1
contract depends on them.
