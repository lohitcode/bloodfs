# BloodFS vs local-s3: Docker-vs-Docker benchmark

**Run date:** 2026-12-27 (UTC) · **Suite:** quick · **Harness:** [`benchmarks/bench.py`](../benchmarks/bench.py) 1.0.0
**BloodFS:** `bloodfs:dev` (v0.1.0, Apache-2.0, built from this repo's Dockerfile) · **local-s3:** `ghcr.io/shyim/local-s3:latest` (v0.2.0, MIT, digest `sha256:18a219cd…`)

> **Disclosure:** BloodFS is the project this repository is for; `local-s3` is an independent MIT-licensed
> local S3 server by shyim. Both were run unmodified as Docker images on the same machine through the exact
> same harness and client. Full tables, raw samples and methodology: [`benchmarks/RESULTS.md`](../benchmarks/RESULTS.md)
> and [`benchmarks/results/20261227-181329.json`](../benchmarks/results/20261227-181329.json).

## TL;DR

- **BloodFS is not a smaller image or a faster small-object writer yet.** Image is 9.91 MB vs 7.56 MB compressed (1.31×), cold start 185 ms vs 153 ms (1.21×); small PUTs (163–235 vs 257–481 ops/s) and DELETEs (260 vs 1,104 ops/s) are **slower**, because every mutation durably writes + fsyncs the blob and rewrites `index.json` (local-s3 writes without fsync).
- **BloodFS is much faster at reads and listings.** Small GETs are 1.2–1.34× faster (up to 2,246 ops/s), 8 MiB GETs 1.21–1.24× faster at 8/32 clients, and `ListObjectsV2` over 1,000 keys is **3.55× faster** at 1 client (265 vs 75 ops/s, 2.01× at 8) thanks to the in-memory sorted index.
- **Idle footprint is tiny for both; BloodFS idles lower.** 1.90 MiB vs 5.63 MiB `docker stats` working set.
- **Peak memory under heavy 8 MiB concurrency is BloodFS's weak spot.** 400 MiB vs 114 MiB working set, because request bodies and responses are buffered and copied in memory (documented limitation; streaming/offload is a 0.3 roadmap item).
- **Correctness: BloodFS passes 19/20 feature checks, local-s3 17/20.** BloodFS passes conditional `If-None-Match: *` PUTs, `<bucket>.localhost` virtual-host addressing and an explicit R2 profile; local-s3 passes those only partially/not at all. BloodFS's single failing row is `/_healthz` on the S3 port — **by design** (port 9000 stays 100% standard S3; the web console is on 9001). Both ship a web UI: local-s3 at `/_ui` on the S3 port, BloodFS on its dedicated port 9001.

## Headline numbers (quick suite, Docker-vs-Docker)

| Metric | BloodFS | local-s3 | BloodFS ÷ local-s3 |
| --- | --- | --- | --- |
| Image size — compressed / uncompressed | 9.91 MB / 50.28 MB | 7.56 MB / 25.65 MB | 1.31× / 1.96× |
| Cold start → first signed request (median of 5) | 184.6 ms | 152.9 ms | 1.21× |
| Idle memory — `docker stats` working set | **1.90 MiB** | 5.63 MiB | **0.34×** |
| Peak memory under load — `docker stats` working set | 400.10 MiB | 113.90 MiB | 3.51× |
| Peak CPU under load (100% = 1 core) | 75.8 % | 94.3 % | 0.80× |
| PUT 1 KiB — 1 / 8 / 32 clients (ops/s) | 163 / 235 / 174 | 257 / 481 / 412 | 0.64× / 0.49× / 0.42× |
| GET 1 KiB — 1 / 8 / 32 clients (ops/s) | **600 / 1,921 / 2,246** | 446 / 1,580 / 1,860 | **1.34× / 1.22× / 1.21×** |
| PUT 8 MiB — 1 / 8 / 32 clients (MiB/s) | 89.9 / 122.0 / 123.3 | 68.1 / 161.0 / 132.6 | 1.32× / 0.76× / 0.93× |
| GET 8 MiB — 1 / 8 / 32 clients (MiB/s) | 128.0 / **173.2 / 168.2** | 162.9 / 139.3 / 139.4 | 0.79× / **1.24× / 1.21×** |
| Multipart upload (3 × 5 MiB, sequential) | 60.9 MiB/s | 69.2 MiB/s | 0.88× |
| ListObjectsV2 (1,000 keys) — 1 / 8 clients (ops/s) | **265 / 376** | 75 / 187 | **3.55× / 2.01×** |
| DELETE 1 KiB — 8 clients (ops/s) | 260 | 1,104 | 0.24× |
| Feature / correctness checks | **19 / 20** | 17 / 20 | — |

*Ratio = BloodFS ÷ local-s3 (higher is better for throughput; for size/startup/RSS/CPU, below 1.0 means BloodFS is smaller/lower).*

## How it was measured

- **Host:** Apple M1 Pro (8 cores), 16 GiB RAM, macOS 27.3, Docker Desktop 29.10.2 (linux/arm64), Python 3.15.2.
- **Containers:** identical limits `--cpus 2 --memory 1g`, fresh host bind-mount at `/data`, pre-created bucket `bench`, servers run **sequentially** on the same host (BloodFS on `127.0.0.1:19000`, console published on `19001`; local-s3 on `127.0.0.1:19001`).
- **Client:** one stdlib-Python SigV4 client over keep-alive `http.client` connections with raw payloads (hex SHA-256 `x-amz-content-sha256`) for every load scenario and most correctness checks — identical code for both servers. AWS CLI v2.40.3 is used only for the CLI rows.
- **Checksums:** the main AWS CLI checks force `AWS_REQUEST_CHECKSUM_CALCULATION=when_required` so both servers get the same plain payloads; a separate check runs the CLI default (`when_supported`, CRC64NVME + `aws-chunked`) against both and both pass.
- **Warm reads:** GET/LIST scenarios run untimed warm-up requests and reuse keys written by the PUT phase, so both servers benefit from warm page cache and their in-memory state.
- **Quick suite:** one pass per scenario, c ∈ {1, 8, 32}, 8 MiB large objects, 15 MiB multipart, 1,000-key listing. Run `./benchmarks/run.sh --full` for 64 MiB objects, 3 repeats and medians.

## Reading the results honestly

| Area | Winner | Why |
| --- | --- | --- |
| Read path & listings | **BloodFS** | Metadata lives in an in-memory map; listings are a sorted walk (no directory scan), responses are written in one buffered pass. 1.2–3.6× faster in this suite. |
| Durable writes | **local-s3** | BloodFS calls `Fs.write` (temp file → fsync → rename → dir sync) for every blob **and** rewrites + fsyncs `index.json` on every PUT/DELETE. That is real durability local-s3 does not pay for, and it costs ~2–4× on tiny writes/deletes. Batching/snapshotting the index is on the 0.3 roadmap. |
| Peak memory | **local-s3** | BloodFS's HTTP layer buffers each request body and each response (plus copies) in memory; 32 concurrent 8 MiB GETs/PUTs peak at ~400 MiB. `local-s3` streams. Streaming request bodies and worker-lane/streaming responses are 0.3 roadmap items; `--max-body-bytes` bounds it in the meantime. |
| Image & boot | **local-s3** (slightly) | Go static binary ≈ 7.6 MB compressed vs BloodFS's Blood binary on a distroless glibc base ≈ 9.9 MB; cold-start medians are 153 vs 185 ms. Both boot in under 0.3 s. |
| Idle memory | **BloodFS** | 1.90 MiB vs 5.63 MiB working set after 5 s idle. |
| Wire correctness breadth | **BloodFS** | See the matrix below: conditional writes, virtual-host addressing, R2 profile, per-bucket CORS via the S3 API. (local-s3 also round-trips 1 KiB and 9 MiB multipart via AWS CLI, ranges, presigned URLs, DeleteObjects and CopyObject.) |

### Feature / correctness matrix (20 checks)

| Check | BloodFS | local-s3 | Notes |
| --- | --- | --- | --- |
| ListBuckets, Create/Head/DeleteBucket, AWS CLI `s3 cp` 1 KiB & 9 MiB, `ls`, `rm`, default checksum mode, presigned GET, bad-signature 403, CORS preflight (with its own config model), ListObjectsV2 pagination, multipart ETag, Range, DeleteObjects, CopyObject | ✅ | ✅ | Both pass the core 16. |
| Conditional PUT `If-None-Match: *` | ✅ | ❌ | local-s3 overwrote the existing key (200 instead of 412). |
| Virtual-host addressing (`<bucket>.localhost`) | ✅ | ❌ | local-s3 returned 404 (path-style only). |
| R2 profile / `region=auto` | ✅ | ⚠️ partial | BloodFS: explicit `BLOODFS_PROFILE=r2` (region `auto`, R2 header policy, `ExpiredRequest`). local-s3 signs `auto` requests but has no R2 profile. |
| Dedicated health endpoint on the S3 port (`/_healthz`) | ❌ (by design) | ✅ | BloodFS keeps port 9000 100% S3/R2: use signed `ListBuckets`/`HeadBucket`, `bloodfs doctor`, or the console on 9001. |
| Web UI reachable | ✅ (port 9001) | ✅ (`/_ui` on port 9000) | local-s3's console is served on the S3 port; BloodFS's is a separate loopback admin port with a numbered-index, hairline-grid UI in the Anomaly design language, four sections, presigned-URL generator and live request log. |

**Totals:** BloodFS 19 pass · 1 fail (by design) — local-s3 17 pass · 1 partial · 2 fail.

## What this means for each project

- **Choose local-s3 today for:** the smallest image, streaming behaviour under concurrent large objects, fastest tiny PUT/DELETE throughput, and a mature single-binary footprint.
- **Choose BloodFS for:** strict S3 + explicit R2 profiles, a pure-S3 API port (no admin/health routes mixed into the bucket namespace), conditional writes and virtual-host addressing, much faster reads/listings, the lowest idle footprint, an agent-friendly CLI/contract, and a local-storage engine written in Blood (the project's point).
- **Known BloodFS improvements already queued** (see `ROADMAP.md` / `PLAN.md` §J.3): index snapshotting/compaction to stop per-mutation full rewrites, streaming request bodies + worker-lane offload to cut peak RSS, and a smaller runtime image via a musl/static build.

## Reproduce

```sh
# 1. Build the BloodFS image from this repo
docker build -t bloodfs:dev .

# 2. Run the same quick suite (pulls local-s3 if missing)
./benchmarks/run.sh --quick --no-pull \
  --bloodfs-image bloodfs:dev \
  --local-s3-image ghcr.io/shyim/local-s3:latest

# 3. Full suite: 64 MiB objects, 3 repeats
./benchmarks/run.sh --full
```

Artifacts land in `benchmarks/results/<timestamp>.json`, regenerate `benchmarks/RESULTS.md` and
`benchmarks/COMPARISON-DRAFT.md`, and this file summarises that run. `benchmarks/local-s3-profile.md`
documents the competitor's surface area and the `docker run` setup used for a fair comparison.

**Caveats:** one host, one run per scenario in quick mode, Python client overhead included, macOS Docker
Desktop VM networking, no TLS, no multi-host clients, no crash/durability measurement, and no 64 MiB
objects in quick mode. Treat the ratios as a well-controlled smoke-level comparison, not a lab benchmark.
