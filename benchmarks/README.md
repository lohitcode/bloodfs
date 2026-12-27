# BloodFS vs `shyim/local-s3` — Docker-vs-Docker benchmark harness

Reproducible, one-command comparison of **BloodFS** (this repo, S3/R2 emulator written in Blood) against **[shyim/local-s3](https://github.com/shyim/local-s3)** (MIT, Go, single-binary S3 emulator with a web UI at `/_ui` and `/_healthz`).

Both servers run as Docker containers on the same host, one after another, with identical resource limits, identical host-bind mounts at `/data`, identical credentials/bucket setup, and the **same stdlib-Python SigV4 HTTP client** driving both. No third-party Python packages are required.

## Quick start

```bash
./benchmarks/run.sh            # --quick (default): one pass, < 3 min per server
./benchmarks/run.sh --full     # adds 64 MiB objects, c=32 listings, 3 repeats
```

That one command:

1. resolves both images — using local images, pulling missing ones (skipped gracefully when offline), building the BloodFS image from `./Dockerfile` when `--build` is passed or the image is missing, and falling back to a local BloodFS binary from `$BLOODFS` only if no image can be obtained;
2. runs the static, load, resource and correctness scenarios through `bench.py`, starting/stopping containers (fresh data directory per container);
3. writes:
   - `benchmarks/results/<timestamp>.json` — raw data (every metric, sample, repeat, feature detail),
   - `benchmarks/results/<timestamp>.log` — full console log,
   - `benchmarks/RESULTS.md` — complete tables, feature matrix, warnings, notes, methodology,
   - `benchmarks/COMPARISON-DRAFT.md` — GitHub-post-ready summary draft with auto-generated ratio-based observations and disclosures.

Post `COMPARISON-DRAFT.md` (after editing its narrative/disclosure placeholders) or use `report_template.md` as a hand-written layout.

### Prerequisites

| Requirement | Notes |
| --- | --- |
| Docker Desktop / Docker Engine | Daemon must be reachable (`docker info`). Tested with Docker Engine 29.10.x on Docker Desktop (macOS arm64, cgroup v2). Apple Silicon pulls `linux/arm64` images. |
| Python 3.8+ | Standard library only — no `pip install`, no boto3. Tested on Python 3.15. |
| `aws` CLI v2 (optional) | Used only for the AWS CLI rows of the feature matrix (`s3 cp/ls/rm`, checksum-mode probe). If missing, those rows are marked `skip`. Tested with 2.40.3. |
| Free loopback ports | `19000` (BloodFS), `19001` (local-s3), plus `19010`/`19011` for throwaway auxiliary containers (R2-profile probe, CORS-with-env probe). Change them with `-- --bloodfs-port N --local-s3-port M` (aux ports are `port + 10`). |

On this Apple M1 Pro / 16 GiB / Docker Desktop host a quick two-target run takes about 2.5 minutes total (~75 s BloodFS + ~60 s local-s3); the per-server budget stays under 3 minutes even for slow servers because of scenario time caps.

### Options

```
./benchmarks/run.sh [--quick|--full] [--bloodfs-image IMG] [--local-s3-image IMG]
                    [--build] [--no-pull|--offline] [--only bloodfs|local-s3]
                    [--bloodfs-binary PATH] [--local-s3-binary PATH] [--keep]
                    [-- EXTRA_BENCH_PY_ARGS...]
```

| Option | Meaning |
| --- | --- |
| `--quick` (default) / `--full` | Scenario set (see [Suites](#suites)) |
| `--bloodfs-image IMG` | Default `ghcr.io/lohitcode/bloodfs:dev` (env `BLOODFS_IMAGE`) |
| `--local-s3-image IMG` | Default `ghcr.io/shyim/local-s3:latest` (env `LOCAL_S3_IMAGE`). Pin a digest for a publishable run, e.g. `ghcr.io/shyim/local-s3@sha256:18a219cd…` |
| `--build` | Build BloodFS from the repo `Dockerfile` as `bloodfs:bench` before running |
| `--no-pull`, `--offline` | Never contact registries; require local images, a build, or binaries |
| `--only bloodfs` / `--only local-s3` | Single-target dry run; reports are clearly marked as **not** a head-to-head comparison |
| `--bloodfs-binary PATH` | Force binary mode for BloodFS (no container) |
| `--local-s3-binary PATH` | Force binary mode for local-s3 (no container) |
| `--keep` | Leave containers/processes running after the run for inspection |
| `-- ...` | Passed to `bench.py run`: `--cpus 4 --memory 2g --startup-runs 7 --bloodfs-port 19020 --local-s3-port 19021` |

### Image resolution order

**BloodFS**
1. `--bloodfs-binary PATH` → binary mode (explicit).
2. `--build` → `docker build -t bloodfs:bench -f Dockerfile .` → use `bloodfs:bench` (falls back to `$BLOODFS` if the build fails and `BLOODFS` is executable).
3. Local image `--bloodfs-image` exists → use it.
4. Otherwise pull it (unless `--no-pull`); if pull fails (offline, or the GHCR package does not exist yet) → build `bloodfs:bench` from `./Dockerfile` if present.
5. If no image can be obtained → run the binary in `$BLOODFS` (`BLOODFS=/path/to/bloodfs ./benchmarks/run.sh`) as a **labelled binary fallback**.
6. Otherwise exit non-zero with instructions.

**local-s3**
1. `--local-s3-binary PATH` → binary mode (explicit).
2. Local image exists → use it.
3. Otherwise pull it (unless `--no-pull`).
4. If still unavailable → `$LOCAL_S3` binary fallback, else exit non-zero.

> **Docker-vs-Docker is the headline mode.** Binary fallback runs (`run_mode: binary`) have no image size and no container-level memory/CPU; reports say so in the header, in the image table and in `COMPARISON-DRAFT.md`. Mixed mode (docker vs binary) is labelled `docker-vs-binary`.
>
> `$BLOODFS` is a **fallback**: if a BloodFS image exists locally or can be pulled/built, it wins. Use `--bloodfs-binary $PWD/bloodfs` if you explicitly want the binary mode even when an image exists.

## What gets measured

### Static

- **Image sizes** — compressed size = sum of layer + config sizes of the host-platform manifest (`docker manifest inspect --verbose`, i.e. what a pull transfers); fallback for locally built images is `docker images --tree` content size (human-rounded, source recorded). Uncompressed = `docker image inspect .Size`. Digest, version/revision/license labels and build date are recorded too.
- **Cold start to ready** — 5 runs; each is `docker run -d …` with a brand-new empty data dir, polling a signed `GET /` (ListBuckets) every 10 ms until HTTP 200. Median/min/max/all runs reported. Includes Docker CLI/daemon scheduling overhead equally for both images.
- **Idle footprint** — after 5 s idle: `docker stats --no-stream` (working set memory, CPU%, PIDs); where the container has a shell, also `/proc/1/status` `VmRSS`/`VmHWM` and a 2 s cgroup v2 `usage_usec` CPU delta as supplementary values.
- **Health & UI probes** — anonymous `GET /_healthz` and `GET /_ui` on the S3 port.

### Load

All load scenarios use the harness's own SigV4 client (`http.client` keep-alive, one connection per thread, raw payloads, hex SHA-256 `x-amz-content-sha256`), with untimed warm-up first. Latency is measured per operation in the client thread (sign + send + full body read). Throughput counts successful operations over the wall time from a shared start barrier to the last completion.

| Scenario key | Operation | Target ops (quick) | Concurrency | Quick cap | Extra in `--full` |
| --- | --- | --- | --- | --- | --- |
| `small_put_1k_c{1,8,32}` | PUT 1 KiB object | 300 / 1,200 / 2,560 | 1, 8, 32 | 4 s | 2× ops, 3 repeats |
| `small_get_1k_c{1,8,32}` | GET 1 KiB object (from PUT keys) | 300 / 1,200 / 2,560 | 1, 8, 32 | 4 s | 2× ops, 3 repeats |
| `large_put_8m_c{1,8,32}` | PUT 8 MiB object | 12 / 32 / 64 | 1, 8, 32 | 8 s | 3 repeats |
| `large_get_8m_c{1,8,32}` | GET 8 MiB object | 12 / 32 / 64 | 1, 8, 32 | 8 s | 3 repeats |
| `xl_put_64m_c{1,4}`, `xl_get_64m_c{1,4}` | PUT/GET 64 MiB object (exactly BloodFS's 64 MiB default body limit) | — | 1, 4 | — | 4+4 ops, 3 repeats, cap 20 s |
| `list_1000_c{1,8}` (+`c32` full) | ListObjectsV2 `prefix=list/&max-keys=1000` on 1,000 seeded keys, each response verified to contain 1,000 keys | 30 / 32 (+64 full) | 1, 8, 32 | 4 s | c=32, 3 repeats, cap 12 s |
| `multipart_15m` | CreateMultipartUpload + 3 × UploadPart (5 MiB A/B/C) + CompleteMultipartUpload, sequential | 4 objects | 1 | 10 s | 12 objects, cap 20 s |
| `delete_c8` (+`delete_c1` full) | DELETE existing 1 KiB keys seeded beforehand (spread over threads) | 1,000 keys | 8 (1, 8 full) | 8 s | c=1 and c=8 on separate key sets, cap 15 s |

- A scenario stops when the target op count is reached **or** the wall-time cap expires (checked before each new op), so a slow server never blows the time budget. Capped rows are marked `⏱` in `RESULTS.md`; `ops done / target` is shown.
- Object keys are deterministic (`load/<tag>/c<c>/t<tid>-<i>`) and repeats overwrite the same keys, so disk usage stays bounded. Reads reuse keys written by the PUT run of the same concurrency.
- 1,000 `list/` keys are seeded by untimed concurrent PUTs before the load scenarios. Quick mode reuses those keys for `delete_c8` after the listing scenarios; full mode seeds a second `del8/` key set for `delete_c8` (and `delete_c1` consumes `list/`).

**Suite comparison**

| | `--quick` (default) | `--full` |
| --- | --- | --- |
| 1 KiB / 8 MiB | c = 1, 8, 32, one run each | 2× target ops for 1 KiB, 3 repeats, median repeat reported |
| 64 MiB single PUT/GET | — | c = 1, 4 (3 repeats) |
| ListObjectsV2 1,000 keys | c = 1, 8 | c = 1, 8, 32 (3 repeats) |
| Multipart 15 MiB | 4 objects | 12 objects |
| DELETE | c = 8 | c = 1, 8 |
| Feature matrix | all 20 checks (incl. CLI, CORS & R2 aux containers) | same |
| Typical duration on M1 Pro / Docker Desktop | ~75 s BloodFS + ~60 s local-s3 | ~5–10 min total |

### Resource sampling (memory & CPU)

- **Primary, identical for both servers:** `docker stats --no-stream` (needs no shell inside the container, so it works for BloodFS's distroless image and for local-s3 alike). Idle: one snapshot after 5 s. Under load: a background thread calls it back-to-back for the whole load phase (0.1 s gap between calls → one sample ≈ every 1.5–2 s, each with memory working set and `CPUPerc` over the CLI's stats window). 100% = one saturated core; 200% = both allowed cores.
- Peak/median RSS and CPU per scenario = max/median of samples inside that scenario's wall-time window (nearest sample if the scenario is shorter than the sampling cadence).
- **Supplementary only:** for containers that have a shell (`local-s3`), `/proc/1/status` `VmRSS`/`VmHWM` and a 2 s cgroup `usage_usec` delta are also recorded; BloodFS 0.1 images are `gcr.io/distroless/cc-debian12:nonroot` (no `/bin/sh`), so those rows are `—` for BloodFS.

### Feature & correctness matrix (20 checks)

| Check | What is verified |
| --- | --- |
| `list_buckets` | Signed `GET /` → 200 and bucket `bench` listed |
| `create_head_delete_bucket` | PUT bucket → 200, HEAD → 200, DELETE → 204, HEAD after → 404 |
| `aws_cli_cp_1kib` | `aws s3 cp` 1 KiB upload + download, byte-compared |
| `aws_cli_cp_9mib` | `aws s3 cp` 9 MiB (CLI multipart) upload + download, byte-compared |
| `aws_cli_ls` | `aws s3 ls s3://bench/features/` lists the uploaded object |
| `aws_cli_rm` | `aws s3 rm` → rc 0 and signed HEAD → 404 |
| `aws_cli_default_checksums` | Same 1 KiB round-trip with CLI default checksum mode (no `AWS_REQUEST_CHECKSUM_CALCULATION=when_required`) |
| `presigned_get_url` | Hand-built SigV4 query-presigned GET URL (`X-Amz-Expires=300`), anonymous fetch → 200 + matching body |
| `auth_rejects_bad_signature` | Signed with wrong secret → 403 |
| `cors_preflight` | BloodFS: `PutBucketCors` on `bench`, then unsigned `OPTIONS` + `Origin` preflight. local-s3: CORS is server-level env — records default preflight status (CORS off) and retries in a throwaway container with `S3_CORS_ALLOWED_ORIGINS=http://localhost:3000` |
| `conditional_put_if_none_match` | `PUT If-None-Match: *` on an existing key → 412 and unchanged body; on a fresh key → 200 |
| `virtual_host_addressing` | Signed `GET /features/presign.bin` with `Host: bench.localhost:<port>` (connection to 127.0.0.1) → 200 |
| `r2_profile_region_auto` | Main instance signed with region `auto`; BloodFS: throwaway container with `BLOODFS_PROFILE=r2`, region `auto` ListBuckets/Put/Get + GetBucketLocation=`auto`; local-s3: `auto`-signed request only (no R2 profile → `partial`) |
| `list_v2_delimiter_pagination` | 8 keys, `delimiter=/&max-keys=2`, follows `NextContinuationToken` to the end; verifies exact Keys + CommonPrefixes without duplicates |
| `multipart_etag_format` | 3 × 5 MiB parts; ETag matches `"<32hex>-3"` and equals `md5(concat(part-md5))-3`; GET size = 15 MiB |
| `range_get` | `Range: bytes=10-19` → 206, exact 10 bytes, `Content-Range: bytes 10-19/100` |
| `delete_objects` | `POST ?delete` with Content-MD5 → 200, 3 Deleted entries, no Errors, HEAD → 404 |
| `copy_object` | PUT with `x-amz-copy-source` → 200 + `CopyObjectResult`; destination GET matches source |
| `health_endpoint` | Anonymous `GET /_healthz` → 2xx |
| `web_ui` | Anonymous `GET /_ui` → 200 HTML |

Checks are independent: an exception marks that row `fail` and continues. AWS CLI rows are `skip` if `aws` is not installed.

## Server configuration used

| | BloodFS | local-s3 |
| --- | --- | --- |
| Image (default) | `ghcr.io/lohitcode/bloodfs:dev` | `ghcr.io/shyim/local-s3:latest` (v0.2.0 at time of writing) |
| Container port → host port | 9000 → `127.0.0.1:19000` | 9000 → `127.0.0.1:19001` |
| Data mount | fresh host dir → `/data` (`BLOODFS_DATA_DIR=/data`) | fresh host dir → `/data` (`S3_DATA_DIR=/data`) |
| Listen | `BLOODFS_HOST=0.0.0.0`, `BLOODFS_PORT=9000` | `S3_LISTEN_ADDR=:9000` |
| Credentials | `BLOODFS_ACCESS_KEY=benchkey`, `BLOODFS_SECRET_KEY=benchsecret` | `S3_ACCOUNT_ADMIN=benchkey:benchsecret` (`S3_ACCOUNT_<NAME>=<access>:<secret>`) |
| Pre-created bucket | `BLOODFS_BUCKETS=bench` | `S3_BUCKETS=bench` |
| Profile / logs / durability | `BLOODFS_PROFILE` unset (default `s3`), `BLOODFS_LOG_FORMAT=text`, `BLOODFS_DURABILITY` unset (default `ordered`) | — (fixed) |
| CORS | off until the `cors_preflight` check calls `PutBucketCors` | disabled by default; enabled only in the throwaway aux container via `S3_CORS_ALLOWED_ORIGINS=http://localhost:3000` |
| Limits | `--cpus 2 --memory 1g --memory-swap 1g --no-healthcheck` | same |
| Auxiliary container | `BLOODFS_PROFILE=r2`, host port `19010` | `S3_CORS_ALLOWED_ORIGINS=http://localhost:3000`, host port `19011` |

Both servers are readiness-checked with the same signed `GET /` (ListBuckets). If a server does not pre-create `bench` from env, the harness creates it explicitly and records a warning.

**Binary modes** (`--bloodfs-binary` / `--local-s3-binary` / `$BLOODFS` fallback): BloodFS runs `<binary> serve`; local-s3 runs `<binary>`. The same env vars are used with `BLOODFS_HOST=127.0.0.1`, `BLOODFS_PORT=<port>`, `BLOODFS_DATA_DIR=<fresh tmp dir>` (BloodFS) and `S3_LISTEN_ADDR=127.0.0.1:<port>`, `S3_DATA_DIR=<fresh tmp dir>` (local-s3).

### `local-s3` facts relied on (v0.2.0)

Verified on 2026-12-27 from the upstream README (`github.com/shyim/local-s3`) and live probing of `ghcr.io/shyim/local-s3:latest` (digest `sha256:18a219cd…`, version label `0.2.0`, revision `42b279f5…`); see also the detailed dossier in [`local-s3-profile.md`](local-s3-profile.md).

- Single binary in Alpine, non-root user `local-s3` (uid 100), volume `/data`, default port `:9000`; `S3_LISTEN_ADDR`, `S3_DATA_DIR`, `S3_BUCKETS`, `S3_ACCOUNT_<NAME>=<access>:<secret>` (+ `_BUCKETS`, `_READONLY`), `S3_CORS_*` env.
- Health `GET /_healthz` → `200 ok`; web UI `GET /_ui` → HTML; both on the S3 port and unauthenticated.
- Path-style only (virtual-host `Host: bench.localhost` is ignored → `404 NoSuchBucket`); SigV4 region is accepted/ignored (region `auto` works).
- No conditional writes: `PUT` with `If-None-Match: *` overwrites an existing key and returns `200`.
- CORS is server-level env configuration, disabled by default (unsigned `OPTIONS` without CORS env → 403; with `S3_CORS_ALLOWED_ORIGINS` set → 204 + `Access-Control-Allow-*`). `PUT ?cors` is accepted (200) but does not configure preflight.
- Multipart ETag is the standard `md5(concat(part-md5))-N`; ListObjectsV2 continuation/delimiter pagination, DeleteObjects, CopyObject, presigned GET, byte ranges all work.
- AWS CLI 2.40.3 works in both `AWS_REQUEST_CHECKSUM_CALCULATION=when_required` and default (`when_supported`) modes for 1 KiB and 9 MiB `s3 cp`.

## How to read the results

- **`benchmarks/RESULTS.md`** (auto-generated, latest run): 1 Environment · 2 Images · 3 Cold start · 4 Idle footprint/health/UI · 5 Memory & CPU under load · 6 Load results (6.1 ops/s, 6.2 MiB/s, 6.3 latency p50/p95/p99, 6.4 per-scenario run details incl. peak RSS/CPU) · 7 Feature matrix with observed details · 8 Warnings · 9 Notes & limitations · 10 Methodology · 11 Reproduce.
- **`benchmarks/COMPARISON-DRAFT.md`**: GitHub-post-ready with TL;DR, setup, headline numbers, throughput/latency detail, feature matrix, auto-generated factual observations, disclosures, limitations and reproduction commands. Edit the narrative blocks marked `<!-- EDIT: … -->` before posting.
- **Ratios** are BloodFS ÷ local-s3. For throughput, > 1 means BloodFS is faster; for size, startup, memory and CPU, < 1 means BloodFS is smaller/lighter. A 1% band is treated as a tie.
- **Markers:** `†` = at least one failed operation in that scenario on at least one server (check raw JSON `error_samples` and §8 Warnings); `⏱` = scenario hit its wall-time cap before the target op count (slow server) — ops/s is still over the cap window. A failed PUT shows up as a corresponding GET miss (404) because the GET pool reuses PUT keys.
- **Run mode labels:** `docker-vs-docker` is the real comparison; `single-target (…)` and `binary`/`mixed` runs are explicitly marked in RESULTS.md, COMPARISON-DRAFT.md and the JSON `run_mode`/`error` fields.
- **Raw JSON** (`results/<ts>.json`, schema 1): `host`, `docker`, `aws_cli`, `config`, `plan`, `targets.{bloodfs,local-s3}.{image,startup,static,features,load,resources}`, `warnings`. `bench.py report <file>` re-renders both Markdown files from it without re-running anything.

## Fairness notes & caveats

- Same host, sequential runs (never concurrent), host otherwise idle, both images pinned by digest/ID in the report.
- Identical container limits (`--cpus 2 --memory 1g --memory-swap 1g --no-healthcheck`), data-dir env, bind-mount style and pre-created bucket. `--no-healthcheck` prevents local-s3's image health probe from adding background noise.
- Identical client/transport; no SDK retries; AWS CLI only for the CLI rows with `AWS_REQUEST_CHECKSUM_CALCULATION=when_required` for raw payloads, plus an explicit probe of the CLI default checksum mode.
- Objects are written before read; page cache/file cache cannot be dropped from a macOS host, so GET/LIST numbers are warm-cache. First-read cold-cache performance is not separately isolated.
- CPython client overhead (signing + HTTP, ≈0.2–0.5 ms/request) is identical for both servers but may bound 1 KiB throughput at high concurrency; treat small-object numbers as relative end-to-end throughput.
- `docker stats` working set includes reclaimable page-cache accounting; it is the only RSS method that works for both images (BloodFS is distroless), so it is the primary memory metric for both.
- `--quick` is single-run per scenario and noisier; use `--full` (3 repeats, median repeat reported, all repeats in JSON) for publishable close calls and run on an idle machine.
- local-s3 CORS (env, server-wide, off by default) and BloodFS CORS (`PutBucketCors`, per bucket) are different configuration models; the matrix shows both local-s3 states and the note explains the difference.
- BloodFS keeps port 9000 100% S3/R2 — the `/_healthz` row fails by design; its web console (on by default, 9001) is probed on its dedicated port, which the harness publishes alongside 9000.
- Not covered: TLS, crash/restart recovery, durability, versioning, multi-node, soak tests, listing > 1,000 keys, 64 MiB objects in quick mode, non-default body limits.

## Manual / interactive use

`docker-compose.bench.yml` mirrors the exact benchmark environment for poking at both servers side by side (the measurement runner itself does **not** use compose — it needs `docker run` timing and a fresh data dir per run):

```bash
mkdir -p benchmarks/results/compose-data/bloodfs benchmarks/results/compose-data/local-s3
chmod 777 benchmarks/results/compose-data/bloodfs benchmarks/results/compose-data/local-s3   # Linux hosts
docker compose -f benchmarks/docker-compose.bench.yml up -d
export AWS_ACCESS_KEY_ID=benchkey AWS_SECRET_ACCESS_KEY=benchsecret AWS_DEFAULT_REGION=us-east-1
aws --endpoint-url http://127.0.0.1:19000 s3 ls        # BloodFS
aws --endpoint-url http://127.0.0.1:19001 s3 ls        # local-s3
open http://127.0.0.1:19001/_ui                        # local-s3 web UI
docker compose -f benchmarks/docker-compose.bench.yml down
```

`bench.py` can also be used directly:

```bash
python3 benchmarks/bench.py doctor                       # Docker/images/aws/ports check
python3 benchmarks/bench.py run --suite quick \
    --bloodfs-image bloodfs:bench --local-s3-image ghcr.io/shyim/local-s3:latest
python3 benchmarks/bench.py run --suite quick --only local-s3        # dry run, one server
python3 benchmarks/bench.py run --suite quick --only bloodfs \
    --bloodfs-mode binary --bloodfs-binary "$PWD/bloodfs"
python3 benchmarks/bench.py report benchmarks/results/<ts>.json      # regenerate Markdown
```

## Adding scenarios and checks

Everything lives in `benchmarks/bench.py` (stdlib only; keep it that way — no boto3/requests):

- **New load scenario:** add parameters to `build_plan()`, create `Scenario(...)` objects in `build_scenarios()` (unique `key`, `kind`, `tag`, target ops, repeats, byte size), and handle the `kind` in `execute_scenario()` returning `run_closed_loop(threads, ops_per_thread, setup, warmup, op, warmup_per_thread, max_duration_s=…)`. `setup(tid)` must return `{"client": S3Client(...), ...}`; `op(ctx, i)` returns `(ok_bool, error_message)`. Add the scenario's cap key to `plan["caps"]`, and map its headline label in `extract_headlines()` if it belongs in the draft's headline table. Tables in `RESULTS.md` pick new keys up automatically.
- **New correctness check:** write `check_something(ctx) -> (status, detail)` with `status` in `pass|fail|partial|skip` using `ctx.client` (signed client), `ctx.aux(tag, env_overrides, fn)` (throwaway second container/process on `port + 10` with extra env) or `ctx.aws_cli(args, checksum_mode="when_required"|"default")`; register it in `FEATURE_CHECKS` (and in `AWS_CHECK_KEYS` if it belongs to the batch AWS CLI block). Wrap exceptions with `_wrap` so one failure never aborts the matrix.
- **New static probe:** extend `probe_static_extras()` / `collect_image_meta()` and render it in `render_results_md()`.
- After edits: `python3 -m py_compile benchmarks/bench.py && bash -n benchmarks/run.sh`, then do a `--only local-s3` dry run before publishing.

## Files

| Path | Purpose |
| --- | --- |
| `run.sh` | One-command runner: image resolution/pull/build/fallback, invokes `bench.py`, prints artifact paths |
| `bench.py` | Harness: SigV4 client, container/process lifecycle, startup/idle/load/feature measurements, JSON + Markdown rendering, `doctor`/`report` |
| `docker-compose.bench.yml` | Manual side-by-side environment matching the benchmark (not used for timing) |
| `RESULTS.md` | Latest generated full report (auto-written by `run.sh` / `bench.py report`) |
| `COMPARISON-DRAFT.md` | Latest generated GitHub-post-ready draft |
| `report_template.md` | Hand-filled GitHub post template with placeholders and disclosure prompts |
| `results/<ts>.json`, `results/<ts>.log` | Raw data + full console log per run |
| `local-s3-profile.md` | Research dossier on local-s3 (owned by the docs track, read-only for this harness) |

## Troubleshooting

| Symptom | Fix |
| --- | --- |
| `Docker daemon is not reachable` | Start Docker Desktop / `dockerd`, or use `--bloodfs-binary` / `--local-s3-binary` |
| `port 19000/19001 is already in use` | Stop the process using it, or pass `-- --bloodfs-port 19020 --local-s3-port 19021` (aux ports follow at +10) |
| `could not pull …` then `no BloodFS image available` | Go online and pull/build, run `./benchmarks/run.sh --build`, or `BLOODFS=/path/to/bloodfs ./benchmarks/run.sh` |
| `no local-s3 image available` | `docker pull ghcr.io/shyim/local-s3:latest` while online, or provide `--local-s3-binary` / `LOCAL_S3` |
| `container … exited before becoming ready` | The harness prints the container log tail; inspect with `docker logs <name>`. Use `--keep` to leave containers around, or rerun `--only bloodfs` / `--only local-s3` |
| AWS CLI rows show `skip` | `aws` CLI v2 not on `PATH` (optional). Install it or ignore those rows |
| Stale containers after an aborted run | `docker rm -f bloodfs-bench local-s3-bench bloodfs-bench-aux-r2 local-s3-bench-aux-cors` |
| Noisy / inconsistent numbers | Close other workloads, use `./benchmarks/run.sh --full`, and compare medians and repeats from the raw JSON |

## Disclosures

BloodFS is maintained by the author of this harness (`@lohitcode`). `shyim/local-s3` is an independent MIT-licensed project with no affiliation and no involvement in this benchmark. Both are local-development emulators; none of these numbers describe production S3 services. Apache-2.0 (same as the repository).
