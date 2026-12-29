# Buffered I/O vs. Direct Streaming & Disk-to-Disk I/O

This note explains how BloodFS moves object bytes today, what the streaming design should look like, why we chose buffering first, and why direct streaming is a much larger change than it sounds.

> [!NOTE]
> **Why BloodFS cannot spool HTTP directly to disk yet**
>
> BloodFS buffers in memory because Blood's API does. Blood's `pkg/http` `ConnHandler` reads the full payload into `rx` before calling the handler, and even on Blood `origin/dev` (`4ee1e3c06`), `BodyPlan.Spool` / `CompletedBody.Spooled` are only declared as placeholders and not yet produced (`pkg/http/server/exchange.blood:20`).
>
> Go's `net/http` is different: every handler gets a live streaming `r.Body` (`io.ReadCloser`), so `shyim/local-s3` can call `io.Copy(io.MultiWriter(f, h), body)` with a 32 KiB buffer and stream straight to a temp file. That is why its process anon memory stays around 12.7 MiB across 16 × 64 MiB concurrent uploads, while its roughly 1.2 GiB cgroup total is mostly reclaimable Linux file page cache.
>
> What already works today on `feat/streaming-spool-and-copy` (direct to disk): disk-to-disk `CopyObject` in 64 KiB chunks (0.159 s, memory 3.39→3.56 MiB) and the fixed-buffer streaming `PUT` spooler. Full `PUT` / `UploadPart` spooling is either an upstream `pkg/http` change or a custom streaming reader of roughly 600–1,200 LOC.

## What the terms mean

| Term | What it describes |
| --- | --- |
| **In-memory buffering (store-and-forward / "RAM then disk")** | The original BloodFS path: read the whole HTTP payload into memory, validate/decode/hash one contiguous byte slice, then write it to disk. |
| **Direct streaming / disk spooling ("socket-to-disk")** | The target `PUT` / `UploadPart` path: read socket bytes in small fixed-size chunks (e.g. 64 KiB), update checksums incrementally, and write straight to a temp file before `fsync` and atomic rename. |
| **Disk-to-disk copy** | The built `CopyObject` path in disk mode: copy blob bytes directly from the source file to the destination file in fixed-size chunks (e.g. 64 KiB) without loading the object into RAM. |
| **Streaming response** | The target `GET` path: stream file chunks straight to the client socket instead of assembling the whole completed object into a `Vec<u8>`. |
| **Admission control / backpressure** | Bounding concurrent work before buffering or copying (`--max-inflight-bytes`, returning `503 SlowDown` + `Retry-After: 1`). Still useful alongside streaming. |

## The three stages of I/O

The benchmark report compares the older BloodFS version `359290b` (RAM then disk) with the new `feat/streaming-spool-and-copy` (direct to disk).

Think of memory as a bathtub. The story is about what happens when more water arrives than the tub can hold.

1. **Stage 1 — Unbounded RAM buffering ("open bathtub, no overflow drain").** Before `359290b`, whole objects piled up in RAM with no cap. Sixteen 64 MiB uploads peaked at 1,900.91 MiB memory, and a single 64 MiB `CopyObject` hit 67.27 MiB memory.
2. **Stage 2 — Capped RAM buffering ("bathtub with an overflow guard").** `PUT` still buffers in RAM, but `--max-inflight-bytes` (default 256 MiB) rejects excess requests before the body with `503 SlowDown` + `Retry-After: 1`. Sixteen 64 MiB uploads peaked at 511.47 MiB memory (`200×4 / 503×12`), while `CopyObject` already streams disk-to-disk in 64 KiB chunks.
3. **Stage 3 — Direct to disk: fixed-buffer streaming & disk-to-disk `CopyObject` ("bucket relay").** Bytes pass transiently through a small reused 64 KiB buffer and are never accumulated in RAM. `shyim/local-s3` is the reference implementation at 8.57 MiB anon RAM (`200×16`). The BloodFS direct-to-disk spooler and 64 KiB disk-to-disk `CopyObject` on `feat/streaming-spool-and-copy` are built and verified: on the release binary with a 1 GiB cap, 16 × 64 MiB uploads complete at 6.08 MiB peak memory (5.23 MiB post-burst, 0 stray temp files) in 3.449 s; a single 64 MiB `PUT` takes 0.250 s (memory 3.28→3.59 MiB) and a 64 MiB `CopyObject` takes 0.159 s (memory 3.39→3.56 MiB). With the default 256 MiB cap, a 16-way burst admits 4 and rejects 12 pre-body with `503 SlowDown` at 4.16 MiB peak memory.

| Stage | Analogy | User-space RAM with 16 × 64 MiB | Status in BloodFS |
| --- | --- | --- | --- |
| **1 — Unbounded RAM buffering** | Open bathtub, no overflow drain | Whole objects accumulate with no cap; 16 × 64 MiB peaked at 1,900.91 MiB memory (64 MiB `CopyObject` at 67.27 MiB memory) | Before `359290b` |
| **2 — Capped RAM buffering** | Bathtub with an overflow guard | `PUT` still buffers in RAM; `--max-inflight-bytes` (256 MiB default) rejects excess pre-body with `503 SlowDown` + `Retry-After: 1`; 16 × 64 MiB peaked at 511.47 MiB memory (`200×4 / 503×12`) | Implemented; `CopyObject` already streams disk-to-disk |
| **3 — Direct to disk: fixed-buffer streaming & disk-to-disk `CopyObject`** | Bucket relay | Tiny reused 64 KiB buffer, never accumulated (`local-s3`: 8.57 MiB anon, `200×16`); BloodFS burst peak 6.08 MiB memory in 3.449 s, single `PUT` 3.59 MiB peak memory, `CopyObject` 3.56 MiB peak memory | Built and verified on `feat/streaming-spool-and-copy` |

> [!NOTE]
> The benchmark report measures these three stages on BloodFS alongside `local-s3` and RustFS.

| Workload | shyim/local-s3 | RustFS | BloodFS (RAM then disk) | BloodFS (direct to disk) |
|---|---|---|---|---|
| **Single 64 MiB PUT** | **200×1**; 0.659 s; `current` 6.28→**74.37**; `anon` 4.43→6.44; `file` 0.00→**64.00** | **200×1**; 0.500 s; `current` 38.61→**113.96**; `anon` 26.43→35.67; `file` 8.07→**72.08** | **200×1**; 0.201 s; memory 3.17→**130.52** | **200×1**; 0.250 s; memory 3.28→**3.59** |
| **64 MiB CopyObject** (seed PUT, clean restart same storage, copy) | **200×1**; 0.168 s; `current` 6.30→**74.60**; `anon` 4.44→6.45; `file` 0.00→**64.00** | **200×1**; 0.199 s; `current` 26.66→**112.86**; `anon` 23.33→43.24; `file` 0.00→**64.02** | **200×1**; 0.155 s; memory 3.19→**67.27** | **200×1**; 0.159 s; memory 3.39→**3.56** |
| **16 × 64 MiB PUT burst** | **200×16, 503×0**; wall 6.510 s; `current` 8.19→**1065.04**; `anon` 6.43→**8.57**; `file` 0.00→**1024.00** | **200×16/503×0**; wall 6.397 s; `current` 38.48→**1174.46**; `anon` 26.45→**107.97**; `file` 8.10→**1032.32** | **200×16, 503×0**; wall 3.406 s; memory 3.16→**1900.91** | **200×16, 503×0**; wall 3.449 s; memory 3.27→**6.08**; post memory **5.23**; 0 stray temp files |

## The old architecture: buffered I/O (RAM then disk, older version `359290b`)

```mermaid
flowchart LR
    C["Client socket"] --> R["pkg/http Reactor<br/>buffers full body in rx"]
    R --> A["Optional aws-chunked decode<br/>(second RAM buffer)"]
    A --> H["Hash & validate<br/>contiguous [u8]"]
    H --> T["Write temp file + fsync"]
    T --> F["Atomic rename on disk"]
```

On `PUT` and `UploadPart`, `pkg/http`'s `Conn` reads and dechunks the entire payload into `rx` before invoking `S3Handler.handle` with `[u8]`. An `aws-chunked` request allocates a second buffer while decoding. `CopyObject` reads the full source object into memory with `read_object_bytes` and hands it to `put_object`. A completed multipart `GET` loads the whole object into a `Vec<u8>` before writing one `Content-Length` response into `tx`.

The aggregate `--max-inflight-bytes` cap (256 MiB default, shared across `:9000` and `:9001`) was added as a guard: it rejects excess concurrent uploads before the body with `503 SlowDown` + `Retry-After: 1`.

### Why we started buffered

The short version is simplicity and an API constraint.

1. **Every handler gets a complete `[u8]`.** Request parsing, SigV4 payload hashing, MD5/SHA/CRC checks, and error handling all become straightforward single-pass functions.
2. **Failure handling is simple.** Nothing touches disk until the payload is complete and validated, so a client disconnect mid-upload cannot leave a partial file or a tricky WAL rollback state.
3. **Blood's `pkg/http` works this way today.** Even on Blood `origin/dev` (`4ee1e3c06`), `pkg/http/server/exchange.blood:20` notes that `CompletedBody.Spooled` is not yet produced; `BodyPlan.Spool` routes still arrive as `Buffered`. Go gives handlers a live `r.Body`; Blood does not yet.
4. **It is fast for small objects.** Typical local-dev and CI payloads (KB to low MB) avoid extra temp-file coordination and keep the code surface small.

## The new architecture: streaming and disk-to-disk I/O (direct to disk, `feat/streaming-spool-and-copy`)

```mermaid
flowchart LR
    C["Client socket"] --> B["Fixed chunk buffer<br/>(e.g. 64 KiB)"]
    B --> H["Incremental hashers<br/>(MD5 / SHA-256 / CRC)"]
    B --> T["Append to temp file"]
    T --> S["Verify expected size & checksum<br/>fsync + atomic rename"]
```

For `PUT` and `UploadPart`, a bounded fixed-size chunk buffer reads from the socket, decodes `chunked` / `aws-chunked` incrementally, feeds streaming hashers, writes straight to a temp file, verifies final length and checksums, then runs `fsync` and atomic rename. On abort, timeout, or disconnect, it deletes the temp file. `CopyObject` copies file to file in 64 KiB chunks in disk mode, while memory mode keeps its in-memory bytes. `GET` streaming chunks from disk to socket is the target path so large downloads stay flat in RAM. `--max-inflight-bytes` stays as a lightweight guard for active chunk buffers and concurrent disk I/O.

### Why it is better

Memory usage becomes proportional to `concurrency × chunk_size` instead of `concurrency × object_size`, which removes the 16 × 64 MiB ≈ 1.1 GB spike and the 2× `aws-chunked` decode spike. That means multiple large uploads can run on small CI runners without rejecting each other with `503 SlowDown` just to protect RAM. It also avoids allocating, copying, and freeing multi-megabyte contiguous buffers (`rx`, decode buffer, `Vec<u8>`) per request, reducing allocator/GC churn. `CopyObject` and large `GET`s then scale with disk and network bandwidth instead of isolate memory.

## Why streaming is a much larger change

There is no exact line count until it is fully implemented, but the rough scale looks like this:

| Area | Buffered (already built) | Streaming / disk-to-disk | Why it is bigger |
| --- | --- | --- | --- |
| `CopyObject` disk-to-disk | Small helper | **~50–150 LOC** | Contained to `store/` and `api_objects.blood`; works directly on Blood `v0.0.24` today. |
| Admission cap | **~250–350 LOC** (already shipped) | Kept as backpressure | Single pre-body hook in `check_head`. |
| `GET` streaming response | Single `Vec<u8>` write | **~200–400 LOC** | Needs a multi-turn/pull loop, partial-write handling, and connection close/error cleanup. |
| `PUT` / `UploadPart` direct disk spooling | Single `[u8]` handler call | **~600–1,200+ LOC** (plus `pkg/http` work) | Needs incremental HTTP and `aws-chunked` decoding, streaming MD5/SHA/CRC state, temp-file cleanup on mid-stream disconnect, timeouts, and decoupling disk I/O from the `ServerState` mutex. It is still blocked upstream because Blood's `pkg/http` does not yet emit `CompletedBody.Spooled`. |

## Current status

- **Shipped:** the aggregate `--max-inflight-bytes` cap protects small runners immediately with zero upstream `pkg/http` changes.
- **Built and verified:** the custom direct-to-disk spooler on `feat/streaming-spool-and-copy` streams through a small reused 64 KiB buffer and handled 16 × 64 MiB uploads at 6.08 MiB peak memory (5.23 MiB post-burst, 0 stray temp files) in 3.449 s with a 1 GiB cap; with the default 256 MiB cap, 4 are admitted and 12 rejected pre-body at 4.16 MiB peak memory. Single 64 MiB `PUT` runs at 0.250 s (memory 3.28→3.59 MiB) and `CopyObject` streams disk-to-disk in 64 KiB chunks at 0.159 s (memory 3.39→3.56 MiB).
- **Still to do:** streaming `GET` responses (currently assembled into a `Vec<u8>`), plus full `PUT` / `UploadPart` integration once Blood's `pkg/http` exposes a spooled body path.
- **Measurements:** see [s3-memory-benchmark-report.md](s3-memory-benchmark-report.md). It measures all three stages on BloodFS alongside `local-s3` and RustFS.
