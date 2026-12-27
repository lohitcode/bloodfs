# 01 — Blood v0.0.24 capability audit for BloodFS

**Scope.** Capability audit of Blood v0.0.24 for building an S3/R2-compatible local-dev object-storage emulator: HTTP server + client, XML, crypto/encoding/time, filesystem, metadata index, supporting packages, CLI/language ergonomics. Research notes only; no production code.

**Evidence base**

| Item | Value |
|---|---|
| Installed compiler | `blood 0.0.24 (store vintage #e480e909)` |
| Source checkout | `/Users/lohit/Documents/blood`, commit `5e11782fa` (2026-12-26) |
| Toolchain assets read | `/Users/lohit/.blood/toolchains/v0.0.24/share/{migrations,skill}` |
| Guides read | `blood guide overview,std,language,ownership,effects,bytes,packages,concurrency,testing,ui,perf,ffi,style,naming,traps` (saved verbatim in `_guides.txt` beside this file) |
| Method | Source/README/guide reading plus `blood show <sym> --sig` to confirm signatures. **No network access, no code changes.** No runtime/compile experiments were run for this report; every claim below is grounded in checked-in source or the compiler's own `show`/`guide` output. |

**Citation convention.** All `path:line` references are relative to `/Users/lohit/Documents/blood` at commit `5e11782fa`. Line numbers are from that commit. `pkg/*` and `std/*` paths are Blood packages/modules; import is by full path (Blood has no `import` statements — `http.Client.execute(...)`, `std.sys.Fs.read(...)`).

**Maturity warning carried by the code itself.** `pkg/http/package.blood:1-2` and `std/crypto/README.md:3-5` declare TLS/crypto "EARLY PRE-ALPHA and UNAUDITED. Do not use them in production." That is acceptable for a local-dev/CI emulator but must be stated in BloodFS docs (plaintext HTTP/1.1 for the data plane; no production TLS claims).

---

## 0. Scorecard

| # | Area | Exists? | Shape in v0.0.24 | Bottom line for BloodFS |
|---|---|---|---|---|
| 1 | HTTP server (`pkg/http`) | Yes | HTTP/1.1 + HTTP/2, three server seams (`Handler`, `App`, `Exchange`), single-threaded poll reactor, SSE, static/range helpers, client + streaming client | Real and capable, but **use the raw `http.Handler` seam for S3 paths**, not the `App`/`Exchange` router; request bodies are buffered (1 MiB default) in every high-level server seam; blocking work must be offloaded |
| 2 | XML (`pkg/xml`) | Scanner only | Bounded incremental XML 1.0 token scanner + entity decode/escape; **no DOM, no writer, no namespace/root validation** | S3 XML response serialization and request-structure extraction must be hand-written; reuse `xml.escape_text` / `xml.escape_attr` and `xml.Scanner` |
| 3 | Crypto / encoding / time | Yes | `std.crypto` (HMAC-SHA256, SHA-256/1, MD5, ct_eq…), `std.hash` (BLAKE3, XXH64, CRC32/CRC32C), `std.enc` (base64/hex/percent), `std.time` (RFC 3339 + civil formatting + HTTP-date parser), `http.date_header`, UUID, `std.sys.Random` | Sufficient for SigV4 v4 signing/verification primitives, ETags, IDs; **no CRC64NVME**, no SigV4 helper, crypto is unaudited |
| 4 | Filesystem | Yes | `std.sys.Fs` service with full file/fd API, atomic temp-write + fsync + rename + dir-sync (`write`, `AtomicFile`, `write_durable`); `std.sys.MemFs` layer + owned `std.test.MemFs` | Strong fit for blob storage; caveats: no handle-relative `open_at`/`O_NOFOLLOW` traversal in `Fs` (documented TOCTOU limit for static serving), no chmod/chown, `MemFs` is test-flavoured |
| 5 | Metadata index | Yes, three options | `pkg/kv` (pure-Blood LSM KV, MVCC, linear `KvDb`), `pkg/bsqlite` (pure-Blood SQLite engine), `pkg/sql` + `pkg/sql/sqlite` (typed SQL, WAL, reader pool) | `sql.sqlite.Open` is the lowest-friction SQL store for buckets/objects/parts/listing; `pkg/kv` is viable for a log-structured metadata store; both need worker-lane offload |
| 6 | Supporting packages | Mostly yes | `config`, `log` (+ `std.Log`), `ratelimit`, `metrics`, `pool`, `semver`, **`verify` (exists, usable in `test_deps`)**, `html`, `ui`/`ui.web`/`tui`, `mcp`+`mcp.stdio` (server only), `schedule`, `cache`, `walk`, `watch` | Most non-core needs are covered; `mcp` has **no client**; `ui.web` is a real Wasm path but heavy; `ui` desktop needs FFI + GPU |
| 7 | Language / CLI | Yes | `@derive(cli.Command)`, signals + graceful drain, `std.Log` + `pkg/log` ring/stderr/file, channels/tasks, `needs`/`fails` + `impl http.Status`, generics/traits/services (no `dyn`) | Good ergonomics; biggest hazards: **traps abort the whole server process (exit 101)**, services are monomorphic, closures can't be stored with captures, `KvDb`/`Shared` are linear |

---

## 1. HTTP server and client (`pkg/http`)

### 1.1 What the package is

- Manifest (`pkg/http/package.blood:6-23`): name `http`; `caps: [.Clock, .Fs, .Net, .Process, .Random, .Scheduler]`; deps `html`, `schedule` (`.Clock`), `tls` (`.Fs`), `tls.io` (`.Fs, .Net`); `test_deps: [Dep { name: "verify" }]`. README (`pkg/http/README.md:1-8`) warns TLS/crypto are pre-alpha/unaudited.
- Module layout: wire parsing and helpers in `pkg/http/http.blood` (1734 lines); HTTP/1.1 connection state machine in `pkg/http/h1/` (`conn.blood`, `response.blood`, `chunked.blood`, `socket.blood`, `fetch.blood`, `outbound_reactor*.blood`, `stream_client.blood`, `egress_reactor.blood`); HTTP/2 in `pkg/http/h2/` (`h2.blood`, `hpack.blood`, `recv.blood`, `send.blood`, `socket.blood`); server reactor/services in `pkg/http/server/`; app-facing seam in `pkg/http/app/`; client in `pkg/http/client/`; SSE helpers `sse.blood`, `sse_writer.blood`; WebSocket `websocket.blood`; forms/cookies `form.blood`; date parsing `date.blood`.
- The README (`pkg/http/README.md`) is current and detailed; it is the best single entry point and matches the source (checked against `http.blood`, `conn.blood`, `routes.blood`, `exchange.blood`, `static.blood`).

### 1.2 Three server seams — pick deliberately

| Seam | Service / trait | Request shape | Body | Response | Routing | Verdict for S3 |
|---|---|---|---|---|---|---|
| **Raw handler** | `http.Handler` trait (`h1/conn.blood:65-76`); served by `serve_handler` (`app/routes.blood:1335`), `serve_on_signals_handler` (`:1959`), `serve_on_signals_handler_plain` (`:1975`), or `Reactor.dispatch_with[_sockets]` (`server/reactor.blood:920-926`) | `handle(mut h, req: WireRequest, rx: [u8], date: [u8], close: bool, mut tx: Bytes)` — `req.head` is the full parsed `RequestHead`; `req.body` is a `Span` into `rx` | **Fully buffered** in `rx` up to `Config.max_body` (default 1 MiB); chunked input already dechunked in place; trailers in `req.trailers` | Writes directly into `tx` (`Bytes`): `write_bytes_response` (`h1/conn.blood:78`), or `ResponseWriter`/`begin_chunks` etc. Whole response is buffered in `tx` until `handle` returns | None — handler implements everything | **Recommended for the S3 data plane.** No router path normalization/rejection; full control over status/headers; raw target/header spans available |
| **App** | `http.App` service (`app/app.blood:345-350`): `routes(mut b: RouterBuilder) fails { RouteConflict }`, `handle(mut req: Request) -> Response`; served by `http.serve(port)` (`server/app_service.blood:839`), `serve_with` (`:846`), `serve_on` (`:869`), `serve_on_signals` (`:881`) | Owned `Request` (`app/app.blood:17-28`) with parsed head, `body_span`, params, `route_id`, `match_status`, `rx: Bytes` | Buffered (`req.body_bytes()` :156) up to route/server `max_body`; `BodyPlan` selects policy (`app/router.blood:138-150`), but `Spool`/`Pipe` fall back to buffered today (`server/app_service.blood:252-274`; `server/exchange.blood:18-19`) | `http.Response` (`app/routes.blood:88-93`): status + content_type + `headers: str` (raw CRLF lines) + `Body` enum (`.Empty`, `.Text(str)`, `.Bytes(Vec<u8>)`, `.SizedEmpty(u64)`) | `http.Router`: static/`{param}`/`*catch-all`; **rejects/normalizes too much for S3 keys** (see 1.3 path table and 1.6) | Fine for admin/control-plane JSON APIs, UI, health, `/_bloodfs/*`; **not** for S3 object paths |
| **Exchange** | `http.Exchange` service (`server/exchange.blood:185-232`), 8 hooks (`routes`, `check_head`, `handle`, `on_send`, `pull`, `pipe_chunk`, `on_upgrade`, `on_close`) | `RequestMeta` (`:62-72`) + `Request` + `CompletedBody` (`.Empty`, `.Buffered`, `.Spooled{path,len}` — `:129-138`; `Spooled` "not yet constructed", :18-19) | Same buffering rules; `handle` returns `Outcome` (`.Reply`, `.Pull`, `.Sse`, `.Pipe`, `.Upgrade`, `.Abort`; :157-183) | Same `Response`/`ResponseHead` plus streaming `Outcome.Pull` (chunked + `Connection: close`), `Outcome.Sse`, `Outcome.Pipe` | Same `Router` | Use only if you need SSE/streaming/worker-offload at exchange level; router still makes it unsafe for raw S3 keys |

Key raw-handler signatures:

```blood
// pkg/http/h1/conn.blood:65-76
pub trait Handler {
    fn check_head(mut h: Self, head: RequestHead, rx: [u8], date: [u8], mut tx: std.bytes.Bytes) -> bool
    fn handle(mut h: Self, req: WireRequest, rx: [u8], date: [u8], close: bool, mut tx: std.bytes.Bytes)
}

// pkg/http/h1/conn.blood:78
pub fn write_bytes_response(mut tx: std.bytes.Bytes, status: u16, content_type: str, body: [u8], date: [u8], close: bool)

// pkg/http/app/routes.blood:1335 (raw handler, no signals; ends when task scope is cancelled)
pub fn serve_handler<H: Handler + ?Discard>(listener: std.os.Fd, mut handler: H, config: Config, max_conns: u64)
    needs { std.sys.Net, std.sys.Poll, std.sys.Clock } fails { std.sys.IoError }

// pkg/http/app/routes.blood:1959 / :1975 (raw handler with graceful signal drain)
pub fn serve_on_signals_handler<H: Handler + ?Discard, T: TickHook + ?Discard>(
    listener: std.os.Fd, mut handler: H, signals: std.sys.SignalWatcher, options: ServeOptions, mut tick: T)
    needs { std.sys.Net, std.sys.Poll, std.sys.Clock, std.sys.Signals } fails { std.sys.IoError }
pub fn serve_on_signals_handler_plain<H: Handler + ?Discard>(
    listener: std.os.Fd, mut handler: H, signals: std.sys.SignalWatcher, options: ServeOptions)
    needs { std.sys.Net, std.sys.Poll, std.sys.Clock, std.sys.Signals } fails { std.sys.IoError }
```

Real handler implementation used by `pkg/http`'s own reactor test (`pkg/http/reactor_tests.blood:1626-1652`): struct `OwnRoutes` implements `Handler::{check_head, handle}` and writes `write_bytes_response(mut tx, 200/404/405, ...)` straight into `tx`; the test drives it with `serve_on_signals_handler::<OwnRoutes, StopAfter>` over a real loopback listener (`:1693-1725`). That is the closest template for BloodFS's S3 handler.

### 1.3 Wire parsing: methods, targets, headers, framing

**Methods — closed enum, unknown = 501.** `http.Method` (`http.blood:30-53`) has exactly `Get, Head, Post, Put, Delete, Patch, Options, Connect, Trace, Query`; `method_name` returns the wire spelling (`:55-57`). An unknown/extension method is refused with `501` by `parse_method_reject` (`:570-580`). `CONNECT` parses but is refused with `501` and connection close before any handler/exchange sees it (`h1/conn.blood:514-519`; `server/app_service.blood:360,370,485`). There is no raw method-string accessor — `req.head.method` is the enum. **S3's methods (GET, HEAD, PUT, POST, DELETE, OPTIONS) are all present; custom extension methods are not supported by the server.**

**Request target validation (parser level).** `target_bytes_ok` (`http.blood:958-963`) validates path octets with `uri_bytes_ok` and query octets with `query_bytes_ok` (`:934-956`): visible ASCII only (0x21–0x7E) with strict RFC 3986 path rules — raw spaces, `#`, `"`, `<`, `>`, `\`, backtick, `{`, `}`, `|`, `^`, non-ASCII and bad `%` escapes are refused (400); `[` `]` allowed only in query. Raw `+`, `//`, `.`/`..`, `%2F` are accepted by the parser. The head parser accepts origin-form, HTTP(S) absolute-form, and `OPTIONS *` (`http.blood` RequestHead docs :85-102; README :180). The parser never decodes or normalizes the path — normalization is the router's or your handler's job.

**Path handling at each layer (S3 key fidelity matters here):**

| Concern | Raw `Handler` (parser only) | `App`/`Exchange` router (`http.Router`) |
|---|---|---|
| `%2F` in path | Preserved as `%2F` bytes; handler decodes | **400 BadTarget** by default anywhere in target (`app/router.blood:2456-2462`, `:2223`). Only an opt-in `{param}` with `ParamEncoding.Encoded` may capture `%2F` (`:117-130`, `:1844-1886`), and even then sub-segments must be non-empty, not end in `.` or space, no `%5C`, no controls — and static/literal/inline-affix/`*catch-all` segments still refuse `%2F` |
| Spaces / `+` / UTF-8 | Raw space and raw non-ASCII rejected by parser (client must percent-encode); `+` literal | Router splits raw bytes, no pre-decoding (`router.blood:6-10`); `+` stays literal |
| Double slashes | Preserved | Distinct empty segments; catch-all captures `"/foo"` after `/assets/` (`router.blood:2336-2344`) |
| Dot segments / trailing `.`/space | Preserved | `*catch-all` rejects traversal/encoded slashes/segments ending in `.` or space (`router.blood:1888-1900`); patterns may not contain `..` |
| Trailing slash | Preserved | Distinct (`/todos` != `/todos/`) (`router.blood:6-10`) |
| Query | `req.head.target` + `path_len`; `http.query_text(rx, head)` (`http.blood:1567`) | Split on raw `?`; bare `#` rejected (`router.blood:2435-2453`) |

**Conclusion:** for S3's `GET /{bucket}/{key}` (and `/{bucket}?list-type=2`, `?uploads`, `?uploadId=`, `?delete`, `?cors`, …) the raw `Handler` seam avoids every router rejection. Decode the key yourself from raw path bytes (percent-decode once; `+` is literal in paths — do not use form decoding; see `std.url.decode_segment`, `std.enc.push_percent_decode`). A raw request target never contains a real space or non-ASCII byte (clients encode them); if a client sends one, the parser answers 400 before the handler.

**Headers (request).** `RequestHead.headers` is a `Span` over raw CRLF header lines; `header_count` is tracked (`http.blood:87-102`). `http.header(rx, head, name)` returns the first case-insensitive match as a `Span` (`:1597`, `http.header_in` `:1694`); `Request.header(req, name) -> Option<str>` is OWS-trimmed UTF-8 or `None` (`app/app.blood:105`; `app/middleware.blood:36`). `Host` falls back to the absolute-form authority (`http.blood:1597-1604`). **Duplicates:** the parser keeps every line and counts them, but there is no public request-side "all values" helper (`TestRes.headers_all` exists only for test responses, `app/testkit.blood:383`). To see duplicates you scan `head.headers` (`rx[span.off..off+len]`) yourself with `http.line_end_of` / `http.header_in` on the remainder (the same trick `RequestMeta`'s traceparent code uses in `server/exchange.blood:76-95`). Head limits: default 8 KiB / 32 header lines (`http.MAX_HEAD=8192`, `MAX_HEADERS=32`, `http.blood:10-14`; `ConnLimits` :22-27) — **S3 presigned URLs and SDK header sets can exceed 32 fields or 8 KiB; raise `Config.max_head` / `Config.max_headers`.**

**Headers (response).** `http.Response.headers` is a raw `str` of CRLF-terminated lines (`app/routes.blood:88-93`); `Response.with_header` replaces (case-insensitive), `with_added_header` appends (duplicates such as `Set-Cookie` preserved), both validate `tchar` names and single-line values (`:335-391`); `HeaderBuf` (`:394-517`) is the validated builder and **refuses framing/hop-by-hop headers** (`Connection`, `Content-Length`, `Transfer-Encoding`, `Trailer`, `Upgrade`) — the server owns framing. Caller's header-name casing is kept as written. In the raw-handler path `ResponseWriter`/`http.push_header(tx, rw, name, value)` (`h1/response.blood:346-362`) writes any valid header, including `Content-Length` (checked for consistency) and `Connection: close`; `write_header_lines` drops forbidden framing lines from `Response.headers` blocks (`app/routes.blood:216-245`).

**Statuses.** `write_response` clamps invalid codes and writes known reason phrases; unknown codes get `"<code> \r\n"` (`h1/response.blood:250-277`); `Response.status` covers 100–505 (`app/routes.blood:264-308`). Arbitrary codes in `100..=599` (206, 304, 412, 416, 403, …) work in all seams; 1xx/204/304 and 205 get bodyless framing rules (`app/routes.blood:1201-1207`). `write_bytes_response` calls `valid_status` and `has_representation` (`h1/conn.blood:78-88`).

**Request bodies (the important limits and features):**

| Feature | Status | Evidence |
|---|---|---|
| `Content-Length` bodies | Yes; refused `413` when over limit, even before body arrives | `h1/conn.blood:28-61` (`Config.max_body`), README :180 |
| `Transfer-Encoding: chunked` | Yes; **one** chunked coding decoded in place; other transfer codings refused `501` (`Rejected` docs `http.blood:64-69`); chunk extensions skipped, chunked wire-byte cap `max_chunked_wire` (default `max_body*2 + 65536`) | `h1/conn.blood`, `h1/chunked.blood`, `http.blood:64-74` |
| Chunked on the standalone sans-I/O helper `http.next_request[_with_limits]` | Refused `501` (not used by the server; server uses `Conn`/`Reactor`) | `http.blood:1468-1492` |
| `Expect: 100-continue` | Handled: `RequestHead.expect_continue` (`http.blood:98`); accepted request gets one interim `100 Continue` after framing/size checks; `Exchange.check_head` can answer early (`app_service`/`exchange.blood:117-127`); `TestReq.expect_continue()` exists (`app/testkit.blood:265`) | README :178; `h1/conn.blood:546` |
| Trailers | Exposed: `WireRequest.trailers` (`http.blood:108-112`), read with `http.header_in(rx, req.trailers, name)`; never override headers | `http.blood:106-111`; README :178 |
| Body buffering | **Entire body contiguous in memory** in `Handler` (inside `rx`) and `App`/`Exchange` (`CompletedBody.Buffered`); default cap **1 MiB** (`Config.max_body = 1048576`, `h1/conn.blood:30-31`) | README :178, :180 |
| Per-route cap | `RoutePolicy.max_body` / `Endpoint.with_max_body` / `@http.<method>(max_body: N)` (`app/router.blood:170-203`; `derive_api.blood:1154-1159`); `Config.max_body` is per server | — |
| `BodyPlan.Spool` (temp-file spool) | Declarable (`@http.put(body_plan: .Spool, max_body: N)`) but **not implemented**: arrives as buffered under the cap | `exchange.blood:18-19`, `:132-135`; `app_service.blood:252-274`; `derive_api.blood:1441-1442` |
| `BodyPlan.Pipe` (incremental request streaming) | Declarable, no runtime lane; falls back to buffered | `app_service.blood:265-274`; README :192 |
| True streaming request read | Only low-level `Conn.begin_body_stream` / `Conn.take_body_chunk` (`h1/conn.blood:1162`, `:1230`; `Phase.Body` `:121-123`; `BodyBegin`/`BodyChunk` types around `:1135-1158`). **No callers outside `h1/conn.blood` and conn tests** — the `Reactor`/`Handler`/`Exchange` paths never use it | grep of `pkg/http` (only `conn.blood`, `conn_tests.blood`, `conn_drain_tests.blood`) |
| No transparent request decompression | Server does not decode `Content-Encoding: gzip` or `aws-chunked`; a SigV4 `STREAMING-…` payload must be decoded/verified by BloodFS itself or refused | README :204 ("no transparent content decompression", stated for h2); no request-decode code in `h1/conn.blood`/`chunked.blood` |

**Consequence for BloodFS PUT/UploadPart:** with the stock server, each request body is one contiguous buffer in memory. That works for small/typical dev objects with `Config.max_body` raised (e.g., 64–256 MiB) but ties peak memory to body size × in-flight PUTs. True streaming uploads require either (a) writing a custom connection loop around `http.Conn` using `begin_body_stream`/`take_body_chunk` (the primitives and tests exist; the reactor integration does not), or (b) accepting the buffering limit and documenting it. `BodyPlan.Worker` does not change buffering; it offloads handling after the body is buffered.

### 1.4 Responses, HEAD, keep-alive, timeouts, connection limits

- **Keep-alive/pipelining:** HTTP/1.1 keep-alive by default unless `Connection: close`; HTTP/1.0 only with `Connection: keep-alive` (`http.blood:85-102`). Pipelined answers are bounded by `PIPE_CAP = 262_144` bytes (`h1/conn.blood:87-90`); `Config.max_requests` caps requests per connection (`0` unlimited); idle connections drop their buffer (`IDLE_CAP 2048`).
- **Timeouts (`Config`, `h1/conn.blood:28-61`):** `idle_ms=60000` (whole request arrival budget from connection open/last answer; request bytes don't extend it), `read_progress_ms=0` (max gap between arriving chunks; `0` off), `write_ms=30000`, `linger_ms=2000`, `linger_max_bytes=0`, `max_head=8192`, `max_headers=32`, `max_body=1048576`, `max_chunked_wire=0`. `max_requests=0`. `max_conns` defaults to `MAX_CONNS = 10000` (`app/routes.blood:1368`); `ServeOptions.max_conns` (`:1500-1507`); `queue_at_cap` pauses the listener instead of closing excess accepts (`h1/conn.blood:60`).
- **Keep-alive with `Outcome.Pull`:** a `Pull` response is chunked **and adds `Connection: close`** on HTTP/1.1 (`server/exchange.blood:492-514`), so streamed object GETs would not be reusable connections. `Outcome.Reply` keeps the connection alive.
- **HEAD:** the server passes `HEAD` to handlers; `App`/`Exchange` write via `BodyMode.HeadOnly` preserving `Content-Length` while omitting the body (`app/routes.blood:1182,1201-1208`; `PreparedReply` omits HEAD bodies, `h1/response.blood:534-575`); router auto-answers HEAD from GET when no explicit HEAD route (`router.blood:2346-2350`). A raw `Handler` must check `head.method is .Head` and omit body bytes itself (`write_bytes_response` does not strip a body for HEAD).
- **Streaming responses:**
  - Raw `Handler`: `http.begin_response(tx, status, date) -> ResponseWriter` (`h1/response.blood:296`), `http.push_header(tx, rw, name, value)` (`:346`), `http.begin_body` (`:374`), `begin_body_sized(tx, rw, len) -> ResponseBody` (`:382`), `finish_headers` (`:416`), `end_response` (`:424`), `begin_chunks(tx, rw) -> ChunkWriter` (`:780`), `write_chunk` (`:791`), `finish_chunks(tx, w, trailers)` (`:807`); `ResponseWriter.sse` (`:495`), `ResponseWriter.chunked` (`:503`), `PreparedReply.new` (`:556`), `PreparedReply.write` (`:568`). **These write into the in-memory `tx` buffer**; `handle` returns, then the reactor flushes `tx`. So `begin_chunks` produces correct chunked wire bytes but does not stream incrementally to the socket across reactor turns.
  - `Exchange`: `Outcome.Pull { head, flight }` + `Exchange.pull(meta, flight, mut out) -> PullStep` (`.More/.Wait/.Done/.Abort`) streams incrementally across reactor turns under backpressure (`EXCHANGE_PULL_HIGH_WATER = 65_536`, `exchange.blood:518`), chunked + close; `Exchange.on_close` is notified. With `TestServer` `Wait` truncates.
  - `StaticReply.write_head(head, tx, date, close)` (`server/static.blood:1411`) writes status/headers/`Content-Length` and leaves body bytes to the caller — README/doc says "ready for `std.sys.Net.sendfile`" (`:1405-1410`). `std.sys.Net.sendfile(fd, file, offset, len)` exists (`std/sys/net.blood:204-209`) and uses kernel `sendfile(2)` when `Fs.native_fd` is a witness. **But** `Response`/`Exchange`/`App` have no sendfile hook; a zero-copy GET needs a custom reactor loop or a different server loop. `StaticReply.into_response(max_bytes)` buffers and returns `413` past `max_bytes` (`static.blood:1534-1545`; default `FileOptions.max_buffered_bytes = 16_777_216`, `:100`).
  - `PreparedReply.new(status, content_type, move bytes)` / `.write(tx, date, close, mode)` (`h1/response.blood:550-575`) caches a pre-serialized head for immutable replies; HEAD never copies the body. Upgrade helpers: `http.write_upgrade_response` (`:322`), `http.write_websocket_upgrade` (`:335`).
- **Range / conditional helpers (not S3-specific):** `server/static.blood` provides `check_conditions(...)` (`:306`), `parse_byte_range(header, size) -> ByteRangeResult` (`:445`; single range only; multi-range/unsupported → `.Ignore`; unsatisfiable → `.Unsatisfiable`), `if_range_matches` (`:540`), `open_static_file(root, raw_path, req, options) -> StaticReply` (`:1210`), `serve_file(...)` (`:1547`). `file_etag(len, modified)` emits **weak** `W/"…"` tags (`:180-199`) and the docs explicitly say strong `If-Match`/`If-Range` needs a proven strong validator. `check_conditions` implements RFC 9110 precondition ordering for GET/HEAD with `If-Match`/`If-None-Match`/`If-Modified-Since`/`If-Unmodified-Since`; read the signature and semantics at `:250-404` before reuse for S3 (`If-Match` strong vs `If-None-Match` weak; PUT conditional semantics differ from GET). These are useful parsing helpers, **not** an integrated S3 range/conditional implementation.
- **`Response` body helpers:** `Response.text/json/status/empty/no_content/bytes/wrong_method` (`app/routes.blood:247-328`), `Response.with_header/with_added_header/with_content_type/with_headers/header` (`:335-391,513-524`), `Response.html(status, html.Html)` (`pkg/http/html.blood:5-12`), `Response.error_json(status, code, message)` (`app/error_response.blood:131`), problem+json helpers (`app/problem.blood`).

### 1.5 Concurrency model — single-threaded reactor, blocking work must be offloaded

- The server is a **non-blocking poll reactor** (`server/reactor.blood`, `server/reactor_stream.blood`, `server/uring_reactor.blood` on Linux io_uring when available). The code says it plainly: *"Because Blood's single-threaded HTTP reactor is non-suspending, each route declares up front whether the server should refuse/discard its body, buffer it in memory, spool it to bounded temporary storage, pipe it incrementally, or dispatch it to the `OffloadQueue` worker lane."* (`app/router.blood:126-132`). `Exchange` is deliberately non-`shareable` so single-threaded handlers keep local state (`server/exchange.blood:8-11`).
- **Worker lane:** routes declared with `BodyPlan.Worker` are handed to a `http.WorkerHandler` layer when a `WorkerLane` is provided (`http.WorkerLane.FromPool(pool)` needs `http.SseHub`; `http.WorkerPool.new(config)` needs `std.tasks.Tasks`; `WorkerPool.run(pool)` runs on worker tasks you fork in a `scope`). `server/worker.blood:1-38`, `:45-58`, `:661`, `:749`, `:862`; real wiring in `examples/llm-gateway/src/main.blood:131-232` (`Exchange.Gateway` + `WorkerHandler.Gateway` + `scope { fork { pool.run() } ... provide { http.SseHub.None, WorkerHandler.Gateway(origin) } { provide { http.WorkerLane.FromPool(pool) } { provide { Exchange.Gateway, http.Ticker.None, http.PipeLane.Live(pipe) } { srv.run() } } } }`). Worker `Outcome.Reply` is capped at `DEFAULT_WORKER_MAX_RESPONSE_BYTES = 16 MiB` serialized; non-Reply worker outcomes close the connection; overload sheds `503` (`worker.blood:1-38`).
- **Raw `Handler` has no worker lane.** If BloodFS uses `serve_handler`/`serve_on_signals_handler`, filesystem/db work in `handle` runs on the reactor thread and stalls every other connection. Options: keep handler work small (memory metadata + direct syscalls) and treat latency as part of the design; or run N separate server processes/threads with `SO_REUSEPORT` (`listen_shards`, `app/routes.blood:1434`; `serve_sharded_until` :1820) sharing storage; or build on `Exchange` + `WorkerHandler`/`WorkerPool` for the data plane while keeping a raw-path front router; or write a custom loop. Given a local-dev emulator, a small number of shards or an Exchange+Worker design is the realistic route if fsync-heavy PUTs shouldn't stall GETs.
- `std.tasks` scoped tasks: `scope { fork { … } }`, `all`, `race`, `with_timeout`; `PoolTasks` for OS threads (`blood guide concurrency`).

### 1.6 Routing and virtual-host (`bucket.localhost`) routing

- `http.RouterBuilder` / `http.Router`: `RouterBuilder.new()` (`router.blood:451`), `.add(mut b, method, pattern, id, policy: RoutePolicy = …) fails { RouteConflict }` (`:505-515`), `.add_stream` (`:519`), `.add_with_plan` (`:528`), `.compile(move b) -> Router fails { RouteConflict }` (`:572`). Patterns: static, `{param}` (one segment), inline affixes, terminal `*catch-all`; 16-capture limit; route ids unique; `GET` auto-serves `HEAD` for reply routes (`:2346-2350`).
- **`HostRouter`** (`app/host_router.blood`) exists: exact DNS / IPv4 / bracketed IPv6 / single-label wildcard `*.example.com` with exact > wildcard > default precedence, optional TLS SNI agreement (`421` on mismatch), zero-alloc lookup. API: `HostRouterBuilder.new` (`:602`), `.add_host` (`:629`), `.set_default` (`:684`), `.compile` (`:698`); `HostRouter.select_host(h, sni, host) -> HostSelect` (`:783`), `.match_bytes` (`:811`), `.match_target_bytes` (`:837`). **It is not referenced anywhere else in `pkg/http`** (grep: only `host_router.blood` itself) — `http.serve`/`BoundServer`/`Exchange`/`App` do not consult it. There is no built-in virtual-host dispatch.
- Workaround for BloodFS: in the raw `Handler`, read the `Host` header (`http.header(rx, head, "Host")`, absolute-form authority handled), strip `:port`, ASCII-lowercase, strip one trailing dot, and decide path-style vs virtual-host style: host `localhost`/IP/configured base domain → path-style (`/{bucket}/{key}`); `<bucket>.<base>` → bucket from first label and key from the whole path. This is ~30 lines and gives exact S3 semantics. (DNS: `*.localhost` resolving to loopback is a client/OS concern — document path-style as default and virtual-host as opt-in.)
- Possible hybrid: run a `HostRouter`-style dispatch yourself in the raw handler but keep S3 key decoding raw; or use `App`/`@derive(http.Api)` only for `/healthz`, `/_bloodfs/*`, UI routes, mounted before the S3 catch-all in your own handler.

### 1.7 SSE (for a live log UI)

SSE is first-class, in three forms:

1. **Low-level writer:** `http.begin_event_stream(tx, status, date)` (`sse_writer.blood:81`), `http.sse_event(mut out, event, id, data)` (`:86`), `SseWriter.{from_response, begin, event, send, patch_elements, keepalive, finish}` (`:19-75`); parser `http.SseParser.{new, step, feed}` (`sse.blood:25-116`; limits `SSE_LINE_MAX=1 MiB`, `SSE_DATA_MAX=4 MiB` `:11-14`).
2. **Exchange `Outcome.Sse { head, config: SseConfig, flight }`** (`exchange.blood:168-172`): live stream across reactor turns; subscribe connections via `http.SseHub.subscribe(conn_id, topic)` (`server/sse_hub.blood:61-112`), publish `SseFrame.data(...)` (`:42-53`); `SseHub.Memory(config)` layer needs `std.sys.Random` and attaches to one reactor (`:460-478`). `SseConfig { max_queue_bytes=262144, heartbeat_ms=0, write_timeout_ms=0 }` (`reactor_stream.blood:61-73`).
3. **`StreamHandler` trait** (`reactor_stream.blood:188-201`): `handle(mut h, id: ConnId, req, rx, date, close, mut tx) -> StreamAction` (`.Respond`, `.StartSse { config }`, `.UpgradeDetach`), plus `on_stream_close`; driven by `Reactor.dispatch_stream[_sockets]` (`:977-984`) or `StreamApp` service + `Reactor.dispatch_stream_service` (`app_service.blood:54-67,696-703`). Live pushes via `Reactor.push_sse[_sockets]` (`reactor_stream.blood:1011-1016`).

For a log UI: `SseHub.Memory` + `Outcome.Sse` (if using Exchange) or `StreamHandler`/`StreamApp` gives real incremental SSE; a raw `Handler` can only produce a whole buffered SSE response (fine for polling, not live). Alternatively the UI can poll a JSON/HTML endpoint backed by `log.Ring.Buffer.snapshot()`.

### 1.8 HTTP client (for `bloodfs-mcp`, CLI status, tests)

Yes, `pkg/http` includes a full client.

- **Service `http.Client`** (`client/service.blood:134-140`): `open(req) -> OpenedResponse fails { ClientError }`, `read_body(mut handle, max_bytes) -> ClientBodyChunk`, `close_body(move handle)`, `execute_all(reqs: [ClientRequest], max_in_flight: u64) -> Vec<Result<ClientResponse, ClientError>>` (`:167`). Helpers: `Client.execute(req) -> ClientResponse` (`:333`), `Client.get(url, options = RequestOptions{})` (`:365`), `post/put/patch/delete/head` (`:371-395`), `execute_with_redirects/retry/retry_and_redirects` (README :64).
- **`ClientRequest`** (`client/request.blood:224-232`): `new(method, url)`, `get/post/put/patch/delete/head` (`:234-267`), `with_header`/`with_added_header`/`with_bearer` (`:281-300`), `with_json_body`/`with_json<T>`/`with_text_body`/`with_bytes_body` (`:322-346`), `with_timeout(ClientTimeout)` (`:351`), `with_max_response_bytes(n)` (`:357`; default `CLIENT_DEFAULT_MAX_RESPONSE_BYTES = 8 MiB`, README :60). Body is a buffered `ClientBody { Empty, Bytes, Text, Json }` (`:45-50`) — uploads are buffered in memory, no streaming request body API on `Client`. `Method` is the same closed enum (no arbitrary methods).
- **`http.ClientResponse`** (`client/request.blood:399-404`): fields `status: u16`, `headers: ClientHeaders`, `body: Vec<u8>`, `method`, `url`; helpers `.is_ok()`, `.bytes()`, `.text()`, `.json<T>()`, `.header(name)`, `.filter_status_ok()` (`:408-475`).
- **Layers:** `http.Client.Host` bundle = `{ std.sys.Host, std.tasks.PoolTasks, http.DnsLookup, http.Client.Live }` (`client/live.blood:871`; README :42) and `http.Client.Live` (`client/live.blood:845`) need host services + `http.HostLookup` + `std.tasks.Tasks`; `http.ClientFetch(ClientFetchConfig)` single-shot HTTP/1.1, no pooling, buffers (`client/live.blood:24-38,810`; needs `std.sys.Host, http.DnsLookup` or `HostLookup`); `http.Client.Reactor(ClientReactorConfig)` streaming + keep-alive pooling over a `std.sys.Poller` (`h1/outbound_reactor.blood:28-53,3297`; default caps 64 conns/host, 256 MiB buffered); `http.Client.Stub` for tests (`client/stub.blood:605`); wrappers `BaseUrl`, `DefaultHeader`, `Bearer`, `Cookies`, `Redirects`, `Retry`, `Decompress` (`client/layers.blood:366-1151`, `decompress.blood:1601`).
- **Fail-closed defaults for local HTTP:** `ClientFetchConfig`, `ClientReactorConfig` and `StreamConfig` all default `allow_http: false` and `allow_private_ips: false` (README :62; `client/live.blood:24-30`; `h1/outbound_reactor.blood:28-31`; `h1/stream_client.blood:52-56`). A client talking to `http://127.0.0.1:9000` or `localhost` must set **both** `with_allow_http(true)` and `with_allow_private_ips(true)` (or the struct fields). Also provide `http.HostLookup` (e.g., `http.DnsLookup` needs `std.sys.Dns`; `http.LiteralLookup` `h1/fetch.blood:169`).
- **Streaming client:** `http.HttpStream.open(req, StreamConfig) -> HttpStream`, `open_with_cancel`, `open_tls`, `open_fd` (`h1/stream_client.blood:1326-1405`); `status/minor/is_ok/framing/headers/header/raw_headers/reply_head` (`:1408-1423`); `next_chunk(mut s) -> Option<Vec<u8>>` (`:1661`), `next_sse`, `read_all_bytes`, `read_all_text`, `close` (linear, `defer HttpStream.close(move s)`); `http.stream_request_body(req, config, on_chunk: |[u8]| -> bool) -> ReplyHead` (`:1768-1790`) streams *response* bodies to a callback (request body still buffered). `http.get_text` (`:2042`). Good enough for `bloodfs-mcp` calling S3 and for the CLI `status` command; default request timeout in `ClientTimeout` is 10s connect / 30s headers / 60s total / 30s idle (`request.blood:13-43`).
- **In-memory test seam:** `http.Call.Loopback` (`client/call.blood:232`) hands typed-client calls to an `App` without sockets; `http.Client.Stub(.empty())` + `http.ClientStubCtrl.on_get(...)` for tests (README :24-38); `TestReq`/`TestRes`/`call_req`/`call_raw`/`TestServer` (`app/testkit.blood`; `server/exchange.blood:2091-2116`).

### 1.9 Real usage examples in-tree

- Service + derived API + typed client + loopback test: `pkg/http/README.md:12-58` ("Notes" example: `@derive(http.Api) service Notes`, `layer Notes.Memory: Notes`, `provide { std.sys.Host, Notes.Memory, Notes.Http.App } { http.serve(8080)? }`, test with `http.Call.Loopback`).
- Raw `http.App` layer: `pkg/http/README.md:101-115` (`App.Hello` with `b.add(.Get, "/", 0)`, `http.unmatched_response(req)`).
- Signals + listener: `pkg/http/README.md:84-98` (`let listener = http.listen(8080)?; let signals = std.sys.Signals.open([.Int, .Term])?; http.serve_on_signals(listener, signals, http.ServeOptions {}, { _ => .Continue })?`).
- `Exchange` + `WorkerPool` + `PipeLane` reverse proxy with 1024 streams: `examples/llm-gateway/src/main.blood` (`Exchange.Gateway` :114-130; `WorkerHandler.Gateway` :132-142; bind/run :194-232).
- `http.App` + `sql.sqlite` real app: `bench/everyday/todobackend/main.blood` (`TodoService` layer :1047, `http.serve(3000)` :1077).
- `http.App` + `std.sync.Channel` tick-driven shutdown + `serve_with`: `bench/everyday/webhook-hub/main.blood:313-330,386-417,627-645`.
- Raw `Handler` + `serve_on_signals_handler`: `pkg/http/reactor_tests.blood:1626-1725`.
- `http.serve_on` / `BoundServer` / `serve_exchange_on`: `bench/io-uring/src/server.blood:40-85,250-260,359-426`.

### 1.10 Gaps & workarounds (HTTP)

| Gap | Impact | Workaround / decision |
|---|---|---|
| `App`/`Exchange` router rejects `%2F`, dot/trailing-dot/space segments in catch-alls, etc. | Cannot express arbitrary S3 keys through `http.App` | Implement S3 data plane behind raw `http.Handler` (`serve_on_signals_handler[_plain]`); keep `App` for admin/UI only |
| No arbitrary HTTP methods (closed `Method` enum; unknown = 501; `CONNECT` = 501) | Custom/extension methods unsupported | Not needed for S3; document |
| Request body fully buffered; `BodyPlan.Spool`/`Pipe` not implemented; default 1 MiB | Large PUT/UploadPart memory blow-up; low default cap | Raise `Config.max_body`; use `@http.max_body` only on control-plane routes; or write custom `Conn` loop with `begin_body_stream`/`take_body_chunk` (unwired, real work) |
| SigV4 streaming payloads (`aws-chunked`, `STREAMING-…`) not decoded | Some SDK upload paths (TLS/streaming checksum mode) send them | Decode `Content-Encoding: aws-chunked` + `x-amz-decoded-content-length` yourself, or reject streamed-signing and document non-streaming signature mode; test with boto3/aws-sdk clients |
| Single-threaded reactor; raw `Handler` has no worker offload | fsync/metadata work blocks GET/HEAD latency | Shard processes with `SO_REUSEPORT` (`listen_shards`/`serve_sharded_until`), or `Exchange` + `BodyPlan.Worker` + `WorkerPool` (bounded 16 MiB buffered replies) |
| `Outcome.Pull` adds `Connection: close` (HTTP/1.1) | Streaming GETs don't reuse connections | Use `Outcome.Reply` for objects that fit memory; accept close for streamed ranges/objects |
| No zero-copy sendfile path from `Response`/`Exchange` | Large GETs buffered in `tx`/`Response` | Custom loop with `StaticReply.write_head` + `std.sys.Net.sendfile`; or bounded object sizes for the emulator; `Outcome.Pull` chunked streaming as middle ground |
| `HostRouter` not wired into serve | No built-in `bucket.localhost` routing | Implement Host parsing in your handler (see 1.6); optional single wildcard label rule |
| Request headers default max 32 lines / 8 KiB head | Presigned URLs and SDK headers can exceed | Raise `Config.max_headers`/`Config.max_head` |
| No request-side "all header values" helper | Duplicate header handling manual | Scan `head.headers` span / repeated `http.header_in` |
| SSE only live via `Exchange.Outcome.Sse`/`StreamHandler`/`SseHub` (router restrictions apply) or `StreamApp`; raw `Handler` can't stream live | Live log UI through raw handler | Serve the UI/SSE routes on a separate `App`/`Exchange`/`StreamHandler` listener, or poll the ring buffer; or implement SSE manually with `Conn` |
| Client can't stream request bodies; `http.Client` buffers bodies/responses (default 8 MiB) | MCP/CLI uploading large objects buffers | Fine for control ops; for big PUT use `HttpStream`? (still buffered request body) → write raw request on `std.sys.Net` or use `Client` with raised `max_response_bytes`; document |
| Client refuses cleartext + loopback by default | `http://127.0.0.1` fails unless configured | Set `allow_http: true` + `allow_private_ips: true` in `ClientFetchConfig`/`ClientReactorConfig`/`StreamConfig` |
| TLS 1.3 + crypto unaudited | No production TLS | Plain HTTP on loopback by default; `--tls` experimental or out of scope |
| Traps in handlers abort the process (exit 101) even on `WorkerPool` (README :152-160) | One malformed input hitting `v[i]`/`+`/`s[a..b]` takes the server down | Only checked APIs on untrusted data: `v.get`, `checked_add`, `std.bytes.to_str`, `std.num.parse_*`, `parse_byte_range`, `std.bytes.validate_utf8`; never `[i]`/slicing `str` on input |

---

## 2. XML (`pkg/xml`)

**Exists, scanner only.** `pkg/xml/package.blood:1-8`: *"a bounded, incremental XML 1.0 token scanner, attribute reader, entity decoder and escaper … Pure Blood: no capabilities, no FFI and no external entity load."*

| API | Signature / location |
|---|---|
| Scanner | `xml.Scanner` (`pkg/xml/scanner.blood:43`); `Scanner.new()` (`:55`), `Scanner.with_options(opts)` (`:60`), `push(mut s, chunk: [u8])` (`:82`), `try_push(mut s, chunk) fails { Error }` (`:102`), `finish(mut s)` (`:124`), `buffer(s) -> [u8]` (`:130`), `offset(s)` (`:136`), `buffered_bytes(s)` (`:142`), `next(mut s) -> Step fails { Error }` (`:257`) |
| Tokens | `TokenKind { Text, StartTag, EndTag, EmptyTag, Comment, Cdata, Pi, Declaration }` (`pkg/xml/types.blood:6-22`); `Token` (`:24`); `Token.qualified/local/prefix/named/content/attrs/attr/attr_qualified` (`:454-764`); `Attributes.next(mut a, buf) -> Option<Attribute>` (`:586`); `Attribute.qualified/local/prefix/named/raw_value/value` (`:770-799`) |
| Options | `Options { max_token_bytes = 16 MiB, max_attributes = 65536, max_buffer_bytes = 0 (→ 2× max_token), reject_duplicate_attrs = true }` (`types.blood:71-80`, README :21-24) |
| Steps/errors | `Step { Token { token }, NeedMore, Eof }` (`types.blood:114`); `Error { Malformed{at,fault}, Truncated{at}, TooLarge{at,cap}, TooManyAttributes{at,cap}, WrongState{at} }` (`:103-112`) |
| Entities/escaping | `xml.decode(src: [u8]) -> str` (`entities.blood:133`), `xml.decode_into(src, mut out: Bytes)` (`:120`); `xml.escape_text(mut out: Bytes, s: str)` (`:360`), `xml.escape_attr(mut out: Bytes, s: str)` (`:364`) — predefined entities + numeric refs; no DTD/external entities; scanner returns `<!DOCTYPE>` as scanned bytes and leaves `&xxe;` literal |

**What it explicitly does not do** (`pkg/xml/README.md:94-99`): build a tree, match start/end tags, resolve namespace bindings, validate a single root, interpret DTD/entity declarations, XML §2.11 CRLF normalization, §3.3.3 attribute whitespace normalization, or strip a UTF-8 BOM. There is **no XML writer/DOM elsewhere** in `std` or `pkg` (no `std.xml`; `pkg/html` is HTML-specific: sealed `Html/Css/Js/Url`, `html"..."` interpolator, entity decoder, context-aware escapers — `pkg/html/README.md:1-12`; `std.json` exists but not XML).

**What BloodFS must build itself:**

1. **Response serializer.** Small functions over `std.bytes.Bytes`: `push_xml_decl`, element open/close with namespace (`xmlns="http://s3.amazonaws.com/doc/2006-03-01/"`), text via `xml.escape_text`, attributes via `xml.escape_attr`, and `encoding-type=url` key encoding via `std.enc.push_percent`. Shapes needed: `ListAllMyBucketsResult`, `ListBucketResult` (v1+v2), `ListMultipartUploadsResult`, `ListPartsResult`, `InitiateMultipartUploadResult`, `CompleteMultipartUploadResult`, `CopyObjectResult`, `CopyPartResult`, `DeleteResult`, `LocationConstraint`, `AccessControlPolicy`/CORS XML, and the S3 `<Error><Code>…</Code><Message>…</Message><Resource>…</Resource><RequestId>…</RequestId></Error>` body (bare `<Error>` root, no xmlns — botocore requirement captured in `03-s3-r2-protocol.md:24`). Hand-rolled XML emission is straightforward and avoids a DOM dependency.
2. **Request parsing.** Use `xml.Scanner` in a small state machine and extract only the expected structure:
   - `DeleteObjects`: `<Delete><Object><Key>…</Key>[<VersionId>…]</Object>…<Quiet>true|false</Quiet></Delete>` (keys may contain XML-escaped chars incl. `&#xD;`/`&#xA;`; `Attribute.value`/`decode` handle numeric refs; text tokens come raw — decode entities on `Text` tokens with `xml.decode`).
   - `CompleteMultipartUpload`: `<CompleteMultipartUpload><Part><ETag>…</ETag><PartNumber>…</PartNumber>…</Part>…</CompleteMultipartUpload>`.
   - `PutBucketCors`: `<CORSConfiguration><CORSRule><AllowedOrigin>…</AllowedOrigin><AllowedMethod>…</AllowedMethod><AllowedHeader>…</AllowedHeader><ExposeHeader>…</ExposeHeader><MaxAgeSeconds>…</MaxAgeSeconds></CORSRule>…</CORSConfiguration>`.
   - Optional: `CreateBucketConfiguration` (`LocationConstraint`), lifecycle XML (if implemented).
   - Reject malformed XML with `MalformedXML` (400) using `xml.Error`; enforce your own body-size cap before scanning; duplicate/unknown elements are your policy (the scanner rejects duplicate attributes by default and returns `TooManyAttributes`/`TooLarge` errors; note a scan error poisons the scanner → return 400 and stop).
   - A tiny tree builder (element name + attrs + children/text via `Vec`) on top of `Scanner` is ~150 lines if you want generic traversal; namespace resolution is not needed for S3 request bodies (unprefixed elements, default namespace ignored).
3. **Not needed:** DTD/entity expansion (never load external entities — scanner doesn't), XPath, schema validation. `xsi:type` is not used by the S3 subset listed in `03-s3-r2-protocol.md`.

**Gaps & workarounds:** no DOM/writer → hand-write as above; `xml.Scanner` is pull-based over chunks with `push`/`try_push`; remember `Token` spans are invalidated by the next `push` (README :28-30), so copy names/values you keep. For responses you can skip `pkg/xml` entirely except for escaping (`xml.escape_text`/`escape_attr`). XML entity decode of text: `xml.decode(token.content(buf))` replaces ill-formed bytes with U+FFFD; for strict key fidelity from `DeleteObjects`, validate UTF-8 (`std.bytes.validate_utf8`) and fail `MalformedXML` on invalid bytes instead of letting `decode` substitute. (S3 keys must be valid UTF-8.)

---

## 3. Crypto, encoding, time, IDs, number parsing

All under `std.*`; all plain functions/types (no service to `provide`; only `std.sys.Random`/`Clock` where noted). **Crypto is unaudited/pre-alpha** (`std/crypto/README.md:3-5`, `pkg/http/package.blood:1-2`) — fine for a local emulator; say so.

### 3.1 Crypto (`std.crypto`)

| Need | API (file:line) |
|---|---|
| HMAC-SHA256 (SigV4) | `std.crypto.hmac_sha256(key: [u8], data: [u8]) -> [u8; 32]` (`std/crypto/hmac.blood:706`); streaming `std.crypto.HmacSha256.new(key)` (`:189`), `.update(mut m, data)` (`:208`), `.finish(mut m) -> [u8; 32]` (`:258`), `.fork`, `.wipe`; `hmac_sha256_into(key, data, mut out)` (`:584`); `hmac_sha256_verify(key, data, tag) -> bool` (constant-time via `ct_eq_fixed`, `:742-749`) |
| HMAC-SHA1 / SHA384 / SHA512 | `hmac_sha1`, `hmac_sha384`, `hmac_sha512` and `_into`/`_verify` variants (`hmac.blood:492-770`) |
| SHA-256 (streaming, payload hashes) | `std.crypto.sha256(data) -> [u8; 32]` (`sha256.blood:195`), `sha256_into` (`:173`), `Sha256.new()` (`:67`), `.update(mut h, data)` (`:99`), `.finish(mut h) -> [u8; 32]` (`:165`), `.finish_into`, `.reset`, `.wipe` |
| SHA-1 / SHA-512 / SHA3 | `sha1(data) -> [u8; 20]` (`sha1.blood:549`; streaming `Sha1` :337-483); `sha512`/`sha384` (`sha512.blood:701-708`); `std.crypto.sha3.*` (`sha3.blood`) |
| MD5 (S3 ETag, single-part & multipart MD5-of-MD5s) | `std.crypto.md5(data: [u8]) -> [u8; 16]` (`md5.blood:155`), `md5_into(data, mut out)` (`:126`); **no streaming `Md5` type** — hash concatenated buffered bytes or accumulate multipart part MD5s yourself |
| Constant-time compare | `ct_eq(a, b) -> bool` (`ct.blood:24`; length-dependent caveats in doc `:15-23`), `ct_eq_fixed(a, b) -> bool requires a.len == b.len` (`:44`), `ct_select_u64`, `ct_copy_if` etc. |
| Other | AES-GCM, ChaCha20-Poly1305, Ed25519, X25519, HKDF, PBKDF2, scrypt, Argon2, BLAKE2b/s, SipHash (`std.crypto.*`; not needed for S3 core) |

SigV4 building blocks all exist: canonical request SHA-256 (`Sha256`), string-to-sign HMAC chain (`HmacSha256`), hex (`std.enc.hex_str`), constant-time signature compare (`ct_eq`/`hmac_sha256_verify`), presigned expiry via `std.time`. No SigV4 helper exists — write `sigv4.blood` (canonical URI/query/headers rules, chunked `STREAMING-AWS4-HMAC-SHA256-PAYLOAD` if supported) and test against the capture vectors in `_scripts/sigv4_vectors.py` (see sibling research files).

### 3.2 Hashes / checksums (`std.hash`, `std.hash_fast`)

| API | Location |
|---|---|
| BLAKE3 | `std.hash.blake3(bytes) -> [u8; 32]` (`std/hash.blood:1983`), `Blake3` streaming (`:1052-1611`), `blake3_derive_key` (`:2106`). README warning: BLAKE3 is under the crypto warning |
| XXH64 | `std.hash.xxh64(data, seed) -> u64` (`hash.blood:2284`), `Xxh64` (`:2200-2264`) — used by kv WAL |
| CRC32C | `std.hash.crc32c(d) -> u32` (`hash.blood:2440`), `crc32c_from(crc, d)` (`:2448`) |
| CRC32 (IEEE) | `std.hash.crc32(d) -> u32` (`std/hash_fast.blood:59`), `crc32_from` (`:71`) |
| Missing | **CRC64NVME** (R2 supports `CRC64NVME` full-object; see `00-orchestrator-web-notes.md` / `03-s3-r2-protocol.md`). Implement if R2 parity for `x-amz-checksum-crc64nvme` is required; otherwise omit CRC64NVME responses and reject/ignore that header like R2 does for unsupported composite checksums. Also no streaming MD5 (see above) |

### 3.3 Encoding (`std.enc`, `std/enc/*.blood`)

| API | Location |
|---|---|
| Enums | `std.enc.Base64 { Standard, StandardNoPad, Url, UrlNoPad }` (`std/enc.blood:9-15`), `Base64Mode { Strict, Lenient }` (`:18-24`), `Base32` (`:30-36`), `PercentSet { Component, Path, Query, Form }` (`:43-49`), `Case { Lower, Upper }` (`:52-55`) |
| Base64 | `std.enc.base64_str(bs: [u8], alphabet: std.enc.Base64) -> str` (`std/enc/base64.blood:447`); `push_base64(mut s: str, bytes, len, alphabet)` (`:395`); `base64_decode_vec(s, alphabet) -> Vec<u8> fails { std.Malformed }` (`:605`); `base64_decode_into` (`:547`), `base64_encoded_len` (`:355`) |
| Hex | `std.enc.hex_str(bs) -> str` (lowercase; `hex_str_in(bs, case)` `std/enc/hex.blood:227,240`), `hex_32([u8; 32])` (`:245`), `push_hex(mut s, bytes, len)` (`:210`), `push_hex_in(..., case)` (`:186`), `hex_decode_vec(s) -> Vec<u8> fails { Malformed }` (`:413`), `hex_decode(s, mut out)` (`:400`), `is_lower_hex` (`:440`) |
| Percent | `std.enc.push_percent(mut s, x: str, set)` (`std/enc/percent.blood:677`), `push_percent_bytes(mut s, bytes, set)` (`:662`); decode: `percent_decode_bytes(s) -> Vec<u8> fails { Malformed }` (`:960`), `percent_decode_into` (`:944`), `percent_decode_form_bytes` (`:968`, `+`→space), `push_percent_decode(mut text, s)` (`:980`), `push_percent_decode_form` (`:987`). Encode/query helpers in `std.url`: `decode_component` (`std/url/codec_query.blood:7`), `decode_segment` (`:13`), `next_param(query, mut at)` (`:86`), `query_param(query, key)` (`:159`); URL parse `std.url.parse` (`std/url/parse.blood:929`) |
| Escaping | XML: `xml.escape_text`/`xml.escape_attr`; HTML: `pkg/html` escapers/interpolators |

For S3 keys: decode path with `std.enc.percent_decode_bytes` (does **not** convert `+`; strict `%XX` validation, fails `Malformed` → return 400 `InvalidURI`/`InvalidArgument`); decode query values with `percent_decode_form_bytes` or `std.url.next_param`. Encode `encoding-type=url` list fields with `push_percent` (S3's URL encoding leaves `/` unencoded in keys? — see `03-s3-r2-protocol.md`; `PercentSet.Path` keeps `/`, while S3's `encoding-type=url` traditionally encodes everything except unreserved; verify against protocol notes before choosing the set).

### 3.4 Time and HTTP dates (`std.time`, `pkg/http/date.blood`, `h1/response.blood`)

| Need | API |
|---|---|
| Clock | `std.time.wall_ns() -> i64 needs { std.sys.Clock }` (`std/time.blood:204`); `std.sys.Clock.wall() -> Timestamp`, `.now() -> u64` (monotonic ns), `.sleep(Duration)` (`std/sys.blood:8-20`); `std.time.Timer.start/elapsed_ns/elapsed_ms` (`time.blood:261-282`) |
| Timestamp / DateTime | `std.time.Timestamp { ns: i64 }` (`time.blood:195`); `std.time.utc(t) -> DateTime` (`:367`), `at_offset(t, offset)` (`:391`), `DateTime { date, time }` (`:319`) |
| RFC 3339 | `std.time.format_rfc3339(t) -> str` (`time.blood:992`; `1970-01-01T00:00:00Z`, fraction omitted on whole seconds); `format_datetime_utc(dt)` (`:982`); `parse_rfc3339(s) -> Timestamp fails { Malformed }` (`:602`) |
| Civil formatting (IMF-fixdate) | `std.time.format_civil(dt, fmt)` (`:876`, `push_civil` `:869`) supports `%Y %y %m %d %e %H %M %S %N %a %A %b %B %F %T %%` (`:854-868`) → `format_civil(std.time.utc(t), "%a, %d %b %Y %H:%M:%S GMT")` gives `Mon, 02 Nov 2026 23:15:04 GMT`. `%z`/`%Z`/`%s` are **not** supported |
| HTTP `Date` header | `http.date_header(t) -> [u8; 37]` = `"Date: Mon, 02 Nov 2026 23:15:04 GMT\r\n"` (`h1/response.blood:108-110`, always 37 bytes); `static.format_date(t) -> str` 29-byte value (`server/static.blood:162-168`) |
| HTTP-date parsing | `http.parse_date(s) -> Option<Timestamp>` and `http.parse_date_at(s, now)` in `pkg/http/date.blood:268-281` (IMF-fixdate, RFC 850, asctime; strict; leap second maps forward; timestamp range 1677–2262). Needs `pkg/http`; for an XML/control-plane-only consumer this pulls `http` deps |
| Date-only | `std.time.parse_date(s) -> Date fails { Malformed }` (`time.blood:584`), `format_date(d) -> str` (`:782`) |

S3's `LastModified` in XML is ISO 8601 (`std.time.format_rfc3339`, or with milliseconds if desired) and HTTP `Last-Modified` is IMF-fixdate (`format_civil` / `static.format_date` / `http.date_header`). Note `std.time.Timestamp` range is i64 ns (1677–2262); fine.

### 3.5 Randomness & IDs (`std.rand`, `std/uuid.blood`)

| Need | API |
|---|---|
| OS entropy | `std.sys.Random.bytes(n) -> Vec<u8> fails { std.os.Errno }` (`std/rand.blood:194-198`; in `Host`; `std.sys.Random.Fixed` in tests) |
| UUID | `std.Uuid` (`std/uuid.blood:12`); `Uuid.v4() needs { std.sys.Random } fails { std.os.Errno }` (`:58`), `Uuid.v7()` (`:46`), `Uuid.v7_from(ms, rand_a, rand_b)` (`:37`), `Uuid.nil()` (`:24`), `.text(u) -> str` (`:176`), `Uuid.parse(s) fails { Malformed }` (`:198`), `uuid.Sequence` (`:87-92`) |
| Deterministic PRNG (tests only) | `std.rand.seeded(seed) -> Rng` (`:16`), `Rng.next/below/range_u64/...` (`:42-144`); `std.rand.below(n)` needs Random (`:305`) |
| Request IDs | No HTTP request-id generator; `RequestMeta.request_id` is a u64 supplied by the reactor (`exchange.blood:62-72`); for S3 `x-amz-request-id` generate e.g. 16-byte Random → uppercase hex (`std.enc.hex_str_in(..., .Upper)`), or `Uuid.v4().text()`. Multipart upload IDs: `Uuid.v4`/`v7` or Random hex |
| HashDoS-safe maps | `std.SecureMap<K, V>` (`std/map/secure.blood:108`; `SecureMap.new` needs `std.sys.Random`, `:121`) for untrusted keys in memory |

### 3.6 Number parsing (`std.num`, `std.bytes`)

- `std.num.parse_u64(s: str) -> u64 fails { std.Malformed, std.Overflow }` (`std/parse.blood:458`), `parse_i64` (`:617`), `parse_u64_radix(s, radix)` (`:329`), `parse_f64(s)` (guide std), `digit_value(b) -> u8` (hex helper, see usage `router.blood:1794-1795`), `min/max/clamp`.
- Byte-slice forms: `std.bytes.parse_u64(src, radix, mut at)` / `parse_i64` (`std/bytes.blood:1383-1414`) for zero-alloc parsing. `std.text.parse_u64`/`parse_i64` also exist (`std/text.blood:1464-1471`). Use these for `Content-Length`, `max-keys`, `partNumber`, range bounds — never `+` on parsed sizes without overflow checks (wrap arithmetic traps).
- `std.bytes` scanning: `find`, `find_byte`, `find_byte2`, `eq_ignore_ascii_case`, `eq`, `to_str` (UTF-8 validate, owned), `validate_utf8`, `Bytes` builder with `push_*`, `push_u64/i64`, `push_hex`, `slice_mut`, `view_range`, `to_str_range`, `into_vec`, `into_str` (`std/bytes.blood`; `blood guide std`/`bytes`).

---

## 4. Filesystem and memory FS

### 4.1 `std.sys.Fs` — the real filesystem service

`std/sys/fs.blood:126`: `pub shareable service std.sys.Fs default std.sys.SystemFs`. Needs `{ std.sys.Fs }`; in `std.sys.Host` (`std/sys/host.blood:1136` lists `SystemFs` among the bundle). All failures are `std.sys.IoError { kind: std.sys.IoKind, path: str }` (`std/sys.blood:172-236`; `IoKind { NotFound, Denied, Exists, NotDir, IsDir, Invalid, Other{code}, NotEmpty, TimedOut, BrokenPipe, UnexpectedEof, WouldBlock, NotPermitted }`; constructors `std.sys.io(kind, path)` `:477`, `std.sys.io_of(code, path)` `:484`).

Core methods (from `std/sys/fs.blood:126-335`; `blood show std.sys.Fs --sig` confirms):

| Method | Signature |
|---|---|
| Whole-file | `read(path) -> Vec<u8>`, `read_into(path, mut into: Bytes)`, `read_text(path) -> str fails { IoError, std.Malformed }`, `write(path, bytes: Vec<u8>)` (**durable atomic replace**: temp + fsync + rename + parent dir sync under SystemFs; preserves existing `0777` bits, new files `0600 & ~umask`), `write_atomic(path, bytes)` (temp+rename, no fsync), `write_atomic_os(OsPath, bytes)`, `write_durable(path, bytes, mode: std.os.SyncMode)`, `write_durable_os` |
| Open/fd | `open(path, how: OpenHow) -> std.os.Fd` (linear fd), `read_some(fd, mut into) -> u64`, `write_all(fd, bytes)`, `sync(fd, how: std.os.SyncMode)`, `size(fd) -> u64`, `read_at(fd, at, len, mut into) -> u64` (pread), `write_at(fd, at, bytes) -> u64` (pwrite), `truncate(fd, len)`, `lock(fd, how: std.os.FlockMode)`, `stat_fd(fd) -> Stat`, `close(move fd)`, `read_some_max(fd, mut into, max_bytes)`, `close_quiet(move fd)` (helper) |
| Metadata/tree | `stat(path) -> Stat` (lstat semantics: symlink reports `.Symlink`), `list(dir) -> Vec<DirEntry>` (no `.`/`..`, UTF-8 names, SystemFs sorts by name), `list_lossless(dir) -> std.os.DirListing`, `exists(path) -> bool` (lstat; dangling symlink counts), `read_link(path) -> str`, `resolve(path) -> str`, `make_dir_all(path)`, `create_dir_mode(path, mode: u32)`, `remove(path)`, `remove_tree(path)` (rm -r, already-gone ok), `rename(from, to)` (atomic rename; replaces target), `exchange(from, to)` (atomic swap: `renameat2(RENAME_EXCHANGE)` on Linux, `renameatx_np(RENAME_SWAP)` on macOS; `SystemFs` fails `ENOTSUP`/`ENOSYS` where unsupported; layers that don't override fail `ENOTSUP`, `fs.blood:293-308`), `copy_file_with(from, to, CopyOptions) -> u64`, `lock(fd, …)`, `temp_seed(leaf) -> (i32, u64)` |
| Times | `set_times(path, atime: FileTime, mtime: FileTime)`, `set_times_nofollow`, `set_times_fd`; `FileTime { Omit, Now, At { value: Timestamp } }` |
| OsPath (lossless) | `open_mode_os(path: OsPath, how, mode)`, `read_into_os`, `write_os`, `stat_os`, `stat_follow_os`, `exists_os`, `remove_os`, `rename_os`, `link_os`, `symlink(target, link)`, `create_dir_mode_os`, `sync_dir_os(dir)`, `mmap_ro_os`, `mmap_ro_fd`, `mmap_shm_ro_fd` |

Helpers outside the service: `std.sys.Fs.lstat` (`fs.blood:1094`), `create_dir(path)` (`:1120`), `read_exact_at(fd, at, len) -> Vec<u8>` (pread loop; short read = `UnexpectedEof`) (`:1474-1491`), `with_lock<R>(path, mode, f)` (`:1501`), `std.sys.atomic`? no. `std.sys.MAX_FILE_LEN = i64.MAX` (`:340`).

Types: `Stat { kind: FileKind{File,Dir,Symlink,Other}, len: u64, modified: Timestamp, inode: u64, inode_hi: u64, mode: u16 (0 on virtual layers), dev: u64, changed: Timestamp, nlink: u64 }` (`fs.blood:43-65`; fields are bare-visibility = readable); `FileId` + `Stat.file_id` (`:34-40,68`); `DirEntry { name: str, kind: FileKind, hidden: bool }` (`:76-80`); `OpenHow { Read, ReadNonBlock, ReadNonBlockNoFollow, WriteOnly, WriteOnlyNoFollow, ReadWrite, ReadWriteCreate, ReadWriteCreateNoFollow, ReadCreate, Truncate, Append, CreateNew, ReadWriteNoFollow, ReadWriteCreateNew, ReadWriteCreateTrunc }` (`:395-410`); `std.os.SyncMode { Ordered, Stable }` (`std/sys/fs/os.blood:744-746`; `Ordered` = fdatasync/F_BARRIERFSYNC, `Stable` = fsync/F_FULLFSYNC); `CopyOptions`/`CopyOverwrite`/`CopyMode` (`:349-390`).

### 4.2 Atomic temp-write + fsync + rename — yes, three levels

1. `std.sys.Fs.write(path, bytes)` — durable atomic replace (temp + fsync + rename + dir sync) (`fs.blood:133-151` docs).
2. `std.sys.Fs.write_atomic(path, bytes)` — temp (`OpenHow.CreateNew` seeded via `temp_seed`, mode 0644) + write + close + rename, **no fsync** (`fs.blood:1417-1441`); `write_durable(path, bytes, mode)` adds sync + dir flush (`:1456-1462`).
3. Streaming staging via **`std.sys.AtomicFile`** (linear): `AtomicFile.create(path, mode) -> AtomicFile` (`:1219`; `create_os` `:1165`), `.write_all(f, bytes)` (`:1236`), `.borrow_fd` (`:1225`), `.temp_path` (`:1230`), `.commit(move f)` (close+rename, no fsync `:1361`), `.commit_with(move f, sync: Option<SyncMode>)` (`:1349`), `.commit_durable(move f, mode)` (`:1383`), `.commit_durable_staged(move f, mode) -> … fails { AtomicCommitError }` (`:1372`; failure stages `Sync/Close/Rename` pre-publish vs `SyncDir` post-rename, `is_published` `:1286`), `.abort(move f)` (close + unlink temp, `:1246`), `.into_parts(move f) -> (OsPath, Fd)` (`:1257`). This is the right primitive for S3 PUT/UploadPart: create staging file, write body chunks, `commit_durable(…, .Stable)` (or `.Ordered` for faster local CI), `errdefer AtomicFile.abort`.

Caveats: `AtomicFile.*` path operations go through the `*_os` methods of `Fs` (so wrapping layers must override those); `commit_durable` closes before rename (Windows); a failed parent-dir sync after rename leaves the new file in place (`AtomicCommitError.SyncDir`). `Fs.rename(from, to)` itself is atomic replace on POSIX; on Windows `std.sys` handles MoveFileEx semantics. `std.sys.Fs.write` preserves an existing file's mode; `write_atomic`/`write_durable` create with 0644 (umask applies). No `chmod`/`chown` in `Fs` (only `open_mode_os` mode at creation and `std.os.fchmod` via `Libc`, which is outside `Host` — `blood guide std`).

**Metadata index atomicity:** for a JSON/SQLite metadata file, `write_atomic`/`write_durable` is enough; for the blob store, publish the blob temp→final first (durable), then commit the metadata transaction; on crash, GC unreferenced blobs on startup.

### 4.3 Memory FS — verify of the plan claim `std.sys.MemFs`

**Precise answer: `std.sys.MemFs` exists, but it is a test layer, not a struct.**

- `std.test.MemFs` (owned, public struct) lives in `std/test/memfs.blood` under `namespace std.r#test`: `MemFs { pub tree: std.sim.MemTree }` (`:8-10`), `MemFs.new()` (`:13`), `.symlink/.read/.read_into/.read_text/.write/.list/.stat/.remove/.rename/.exchange/.create_dir/.exists/.make_dir_all/.remove_tree/.read_link/.resolve` (`:17-78`). This struct owns a `std.sim.MemTree` and is not itself a `std.sys.Fs` service.
- `pub layer std.sys.MemFs(): std.sys.Fs, std.sys.VolumeSwap` (`std/test/memfs.blood:133-391`; doc :126-132) is the `provide`-able in-memory `std.sys.Fs`. It keeps its own private `MemFsBox { tree, fds, ranges, slot_paths, ino, files_by_id, mtime_by_id, clock_ns, next_id }` under `Shared<Mutex<…>>` (thread-safe, `shareable`-compatible) — it is **not** backed by a caller-held `std.test.MemFs` value. Behaviour:
  - Full `Fs` surface implemented (read/write/list/stat/open/read_some/write_all/sync/lock/stat_fd/size/read_at/write_at/truncate/close/read_into_os/write_os/rename_os/link_os/symlink/create_dir_mode_os/sync_dir_os/mmap_ro_*/read_some_max/exchange/set_times*). `sync` is a no-op (no durability); `native_fd` → `None`; `temp_seed` → `(0, 0)` (so `AtomicFile` temp names are deterministic: `pid=0`+nonce `0`, fine single-process); `Stat.mode` 0; `mtime` is a logical tick starting at 1 (`FileTime.Now` docs `std/sys/fs.blood:85-90`); `stat.len` reflects inode-attached bytes; open descriptors keep reading the old inode after whole-file replace (`memfs_locked_write` comment :340s); symlinks supported; hard links; advisory locks (per-instance process-wide mutex semantics, `IoKind.WouldBlock` on contention); `rename` implements POSIX no-op for same-inode and inode move.
  - `std.sys.MemoryVolume` (linear) + `std.sys.VolumeSwap` service (`memfs.blood:100-131`) let you snapshot/swap the mounted volume state within a `provide` scope (preserves open fds/inodes/locks).
- **Availability:** `std/test/*.blood` ships in the sealed std-store's public `testing` batch (`std/package.blood:4-6,24-32`), so `provide { std.sys.MemFs }` works in normal builds too — not only in `test` blocks. Guide testing: *"`provide { std.sys.MemFs }` keeps `std.sys.Fs` in memory; an owned `std.r#test.MemFs.new()` has `write`, `read_text`, `list`, `remove_tree`."*
- **Test layers** in `std/test/layers.blood` (same `std.r#test` namespace): `std.sys.Stdio.Null`, `Stdio.BrokenPipe`, `Stdio.Full`, `Stdio.Capture` (+ `Stdio.CaptureControl`), `Env.Test`/`Env.TestControl`, `Clock.Test`/`Clock.TestControl`, `Clock.Fixed`, `TlsRoots.Empty/Test`, `Random.Fixed`; `std.r#test.TempDir` (linear: `new`, `with_prefix`, `new_in`, `path`, `join`, `close`, `keep`) in `std/test/temp_dir.blood`. `std.test.fs_contract` provides reusable conformance checks for an `Fs` layer: `verify_copy_contract(root)` (`std/test/fs_contract.blood:55`), `verify_write_atomic_contract` (`:102`), `verify_write_at_contract` (`:118`), `verify_range_lock_contract` (`:240`).

**Fit for BloodFS:** use `provide { std.sys.MemFs }` for unit tests of storage code written against `needs { std.sys.Fs }` (it is in-memory, fast, no fsync). Do **not** build a user-facing "in-memory backend" by wrapping `std.sys.MemFs` — its state is inaccessible except by mounting `std.sys.Fs` calls, and it is explicitly documented as a test FS. If BloodFS wants a `--memory` mode, either (a) `provide { std.sys.MemFs }` for the whole process (works: all code talks to `std.sys.Fs`; you lose direct inspection/snapshot of data but don't need it), or (b) implement your own `MemoryFs` layer over a `Shared<Mutex<…>>` or an enum storage backend with plain `std.Map`/`Vec` (simpler for a storage engine abstraction), or (c) use an in-memory `sql.sqlite.Memory` metadata DB + `std.sys.MemFs`.

**Can Fs and MemFs sit behind one common interface?** Yes — that is exactly how `std.sys.Fs` works: production `std.sys.SystemFs` (or `std.sys.Host`) vs `provide { std.sys.MemFs }`; all BloodFS storage code declares `needs { std.sys.Fs }`. Services (`std.sys.Fs` is `shareable`, so a layer's bound state must be `Shareable + Portable`; `MemFs` uses `Shared<Mutex<MemFsBox>>`), `provide { L } { … }` at root, `needs { S }` in helpers (`blood guide effects`, `blood guide testing`). A wrapper layer (`layer LoggedFs: std.sys.Fs needs { std.sys.Fs } { … .. }`) can forward ops, but must override the `*_os` ops to intercept `AtomicFile`/`write_atomic` paths (`fs.blood:1136-1140`).

### 4.4 Gaps & workarounds (filesystem)

| Gap | Impact | Workaround |
|---|---|---|
| No handle-relative open (`openat` + `O_DIRECTORY`/`O_NOFOLLOW`) in `Fs` | Documented TOCTOU limit for static file serving: intermediate dirs swapped for symlinks (`static.blood:1-21`) | Trusted root only; `open_os`/`stat_os` + `ReadNonBlockNoFollow` + `FileId` check as `static.blood` does; or use opaque blob file names (hash/UUID) so paths never derive from untrusted keys (best for BloodFS) |
| No chmod/chown/unlinkat/fsync-path in `Fs` | Fine for emulator | `open_mode_os` mode at create; `std.os.Libc` only in dedicated host helpers if ever needed |
| `AtomicFile` ops go through `*_os` methods | Wrapping `Fs` layers that only override `rename`/`remove` miss them | Override `*_os` in wrapping layers |
| `exchange` (renameat2) not on all OSes | Only if used for atomic swap | Use `rename`/`AtomicFile` instead |
| Filenames must be UTF-8 for `str` APIs | Non-UTF-8 paths need `OsPath` API | Use `OsPath` from `std.path`; or content-addressed ASCII names |
| Path length limits | OS `PATH_MAX`/component 255 bytes; `str` path-based API | Use shallow fan-out dirs (e.g., `<root>/blobs/<2hex>/<2hex>/<id>`) and short blob IDs |
| `MemFs` is test-oriented (logical mtime, no sync, deterministic temp seed) | Not a durable store; no direct introspection | Test-only; for `--memory`, wrap whole process in `provide { std.sys.MemFs }` or write your own layer |
| `list` returns UTF-8 names only (invalid names omitted; `list_lossless` has them) | Fine for blob IDs | Use opaque IDs |
| Symlinks/permissions not enforced by BloodFS | Emulator doesn't need | `SymlinkPolicy.Forbid` patterns if serving static UI files |

---

## 5. Metadata index: `pkg/kv`, `pkg/bsqlite`, `pkg/sql`, alternatives

### 5.1 `pkg/kv` — pure-Blood LSM key/value store

`pkg/kv/package.blood:1-10`: `name: "kv"`, `caps: [.Fs]`, `test_deps: [verify]`, pure Blood, no FFI. README (`pkg/kv/README.md`) is detailed and matches source.

- **Model:** one directory per `KvDb`; checksummed WAL (`B2W2`, XXH64 default, BLAKE3 optional), memtable, immutable `B2SST01` SSTs with split-block Bloom filter and WiscKey blobs (`blob_threshold` default 1 KiB), atomic `MANIFEST`/`CURRENT`, one writer per dir via `LOCK` (`open`/`open_with`/`open_mapped`), `close`/`close_quiet` (linear `KvDb`).
- **API (from `pkg/kv/db.blood`, `tx.blood`, `config.blood`, `types.blood`):**
  - `KvDb.open(dir) -> KvDb needs { Fs } fails { Error }` (`db.blood:384`), `open_with(dir, config)` (`:342`), `open_mapped(dir, config)` (`:644`), `KvDb.close(move db)` (`:655`), `close_quiet` (`:708`), `is_poisoned` (`:1178`), `fsck` (`:1185`), `stats` (`:1194`).
  - `get(mut db, key: [u8]) -> Option<Vec<u8>>` (`:769`), `get_into` (`:743`), `contains` (`:773`), `put(mut db, key, val)` (`:864`), `delete(mut db, key)` (`:868`), `write_batch(mut db, batch)` (`:830`), `write_batch_with(mut db, batch, dur: Durability)` (`:807`), `write_group(mut db, batches, dur)` (`:835`).
  - Scans: `scan(db, from: Option<[u8]>, to: Option<[u8]>) -> Vec<Entry>` (`:1100`), `scan_prefix(db, prefix)` (`:1117`), `scan_prefix_each(db, prefix, each: |[u8],[u8]| -> ()) -> ScanStats` (`:1123`), `scan_each_while` (`:1163`), `scan_prefix_each_while` (`:1153`), `scan_at`/`scan_each` with `Snapshot` (`:1109`); ascending keys; `from` inclusive, `to` exclusive.
  - Transactions: `KvDb.begin(move db) -> WriteTx` (`tx.blood:66`); `WriteTx.get(mut tx, key)` (`:72`), `.put(mut tx, key, val)` (`:97`), `.delete` (`:107`), `.rollback(move tx) -> KvDb` (`:116`), `.commit(move tx) -> TxOutcome` (`:123`); `KvDb.write_tx(move db, body) -> TxOutcome` (`:140`); `KvDb.with_tx(mut db, |mut WriteTx| -> Result<(), Error>)` (`:156`); `TxOutcome { Committed(KvDb), RolledBack(KvDb), Failed(...) }` (`tx.blood:5-11`); `KvDb.snapshot(mut db) -> Snapshot` (`db.blood:778`), `release_snapshot` (`:791`).
  - Durability: `Durability { Async, Ordered, Stable }` (`config.blood:19`; default Stable = fsync/WAL per commit; `Ordered` = fdatasync; `Async` skips sync, `close` syncs unsynced frames). Config: `DEFAULT_MEMTABLE_BYTES = 16 MiB` (`config.blood:5`), blob threshold 1 KiB (`:6`), cache slots 1024, L0 trigger 4 etc. (`Config` `:22`).
  - `Entry { key: Vec<u8>, value: Vec<u8>, seq? }` (`config.blood:62`), `Error { Corrupt, Io, CommitUnknown, KeyOutOfOrder, KeyTooLarge, InvalidOption, Locked, Poisoned, Exhausted, NotFound, Usage }` (`types.blood:67-83`).
  - Limits: keys ≤ `MAX_KEY_LEN = 65535` bytes (`types.blood:35`), values ≤ `0xffff_ffff − 128 KiB`, sequences ≤ 2^56−1, no range delete, no savepoint, no cross-handle tx, single writer per directory, WAL-first with poisoning on ambiguous failures (`db.blood` docs; README).
  - Fs requirements: reliable `nlink` (exactly one link for WAL/LOCK; `stat`/`stat_fd`), stable `FileId` for LOCK, `temp_seed`; `std.sys.MemFs` likely satisfies (nlink tracked, deterministic seed) — verify before relying on it in unit tests; `pkg/kv` tests use real/Host Fs plus `.Env` (`pkg/kv/package.blood`).
- **Fit for BloodFS metadata:** good if you want a zero-SQL engine and ordered prefix scans for listing (`m:o/<bucket>/<key>` → metadata), multipart (`m:u/<uploadId>/<part>`), and a bucket index (`m:b/<bucket>`). Linear `KvDb` must be threaded through your app (one owner; wrap in `Shared<Mutex<…>>`? `Mutex<T>` requires inline-able value — `KvDb` is linear and holds Vecs; `Shared.new_mutex` on linear struct? Use `Shared<KvDb>`? `Shared<T>` is linear and `T` likely `Shareable`? Not sure — simplest: run all kv access inside one worker/task or a service layer whose state owns `KvDb`; since `KvDb` is linear, a `layer DbStore` would need to hold it as state and close on exit — check linear handling in layers). Treat it as an engine owned by one storage actor; requests go through a channel/worker. Blob values ≥ 1 KiB go to blob files inside the kv dir — for object data you likely keep blobs in your own store and only metadata in kv (values small; consider `blob_threshold` config or keep small values inline; SSTs hold values < threshold inline, larger as BlobPtr).
- **Listing semantics:** kv gives ordered keys; S3 delimiter/CommonPrefixes/max-keys/continuation-token logic must be built on `scan_prefix_each_while` or range scans; `encoding-type=url` etc. is application-level.

### 5.2 `pkg/bsqlite` — pure-Blood SQLite 3 engine

- Manifest: `name: "bsqlite"`, `caps: [.Clock, .Fs, .Stdio]`, pure Blood, `test_deps: [verify]` (`pkg/bsqlite/package.blood:1-8`). Read `pkg/bsqlite/README.md` before use — it documents limits precisely.
- Library API (README "Library API"): `bsqlite.Database.open(path)`, `open_rw(path)`, `open_writer(path, scratch)`, `close(move db)`, `query_params(sql, [OwnedVal]) -> RowSet`, `exec`, `execute_script` (row-producing `exec` etc. in `pkg/bsqlite/*.blood`: `Database.exec` `database.blood:316`, `Database.query_params` `:730`); `prepare` → linear `Statement` + `Statement.finish(move st, mut db)`; `begin/commit/rollback`, savepoints (64), `PRAGMA`s, `set_clock_wall_ns(std.sys.Clock.wall().ns)` (clock is stopped at 2026-12-15 until set; `sql.sqlite` layers set it per statement).
- **SQL support:** SELECT/VALUES/WITH (non-recursive), joins, set ops, subqueries (limited correlated), grouping/ordering/limits, aggregates, window functions, JSON1, date/time, `json_each`/`json_tree`, `RETURNING`, upserts, FKs, EXISTS, ALTER TABLE, triggers, views, VACUUM; FTS5; unsupported: `WITH RECURSIVE`, RIGHT/FULL/NATURAL joins, REGEXP, custom collations, virtual tables beyond FTS5, UTF-16, `ATTACH`/`DETACH`, `ANALYZE`, `EXPLAIN`, general correlated subqueries, etc. (README "File format and SQL support"). For bucket/object/part metadata and listing queries (prefix ranges via `>= prefix AND < nextPrefix`, `ORDER BY key LIMIT n`), this subset is more than enough.
- **Durability:** WAL commits flush per commit by default (`FULL`/`EXTRA`), `synchronous=NORMAL` defers WAL flush to checkpoint (can lose recent commits on power failure), `OFF` skips; `fullfsync` option; WAL frame limit 262,144 frames (~1 GiB at 4 KiB pages) per generation until checkpoint (`Error.ResourceLimit`); DELETE journal mode unbounded. Writes edit pages in place with rollback journal or WAL append; locking nonblocking `fcntl` OFD locks (Linux/macOS) — concurrent SQLite processes work, but "database is locked" retry is on the caller.
- **Fs requirements:** needs reliable `nlink` (sidecars exactly one hard link when admitted), `FileId` checks, `sync`; uses fcntl locks via `std.os`/Libc? Actually `bsqlite` relies on `std.sys.Fs.lock` with `FlockMode` ranges plus `stat`/`stat_fd` and `Fs.sync`; works on `SystemFs`; `std.sys.MemFs` supports locks (per-instance) and may work for in-memory tests, but `sql.sqlite.Memory` is the supported in-memory layer.
- Bottom line: use via `pkg/sql/sqlite` for typed ergonomics rather than raw `bsqlite`, unless you need direct Statement control.

### 5.3 `pkg/sql`, `pkg/sql/sqlite`, `pkg/sql/pg`

- `pkg/sql` (`caps: [.Clock]`, pure interface + derive codegen; README): `sql"…"` interpolated queries with bound params (`$x`, `${expr}`), methods `exec`, `query_as<T>`, `query_one<T>`, `query_opt<T>`, `scalar<T>`, `scalar_opt<T>`, `returning_one/opt/all`; `@derive(sql.Row)` maps columns to struct fields by name (types bool, i8–i64, u8–u64, f32/f64, str, Vec<u8>, nested `FromVal`, `Option<T>`); `@derive(sql.Table)` adds `create_table_sql`, `insert`, `find`, `update`, `delete`, column helpers; `sql.exec_script(text)`; dynamic filters `sql.where_all`, `sql.Update`; `sql.Tx` with `sql.tx(|mut tx| …)`, `sql.tx_write`, `sql.tx_with`, `sql.tx_retry/_write`, `provide { sql.InTx(tx.id()) }` for nested savepoints; `sql.Db` service (`pkg/sql/db.blood:128-140`: `dialect`, `run`, batch ops).
- `pkg/sql/sqlite` (`caps: [.Clock, .Fs, .Stdio]`, deps `sql`, `bsqlite`; `pkg/sql/sqlite/layer.blood`):
  - `sql.sqlite.Open(path, options: OpenOptions): sql.Db, Sqlite needs { std.sys.Fs, std.sys.Clock } fails { sql.Error }` (`:110`) — file-backed, sets `PRAGMA journal_mode = WAL`, `synchronous = NORMAL`, `foreign_keys = ON`; `OpenOptions { readers: u64 = 0, busy_ms = 5000, stmt_cache = .Lru { cap: 64 }, trusted: false, scratch: None }` (`:39-69`). `readers > 0` opens read-only WAL readers (Linux/macOS) so reads scale; single writer serialized with FIFO slot + `busy_ms` timeout (`sql.Error.Busy`).
  - `sql.sqlite.Memory: sql.Db, Sqlite needs { Clock }` (`:136`), `MemoryWith(MemoryOptions { busy_ms, stmt_cache, migrations })` (`:164`, `:71-79`).
  - Provides peer service `Sqlite` (`pragma_i64`, `pragma_str`, `pragma_exec`, `last_insert_rowid`, `changes`, `wal_checkpoint`, `wal_checkpoint_mode`) — useful to set `PRAGMA synchronous = FULL` or checkpoint.
  - One `Open`/`Memory`/`MemoryWith` layer can be shared across `fork` tasks within its `provide` scope (README "Transactions and Pooling"); poisoning auto-recovery; statement cache; 32,766 bind params max.
  - Default `synchronous = NORMAL` is a deliberate speed/durability trade-off — for BloodFS local-dev data, acceptable if documented; metadata must be consistent with blob publication ordering (publish blob durable → commit metadata; on reopen, orphan blobs are harmless, missing blobs are corruption to detect).
- `pkg/sql` has `@derive(sql.Table)`/migrations support etc. `sql.pg` irrelevant (no network DB).

### 5.4 Comparison & recommendation

| Criterion | `pkg/kv` | `sql.sqlite.Open` (`bsqlite`) |
|---|---|---|
| Language/purity | Pure Blood, no FFI | Pure Blood, no FFI |
| Data model | ordered byte KV, prefix/range scans, MVCC snapshots, WriteBatch tx | relational SQL (subset), typed rows, indexes, transactions, SQL aggregates |
| Listing queries (prefix, delimiter, pagination) | natural (`scan_prefix_each_while`), but delimiter/CommonPrefixes/continuation logic yours | natural (`WHERE bucket=? AND key>=? AND key<? ORDER BY key LIMIT ?`), arbitrary queries for stats/admin |
| Multipart parts | prefix keys `u/<uploadId>/<NNNN>` + batch delete? (no range delete → iterate + delete batch) | table `parts(upload_id, part_number, …)` PK, cascade, `UPDATE`/`DELETE` easy |
| Transactions | WriteTx batch + `get`; commit atomic via WAL | full SQL tx, savepoints, rollback |
| Concurrency | single writer per dir; readers need `&`/single owner; `KvDb` linear | single writer + optional WAL readers; writer serialized via `busy_ms`; shared layer across tasks |
| Durability default | Stable (fsync per commit) — stronger by default | WAL + `synchronous=NORMAL` — can lose recent commits on power loss; raise to FULL via `Sqlite.pragma_exec` |
| Crash safety claims | extensively documented (torn WAL tails, poison on ambiguous) | SQLite file-format + WAL/journal; address-in-use "database is locked" retries |
| Size/performance | memtable 16 MiB, blobs ≥1 KiB separate | page-based, WAL frame cap 1 GiB/generation until checkpoint |
| Ergonomics | hand-rolled key encoding, linear handle plumbing | `@derive(sql.Row)` / `sql"…"` typed queries, `sql.sqlite.Open` layer |
| Best fit | metadata store with blob refs, write-ahead index, ordered listing, minimal deps | default choice for BloodFS metadata unless you specifically want an LSM |

**Recommendation:** start with `pkg/sql` + `pkg/sql/sqlite` `sql.sqlite.Open(path, readers: N)` for metadata (buckets, objects, multipart uploads/parts, CORS policies, listing index via SQL `ORDER BY key`), run inside a worker lane or dedicated task; keep object bytes in `std.sys.Fs` (blob files + `AtomicFile` durable commit). Use `sql.sqlite.Memory` for unit tests and `std.sys.MemFs` for blob I/O tests. Keep `pkg/kv` as an alternative; don't run both.

**Concurrency note:** both DBs use `std.sys.Fs` and do blocking I/O/fsync. In a single-threaded HTTP reactor, DB calls inside handlers stall the reactor; use `Exchange` + `WorkerHandler` (worker lane), or shard servers, or a single storage actor task fed by `std.sync.Channel` (but then HTTP handlers block waiting on the reply unless async `Outcome.Pull`/SSE — so worker lane or shards is simpler).

---

## 6. Supporting packages

| Package (path) | Manifest (caps/deps) | What it gives BloodFS | Notes / caveats |
|---|---|---|---|
| `pkg/config` | `caps: [.Env, .Fs]`, dep `toml` | Layered `.env` + TOML + env + overrides into an immutable `Snapshot` with provenance and redacted errors; `@derive(config.Config)` typed decode (`Snapshot.decode<C>`, `Loader.decode<C>`); `Loader.new().with_defaults(...).with_dotenv_file(path, optional).with_toml_file(...).with_env_keys(...).with_env_prefixed(...)`; `Snapshot.get_str/get/require`; `std.Redacted<str>` fields | Great for server config (bind addr, port, data dir, credentials, region, limits). No JSON config loader (TOML/.env only) |
| `pkg/log` + `std.Log` | `pkg/log` caps `[.Clock, .Env, .Fs, .Stdio]`; no FFI; deps none | Sinks/layers for `std.Log`: `log.Ring(buf: log.Ring.Buffer)` (bounded in-memory ring, evicts oldest, `dropped` count, `snapshot`, `drain`, `clear`, `close`; `Ring.Buffer.new(cap)`, `with_min_level`, `MAX_RING_CAPACITY = 1_048_576`, thread-safe `Shared<Mutex<RingState>>`), `log.Stderr(config: Stderr.Config)` (+ `Stderr.Control.dropped()`), `log.File(config: File.Config)` (append-mode JSONL + rotation, needs Fs+Clock+Stdio), `log.Filter(min)`, `log.Filter.By(spec)` (`Filter.Spec.from_env("BLOOD_LOG")` reads env), `log.With(fields)`; formatting `log.format_jsonl(r)` / `log.push_jsonl(mut out, r)` / `log.push_text(mut out, r, color)`; owned record model `OwnedRecord/OwnedField/OwnedValue` (`pkg/log/record.blood`, `format.blood`, `ring.blood:18-100,161`, `stderr.blood:134`, `file.blood:972`, `filter.blood:116-131`, `with.blood:36`). `std.Log` service: `enabled/emit/begin_span/end_span` (`std/log.blood:237-247`); helpers `std.Log.log(level, target, msg, fields, ctx)` (`:270`), `std.Log.trace/debug/info/warn/error(msg, fields)` (`:274-282`), `std.Log.span_at/span/with_span` (`:285-315`), `SpanContext.parse_traceparent` (`:156`) | **No stdout sink** in `pkg/log` (Stderr and File only): for structured logs on **stdout**, write a ~20-line `layer Stdout: std.Log` calling `std.sys.Stdio.write_out` with `log.push_jsonl`/`format_jsonl`, and provide `{ log.Ring(buf), StdoutLog }` (wrapping layers forward to `std.Log` downstream; `Ring` OR-gates `enabled` and forwards `emit`/span calls). `pkg/log/otlp` is a separate package (needs `.Net`). SSE log UI: drain/snapshot the `Ring.Buffer` from a tick (`TickHook`) and publish via `SseHub`, or poll snapshot from an endpoint |
| `pkg/ratelimit` | `caps: []` | Token-bucket/GCRA limiters: `ratelimit.Limiter` (value, exact rational rates, `allow`, `check_n`, `reserve_n`, `cancel`), `AtomicLimiter` (lock-free), `KeyedLimiter<K>` (`retain_recent`, `max_keys`), `ShardedKeyedLimiter<K>` (32-stripe, u64/inline-str keys), `Rate`, `Config.per_second(n, burst)`; explicit `now_ns` timestamps, no ambient clock | Useful for optional S3-style 503 `SlowDown`/429 throttling; not required for local-dev |
| `pkg/metrics` | `caps: []` | Prometheus/OpenMetrics-compatible `Counter`, `FloatCounter`, `Gauge`, `FloatGauge`, `Histogram`, labeled `*Vec`, `Registry.new()/with_prefix/with_const_labels/register_counter/register_gauge/register_histogram/register_*_with_labels/gather/export_prometheus(_into)/export_openmetrics(_into)`, bucket helpers (`default_buckets`, `linear/exponential_buckets`), `CONTENT_TYPE_PROMETHEUS` | Handles/Registry linear+shareable (`share()`/`close()`), cache-line-padded atomics. Great for `/_bloodfs/metrics` and MCP status. No protobuf/`_created`/exemplars |
| `pkg/pool` | `caps: []` | Generic bounded `Pool`/`KeyedPool` with LIFO reuse, idle TTL/max lifetime, linear checkout tickets | Could pool DB handles or file descriptors; not essential |
| `pkg/semver` | `caps: []` | `semver.Version`, `VersionReq`, `Op`, `Comparator`, `parse`, `cmp_precedence`, `matches` | Version display/`--version` checks |
| `pkg/verify` | `caps: []`; `test_caps: [.Clock,.Env,.Scheduler,.Stdio]` | **Exists and is usable in `test_deps`** (used by `pkg/http`, `pkg/kv`, `pkg/bsqlite`, `pkg/ratelimit`, `pkg/schedule`: e.g. `pkg/http/package.blood:15-17`). Property tests: `verify.property(seed:, trials:, ...) { mut t => … }` / `verify.check(...) -> Proof<()>` (`pkg/verify/pbt.blood:24-110`), differential `verify.compare`/`check_compare` (`compare.blood:16,102`), `TrialOptions { seed, trials, shrink_replays, replay, regress, name }`, `std.Tape` draws (`t.draw<T>`, `t.pick`, `t.uint_span`, `t.vec`), shrinking + `bt1_` replay tokens. Model checking: `Model<S,A> { init, actions, step, check }`, `verify.spec<M,S,A>(model)`; `Spec.explore` (BFS safety/deadlock), `Spec.liveness` (Tarjan SCC fairness), `Spec.conform`/`refine` (SUT conformance), `Spec.linearizable` (Wing–Gong), `Spec.campaign`/`sweep`/`walk`; `verify.simulate`; `ReachTracker`; mutation gate `verify.breaks`/`assert_all_break`; `Proof { Proved, Bounded, Sampled, Violated, Unknown }`; Mermaid statecharts; `@derive(verify.Statechart)` (`pkg/verify/README.md` table + drivers) | Use as `test_deps: [Dep { name: "verify" }]`. Ideal for SigV4 canonicalization property tests, XML round-trip, range parser, conditional-request matrix, storage-engine model checking (put/delete/list/multipart state machine + concurrency linearizability), crash-consistency `ReachTracker` simulations. No runtime dependency; `caps: []` so grant-free in tests |
| `pkg/html` | `caps: []` | Sealed `Html`, `Css`, `Js`, `Url` types; `html"..."` and `html.strict"..."` context-aware interpolators (`Interpolator`, `Render`, `Json`); `html.Buffer`/`Tag` builders; escaping; WHATWG entity decode; `Attrs`; `Url.parse` (scheme allowlist) | Server-side rendering is first-class via `html.strict"""…"""` + `http.Response.html(200, page)` (`pkg/http/html.blood:5`). Use `v.text_untrusted`-style discipline: interpolate external strings only through the typed holes |
| `pkg/ui` / `pkg/ui.web` / `pkg/ui.app` / `pkg/ui.desktop` | `ui` has native FFI (`allow_ffi: true`, `allow_callbacks: ["blood_ui_live_relayout_cb"]`); macOS Xcode CLT 16.3+, Linux wgpu-native + Vulkan + dev libs, Windows experimental (`pkg/ui/README.md:52-64`) | Native GPU desktop windows with retained view/layout/text/accessibility; `ui.app.run(title, w, h, state, draw, on) -> u8`; `ui.web`: `ui.web.Surface<Msg>` browser adapter over headless `ui.Scene`/`ui.Window`, 12-plane frame snapshot + JS host (`pkg/ui/web/js/{abi,window,host,render,editor,trap}.js`), zero Wasm imports, built with `--target wasm32-unknown-unknown` (see `tools/ui-preview/` and `bench/wasm/`) | **Not needed for BloodFS.** `ui.web` is real (guide ui: "iOS/Web use `ui.App<Msg>` + `ui.web.Surface<Msg>`"; `pkg/ui/web/README.md`; `tools/ui-preview/README.md`) but you ship and serve JS modules, build a wasm32 cdylib, wire ABI/offsets. For an optional live log UI, HTML+SSE via `pkg/html` + `pkg/http` is dramatically cheaper. Desktop `ui` requires FFI grants and native toolchains — wrong fit for a CLI/CI tool |
| `pkg/tui` (+ `pkg/terminal`) | `caps: [.Env]`, `ffi: Ffi {}`, deps `terminal` (allow_ffi), `ui.tokens`, `ui.doc`, `fuzzy` | Retained-frame cell terminal UIs, widgets, `tui.Runtime`, `tui.run`; no GPU dep | Possible for an optional `bloodfs top` terminal dashboard, but heavier manifest (FFI + `pkg/terminal`). Skip unless desired |
| `pkg/mcp` + `pkg/mcp/stdio` + `pkg/jsonrpc` | `mcp`: `caps: []`, dep `jsonrpc`; `mcp.stdio`: `caps: [.Stdio]`, dep `mcp` | **MCP server only.** `mcp.Schema`, `mcp.Catalog`, `mcp.Tool/Resource/Prompt`, `mcp.Session` (protocol versions `2025-06-18`, `2025-11-25`, `2026-07-28`; `server/discover`, `initialize`, `ping`, `*/list`, `tools/call` events; `Session.reply_tool`, `notify_progress`, `log_call`, caching, pagination, cancellation, `tools` with inputSchema/outputSchema/structuredContent, resources, prompts); `mcp.stdio.Runner`: `Runner.new(config)`, `Runner.next(mut session)` yields `Option<Event>`, `Runner.flush(...)`, `stop_reason`, uses `write_out_no_sigpipe`; max line = `session.max_message_bytes()` default 4 MiB (`pkg/mcp/README.md`; `pkg/mcp/stdio/runner.blood:50-127`; `pkg/mcp/stdio/package.blood:1-9`) | **No MCP client.** `pkg/jsonrpc` has both server (`server.blood`) and client (`client.blood`) for JSON-RPC 2.0 only ("transport-independent … callers keep their own framing"). A `bloodfs-mcp` binary is an MCP server: its tool handlers (inside the `main` loop or functions it calls) can `needs { http.Client }` (or link the storage engine) to call S3 over `pkg/http` client with `allow_http`/`allow_private_ips` or in-process storage. `mcp.stdio` is newline-delimited JSON-RPC over `std.sys.Stdio` (not HTTP); no SSE/streamable-HTTP MCP transport in-tree. Capability grants: `mcp` is `caps: []`; `mcp.stdio` needs `.Stdio` |
| `pkg/schedule` | `caps: [.Clock]`, `test_deps: [verify]` | Zero-alloc retry/repeat/cron schedules (`schedule.retry`, `retry_if`, `retry_with_hint`, `retry_with`, `retry_with_budget`, `RetryBudget`, `Driver`, cron parse/search, deterministic jitter) | Used by `http.Client.Retry`; useful for background GC/cleanup scheduling, retry of webhook notifications etc. |
| `pkg/cache` | `caps: []` | `cache.Lru`, `cache.Cache` (LRU/W-TinyLFU, weighted, TTL/TTI), `ShardedLru`/`ShardedCache` (linear, shareable), `Loading` (single-flight, SWR) | Good for metadata/object caches; **unseeded hash** — not HashDoS-safe for untrusted keys (use `std.SecureMap` or outer seeded hash) |
| `pkg/walk`, `pkg/watch` | `walk`: `caps: [.Env, .Fs]`, FFI symbol `getattrlistbulk`; `watch`: `caps: [.Clock, .Env, .Fs]`, deps walk | Directory walking with ignore rules; recursive filesystem watcher (inotify/FSEvents/ReadDirectoryChanges) | Optional (e.g., watching a data dir); not needed for S3 semantics |
| `std.json` | std | `@derive(std.Json)`, `std.json.encode<T>` (`std/json.blood:1144`), `decode<T>` (`:1219`), `decode_bytes` (`:1210`), `encode_pretty*`, `Cursor` for streaming parse, `Value`/object builder | For JSON control-plane/MCP/admin APIs. S3 REST is XML; JSON only for BloodFS's own UI/status/MCP |

---

## 7. Language and CLI ergonomics for BloodFS

### 7.1 CLI parsing: `@derive(cli.Command)` + `std.cli`

- Example (from toolchain `share/skill/examples/cli/main.blood`, identical to docs):

```blood
@derive(cli.Command)
pub struct Greet {
    @cli.Command(short: "n", help: "How many times to greet", default: "1")
    count: u64,
    @cli.Command(positional: true, help: "Who to greet")
    names: Vec<str>,
}

pub fn main() -> u8 needs { std.sys.Env, std.sys.Stdio } {
    try {
        let g = cli.parse<Greet>(std.os.args())?
        greet(g)?
        0
    } catch {
        std.sys.IoError { .. } => 1,
        u => cli.report(u),
    }
}
```

- API: `cli.parse<T: cli.Command>(args: Vec<str>) -> T fails { cli.Usage }` (`std/cli/parse.blood:20`), `cli.parse_versioned<T>(name, version, args)` (`:28`), `cli.parse_spec<T>(spec, args: [str])` (`:35`), `cli.parse_bytes` (`:45`), `cli.parse_self<T>() needs { std.sys.Env, std.sys.Process } fails { cli.Usage }` (`:95`, reads real argv), `cli.report(move usage) -> u8 needs { std.sys.Stdio }` (`:175`); `cli.Command` trait (`std/cli/lib.blood:285`), `cli.Spec`, `cli.Attrs`, `cli.Header`, `cli.Toggle`, `cli.RawOperand`; help/completion modules (`std/cli/help.blood`, `complete.blood`). Attributes seen in tests: `short`, `help`, `default`, `positional`, `last_wins: true`, `value_name` (e.g., `examples/llm-gateway/src/main.blood:36-43` uses `@cli.Command(last_wins: true, default: "8080", value_name: "PORT", help: "...") port: u16`, subcommands/enums, options).
- **Argv quirk:** `std.os.args()[0]` is the *first argument*, not the program name (skill table); use `cli.parse_self<T>()` to handle argv[0] correctly, or `std.sys.Env.arg(i)` (`argv[i+1]`, `std/sys/host.blood:27`). `examples/llm-gateway` uses a custom `Cli` struct with `std.os.args()`.
- Subcommands: enum variants with `@cli.Command` fields (tests in `std/cli/cli_tests.blood`: `enum Tool`, `enum Viewer`, `enum RootCountEnum`); exit codes via `main() -> u8`.
- Ergonomics verdict: excellent fit for `bloodfs serve|status|bucket|object|ls|cp|rm|gc|version`; `cli.report` prints usage/errors.

### 7.2 Signals and graceful shutdown

- `std.sys.Signal` enum (`std/sys/signals.blood:70`), `WATCHED_SIGNALS` (`:81`); `std.sys.Signals` service (`:499-521`): `open(signals: Vec<Signal>) -> SignalWatcher fails { IoError }`, `poll_fd(w: view SignalWatcher) -> Option<BorrowedFd>`, `try_recv(w) -> Option<Signal>`, `wait(w, timeout_ns: Option<u64>) -> Option<Signal>`, `close(move w)`; `SignalWatcher.close` helper (`:522`). `std.sys.Signals.Live` is in `Host`. Platform details: Darwin `EVFILT_SIGNAL` + `SIG_IGN`; Linux `signalfd` + block; restore on last close; `Signals.Test` for tests.
- Server integration: `http.serve_on_signals(listener, signals, options, on_tick)` (`server/app_service.blood:881`, App); `BoundServer.run_on_signals` (`server/server.blood:930`, Exchange); `serve_on_signals_handler[_plain]` (`app/routes.blood:1959,1975`, raw Handler); `ServeOptions.drain_ms = 5000` (`:1500-1507`) bounds drain when signal/tick says stop; `ServerHandle.shutdown()`/`wait_timeout(ns)`/`wait()` (`server/server.blood:281-296`) when using `BoundServer.bind` + `run` in a forked task.
- Pattern (README :86-98): `let listener = http.listen(8080)?; let signals = std.sys.Signals.open([.Int, .Term])?; defer signals.close() ?? (); http.serve_on_signals(listener, signals, http.ServeOptions {}, { _ => .Continue })?`. The `on_tick` closure is pure (no `needs`); a tick hook type (`http.TickHook` + `NoTick`, `app/routes.blood:1513-1527`) carries state/needs.
- On shutdown: close metadata DB cleanly (WAL checkpoint/close), stop worker pool (`pool.close()`), join scope; for `sql.sqlite.Open` closing on `provide` exit drains/closes statements/connections.

### 7.3 Structured logging to stdout + bounded ring buffer (tasks/channels)

- `std.Log` service is the single seam (`std/log.blood:236-250`), default `std.Log.Null`; all library code logs through `std.Log.*`; logs in handlers should use it (not `dbg`, which prints debug and is banned in external deps; `dbg` returns value).
- Provide a chain: e.g., a `Ring.Buffer` created before `provide` (`let ring = log.Ring.Buffer.new(4096)` — it is `Shared<Mutex<…>>`-backed, so it can be borrowed/shared), then `provide { log.Stderr(cfg), log.Ring(ring), StdoutJsonLayer } { … }`. `Ring(buf)` forwards to the inner `std.Log` and OR-gates `enabled`. Each `provide` drops stateful layers LIFO; `Ring.Buffer.close(move buf)` to release.
- For async fan-out to an SSE UI: keep `Ring.Buffer` accessible in the server's `Exchange`/`tick` state (it is `Shareable + Portable`? docs: "non-`linear` wrapper struct remains structurally linear via `Shared<Mutex<RingState>>`" — borrow across `fork`; to store in a layer/struct you can move it in and `close` on exit). On each tick (`ServeOptions.tick_ms` + `TickHook` or `on_tick` closure) call `ring.drain()` → records → `SseHub.publish(topic, SseFrame.data(json))` (`server/sse_hub.blood:77`), or render HTML/JSON polling from `ring.snapshot()`.
- Channels/tasks for a bounded log pipeline: `std.sync.Channel<T: ?Discard + std.Portable>` (`std/sync/channel.blood:177`), `Channel.new<T>(cap)` (`:373`; `cap=0` unbounded), `try_send`/`send` return `Result<(), SendError<T>>` (`:2499-2502`), `try_recv` (`:2504`), `recv() -> T fails { ChannelClosed }` (`:2508`), `recv_timeout` (`:2517`), `drain` (`:2519`), `close`, `sink`, `into_vec`, `release`; linear; MPMC FIFO; items must be `std.Portable`. `std.sync.Mutex<T>` inline linear lock (`Mutex.new`, `.with { mut v => … }`, `into_inner`), `std.sync.Shared<T>` linear atomic-RC (`new`, `new_mutex`, `share()` in `fork`, `with`, `with_mutex`, `release`/`release_mutex`), `std.sync.Atomic<T>`, `WaitFlag`. Tasks: `scope { fork { … } }`, `Task.join/join_ok/cancel`, `all`, `race`, `with_timeout`, `Channel.close` semantics (close inputs before joining; bounded outputs before joining blocked senders). Guide concurrency (`_guides.txt`).
- For BloodFS log capture, the simplest correct design: `pkg/log` `Ring.Buffer` (already bounded + dropped counter) + a stdout/stderr sink; no custom channel needed unless logs must cross threads to an OTLP/HTTP sink (`pkg/log/otlp` uses its own batching). If you do want a background writer task: bounded `Channel<OwnedRecord>` + `fork` writer with `try_send` and drop-on-full counter; but `ring.blood` already gives bounded memory + counters for free.

### 7.4 Error handling in handlers (`needs` / `fails`)

- `fn f(…) -> T needs { S } fails { E }`; `?` propagates, `??` defaults, `try { } catch { Variant { .. } => … }`; `fail .Variant` infers unique error type (`blood guide effects`). Error types must implement `Discard` (struct/enum) — no `str` errors.
- `@derive(http.Api)` / `@derive(http.Route)` handlers: declared `fails` map to status via `http.Status` trait (`app/routes.blood:540-563`): `impl http.Status for MyErr { fn status(_e: Self) -> u16 { … } }`; built-ins: `std.NotFound`→404, `std.Malformed`→400, `std.Overflow`→400, `std.sys.IoError`→500; body decode failure→422 (`README.md:122-125`); `http.Answered { answer: Response }` short-circuits to a custom response (`app/routes.blood:95-99`; `Request.json` fails `Answered`, `app/app.blood:169`).
- Manual `http.App` / `Handler`: exceptions don't exist — failures must be handled locally with `try/catch`/`??` and converted to `Response`/`tx` bytes. For S3, define your own `S3Error` enum (NoSuchBucket, NoSuchKey, InvalidRange, PreconditionFailed, MalformedXML, SignatureDoesNotMatch, …) with `code`, `message`, HTTP status, and a single `render_s3_error(tx, err, request_id, resource)` writer (XML `<Error>`).
- **Traps:** a runtime trap (checked `+ - *`, shift, divide-by-zero, bounds check `v[i]`, `utf8_boundary` slicing `str`, failed `requires`/`ensures`, `assert`) exits the **whole server process with status 101**, skips `defer` and graceful drain, closes all connections — also inside `WorkerPool` handlers (`README.md:152-160`; `blood guide traps`). Recoverable overflow uses the integer methods `checked_add` / `checked_mul` / `checked_sub` (returning `Result<_, std.Overflow>`, used e.g. in `pkg/http/h1/chunked.blood:577` and `pkg/http/date.blood:192`); integer conversions never trap but wrap (`to_u64()` of -4 wraps) — clamp before converting (`std.num.clamp`); `str` slicing must use char boundaries or bytes → `std.bytes.Bytes` → `to_str`/`from_utf8`; never index untrusted data with `[]`. Trap behavior is the single biggest robustness rule for BloodFS: validate every S3 input through checked APIs.

### 7.5 Enums, generics, services for the storage abstraction

- Generics: `fn f<T>(x: T) …` with trait bounds (`T: Eq + Hash`, `T: Show`, `T: ?Discard` for linear-aware containers, `T: std.Json`), monomorphized; `@derive` for Copy/Eq/Show/Hash/Json/Row/Table/Config/Command/Api/Statechart; no `dyn`, no associated types, no generic trait methods (`blood guide traps` "Not here yet").
- Two idiomatic abstraction styles:
  1. **Service + layers:** `service Storage { fn put(...) …; fn get(...) … }` with `layer Storage.Local(dir): Storage needs { std.sys.Fs, sql.Db }` and `layer Storage.Memory: Storage` (tests/`--memory`), selected once in `main` via `provide { Storage.Local(dir) } { … }`, helpers declare `needs { Storage }`. Services are monomorphic, so methods cannot be generic; use concrete types or `std.Json`/`Vec<u8>` payloads. This matches `std.sys.Fs`, `sql.Db`, `http.App` patterns and lets tests swap implementations (`provide { Storage.Memory, std.sys.MemFs }`). A layer can hold state; `std.sys.Fs` is `shareable`, so keep layer state `Shareable + Portable` if worker/shards need it (e.g., `Shared<Mutex<…>>`).
  2. **Closed enum backend + generic functions:** `enum Backend { Fs { root: str }, Mem { … } }` with functions `fn put<B: BackendLike>(…)`; or simply one implementation over `std.sys.Fs` (then `SystemFs` vs `MemFs` is already the swap).
- Linear types: `std.os.Fd`, `Task`, `Shared`, `Channel`, `kv.KvDb`, `AtomicFile` must be consumed exactly once; `Option<linear T>` needs `move` handling (`if x is .Some(v)` borrows a local unless `move x`); containers storing linear values use `Vec.new_linear<T>()`, `push_linear`, `pop_linear`, `drain_with`; `defer`/`errdefer` actions may call one direct non-generic call (`defer std.sys.Fs.close_quiet(move fd)`); `errdefer` cannot fail; jumping out of a defer is refused (`jump_out_of_defer`); a defer with `?` propagates on normal exit, and during unwinding an earlier failure wins — handle cleanup errors locally before returning.
- `@derive(Copy)` vs affine: structs holding `Vec`/`str`/DB handles are not `Copy`; moving into `Vec`/`Map` requires `move`; `Map.get` clones, `get_view` borrows (use `get_view`/`keys_view`/`for_each`); `for x in move xs` consumes.

### 7.6 Ownership traps that affect streaming bodies and handlers

| Trap | Effect / rule | Mitigation for BloodFS |
|---|---|---|
| Views into `rx` | `Request.body_bytes()`, `Request.path()`, `head.headers` spans, `WireRequest` spans all borrow the connection's receive buffer; cannot outlive the request or be stored in `Response`/`Exchange` state without copying | Copy what you keep (`.to_owned()`, `Bytes.push_bytes`, `Vec`); finish parsing before returning; don't stash `view str` in structs that outlive `handle` |
| `Response` owns its body | `Body.Text(str)`/`Body.Bytes(Vec<u8>)` moved into `Response`; `Body.SizedEmpty(n)` must never be serialized with body bytes (serializer answers 500 if `BodyMode.Full` with `n>0`) | Use `Body.SizedEmpty` only for HEAD; `Response.bytes` moves `Vec<u8>`; build large bodies into `tx` directly in raw `Handler` |
| `Handler.handle` signature | `mut tx: std.bytes.Bytes` — appending writes bytes; `write_bytes_response`/`ResponseWriter` append to `tx`; returning without writing a complete response breaks framing | Always write a complete status+headers+body (or error response) on every path; use `errdefer`-free plain code because `Handler::handle` cannot fail (catch internally) |
| `Exchange` is monomorphic and non-shareable | `Outcome.Pull`/`Sse` per-flight state must be stored in your `Exchange` struct keyed by `FlightId` (`pull(meta, flight, mut out)`); can't capture state in closures; cannot be shared across worker threads | Keep a map/queue keyed by `FlightId` inside the Exchange layer; `Exchange.on_close` to clean up; worker offload uses separate `WorkerHandler` |
| Closures | Stored closures (`fn(T) -> R`) cannot capture; capturing closures only inline at call sites; `needs` can't be written on callback types (call inline closure in a function that declares `needs`) | Handler callbacks (`TickHook`, `Handler`, `WorkerHandler`, `Exchange`, `App`) are service/trait types with their own `needs`, not closures |
| `Vec<view str>` vs `Vec<str>` | Only `Vec<view str>` (e.g., `std.text.split_views`) can hold views; `Vec<str>` always owns | Parse headers into owned strings or process in place |
| `str` indexing/slicing | `s[a..b]` traps on non-char boundary; `byte(i)`/`std.bytes` for byte-level parsing; `$"...${e}"` builds strings via `push` | Keep wire data as `[u8]`/`Bytes`; validate UTF-8 once with `to_str`/`validate_utf8`; use `std.text.find*`/`floor_char_boundary` for text |
| `std.sync.Channel<T>` items | `T: ?Discard + std.Portable`; channels linear (close/release rules; close before joining) | Use for job queues (`Channel<Job>` with plain structs/Vecs); careful with linear items (`close_drain`, `into_vec`) |
| `Shared<T>`/`Mutex<T>` | Linear; `share()` only inside `fork`; closure passed to `with_mutex` may `fail`/`?` via `fails E` | Wrap shared metadata caches/ring buffers; release with `Shared.release*`/`Mutex.into_inner` |
| `error` deallocation / `defer` | `defer` does not run on traps; `errdefer` only on failure; a failed cleanup during unwinding is swallowed unless handled | Rely on `AtomicFile.abort` via `errdefer` for temp cleanup (structured failures); traps still kill the process, so prevent traps |
| Recursion | No guaranteed tail calls; recursive enum cells are deep-copied on `.clone()`; use `loop`/`continue` | Use iterative parsers for XML/query/path; `xml.Scanner` is iterative |

---

## 8. Draft-plan corrections (explicit)

Each item: claim → verdict → what is actually true in v0.0.24 → evidence → what to write instead.

1. **"`std.sys.MemFs`" (as if it were the in-memory FS type / backend).**
   - **Mostly right, misleading.** `std.sys.MemFs` exists as a `provide`-able **layer** `pub layer std.sys.MemFs(): std.sys.Fs, std.sys.VolumeSwap` in `std/test/memfs.blood:133` (namespace `std.r#test`), intended for tests and shipped in the public `testing` std batch (`std/package.blood:4-6,24-32`). The owned in-memory FS struct is `std.test.MemFs` (`std/test/memfs.blood:8-10`), which is *not* the layer's storage (the layer holds a private `MemFsBox` under `Shared<Mutex<…>>`). Its `sync` is a no-op, `native_fd` returns `None`, `mtime` is a logical counter (not wall clock), `temp_seed` is `(0, 0)`, and `Stat.mode == 0`.
   - **Fix in plan:** call it "`std.sys.MemFs` test layer for `needs { std.sys.Fs }` code; `std.test.MemFs` is a separate owned struct". Don't claim an inspectable production in-memory backend from `std.sys.MemFs`; for `--memory` either wrap the whole process in `provide { std.sys.MemFs }` or implement BloodFS's own layer.

2. **"`pkg/xml` = canonical S3 XML serialization."**
   - **Wrong.** `pkg/xml` is a bounded incremental XML 1.0 **token scanner** plus entity decode/escape (`pkg/xml/package.blood:1-8`; scanner API `pkg/xml/scanner.blood`; `escape_text`/`escape_attr` `entities.blood:360-364`). It explicitly does **not** build a tree, match tags, resolve namespaces, validate a single root, interpret DTDs, normalize CRLF/attributes, or strip a BOM (`pkg/xml/README.md:94-99`). No XML writer or DOM exists in `std` or `pkg`.
   - **Fix:** "Use `pkg/xml.Scanner` for request bodies and hand-write S3 XML response serialization over `std.bytes.Bytes` using `xml.escape_text`/`xml.escape_attr`; build a small tree/state machine for `DeleteObjects`, `CompleteMultipartUpload`, `PutBucketCors`." Plan XML writer + fixture tests as real work.

3. **"`pkg/verify`" — does it exist, usable as `test_deps`?**
   - **Correct.** `pkg/verify` exists (`pkg/verify/package.blood`, `caps: []`), provides property tests (`verify.property`/`verify.check`/`verify.compare`), model checking (`Model<S,A>`, `Spec.explore/liveness/conform/refine/linearizable/campaign/sweep/walk`), `ReachTracker`, mutation gate `verify.breaks`, Mermaid statecharts (`pkg/verify/README.md`). It is already used as `test_deps: [Dep { name: "verify" }]` by `pkg/http`, `pkg/kv`, `pkg/bsqlite`, `pkg/ratelimit`, `pkg/schedule` (`pkg/http/package.blood:15-17`; `pkg/kv/package.blood:8`). Guide testing documents it (`blood guide testing`, "pkg/verify" section).
   - **Fix:** keep the plan's use of `pkg/verify` in `test_deps` (not a runtime dep); add model-based tests for storage state machine + SigV4/range/XML properties.

4. **"`ui.web` Wasm" (as a cheap optional UI).**
   - **Exists but not cheap.** `pkg/ui.web` (manifest `pkg/ui/web/package.blood`: `caps: []`, deps `ui` with `allow_ffi`, `ui.authority`, `abi`) is a browser host adapter: Blood-side `ui.web.Surface<Msg>` + zero-import 12-plane frame snapshot + **browser JS modules you must ship** (`pkg/ui/web/js/{abi,window,host,render,editor,trap}.js`), plus a wasm32 build (`--target wasm32-unknown-unknown`, wasm-ld; see `docs/targets.md:19-20,46`, `tools/ui-preview/README.md`, `bench/wasm/`). `pkg/ui` desktop is native GPU with FFI grants/callbacks and Xcode/wgpu requirements (`pkg/ui/README.md:52-64`).
   - **Fix:** for an optional live log UI, plan **server-rendered HTML (`pkg/html` + `http.Response.html`) + SSE** (or JSON polling) instead of `ui.web`; treat `ui.web`/`tui` as out-of-scope stretch goals. Don't put Wasm/JS toolchain requirements on the main build.

5. **"`pkg/mcp/stdio` client."**
   - **Wrong.** `pkg/mcp` is a sans-I/O MCP **server** core (`pkg/mcp/README.md`: `mcp.Session` answers `server/discover`, `initialize`, `*/list`, `tools/call`); `pkg/mcp/stdio` is a newline-delimited JSON-RPC **server transport** over stdio (`mcp.stdio.Runner.next(mut session)` yields inbound requests; `Runner.flush` writes replies; `mcp.stdio/package.blood:1-9`). There is no MCP client (protocol versions, catalog, session) in-tree. `pkg/jsonrpc` has a JSON-RPC 2.0 client (`pkg/jsonrpc/client.blood`) but that is not MCP.
   - **Fix:** plan `bloodfs-mcp` as an **MCP server** (stdio transport). Its tool handlers run in your `main` loop and may declare `needs { http.Client }` (calling the local S3 endpoint with `allow_http` + `allow_private_ips`) or call the storage engine in-process. If an MCP *client* is ever needed (e.g., tests driving an MCP server), you'd have to write the client side over stdin/stdout yourself (JSON-RPC 2.0 framing via `std.json` or `pkg/jsonrpc`).

6. **`pkg/http` "HTTP/2 + streaming + range responses" (as drop-in features of the server).**
   - **Overstated on all three counts unless qualified.**
     - **HTTP/2:** client and server exist (`H2Socket.accept(move fd, config)` `pkg/http/h2/socket.blood:52`, `H2Socket.respond`, `H2Conn.*`, HTTP/2 client `H2Socket.connect`, `h2/socket.blood:37`; `http.accept_tls` ALPN negotiation `h1/socket.blood:895`), **but** the high-level server (`http.serve`, `BoundServer`, `App`, `Exchange`) is HTTP/1.1 only (`BoundServer.run_tls*` serves HTTP/1.1 over TLS 1.3, README :206); HTTP/2 serving requires writing your own `H2Socket`/`H2Conn` event loop and `H2Config` (buffered default, `.Streaming` opt-in, limits README :195-204). No h2c upgrade, no server push, no automatic fallback. S3 SDKs use HTTP/1.1 by default — **drop HTTP/2 from the BloodFS plan** (or mark experimental, not via `serve`).
     - **Streaming:** **request** bodies are fully buffered in every high-level server seam (default 1 MiB, `h1/conn.blood:30-31`; `CompletedBody.Spooled` not constructed `exchange.blood:18-19`; `BodyPlan.Spool`/`Pipe` fall back to buffered `app_service.blood:252-274`); the only streaming request primitive (`Conn.begin_body_stream`/`take_body_chunk`, `h1/conn.blood:1162,1230`) is unused by the reactor/Handler/Exchange. **Response** streaming: `Outcome.Pull` streams chunks across turns but is chunked with `Connection: close` on HTTP/1.1 (`exchange.blood:492-514,796-870`); SSE is genuinely first-class (`SseHub.Memory` + `Outcome.Sse`/`StreamHandler`/`SSE writer`); raw-Handler `begin_chunks`/`write_chunk` only build chunked bytes inside the buffered `tx`; `StaticReply.write_head` + `std.sys.Net.sendfile` exists only for custom loops, and `StaticReply.into_response`/`serve_file` buffer with a 16 MiB default cap (`static.blood:100,1534-1545`).
     - **Range responses:** support lives in `pkg/http/server/static.blood` as reusable helpers for static files: single byte range parsing (`parse_byte_range`, `static.blood:445`; multi-range `.Ignore`), RFC 9110 conditionals (`check_conditions` `:306`, `if_range_matches` `:540`), `open_static_file` (`:1210`), `StaticReply.write_head` (`:1411`), weak ETags `file_etag` (`:180-199`). There is **no S3 range/conditional implementation** in `Response`/`App`/`Exchange`; you must implement `Range`/`If-Match`/`If-None-Match`/`If-Modified-Since`/`If-Unmodified-Since` semantics for GET/HEAD/PUT/Copy with strong ETags (MD5) and build `Content-Range`/206/416/304/412 yourself (reusing `parse_byte_range` and `check_conditions` where the semantics match).
   - **Fix in plan:** replace "HTTP/2 + streaming + range responses" with: "HTTP/1.1 server via raw `http.Handler` (HTTP/2 primitives exist but not integrated); buffered request bodies up to configurable cap (streaming upload/download needs custom `Conn` loop or `Exchange.Outcome.Pull` with connection-close); range/conditional parsing helpers in `static.blood` reused for an S3-specific range/conditional layer; SSE only via `Exchange`/`StreamHandler` or polled snapshot."

7. **Implicit claim that `http.App`/`@derive(http.Api)` can serve S3 routes.**
   - **Wrong for the data plane.** Router default rejects `%2F` anywhere (`app/router.blood:2456-2462`), `*catch-all` rejects `%2F`, traversal, segments ending in `.` or space (`:1888-1900`), and only `ParamEncoding.Encoded` `{param}` may capture `%2F` with further restrictions (`:1844-1886`). Use `http.App`/`@derive(http.Api)` for admin/UI/control endpoints only; S3 buckets/keys go through raw `Handler` (or your own request parsing) with no router in between.

8. **`HostRouter` / virtual-host routing as if built in.**
   - `http.HostRouter` exists (`app/host_router.blood:268-861`, exact/wildcard/default, SNI) but is **not wired into** `http.serve`/`BoundServer`/`Exchange`/`App` (no references outside its file). `bucket.localhost` routing must be written in your handler (Host header parsing) or a custom dispatcher. Also note `*.localhost` DNS resolution is an OS/client concern.

9. **Server configuration defaults.**
   - The defaults are developer-sized: 1 MiB body, 8 KiB head, 32 header fields, 60 s idle, 10,000 connections (`h1/conn.blood:28-61`; `app/routes.blood:1368`). Presigned S3 URLs/headers can exceed 8 KiB/32 fields; plan explicit `Config { max_head, max_headers, max_body, idle_ms, … }` values and document memory/body trade-offs.

10. **SigV4 / checksums / crypto maturity.**
    - No SigV4 implementation in `std`/`pkg`; primitives exist (`std.crypto.hmac_sha256`, `Sha256`, `md5`, `ct_eq`, hex/base64) but crypto is declared unaudited (`std/crypto/README.md:3-5`). No streaming MD5; **no CRC64NVME** (only CRC32/CRC32C/SHA1/SHA256); `sql.sqlite.Open` defaults `synchronous=NORMAL` (can lose recent commits on power loss — raise via `Sqlite.pragma_exec` if your durability tests need it). Plan to implement SigV4 (and optionally `aws-chunked` decoding), add CRC64NVME if R2 checksum parity is targeted, and state the crypto/durability posture.

11. **"pkg/http server does arbitrary methods" (if implied).**
    - `http.Method` is a closed 10-variant enum; unknown methods get `501`, `CONNECT` is refused `501` (`http.blood:30-53,570-580`; `h1/conn.blood:514-519`). The S3/R2 method set (GET, HEAD, PUT, POST, DELETE, OPTIONS) is covered; no arbitrary extension methods.

---

## 9. What this implies for the BloodFS architecture (condensed)

| Layer | Recommended Blood seam | Why / evidence |
|---|---|---|
| S3 HTTP data plane | Raw `http.Handler` (`serve_on_signals_handler[_plain]` with `Config` raised; host parsing in handler; percent-decoded key from raw target) — or a custom `Conn` loop if true streaming uploads are required | Router rejects S3-valid targets (§1.2, §1.3, §1.6); raw handler gives parser-level access with no normalization; signals + drain built in (`routes.blood:1959-1987`) |
| Blocking storage work | Worker-lane via `Exchange` + `BodyPlan.Worker` + `WorkerHandler` + `WorkerPool` (requires restructuring around `Exchange`), or shard servers with `SO_REUSEPORT` (`listen_shards`), or accept single-thread latency for a local emulator | Reactor is single-threaded/non-suspending (`router.blood:126-132`; `worker.blood:1-38`) |
| Control plane / admin UI / status / metrics | `http.App` or `@derive(http.Api)` (typed routes + typed client) on separate listener or within the same handler for `/_bloodfs/*`; `pkg/html` SSR + SSE/polling | Router restrictions are fine for fixed control paths; `@derive(http.Api)` gives client for CLI/MCP tests |
| XML | Hand-written writer + `pkg/xml.Scanner` parser | §2 |
| Object blobs | `std.sys.Fs` with opaque blob IDs, `AtomicFile.create` + `write_all` + `commit_durable(..., .Stable|.Ordered)`, `errdefer abort` | §4 |
| Metadata | `pkg/sql` + `pkg/sql/sqlite` `sql.sqlite.Open` (WAL, `readers`), run in worker/shard; `sql.sqlite.Memory` + `std.sys.MemFs` in tests; `pkg/kv` alternative | §5 |
| SigV4 / checksums | Own module over `std.crypto` (`hmac_sha256`, `Sha256`, `md5`, `ct_eq`), `std.enc`; add CRC64NVME if R2 parity | §3, §8.10 |
| CLI | `@derive(cli.Command)` + `cli.parse_self` + `cli.report`; `main() -> u8` | §7.1 |
| Config | `pkg/config` (TOML/env/flags overrides) | §6 |
| Logging / live log UI | `std.Log` + `pkg/log` `Ring.Buffer` + `Stderr`/custom stdout JSONL; SSE via `Exchange`/`StreamHandler` or polled `ring.snapshot()` | §6, §7.3 |
| Signals / shutdown | `std.sys.Signals.open([.Int, .Term])` + `serve_on_signals*`/`run_on_signals`; `drain_ms`; close DB/pool | §7.2 |
| MCP | `pkg/mcp` + `pkg/mcp.stdio` MCP server; tool handlers call `http.Client` (with `allow_http` + `allow_private_ips`) or engine directly | §6, §8.5 |
| Tests | `provide { std.sys.MemFs }`; `sql.sqlite.Memory`; `pkg/verify` in `test_deps` (`verify.property`, `Model`, `Spec.explore/linearizable`); `std.test.fs_contract`; `pkg/http` `TestReq`/`TestRes`/`Client.Stub` | §4.3, §6 |
| UI | Server-rendered HTML + SSE; avoid `ui`/`ui.web`/`tui` in v1 | §6, §8.4 |

---

## 10. Residual uncertainties / things to verify empirically before finalizing the plan

1. **Compile/run smoke tests** were not executed for this report (other agents' scratch builds confirm the toolchain works). First implementation spike should compile a raw `Handler` + `serve_on_signals_handler[_plain]` + `std.sys.MemFs` test to confirm the exact `needs`/`provide` clause set and grants in a fresh package manifest (`pkg/http` needs grants for its transitive `tls`/`tls.io`/`schedule` caps per `blood guide packages`).
2. **`pkg/kv` over `std.sys.MemFs`** (nlink/FileId/temp_seed/lock) is likely supported but untested here; `sql.sqlite.Memory` + `std.sys.MemFs` is the safer in-memory test combo.
3. **SigV4 streaming (`aws-chunked`)** behavior of the actual SDK versions in CI (boto3, aws-sdk-js v3, aws CLI) must be captured (see `03-s3-r2-protocol.md` / `_scripts/cap`); decide whether to decode streaming payloads or force non-streaming signing in docs/config.
4. **Memory ceiling** of buffered request bodies at chosen `Config.max_body` × concurrent PUTs, and whether `Exchange`+`WorkerPool` restructuring is worth it versus `SO_REUSEPORT` shards.
5. **`std.sys.Fs.exchange`** is Linux `renameat2(RENAME_EXCHANGE)` / macOS `renameatx_np(RENAME_SWAP)` and unsupported (`ENOTSUP`) on Windows (`fs.blood:293-308`); and `sql.sqlite.Open` `synchronous=NORMAL` behavior under the emulator's crash tests (`verify` + SIGKILL harness) — confirm what durability BloodFS promises and test on each target OS.

---

*End of report. Companion files: `_guides.txt` (raw guide dumps), `00-orchestrator-web-notes.md`, `03-s3-r2-protocol.md`, `04-license-strategy.md`.*
