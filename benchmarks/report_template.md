# BloodFS vs local-s3: {{TITLE_SUBTITLE}}

<!--
HOW TO USE THIS TEMPLATE (delete this comment before posting)
============================================================
1. Run the harness:         ./benchmarks/run.sh --quick      (or --full)
2. Open benchmarks/COMPARISON-DRAFT.md — it is already filled in by bench.py from
   benchmarks/results/<timestamp>.json (TL;DR, setup, headline table, detailed
   throughput/latency, feature matrix, auto observations, disclosures, limitations).
3. Either post COMPARISON-DRAFT.md after editing the narrative/disclosures, or paste
   its values into this template if you prefer a hand-written post.
4. Placeholders use {{UPPER_SNAKE}}. Nothing in braces is auto-filled here on purpose:
   every number must be copied from the raw run, not typed from memory.
5. Disclose: you maintain BloodFS; local-s3 is an unaffiliated MIT project; name the
   exact local-s3 tag + digest, BloodFS image/digest, host, Docker version, date, and
   any manual edits you made to the generated numbers.
-->

**Posted:** {{DATE}} · **Author:** {{AUTHOR}} ([@lohitcode](https://github.com/lohitcode)) · **Harness:** `benchmarks/bench.py` {{HARNESS_VERSION}} · **Raw data:** `benchmarks/results/{{RESULTS_JSON}}`

## TL;DR

- **What was compared:** {{BLOODFS_VERSION}} vs local-s3 {{LOCAL_S3_VERSION}}, both as Docker images on the same host, same limits (`--cpus {{CPUS}} --memory {{MEMORY}}`), same fresh host bind mount at `/data`, same SigV4 HTTP client.
- **Startup & size:** compressed image {{BLOODFS_IMAGE_SIZE}} vs {{LOCAL_S3_IMAGE_SIZE}}; cold start to first successful request (median of {{STARTUP_RUNS}}) {{BLOODFS_STARTUP_MS}} ms vs {{LOCAL_S3_STARTUP_MS}} ms.
- **Memory:** idle working set {{BLOODFS_IDLE_MEM}} vs {{LOCAL_S3_IDLE_MEM}}; peak under load {{BLOODFS_PEAK_MEM}} vs {{LOCAL_S3_PEAK_MEM}}.
- **Small objects (1 KiB, c=8):** PUT {{BLOODFS_PUT1K_C8}} vs {{LOCAL_S3_PUT1K_C8}} ops/s; GET {{BLOODFS_GET1K_C8}} vs {{LOCAL_S3_GET1K_C8}} ops/s.
- **Large objects (8 MiB, c=1):** PUT {{BLOODFS_PUT8M_C1}} vs {{LOCAL_S3_PUT8M_C1}} MiB/s; GET {{BLOODFS_GET8M_C1}} vs {{LOCAL_S3_GET8M_C1}} MiB/s.
- **Listing 1,000-key pages (c=1):** {{BLOODFS_LIST_C1}} vs {{LOCAL_S3_LIST_C1}} ops/s. **Multipart 3 × 5 MiB:** {{BLOODFS_MPU}} vs {{LOCAL_S3_MPU}} MiB/s. **DELETE (c=8):** {{BLOODFS_DELETE_C8}} vs {{LOCAL_S3_DELETE_C8}} ops/s.
- **Correctness / features:** BloodFS passes {{BLOODFS_FEATURE_PASS}}/{{FEATURE_TOTAL}} checks, local-s3 passes {{LOCAL_S3_FEATURE_PASS}}/{{FEATURE_TOTAL}}. {{ONE_LINE_VERDICT}}

<!-- EDIT: replace ONE_LINE_VERDICT with a fair 1–2 sentence takeaway. -->

## Setup

| Item | Value |
| --- | --- |
| Date (UTC) | {{DATE}} |
| Host | {{HOST_CPU}}, {{HOST_CORES}} logical cores, {{HOST_MEMORY}} RAM |
| OS | {{HOST_OS}} |
| Docker | {{DOCKER_VERSION}} ({{DOCKER_PLATFORM}}, cgroup {{CGROUP_VERSION}}) |
| Suite / mode | `{{SUITE}}` · `{{MODE}}` · harness `bench.py` {{HARNESS_VERSION}} |
| BloodFS image | `{{BLOODFS_IMAGE}}` · digest `{{BLOODFS_DIGEST}}` · version label `{{BLOODFS_VERSION}}` |
| local-s3 image | `{{LOCAL_S3_IMAGE}}` · digest `{{LOCAL_S3_DIGEST}}` · version label `{{LOCAL_S3_VERSION}}` · upstream revision `{{LOCAL_S3_REVISION}}` |
| Container limits | `--cpus {{CPUS}} --memory {{MEMORY}} --memory-swap {{MEMORY}} --no-healthcheck` |
| Storage | fresh host directory bind-mounted at `/data` for each container; bucket `bench` pre-created via env |
| Credentials | access key `benchkey` / secret `benchsecret` (throwaway bench-only credentials) |
| Client | identical stdlib-Python SigV4 client over `http.client` keep-alive, raw bodies, hex SHA-256 payload hash; AWS CLI v2 (`{{AWS_CLI_VERSION}}`) only for CLI checks |
| Ports | BloodFS `127.0.0.1:{{BLOODFS_PORT}}`, local-s3 `127.0.0.1:{{LOCAL_S3_PORT}}` |

## Headline numbers

| Metric | BloodFS | local-s3 | BloodFS ÷ local-s3 | Better |
| --- | ---: | ---: | ---: | --- |
| Image size — compressed | {{BLOODFS_IMAGE_SIZE}} | {{LOCAL_S3_IMAGE_SIZE}} | {{RATIO_IMAGE_SIZE}} | {{BETTER_IMAGE_SIZE}} |
| Cold start to ready — median | {{BLOODFS_STARTUP_MS}} ms | {{LOCAL_S3_STARTUP_MS}} ms | {{RATIO_STARTUP}} | {{BETTER_STARTUP}} |
| Idle memory — `docker stats` working set | {{BLOODFS_IDLE_MEM}} | {{LOCAL_S3_IDLE_MEM}} | {{RATIO_IDLE_MEM}} | {{BETTER_IDLE_MEM}} |
| Peak memory under load — `docker stats` working set | {{BLOODFS_PEAK_MEM}} | {{LOCAL_S3_PEAK_MEM}} | {{RATIO_PEAK_MEM}} | {{BETTER_PEAK_MEM}} |
| Peak CPU under load — `docker stats` (≈1 s window) | {{BLOODFS_PEAK_CPU}} | {{LOCAL_S3_PEAK_CPU}} | {{RATIO_PEAK_CPU}} | {{BETTER_PEAK_CPU}} |
| PUT 1 KiB, c=1 | {{BLOODFS_PUT1K_C1}} ops/s | {{LOCAL_S3_PUT1K_C1}} ops/s | {{RATIO_PUT1K_C1}} | {{BETTER_PUT1K_C1}} |
| PUT 1 KiB, c=8 | {{BLOODFS_PUT1K_C8}} ops/s | {{LOCAL_S3_PUT1K_C8}} ops/s | {{RATIO_PUT1K_C8}} | {{BETTER_PUT1K_C8}} |
| PUT 1 KiB, c=32 | {{BLOODFS_PUT1K_C32}} ops/s | {{LOCAL_S3_PUT1K_C32}} ops/s | {{RATIO_PUT1K_C32}} | {{BETTER_PUT1K_C32}} |
| GET 1 KiB, c=1 | {{BLOODFS_GET1K_C1}} ops/s | {{LOCAL_S3_GET1K_C1}} ops/s | {{RATIO_GET1K_C1}} | {{BETTER_GET1K_C1}} |
| GET 1 KiB, c=8 | {{BLOODFS_GET1K_C8}} ops/s | {{LOCAL_S3_GET1K_C8}} ops/s | {{RATIO_GET1K_C8}} | {{BETTER_GET1K_C8}} |
| GET 1 KiB, c=32 | {{BLOODFS_GET1K_C32}} ops/s | {{LOCAL_S3_GET1K_C32}} ops/s | {{RATIO_GET1K_C32}} | {{BETTER_GET1K_C32}} |
| PUT 8 MiB, c=1 | {{BLOODFS_PUT8M_C1}} MiB/s | {{LOCAL_S3_PUT8M_C1}} MiB/s | {{RATIO_PUT8M_C1}} | {{BETTER_PUT8M_C1}} |
| PUT 8 MiB, c=8 | {{BLOODFS_PUT8M_C8}} MiB/s | {{LOCAL_S3_PUT8M_C8}} MiB/s | {{RATIO_PUT8M_C8}} | {{BETTER_PUT8M_C8}} |
| PUT 8 MiB, c=32 | {{BLOODFS_PUT8M_C32}} MiB/s | {{LOCAL_S3_PUT8M_C32}} MiB/s | {{RATIO_PUT8M_C32}} | {{BETTER_PUT8M_C32}} |
| GET 8 MiB, c=1 | {{BLOODFS_GET8M_C1}} MiB/s | {{LOCAL_S3_GET8M_C1}} MiB/s | {{RATIO_GET8M_C1}} | {{BETTER_GET8M_C1}} |
| GET 8 MiB, c=8 | {{BLOODFS_GET8M_C8}} MiB/s | {{LOCAL_S3_GET8M_C8}} MiB/s | {{RATIO_GET8M_C8}} | {{BETTER_GET8M_C8}} |
| GET 8 MiB, c=32 | {{BLOODFS_GET8M_C32}} MiB/s | {{LOCAL_S3_GET8M_C32}} MiB/s | {{RATIO_GET8M_C32}} | {{BETTER_GET8M_C32}} |
<!-- Only for --full runs: -->
| PUT 64 MiB, c=1 | {{BLOODFS_PUT64M_C1}} MiB/s | {{LOCAL_S3_PUT64M_C1}} MiB/s | {{RATIO_PUT64M_C1}} | {{BETTER_PUT64M_C1}} |
| GET 64 MiB, c=1 | {{BLOODFS_GET64M_C1}} MiB/s | {{LOCAL_S3_GET64M_C1}} MiB/s | {{RATIO_GET64M_C1}} | {{BETTER_GET64M_C1}} |
| ListObjectsV2 (1,000 keys/page), c=1 | {{BLOODFS_LIST_C1}} ops/s | {{LOCAL_S3_LIST_C1}} ops/s | {{RATIO_LIST_C1}} | {{BETTER_LIST_C1}} |
| ListObjectsV2 (1,000 keys/page), c=8 | {{BLOODFS_LIST_C8}} ops/s | {{LOCAL_S3_LIST_C8}} ops/s | {{RATIO_LIST_C8}} | {{BETTER_LIST_C8}} |
| Multipart upload (3 × 5 MiB, sequential) | {{BLOODFS_MPU}} MiB/s | {{LOCAL_S3_MPU}} MiB/s | {{RATIO_MPU}} | {{BETTER_MPU}} |
| DELETE 1 KiB objects, c=8 | {{BLOODFS_DELETE_C8}} ops/s | {{LOCAL_S3_DELETE_C8}} ops/s | {{RATIO_DELETE_C8}} | {{BETTER_DELETE_C8}} |
| Feature checks passed | {{BLOODFS_FEATURE_PASS}} / {{FEATURE_TOTAL}} | {{LOCAL_S3_FEATURE_PASS}} / {{FEATURE_TOTAL}} | — | {{BETTER_FEATURES}} |

*Ratio = BloodFS ÷ local-s3. Throughput rows: higher is better for BloodFS. Size, startup, memory and CPU rows: lower is better for BloodFS. `†` marks a row with failed operations on either server; `⏱` marks a row that hit the per-scenario wall-time cap. Copy exact values from `benchmarks/COMPARISON-DRAFT.md`; do not round differently between prose and tables.*

## Latency (quick reference)

| Scenario | BloodFS p50 | BloodFS p95 | BloodFS p99 | local-s3 p50 | local-s3 p95 | local-s3 p99 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| PUT 1 KiB, c=1 (ms) | {{B_PUT1K_C1_P50}} | {{B_PUT1K_C1_P95}} | {{B_PUT1K_C1_P99}} | {{L_PUT1K_C1_P50}} | {{L_PUT1K_C1_P95}} | {{L_PUT1K_C1_P99}} |
| PUT 1 KiB, c=8 (ms) | {{B_PUT1K_C8_P50}} | {{B_PUT1K_C8_P95}} | {{B_PUT1K_C8_P99}} | {{L_PUT1K_C8_P50}} | {{L_PUT1K_C8_P95}} | {{L_PUT1K_C8_P99}} |
| GET 1 KiB, c=8 (ms) | {{B_GET1K_C8_P50}} | {{B_GET1K_C8_P95}} | {{B_GET1K_C8_P99}} | {{L_GET1K_C8_P50}} | {{L_GET1K_C8_P95}} | {{L_GET1K_C8_P99}} |
| PUT 8 MiB, c=1 (ms) | {{B_PUT8M_C1_P50}} | {{B_PUT8M_C1_P95}} | {{B_PUT8M_C1_P99}} | {{L_PUT8M_C1_P50}} | {{L_PUT8M_C1_P95}} | {{L_PUT8M_C1_P99}} |
| GET 8 MiB, c=1 (ms) | {{B_GET8M_C1_P50}} | {{B_GET8M_C1_P95}} | {{B_GET8M_C1_P99}} | {{L_GET8M_C1_P50}} | {{L_GET8M_C1_P95}} | {{L_GET8M_C1_P99}} |
| ListObjectsV2, c=1 (ms) | {{B_LIST_C1_P50}} | {{B_LIST_C1_P95}} | {{B_LIST_C1_P99}} | {{L_LIST_C1_P50}} | {{L_LIST_C1_P95}} | {{L_LIST_C1_P99}} |
| Multipart 15 MiB object (ms) | {{B_MPU_P50}} | {{B_MPU_P95}} | {{B_MPU_P99}} | {{L_MPU_P50}} | {{L_MPU_P95}} | {{L_MPU_P99}} |
| DELETE, c=8 (ms) | {{B_DELETE_C8_P50}} | {{B_DELETE_C8_P95}} | {{B_DELETE_C8_P99}} | {{L_DELETE_C8_P50}} | {{L_DELETE_C8_P95}} | {{L_DELETE_C8_P99}} |

Full per-scenario tables (throughput, bandwidth, latency, per-scenario RSS/CPU, raw repeats) live in `benchmarks/RESULTS.md` §6.

## Feature & correctness matrix

| Check | BloodFS | local-s3 | Notes |
| --- | --- | --- | --- |
| ListBuckets (`GET /`) | {{F_LIST_BUCKETS_B}} | {{F_LIST_BUCKETS_L}} | {{N_LIST_BUCKETS}} |
| CreateBucket / HeadBucket / DeleteBucket | {{F_BUCKET_LIFECYCLE_B}} | {{F_BUCKET_LIFECYCLE_L}} | {{N_BUCKET_LIFECYCLE}} |
| AWS CLI `s3 cp` 1 KiB | {{F_CLI_SMALL_B}} | {{F_CLI_SMALL_L}} | {{N_CLI_SMALL}} |
| AWS CLI `s3 cp` 9 MiB (CLI multipart) | {{F_CLI_BIG_B}} | {{F_CLI_BIG_L}} | {{N_CLI_BIG}} |
| AWS CLI `s3 ls` / `s3 rm` | {{F_CLI_LSRM_B}} | {{F_CLI_LSRM_L}} | {{N_CLI_LSRM}} |
| AWS CLI default checksum mode | {{F_CLI_DEFAULT_B}} | {{F_CLI_DEFAULT_L}} | {{N_CLI_DEFAULT}} |
| Presigned GET URL | {{F_PRESIGN_B}} | {{F_PRESIGN_L}} | {{N_PRESIGN}} |
| Bad SigV4 secret rejected (403) | {{F_BAD_SIG_B}} | {{F_BAD_SIG_L}} | {{N_BAD_SIG}} |
| CORS preflight (`OPTIONS` + `Origin`) | {{F_CORS_B}} | {{F_CORS_L}} | {{N_CORS}} |
| Conditional PUT `If-None-Match: *` | {{F_COND_B}} | {{F_COND_L}} | {{N_COND}} |
| Virtual-host addressing (`<bucket>.localhost`) | {{F_VHOST_B}} | {{F_VHOST_L}} | {{N_VHOST}} |
| R2 profile / `region=auto` | {{F_R2_B}} | {{F_R2_L}} | {{N_R2}} |
| ListObjectsV2 delimiter + pagination | {{F_LIST_PAG_B}} | {{F_LIST_PAG_L}} | {{N_LIST_PAG}} |
| Multipart ETag `<md5>-N` | {{F_MPU_ETAG_B}} | {{F_MPU_ETAG_L}} | {{N_MPU_ETAG}} |
| Range GET (206 + Content-Range) | {{F_RANGE_B}} | {{F_RANGE_L}} | {{N_RANGE}} |
| DeleteObjects (`POST ?delete`) | {{F_DELETE_OBJS_B}} | {{F_DELETE_OBJS_L}} | {{N_DELETE_OBJS}} |
| CopyObject (`x-amz-copy-source`) | {{F_COPY_B}} | {{F_COPY_L}} | {{N_COPY}} |
| Health endpoint (`/_healthz`) | {{F_HEALTH_B}} | {{F_HEALTH_L}} | {{N_HEALTH}} |
| Web UI on API port (`/_ui`) | {{F_UI_B}} | {{F_UI_L}} | {{N_UI}} |

Status words: `pass`, `fail`, `partial`, `skip`/`n/a`. Observed details for every row (HTTP codes, ETags, pages) are in `benchmarks/RESULTS.md` §7 — paste the important ones into Notes instead of "works / doesn't work".

## What this means

<!-- EDIT: 2–4 short paragraphs or bullets in your own words. Keep it factual and symmetric:
     where local-s3 is better (say so first), where BloodFS is better, and which differences are
     design choices (UI/health in 0.1, CORS config model) vs. measured gaps. -->

- {{INTERPRETATION_WHERE_LOCAL_S3_WINS}}
- {{INTERPRETATION_WHERE_BLOODFS_WINS}}
- {{INTERPRETATION_FEATURE_DIFFERENCES}}
- {{INTERPRETATION_WHO_SHOULD_USE_WHICH}}

## Disclosures

- **BloodFS is the author's own project.** I maintain BloodFS ([github.com/lohitcode/bloodfs](https://github.com/lohitcode/bloodfs), Apache-2.0). This is a self-benchmark: the scripts, raw JSON and methodology are public so the numbers can be checked and re-run.
- **local-s3 is an independent project** by shyim ([github.com/shyim/local-s3](https://github.com/shyim/local-s3), MIT). No affiliation, no payment, no coordination; its maintainers have not reviewed this harness.
- **Versions tested:** BloodFS `{{BLOODFS_IMAGE}}` (digest `{{BLOODFS_DIGEST}}`, built {{BLOODFS_BUILD_DATE}}); local-s3 `{{LOCAL_S3_IMAGE}}` (digest `{{LOCAL_S3_DIGEST}}`, version `{{LOCAL_S3_VERSION}}`, upstream revision `{{LOCAL_S3_REVISION}}`, image built {{LOCAL_S3_BUILD_DATE}}).
- **Host:** {{HOST_DESCRIPTION}}, {{DOCKER_PLATFORM}}, Docker {{DOCKER_VERSION}}, run date {{DATE}} (UTC).
- **Edits:** {{DISCLOSE_EDITS}} — e.g. "Numbers are unedited output of `bench.py`; only narrative sections were written by hand." If you edited, re-ran, or excluded anything, say exactly what.
- **AI assistance:** {{DISCLOSE_AI_ASSISTANCE}} — state how the harness and/or narrative were produced.

## Limitations & fairness notes

- One host, one Docker Desktop VM, loopback networking; absolute numbers are environment-specific and should be compared relatively (BloodFS vs local-s3 on the same machine), not against bare-metal or production S3 numbers.
- Container labels: both containers use the same `--cpus {{CPUS}} --memory {{MEMORY}} --memory-swap {{MEMORY}} --no-healthcheck`, the same fresh host bind mount at `/data`, the same pre-created bucket, and bench-only credentials.
- Host page cache cannot be dropped for HTTP object stores on macOS; GET/LIST run after warm-up and reuse objects written by the PUT scenarios, so reads are warm-cache.
- Small-object results are end-to-end client+server throughput from a stdlib Python SigV4 client; at high concurrency the client itself can be the limiter.
- Memory is `docker stats --no-stream` working set (includes reclaimable cache accounting), sampled roughly every 1.5–2 s during load; BloodFS's distroless image has no shell, so `/proc`-level VmRSS is only reported for local-s3 as a supplementary value.
- `--quick` runs each scenario once and caps slow scenarios by wall time (4–10 s); `--full` repeats PUT/GET/List three times and adds 64 MiB objects and concurrency-32 listings. Single-run numbers are noisy — quote medians from `--full` when making close calls.
- BloodFS keeps port 9000 100% S3/R2 (no `/_ui` or `/_healthz`; its web console is served on a separate port 9001 and probed there, on by default), so the `/_healthz` matrix row fail for BloodFS by design.
- local-s3 CORS is server-level env configuration (off by default; tested again with `S3_CORS_ALLOWED_ORIGINS=http://localhost:3000` in a throwaway container), whereas BloodFS configures CORS per bucket through `PutBucketCors`.
- Not measured: TLS, durability/crash recovery, versioning, multi-node setups, soak tests, large-scale listings, SDK-specific retry behaviour, or production security hardening.
- Full methodology, exact env vars, warnings and all raw samples: `benchmarks/RESULTS.md`, `benchmarks/README.md`, `benchmarks/results/{{RESULTS_JSON}}`.

## Reproduce

```bash
git clone https://github.com/lohitcode/bloodfs.git && cd bloodfs
./benchmarks/run.sh --{{SUITE}}         # Docker-vs-Docker; pulls/builds as needed
# or pin the exact local-s3 digest:
./benchmarks/run.sh --{{SUITE}} --local-s3-image ghcr.io/shyim/local-s3@{{LOCAL_S3_DIGEST}}
# regenerate the report from raw JSON without re-running:
python3 benchmarks/bench.py report benchmarks/results/{{RESULTS_JSON}}
```

Prerequisites: Docker (Desktop or Engine), Python 3.8+ (stdlib only), optional AWS CLI v2 for the CLI matrix rows. The harness never fakes missing numbers: if an image or binary is unavailable it stops with a clear error, and single-target/binary-fallback runs are labelled as such in the report.
