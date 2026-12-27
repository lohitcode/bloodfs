# BloodFS — End-to-End Plan & Architecture

> **Status:** Plan and architecture of record for BloodFS **0.1.0** (in development; pre-release). **Date:** 2026-12-27.
> **Pinned toolchain:** Blood **0.0.24** (tag commit `41b020de`, store vintage `#e480e909`). **Data format:** `formatVersion` 1. **License:** Apache-2.0.
> **Audience:** maintainers, contributors, reviewers, and the orchestrator + specialist subagents building the repository. **Release tracker:** the "whenever a new Blood version is released" note and upgrade checklist live in [`ROADMAP.md`](ROADMAP.md).

**Evidence legend.** `[R01]` = `01-blood-capabilities.md`, `[R02]` = `02-blood-toolchain-upgrade.md`, `[R03]` = `03-s3-r2-protocol.md`, `[R04]` = `04-license-strategy.md`, `[R05]` = `05-product-contract-ux.md`, `[R06]` = `06-build-decisions.md` (implementation source of truth) — kept in [`docs/research/`](docs/research/). `[WEB]` = `00-orchestrator-web-notes.md` (Cloudflare R2 docs read through Browse on 2026-12-27). `[DRAFT]` = the user's original draft plan. `[REPO]` = files in this repository at the time of writing. **UNVERIFIED** = memory-only, draft-only, or otherwise not verified in this cycle.

## Contents

1. [Executive summary](#a-executive-summary)
2. [Vision, goals, non-goals, positioning](#b-vision-goals-non-goals-positioning)
3. [What the research changed in the draft plan](#c-what-the-research-changed-in-the-draft-plan)
4. [Architecture](#d-architecture)
5. [The public contract](#e-the-public-contract)
6. [The BloodFS Promise and versioning](#f-the-bloodfs-promise-and-versioning)
7. [Upgrade mechanics](#g-upgrade-mechanics)
8. [Testing, parity and verification](#h-testing-parity-and-verification)
9. [License and brand strategy](#i-license-and-brand-strategy)
10. [Roadmap and current implementation status](#j-roadmap-and-current-implementation-status)
11. [Risks, decisions, open questions, references](#k-risks-mitigations-decisions-open-questions-references)

---

## A. Executive summary

**What BloodFS is.** BloodFS is an **S3 + Cloudflare R2-compatible object-storage emulator written in Blood**, strictly for local development and CI, shipped as a single native binary and a Docker image. Port **9000** speaks only standard S3/R2 REST + SigV4 (no proprietary endpoints); an optional web UI lives on **9001**. Repo `github.com/lohitcode/bloodfs`, image `ghcr.io/lohitcode/bloodfs`, copyright "BloodFS contributors" `[R06]`.

**What is built in 0.1.0.** A complete baseline server: buckets (List/Create/Head/Delete/GetBucketLocation), objects (Put/Get/Head/Delete/DeleteObjects/Copy with Range, `partNumber`, conditional GET/HEAD, `response-*` overrides), listing (ListObjectsV2 and v1), multipart (Create/UploadPart/ListParts/Complete/Abort/ListMultipartUploads), CORS (Put/Get/Delete/OPTIONS preflight + `Access-Control-*`), SigV4 header and presigned-query auth, modern AWS CLI 2.40.3 compatibility (`aws-chunked` bodies, CRC64NVME trailers, `x-amz-checksum-mode: ENABLED`), two policy profiles (`s3`, `r2`), file-backed and `memory` data modes, CLI commands `serve|version|doctor|contract|migrate|help`, and a Docker image `[R06]`. Section J lists the exact repository state and remaining 0.1 gates.

**The upgrade promise (spine of this document).** BloodFS is released in versions. When a new Blood release appears, BloodFS is upgraded to it and adopts its new language/library features. A user upgrading from any released BloodFS to any later released BloodFS experiences **no breakage**: the S3/R2 wire API, CLI commands/flags/exit codes and `--json` schemas, environment variables and defaults, ports, Docker image usage, and the data-directory contract stay the same; existing data remains readable and writable. Internals — Blood APIs, index engine, HTTP internals, UI, logging backend — may change. This is stronger than SemVer requires for `0.x`: inside 0.x BloodFS makes **zero breaking contract changes**; the first legal removals are at **1.0.0** `[R05 §1, §3]`.

**How upgrades are made safe.** Each BloodFS release pins exactly one Blood toolchain in `workspace.blood` and a committed `package.lock`; release builds use only tagged Blood archives verified by SHA-256 `[R02 §E.1]`. Upstream churn is absorbed behind `platform/` adapters, measured by the **ripple metric** (files changed outside `platform/` per Blood bump; target 0), gated by a filtered API-surface diff, and guarded by a black-box contract diff against the previous stable release plus replay of golden data-dir fixtures from every released version `[R05 §4.4–4.5, §5.4]`.

**License.** **Apache-2.0 for everything** — code, docs, `SKILL.md`, Dockerfile, CI — with `NOTICE`, generated `THIRD-PARTY-NOTICES.md` (Blood's MIT license and notices, Unicode License V3, embedded `std` notices), `TRADEMARK.md`, DCO 1.1 sign-off, no CLA, and human-accountable AI provenance `[R04]`.

**Execution.** Work is tracked with an **orchestrator + specialist subagents** (see §J.0): research first, then implementation workstreams (core/wire, store, platform, app/S3 API, CLI, UI, contract tests, benchmark harness, docs, license/brand). `06-build-decisions.md` is the shared implementation source of truth; this document is the plan of record.

---

## B. Vision, goals, non-goals, positioning

**Vision.** The default zero-friction S3/R2 emulator for local dev and CI that is itself a flagship Blood program: tiny, fast, honest about scope, reproducible, and maintained across every Blood release without ever breaking its users.

**Goals**

| # | Goal | How it is measured |
|---|---|---|
| G1 | Exact S3/R2 wire behavior for the documented baseline, driven by real clients (AWS CLI v2.40.3, boto3, `@aws-sdk/client-s3`, curl) | Contract suite vs previous stable has an empty normalized diff (or an approved `contract/changes/` record) `[R05 §4.5]` |
| G2 | Two compatibility profiles, one API | `s3` and `r2` run the same suite with documented expected deltas `[R06, WEB]` |
| G3 | Zero proprietary endpoints on the API port | Invariant probes: `/_health`, `/healthz`, `/minio/health/live`, `/metrics`, `/_admin` behave as S3 bucket/key paths |
| G4 | Single binary, small image, generic CPU, memory or disk mode | `BLOOD_CPU=generic`; image size, cold start, RSS, throughput measured in `benchmarks/RESULTS.md` |
| G5 | Upgrades never break users | Contract diff gate + golden data-dir fixtures from every released version + crash-safe automatic migration |
| G6 | Cheap Blood upgrades | Ripple metric 0 for typical Blood bumps; upgrade runbook is a ~30–60 minute mechanical PR when the surface diff is empty `[R02 §E.5]` |
| G7 | Agent-native | `SKILL.md` + `bloodfs ... --json` + optional `bloodfs-mcp`; agents use only public S3 API and documented JSON |
| G8 | Best-possible license posture | Apache-2.0 everywhere, notices, SBOM, provenance, signing, trademark policy `[R04]` |

**Explicit non-goals (0.x)**

| Non-goal | Why / boundary |
|---|---|
| Production storage, real user data, internet-exposed deployments | Blood is pre-alpha with unaudited `std.crypto`/TLS; BloodFS binds loopback by default and warns on non-loopback `[R01, R04 §5.3]` |
| HA, replication, erasure coding, multi-node, consistency protocols | Single-process local emulator |
| TLS/HTTP/2/HTTP/3 listeners | HTTP/1.1 plaintext only; `pkg/http` high-level serve path is HTTP/1.1; HTTP/2 primitives exist but are not integrated `[R01 §1.5, §8.6]`. Terminate TLS with a proxy if ever needed (unsupported) |
| Versioning, object lock, ACLs/policies, lifecycle, tagging, encryption/SSE, notification, replication, website, Select, Object Lambda, S3 Express | Recognized and answered `501 NotImplemented` (or policy-specific 501) in 0.1 `[R06]` |
| Multiple credentials, IAM, STS, SigV2 | Single access/secret pair; SigV2 rejected with `InvalidRequest` `[R03 §3.4]` |
| A "production hardening" of Blood's crypto | SigV4 and checksums use `std.crypto` (unaudited) with `ct_eq` for comparison; documented as a compatibility boundary, not a security boundary `[R01 §3, R04 §5.3]` |
| Windows | Experimental in Blood; unsupported by BloodFS in 0.x |
| `ui.web` Wasm UI, `tui` dashboard, `pkg/quic`/HTTP-3 | Heavy FFI/Wasm paths; unnecessary for 0.x `[R01 §6, §8.4]` |
| Being a general S3 gateway/proxy or an AWS mock suite (that is Moto's niche) | BloodFS is an S3/R2 *server* emulator |

**Positioning vs alternatives.** BloodFS competes on (1) dual `s3`/`r2` profiles, (2) zero proprietary endpoints on the API port, (3) a written, mechanically enforced upgrade promise, (4) single static-style binary + tiny image + memory mode, (5) agent-native docs and MCP. It does **not** claim feature superiority at 0.1. The comparison will be measured, not asserted: benchmarks vs `shyim/local-s3` as Docker images (`benchmarks/RESULTS.md`, `docs/COMPARISON.md`, §H.7).

| Project | Form factor | License | Why it matters to BloodFS | Verification |
|---|---|---|---|---|
| `shyim/local-s3` | Single-binary local S3 + `/_ui` | MIT (draft; research could not identify it offline) | Closest direct competitor; primary benchmark target | **UNVERIFIED** |
| `adobe/S3Mock` | Java, Testcontainers mock | Apache-2.0 | Larger JVM footprint; integration-test niche | **UNVERIFIED** (memory) |
| `johannesboyne/gofakes3` | Go server/library | Draft: MIT; `[R04 §3.2]`: BSD-3-Clause | Embeddable fake, smaller surface | **UNVERIFIED**, conflicting sources |
| `jamhall/s3rver` | Node.js S3 server | Draft: MIT, archived; `[R04 §3.2]`: MIT | Requires Node runtime | **UNVERIFIED** |
| `getmoto/moto` | Python AWS mock suite | Apache-2.0 | Broad AWS coverage, not an S3 wire server first | **UNVERIFIED** (memory) |
| `minio/minio` | Go object store | AGPL-3.0; archived Apr 2026 per draft | Copyleft; no more free patches per draft | **UNVERIFIED** (memory/draft) |
| `rustfs/rustfs` | Rust distributed store | Apache-2.0 | Production cluster storage, overkill for mocking | **UNVERIFIED** (memory) |
| `garage` (Deuxfleurs) | Rust self-hosted store | AGPL-3.0 | Copyleft, community storage | **UNVERIFIED** (memory) |
| `seaweedfs` | Go distributed store | Apache-2.0 | Permissive cluster store | **UNVERIFIED** (memory) |
| `ceph/s3-tests` | pytest S3 conformance suite | (not audited) | Third-party parity yardstick; pinned scoped subset planned | **UNVERIFIED** (repo not available locally) `[R03 §7]` |

> Note: the 2026-12-27 web-verification pass covered Cloudflare R2 documentation only `[WEB]`; no competitor repository or license page was fetched. Treat the table above as leads to re-verify before external publication.

---

## C. What the research changed in the draft plan

Each row is a claim in the original draft `[DRAFT]` that had to be corrected against Blood 0.0.24 `[R01]`, the toolchain `[R02]`, protocol captures `[R03]`, and live R2 docs `[WEB]`.

| # | Draft plan assumed / implied | What is actually true | What BloodFS does instead |
|---|---|---|---|
| C1 | `pkg/xml` gives canonical S3 XML serialization | `pkg/xml` is a bounded incremental XML 1.0 **scanner** plus entity decode/escape; no DOM, no writer, no namespace/root validation `[R01 §2, §8.2]` | Hand-written S3 XML writer over `std.bytes.Bytes` using `xml.escape_text`/`escape_attr`; small `XmlNode` DOM in `core/wire/xml.blood` built on `pkg/xml.Scanner` |
| C2 | `std.sys.MemFs` is the in-memory storage backend | It is a `provide`-able **test layer** (`std/test/memfs.blood`, no-op `sync`, logical mtime, deterministic `temp_seed`); `std.test.MemFs` is a separate owned struct `[R01 §4.3, §8.1]` | `BLOODFS_DATA_DIR=memory` uses `store.memory()` — in-memory maps + `mem_blobs`, `root == ""`, no FS touched `[R06]`; `MemFs` only as a unit-test layer if needed |
| C3 | `pkg/verify` as a runtime verification layer | Exists and is usable, but as a **`test_deps`** dependency (`caps: []`), already used that way by `pkg/http`, `pkg/kv`, `pkg/bsqlite` `[R01 §6, §8.3]` | `verify` in `test_deps` only: property tests, model checking, linearizability, crash-consistency simulations |
| C4 | `ui.web` Wasm is a cheap optional UI | Real but heavy: `wasm32` cdylib + JS host modules + `wasm-ld`; desktop `ui` needs FFI/GPU `[R01 §6, §8.4]` | UI is server-rendered HTML (`pkg/html`) + polling/SSE on port 9001 (0.2); no Wasm/JS toolchain in the main build; UI remains internal and swappable |
| C5 | `pkg/mcp/stdio` gives an MCP client | `pkg/mcp` + `pkg/mcp/stdio` are **server-only** (sans-I/O session + stdio runner); no MCP client in-tree `[R01 §6, §8.5]` | `bloodfs-mcp` is an MCP **server** over stdio; its tools call only the public S3 endpoint through `pkg/http` client (`allow_http` + `allow_private_ips` required) |
| C6 | `http.App`/router can serve S3 routes | Router rejects `%2F` by default anywhere, restricts `*`-catch-alls (no traversal, no segments ending in `.`/space), and `App`/`Exchange` bodies are buffered `[R01 §1.2–1.3, §8.7]` | S3 data plane uses the **raw `ConnHandler` seam** behind `platform.Handler` + `BridgeHandler`; `pkg/http.Router` is reserved for fixed control/UI paths on 9001 |
| C7 | Request bodies stream "for free" | Bodies are fully buffered in memory in every high-level server seam; default `Config.max_body` is **1 MiB**, `max_head` 8 KiB, `max_headers` 32 `[R01 §1.3, §8.9]` | `platform.Options` raises limits: `max_body` 64 MiB, `max_head` 16384, `max_headers` 64, `idle_ms` 60000, `drain_ms` 5000 `[R06, REPO]`; memory cost documented (§D.13); streaming/worker lane is 0.3 |
| C8 | The HTTP server handles concurrent requests | Single-threaded non-blocking poll reactor; raw `Handler` runs on the reactor thread, so blocking FS work (fsync, index write) stalls other connections `[R01 §1.5, §8.6]` | Accepted in 0.1 (serialized requests, documented latency); worker lane (`Exchange`+`WorkerHandler`/`WorkerPool`) or shards (`SO_REUSEPORT`) planned for 0.3 |
| C9 | HTTP/2, streaming, range responses are drop-in | High-level server is HTTP/1.1 only; `Outcome.Pull` streams with `Connection: close`; `BodyPlan.Spool`/`Pipe` fall back to buffered; `static.blood` range helpers are weak-ETag/static-file oriented `[R01 §8.6]` | HTTP/1.1 only; S3 range/conditional semantics written in `core/domain` with strong MD5 ETags; HTTP/2 deferred and experimental at best |
| C10 | `std` provides SigV4 and CRC64NVME | Primitives exist (`hmac_sha256`, `Sha256`, `md5`, `crc32`, `crc32c`, `ct_eq`, hex/base64/percent); no SigV4 helper, no CRC64NVME, no streaming MD5 `[R01 §3, §8.10]` | Implemented in `core/wire`: `sigv4.blood` (canonical request, presign, vectors) and `crypto.blood` CRC64NVME (reflected poly `0x9A6C9329AC4BC9B5`, check value `0xAE8B14860A799888`, captured AWS CLI trailer vector) |
| C11 | Legacy SDK behavior is enough | AWS CLI 2.40.3 defaults to CRC64NVME on every upload; CRT sends `Content-Encoding: aws-chunked`, `STREAMING-UNSIGNED-PAYLOAD-TRAILER`, trailer checksums; every GET/HEAD sends `x-amz-checksum-mode: ENABLED`; errors must use a bare `<Error>` root; paths are never normalized `[R03 §0, §2]` | `app/src/chunked.blood` decoder, checksum verify/record/echo pipeline, bare `<Error>`, raw-path routing, path-style default (plus `<bucket>.localhost` virtual-host) |
| C12 | R2 profile facts were memory-only (`[R03 §6]`) | Web-verified 2026-12-27 `[WEB]`: region `auto` (empty/`us-east-1` alias), checksum matrix (CRC64NVME full-object only; CRC32/CRC32C/SHA1/SHA256 composite only), atomic conditional PutObject/CompleteMultipartUpload, limits (1,024-byte key, 8,192-byte metadata, 10,000 parts, 5 MiB–5 GiB parts, 4.995 GiB single part, 4.995 TiB object), presign 1 s–7 days with `403 ExpiredRequest`, NFC key normalization, **ListObjects v1 is implemented by R2** | `r2` profile implements `auto`, metadata 8192, `ExpiredRequest` and R2 header rejections in 0.1; R2 v1 listing is supported (not 501); R2 checksum-type matrix, NFC normalization and conditional-write details tracked as parity items (§D.7) |
| C13 | Pin compiler in Dockerfile/`package.blood`; `pkg/bsqlite` index; "MemFs ephemeral mode" | Blood tags are near-daily (v0.0.19 Dec 22 → v0.0.24 Dec 26; 1,026 commits in 34h35m; 565 more within 3h43m); version string is not a commit id; `OLDEST_CHECKOUT_PIN=0.0.24`; no musl compiler archive; no official Blood Docker image; compiler needs glibc ≥ 2.27 and Clang 16+; programs link build-host glibc; default CPU is x86-64-v3/AVX2; `BLOOD_CPU=generic` removes it; `api-diff.txt` v0.0.24 = 711 removed / 2,237 changed / 210 added (553 removals `ui.*`, 727 cosmetic, 609 `{ .. }`, 901 real) `[R02]` | `toolchain: "0.0.24"` in `workspace.blood` + committed `package.lock`; build only from tagged archives with SHA-256; `BLOOD_CPU=generic`; glibc base in Docker; filtered API-surface diff + contract gate instead of raw `api-diff.txt`; 0.1 index is in-memory maps + atomic `index.json`; `pkg/kv`/sqlite is 0.3 with a `formatVersion` bump |
| C14 | Baseline auth includes verifiable streaming chunk signatures | `STREAMING-AWS4-HMAC-SHA256-PAYLOAD[-TRAILER]` is not emitted by AWS CLI v2.40.3; chunk signatures are phase-2 work `[R03 §3.5, §2.4]` | 0.1 decodes unsigned trailers and **tolerates, does not verify** `;chunk-signature=`; documented in SECURITY.md |
| C15 | Phase 1 includes virtual-hosted style as core | `<bucket>.localhost` routing must be hand-written (the `HostRouter` is not wired into serve); path-style is the guaranteed contract `[R01 §1.6, §8.8, R05 §2.1]` | `<bucket>.localhost` parsing implemented in `app/src/request.blood`; contract guarantees path-style; configurable virtual-host suffixes are a 0.3 additive feature |

---

## D. Architecture

### D.1 Workspace package graph (as built) and future split

`workspace.blood`: `toolchain: "0.0.24"`, `members: ["core", "store", "platform", "app"]`, three grants for `pkg/http`'s transitive capabilities (`http→schedule .Clock`, `http→tls .Fs`, `http→tls.io .Fs .Net`) `[REPO]`. `package.lock` pins `html`, `http`, `schedule`, `tls`, `tls.io`, `xml` at commit `41b020de…` (tag `v0.0.24`) with blake3 tree hashes `[REPO]`.

| Member | Package / entry | `caps` | Deps | Responsibility (0.1.0) |
|---|---|---|---|---|
| `core/` | `core` | `[]` | `xml` (`.Blood`) | Pure logic. `wire/`: `uri`, `dates`, `crypto` (SHA/HMAC/MD5/CRC32/CRC32C/CRC64NVME/checksums), `xml` (DOM on `pkg/xml.Scanner`), `headers`, `sigv4`. `domain/`: `model`, `errors`, `validation`, `conditions`, `range`, `etag`, `listing`. `profile/`: `s3`/`r2` policy tables. `version.blood` (`BUILD_VERSION="0.1.0"`, `DATA_FORMAT_VERSION=1`) |
| `store/` | `store` | `.Fs .Clock` | `core` | Storage engine: `Store { root, buckets, objects, uploads, mem_blobs }`; atomic `index.json` mirror; hashed payload files; multipart part files; `format.json`; `root == ""` memory mode |
| `platform/` | `platform` | `.Clock .Fs .Net .Process .Random .Scheduler` | `http` (`.Blood`, same caps) | The only package that imports `pkg/http`. `Options`, `platform.Handler` service, `BridgeHandler` layer over `http.ConnHandler`, `listen(host, port)`, `serve_service(listener, signals, Options) -> bool` (signals + drain via `http.SignalCycle` and `Reactor.dispatch_handler_service_sockets`) |
| `app/` | `bloodfs`, entry `bloodfs.main` | `.Clock .Fs .Net .Process .Random .Scheduler .Stdio .Env .Tty` | `core`, `store`, `platform` | Config, request parsing, aws-chunked, SigV4 auth, response writer, S3 API layer, dispatch, CLI, shared `ServerState` + request-log ring; later UI wiring |

**Future split (0.2+, additive, internal).** `ui/` (SSR pages + status API, no contract); `app/bloodfs-mcp` (separate binary, 0.4); `platform/` may split into `platform/http`, `platform/fs`, `platform/crypto`, `platform/time`, `platform/json`, `platform/config`, `platform/log`, `platform/index.kv` when the ripple metric justifies it `[R05 §5.2]`; `store/index` adapter for `pkg/kv` or `pkg/sql`+`sql.sqlite` (0.3, bumps `formatVersion`). BloodFS must not add `ffi:`/`allow_ffi` or packages like `pkg/quic`, `pkg/ui` without license review `[R04 §2.2, §6.7]`.

### D.2 Compiler-enforced capability walls

- Blood `caps` are enforced per package: a `caps: []` package cannot depend on a package requiring `.Net`/`.Fs`; each `pkg` dependency needs `Dep { caps }` plus a root `Grant` `[R05 §5.2, App. A]`.
- **Wall 1 — `core` has no host capabilities.** It cannot touch FS, network, clock, or env; SigV4/SigV2 helpers take `now` as a parameter. `core` is testable with no `provide` layers (28 tests run with zero host setup). `core` uses pure `std` modules (`std.crypto`, `std.hash`, `std.enc`, `std.time` formatting, `std.json`, `std.num`) and `pkg/xml`, which require no capabilities — so pure-std API churn can ripple into `core/wire` (measured by the ripple metric, §G.2).
- **Wall 2 — `store` has only `.Fs` and `.Clock`.** No network, no env; storage logic is testable against host FS or a test FS layer.
- **Wall 3 — only `platform/` names `pkg/http` types.** The app and core never see `http.RequestHead`, `http.Config`, or reactor types; `platform.Handler` carries owned strings and `[u8]` body, and `BridgeHandler` is the sole adapter. When Blood renames or moves `http` APIs, the fix belongs in `platform/src/server.blood`.
- **Wall 4 — `app` is the only member holding full host caps** (`.Stdio .Env .Tty` added) and is the composition root.
- **Target hardening (0.2+):** extend the "platform-only" rule to `std.*` and other `pkg/*` imports; keep `core`, `store`, `app` free of `std.sys`/`std.json` where practical so a Blood bump only touches `platform/*` + `package.lock`. Track via the ripple metric.

### D.3 Request pipeline

```mermaid
flowchart LR
  C["S3 clients: AWS CLI v2.40.3, SDKs, curl"] -->|"HTTP/1.1 + SigV4 on :9000"| P
  A["AI agent: SKILL.md or bloodfs-mcp"] -->|"S3 :9000 or MCP stdio"| P
  subgraph PLAT["platform/ (pkg/http adapter)"]
    P["BridgeHandler + serve_service: raw ConnHandler seam, signal drain"]
  end
  subgraph APP["app/ (package bloodfs)"]
    R["parse request + aws-chunked"] --> AU["SigV4 header / presign"] --> HP["header policy"] --> D["dispatch + S3 API"] --> RW["response writer"] --> L["request-log ring + stdout"]
  end
  subgraph PURE["core/ (caps: [])"]
    W["wire: uri, dates, crypto, xml, sigv4"]
    DM["domain: model, errors, conditions, range, listing"]
    PR["profile: s3 / r2 tables"]
  end
  subgraph ST["store/ (caps .Fs .Clock)"]
    S["in-memory Maps"] --> I["index.json (internal)"]
    S --> B["objects/ + uploads/ payloads"]
  end
  P --> R
  D --> PURE
  D --> ST
  S --> DD[("data dir or memory")]
  U["Browser: optional UI on :9001 (0.2+)"] -.->|"internal API, not contract"| APP
```

**Normative pipeline (0.1):** raw `http.ConnHandler` → `platform.BridgeHandler` (`check_head` + `handle`) → `platform.Handler.handle(method, target, header_block, body, date, close, mut tx)` → `bloodfs.parse_request` → `bloodfs.authenticate` → `check_header_policy` → dispatch (method + bucket/key + subresource) → `store.*` and `core.*` → `bloodfs.write_response(tx, ...)`.

| Stage | Where (0.1) | Behavior / rules |
|---|---|---|
| Transport | `platform/src/server.blood` | `listen(host, port)`: `0.0.0.0` → `http.ANY_ADDR`, anything else → `http.LOOPBACK`. `serve_service` opens `http.SignalCycle`, loops `Reactor.dispatch_handler_service_sockets`, drains on SIGINT/SIGTERM for `drain_ms` 5000. `http.Config { max_body 64 MiB, max_head 16384, max_headers 64, idle_ms 60000 }` |
| Parse | `app/src/request.blood` | Split raw target into `raw_path`/`raw_query`; **never normalize**; percent-decode path once for the key (`+` stays `+`); lowercase `Host` without port; host `*.localhost` → virtual-host bucket, else path-style `/{bucket}/{key}`. Header lines parsed into owned lowercase `Header{name,value}`. `Content-Encoding: aws-chunked` triggers `decode_aws_chunked`; `x-amz-decoded-content-length` mismatches set `decode_ok=false` |
| Auth | `app/src/auth.blood` | `OPTIONS` exempt (CORS preflight). `Authorization: AWS4-HMAC-SHA256 …` or `?X-Amz-Algorithm=…` presign; missing → `403 AccessDenied`. See §D.5 |
| Header policy | `app/src/api_common.blood` + `core/profile` | `bloodfs_unimplemented_header` (SSE, object-lock, tagging, website-redirect, MFA, grants) → `501 NotImplemented` in both profiles; `r2_unimplemented_header` adds ACL, grant, expected-owner, SSE, request-payer, etc. `x-amz-acl: private` accepted no-op on `s3`, any other ACL value → `501` |
| Dispatch | `app/` (in progress) | Route by method, bucket/key, and subresource (`?uploads`, `?uploadId=`, `?delete`, `?cors`, `?location`, `?list-type=2`, …); unknown subresources/ops → `501 NotImplemented` XML; no proprietary paths on 9000 |
| Store | `store/store.blood` | `put_object` writes payload blob first, then updates maps and persists `index.json`; `delete_object` removes metadata, persists, then removes blob; `put_part` replaces a part number and re-sorts; `drop_upload` deletes part blobs. All FS calls via `std.sys.Fs` (durable atomic `write`) |
| Response | `app/src/response.blood` | `Resp { status, headers, body }`; `write_response` emits status line, `Server: bloodfs`, `x-amz-request-id`, `x-amz-id-2` (16 hex), the `pkg/http`-generated `Date`, managed `Content-Length`, optional `Connection: close`; HEAD keeps `Content-Length` but omits body; 204/304/1xx are bodyless without `Content-Length`. Response headers are buffered into `tx` and flushed when `handle` returns |
| Log | `app/src/state.blood` | `ServerState { store, startedAt, requests, logNextSeq, logs, bytesIn, bytesOut }`; bounded ring of 1000 `LogEntry`; text or JSON request log |

### D.4 Storage engine and data-directory layout

**Model (`core/domain/model.blood`).** `ObjectMeta { bucket, key, size, etag (hex, no quotes; multipart "<md5>-N"), content_type, last_modified, headers[], user_meta[], checksums[] (alg → base64), checksum_type, storage_class, part_count, part_sizes[], part_checksums[] }`; `UploadMeta { upload_id, bucket, key, initiated, content_type, headers, user_meta, checksum_algorithm, checksum_type, storage_class, parts[] }`; `BucketMeta { name, created_at, cors[] }` `[R06, REPO]`. Data classes are JSON-encoded (`std.json`) for the index; `FormatFile { format_version, product, created_with }`; `DataState { buckets, objects, uploads }`.

**Data directory (formatVersion 1)** `[REPO, R06, R05 §2.6]`:

```text
$BLOODFS_DATA_DIR/                               default ~/.local/share/bloodfs (binary); /data (image)
├── format.json                                  COMMIT POINT: {format_version, product, created_with}   [contract, stable]
├── index.json                                   metadata mirror (INTERNAL; rewritten atomically on mutation)
├── objects/<bucket>/<h0h1>/<h2h3>/<sha256-hex-of-key>    raw object payload bytes (plain files)      [payload bytes stable]
├── uploads/<bucket>/<uploadId>/part-<N>.part     multipart staging (INTERNAL)
├── backups/                                     reserved for pre-migration backups (0.1 writes none yet)
└── bloodfs.lock                                 reserved data-dir lock (contract behavior; 0.1 must enforce, §J.3)
```

- **Hashed payload names.** Payload files are named by `sha256(key)` (two-level 2-hex fan-out) under the bucket directory, never by the key, so every S3-legal key works on case-insensitive macOS/Windows filesystems, 255-byte component limits, Unicode-normalization collisions, and reserved names `[R05 §2.6]`. Bucket names are restricted to S3-legal lowercase names (no `/`), which keeps `<bucket>/...` paths unambiguous.
- **Memory mode.** `BLOODFS_DATA_DIR=memory` (or `--data-dir memory`) sets `root == ""`; `store.memory()` keeps buckets/objects/uploads in maps and payloads in `mem_blobs`; `persist()` returns `true` without touching the FS `[R06, REPO]`. `std.sys.MemFs` is not used for this mode (C2).
- **Atomic-write ordering.** `std.sys.Fs.write` is a durable atomic replace (temp + fsync + rename + parent-dir sync). `put_object`: (1) blob write; (2) insert metadata; (3) `persist`. `put_part`: (1) part blob write; (2) replace part metadata; (3) `persist`. Crash before `persist` leaves an unreferenced blob (harmless; GC is a future internal task). `store.open`: `make_dir_all(root)`; if `format.json` is absent write it with the current `format_version`; read `index.json` if present; missing files start empty.
- **Index is internal.** `index.json` (full rewrite per mutation) is a 0.1 implementation detail, not contract. It is O(metadata size) per write and unbounded in RAM; acceptable for local-dev scale. 0.3 replaces it behind the same model with `pkg/kv` or `pkg/sql`+`sql.sqlite`, bumping `formatVersion` to 2 with backup, staged copy-on-write migration, atomic `format.json` swap, and fixtures (§G.1) `[R05 §2.6]`.
- **`format.json` is the sole commit point.** Its atomic replacement is the linearization point of any format change; everything else is either internal or pointed at by `format.json` in later formats. 0.1 keeps the schema at exactly `{format_version, product, created_with}`; future additive keys (`index`, `layout`, `migrations[]`) are added only when format 2 ships.
- **Write ordering invariant.** Payload durable before index commit; index commit before response; orphan payloads are garbage-collected only when older than a safety window (internal rule).
- **0.1 gaps to close before release:** `store.open` currently ignores a `format_version` newer than `DATA_FORMAT_VERSION` (must refuse with exit 3 and zero writes), takes no data-dir lock (exit 4), and has no migration/backup path (exit 5, `migrate`). These are contract requirements, not optional features (§G.1, §J.3).

### D.5 Authentication (SigV4)

| Aspect | 0.1 behavior `[REPO, R03 §3, R06]` |
|---|---|
| Header auth | `Authorization: AWS4-HMAC-SHA256 Credential=<AK>/<date>/<region>/s3/aws4_request, SignedHeaders=<h;…>, Signature=<hex>`; scope date must equal the first 8 chars of `x-amz-date`; `x-amz-date` required; `host` must be signed; service must be `s3` |
| Presigned auth | `X-Amz-Algorithm`, `X-Amz-Credential`, `X-Amz-Date`, `X-Amz-Expires`, `X-Amz-SignedHeaders`, `X-Amz-Signature`; `X-Amz-Expires` in **1..604800** (400 `AuthorizationQueryParametersError`-class malformed error otherwise — 0.1 uses `err_auth_query_malformed`); payload literal `UNSIGNED-PAYLOAD`; `host` must be signed |
| Canonicalization | S3 rules: canonical URI = **raw path exactly as sent** (no normalization, no double-encoding); canonical query = encoded pairs sorted by name then value, RFC 3986 (`%20`, not `+`), `X-Amz-Signature` excluded for presign; canonical headers from the request's `SignedHeaders` list; payload hash = literal `x-amz-content-sha256` when present (64-hex values are verified against the body after aws-chunked decoding; `UNSIGNED-PAYLOAD` / `STREAMING-UNSIGNED-PAYLOAD-TRAILER` accepted as literals) |
| Region | `s3`: effective region (`us-east-1` default, configured `BLOODFS_REGION` honored); `auto` accepted as `us-east-1` alias. `r2`: always `auto`; credential-scope `auto`, `us-east-1`, or empty accepted |
| Clock | `abs(now − x-amz-date) > skew` → 403 `RequestTimeTooSkewed` (default 900 s, `--clock-skew-seconds` / `BLOODFS_CLOCK_SKEW_SECONDS`); presign future-dated beyond skew → skewed; `now > date + expires` → expired (`s3`: 403 `AccessDenied` "Request has expired"; `r2`: 403 `ExpiredRequest`) |
| Errors | 403 `InvalidAccessKeyId`; 403 `SignatureDoesNotMatch`; 403 `AccessDenied` (missing auth); 400 `AuthorizationHeaderMalformed` (malformed header, missing/bad `x-amz-date`, bad scope date, wrong region, malformed presign); 400 `InvalidRequest` for `Authorization: AWS …` (SigV2); 400 SHA-256 mismatch |
| Comparison | Constant-time via `std.crypto.ct_eq` wrapped by `core.signatures_match`; `std.crypto` is **unaudited** |
| Not verified | `;chunk-signature=` values in `STREAMING-AWS4-HMAC-SHA256-PAYLOAD*` bodies are tolerated, not verified; `X-Amz-Security-Token` ignored; presigned POST out of scope (501/400); single credential pair only |

### D.6 Checksums and the aws-chunked pipeline

**Why it exists.** AWS CLI 2.40.3's CRT client sends every `PutObject`/`UploadPart` as `Content-Encoding: aws-chunked` with `x-amz-content-sha256: STREAMING-UNSIGNED-PAYLOAD-TRAILER`, `x-amz-trailer: x-amz-checksum-crc64nvme`, `x-amz-decoded-content-length: N`, `Content-Length` = encoded length, and a final trailer `x-amz-checksum-crc64nvme:<base64>`; pure-Python paths add `x-amz-sdk-checksum-algorithm: CRC64NVME` plus a header checksum over HTTP. Every `GetObject`/`HeadObject` sends `x-amz-checksum-mode: ENABLED` and validates any returned checksum, failing the download on mismatch `[R03 §0, §2.3–2.7]`.

**Pipeline (0.1)** `[R06, REPO]`

1. **Decode.** If `Content-Encoding` contains `aws-chunked`, `decode_aws_chunked` parses `<hex-size>[;ext]\r\n<data>\r\n…0\r\n<trailer lines>\r\n` (chunk sizes hex; CRLF tolerant of whitespace around trailer names/values; unknown extensions ignored). `Content-Encoding` with `aws-chunked` stripped is stored as object metadata (`gzip,aws-chunked` keeps `gzip`). Decoded length is checked against `x-amz-decoded-content-length`.
2. **Locate the checksum.** `extract_checksum` prefers a trailer `x-amz-checksum-<alg>`, then a request header. `x-amz-sdk-checksum-algorithm` must name an algorithm whose checksum is present and identical (`400 InvalidRequest` otherwise: "the matching x-amz-checksum-<algorithm> value is missing" / "not consistent").
3. **Verify.** `Content-MD5`: base64 must decode to 16 bytes (`InvalidDigest`) and match MD5 of the decoded body (`BadDigest`). Flexible checksums: recompute `CRC32`, `CRC32C`, `CRC64NVME`, `SHA1`, `SHA256` and compare to the base64 value (`BadDigest` on mismatch). Unknown algorithms (for example xxhash variants sent by some SDKs) are accepted **without verification** — a documented 0.1 deviation to close or reject explicitly.
4. **Implementations.** CRC32/CRC32C from `std.hash`; CRC64NVME in `core/wire/crypto.blood` (reflected polynomial `0x9A6C9329AC4BC9B5`, init/xorout `0xFFFF…FF`, check value `0xAE8B14860A799888`, test vector from a captured AWS CLI trailer); SHA-1/SHA-256/MD5/HMAC-SHA256 from `std.crypto` (no streaming MD5).
5. **Record.** `ObjectMeta.checksums[]` stores algorithm name → base64 value; `checksum_type` is `FULL_OBJECT` or `COMPOSITE`. Multipart objects: full-object CRC64NVME/CRC32/CRC32C; composite SHA1/SHA256 as `<base64>-N`; per-part checksums recorded on `PartMeta` and returned in `ListParts`; `x-amz-mp-parts-count` exposed with `partNumber` GET/HEAD.
6. **Respond.** On `GET`/`HEAD`, return `x-amz-checksum-<alg>` (+ `x-amz-checksum-type`) **only** when `x-amz-checksum-mode: ENABLED` (case-insensitive) and the response is not `206 Partial Content`; never return placeholder checksums; ranged/multipart downloads rely on correct `x-amz-mp-parts-count` and per-part checksums `[R03 §2.7]`.
7. **Checksum-required operations.** `DeleteObjects`, `PutBucketCors` (and other SDK `requestChecksumRequired` ops) carry `x-amz-checksum-crc64nvme` + `x-amz-sdk-checksum-algorithm: CRC64NVME`; they go through the same verify step. Missing both `Content-MD5` and any flexible checksum on `DeleteObjects` → `400 InvalidRequest` (real S3 message: "Content-MD5 OR x-amz-checksum-* header is required").

### D.7 Profile policy tables

A profile is a **policy table**, not an API fork: same operations, different defaults, limits, error codes, and feature flags `[R05 §2.1]`.

| Policy | `s3` profile (default) | `r2` profile | 0.1 status |
|---|---|---|---|
| Default/effective region | `us-east-1`; explicit `BLOODFS_REGION` honored | `auto`; empty and `us-east-1` alias to `auto` `[WEB]` | Implemented `[REPO]` |
| SigV4 credential-scope region | effective region (or empty); `auto` normalized to `us-east-1` | `auto`, `us-east-1`, or empty | Implemented |
| `GetBucketLocation` | empty element for `us-east-1`, else region | `<LocationConstraint>auto</LocationConstraint>` `[WEB]` | Implemented |
| `CreateBucket` `LocationConstraint` | empty or configured region, else `400 InvalidLocationConstraint` | empty, `auto`, or `us-east-1` → accepted as `auto` `[WEB]` | Implemented `[REPO]` |
| User metadata limit (sum of name+value bytes) | 2,048 B → `400 MetadataTooLarge` | 8,192 B → `400 MetadataTooLarge` `[WEB]` | Policy in `core/profile`; enforce in PutObject/Copy |
| Checksum matrix (multipart object checksum type) | CRC32/CRC32C/CRC64NVME full-object; SHA1/SHA256 composite (`-N`) | **CRC64NVME full-object only; CRC32/CRC32C/SHA1/SHA256 composite only** `[WEB]` | S3 semantics implemented; R2 type restrictions are a parity item |
| Presigned expiry | 1..604800 s; expired → `403 AccessDenied` ("Request has expired") | 1..604800 s; expired → `403 ExpiredRequest` (no CORS headers on that response) `[WEB]` | Implemented |
| Key normalization | byte-exact UTF-8 | NFC before storing (default) `[WEB]` | Not in 0.1; parity backlog (document as known R2 delta) |
| Key length | 1,024 bytes → `400 KeyTooLongError` (S3 docs, **UNVERIFIED**) | 1,024 bytes `[WEB]` | Enforce in validation |
| ACL / grant headers | `x-amz-acl: private` accepted no-op; other canned ACLs → `501` | `x-amz-acl`, `x-amz-grant-*`, `x-amz-bucket-object-lock-enabled`, `x-amz-expected-bucket-owner`, SSE, tagging, website-redirect, request-payer → `501 NotImplemented` | Implemented `[REPO]` |
| Unimplemented everywhere | SSE, object-lock, tagging, website-redirect, MFA, grants → `501` | same | Implemented |
| ListObjects v1 | Supported | **Implemented by R2** `[WEB]` | Supported in both |
| Conditional PutObject / CompleteMultipartUpload | `If-Match`, `If-None-Match: *`, date conditions as documented for S3 | Supported and atomic; competing `If-None-Match: *` → exactly one wins, others `412` `[WEB]` | Conditional checks in domain; atomicity by single-threaded commit in 0.1 |
| Conditional CopyObject destination | `If-Match` / `If-None-Match` on destination | R2-specific `cf-copy-destination-if-*` headers `[WEB]` | Parity backlog |
| Multipart limits | 10,000 parts; 5 MiB minimum non-last part; 5 GiB part; 5 TiB object; 5 GiB single PUT | 10,000 parts; 5 MiB–5 GiB parts; 4.995 GiB single part; 4.995 TiB object `[WEB]` | Validation constants per profile |
| Write rate per key | no emulator limit | R2 limit ≈1 write/s/key → 429 (parity decision, not emulated by default) | Profile table flag only |
| Virtual-host routing | `<bucket>.localhost` accepted (additive), path-style guaranteed | same | Implemented for `.localhost` |
| Server-side encryption (SSE-C) | `501 NotImplemented` in 0.1 | `501 NotImplemented` in 0.1 | Matrix item |

### D.8 XML and error model

- **Parsing.** `core/wire/xml.blood`: `XmlNode` tree (`name`, `text`, `children`) parsed from `pkg/xml.Scanner` tokens with `xml.decode` for entities; strict UTF-8 (`std.bytes.to_str`); malformed input → `400 MalformedXML`. Used for `DeleteObjects`, `CompleteMultipartUpload`, `PutBucketCors`, `CreateBucketConfiguration`. No DTD/external entities (scanner never loads them).
- **Success XML.** `<?xml version="1.0" encoding="UTF-8"?>` followed by a root element carrying `xmlns="http://s3.amazonaws.com/doc/2006-03-01/"`. Roots: `ListAllMyBucketsResult`, `ListBucketResult` (v1/v2), `LocationConstraint`, `InitiateMultipartUploadResult`, `CompleteMultipartUploadResult`, `ListPartsResult`, `ListMultipartUploadsResult`, `CopyObjectResult`, `CopyPartResult`, `DeleteResult`, `CORSConfiguration`. Exact element names matter (repeated `Contents`, `Buckets/Bucket`, `CommonPrefixes/Prefix`, `Part`, `Upload`, `Deleted`, `Error`); see `[R03 §8]` pitfall 6.
- **Error XML.** Bare `<Error>` root with **no `xmlns`** (botocore checks `root.tag == "Error"`), children `Code`, `Message`, `Resource`, `RequestId` `[R03 §4.1, R06]`. `<Message>` text is not contract; codes and HTTP statuses are.
- **Every response** carries `x-amz-request-id` and `x-amz-id-2` (16 hex each) and `Date` from `pkg/http`; `HEAD` responses never carry a body (errors are status + headers only); `304` carries an empty body and no error XML; `204` is bodyless. `200` XML ops use `Content-Type: application/xml`.
- **Selected error codes:** `InvalidBucketName`, `InvalidLocationConstraint`, `BucketAlreadyOwnedByYou`, `BucketAlreadyExists`, `BucketNotEmpty`, `MalformedXML`, `InvalidArgument`, `KeyTooLongError`, `MetadataTooLarge`, `EntityTooLarge`, `EntityTooSmall`, `InvalidPart`, `InvalidPartOrder`, `InvalidDigest`, `BadDigest`, `IncompleteBody`, `InvalidRequest`, `NoSuchBucket`, `NoSuchKey`, `NoSuchUpload`, `NoSuchCORSConfiguration`, `InvalidRange` (416 + `Content-Range: bytes */<size>`), `PreconditionFailed` (412), `NotModified` (304), `NotImplemented` (501), `MethodNotAllowed` (405), `AccessDenied`, `InvalidAccessKeyId`, `SignatureDoesNotMatch`, `AuthorizationHeaderMalformed`, `RequestTimeTooSkewed`, `ExpiredRequest` (r2), `InternalError` (500), `SlowDown`/`ServiceUnavailable` (503).

### D.9 Logging

- **0.1:** one event model with two sinks — stdout/stderr text or JSON (`--log-format text|json`, `BLOODFS_LOG_FORMAT`) and the bounded in-memory ring (`LOG_RING_CAPACITY = 1000` entries) read by the UI (0.2), `status`/`logs` commands (0.2), and control listener. `LogEntry { seq, time, requestId, method, path, status, bytesSent, durationMs, errorCode }`. No files are written by the logger.
- **Target envelope (0.2, contract):** `bloodfs.log/v1` — `{schema, ts, level, event, msg, …fields}` with event catalog `server.starting`, `server.migrating`, `migration.completed`, `server.ready`, `server.stopping`, `server.stopped`, `startup.failed`, `request.completed`, `deprecation.used`, `config.warning` `[R05 §2.7]`. 0.1's flat `LogEntry` is the seed; the envelope and event names become contract when frozen in 0.2.
- **Redaction invariant (tested):** `Authorization`, signatures, `X-Amz-Signature`, secret keys and `BLOODFS_SECRET_KEY*` never appear in logs, ring, status, doctor, contract, or UI. Log `path` never includes the query string (presign parameters are sensitive).
- `requestId` in `request.completed` equals `x-amz-request-id`.

### D.10 CLI (0.1.0)

Commands: `serve` (default) `| version | doctor | contract | migrate | help` `[R06, REPO]`. Flags: `--profile s3|r2`, `--host 127.0.0.1|0.0.0.0` (also `localhost`, empty), `--port N`, `--data-dir DIR|memory`, `--access-key`, `--secret-key`, `--region`, `--buckets a,b`, `--log-format text|json`, `--max-body-bytes`, `--max-head-bytes`, `--max-headers`, `--clock-skew-seconds`, `--json`, `--no-ui` (disable the web console; equivalent to `BLOODFS_UI=off`), `--no-migrate`, `--help|-h`, `--version`; `--name=value` and `--name value` both accepted `[REPO]`. Precedence in 0.1: built-in defaults → `BLOODFS_*` env → CLI flags (TOML config file is 0.2+). Invalid values set a usage error (exit 2). Data to stdout, diagnostics to stderr; `--json` prints exactly one JSON document for non-streaming commands.

**Exit codes (reserved forever):** `0` OK, `1` failed/negative answer, `2` usage/config, `3` data too new (downgrade refused, zero writes), `4` data locked (another process holds the lock), `5` migration blocked/failed/not a data dir `[R06, R05 §2.2]`.

### D.11 Web console (shipped in 0.1.0; optional, on by default)

- **Decision:** server-rendered HTML written in Blood (hand-built HTML/CSS/JS assets embedded from `app/src/ui_assets.blood`; no Wasm/`ui.web`, no npm, no CDN) on **port 9001**, never Wasm/`ui.web` (C4). On by default in 0.1.0 (`BLOODFS_UI=off` or `--no-ui` disables; `BLOODFS_UI_PORT` changes the port). If 9001 cannot be bound the console is skipped with a warning and S3 keeps serving.
- **Integration:** `app/src/ui.blood` defines a second `platform.Handler` service layer, `UiHandler`, sharing the same `Shared<Mutex<ServerState>>` as `S3Handler`. `serve_with_ui` forks the console task inside a scoped `std.tasks.PoolTasks` task and cancels/joins it when the S3 loop drains on SIGINT/SIGTERM. The console always binds loopback (`127.0.0.1`) regardless of `BLOODFS_HOST`, rejects non-loopback `Host` headers, and checks same-origin on mutating requests.
- **Sections:** Buckets & Objects; Keys & Snippets; Bucket Settings (reflects the active `s3`/`r2` profile); Live Request Log — plus a read-only **"Preview as key"** selector that simulates access policy without revealing the secret key. Snippets are generated from the current host/port/profile.
- **Theming and accessibility:** semantic tokens, dark/light/system (`prefers-color-scheme` + manual toggle persisted in `localStorage`, no flash), WCAG 2.1 AA contrast, full keyboard operation with visible focus, semantic landmarks/ARIA, `aria-live` for the log stream, `prefers-reduced-motion`.
- **Data path:** reads and writes go through the same `store.Store` calls as S3 under the shared mutex (no second source of truth); the Live Request Log polls `GET /api/logs?since=<seq>` every second against the bounded ring. Endpoints (`/api/state`, `/api/buckets`, `/api/objects`, `/api/object`, `/api/cors`, `/api/logs`, `/api/presign`) are **internal**, unversioned, never for agents.
- **Contractual:** port 9001 (default), `--no-ui`/`BLOODFS_UI=off` means nothing listens there and every non-UI feature works identically. **Internal:** routes, DOM, `/api/*`, SSR vs anything else.
- **Security:** UI is an unauthenticated admin console in 0.x → loopback only (even when the API binds `0.0.0.0`), Host-header allowlist (`localhost`, `127.0.0.1`, `[::1]` + the UI port), `Sec-Fetch-Site`/Origin same-origin checks on mutations, `Referrer-Policy: no-referrer`, strict CSP with no inline scripts outside the single shell's hashed/embedded bootstrap, offline-only assets (no CDN), no vendor logos. Session-only admin console: no cookies, no stored tokens.

### D.12 AI agents: `SKILL.md` + optional `bloodfs-mcp`

**`SKILL.md`** (`skills/bloodfs/SKILL.md`, copied to `/usr/share/bloodfs/skill/SKILL.md` in images; ≤ ~180 lines / 2,500 tokens; details in `references/`) `[R05 §6.1]`: frontmatter triggers (local S3/R2 emulator, port 9000, buckets, presigned URLs, `bloodfs` CLI, upgrades/doctor); when to use / not; connect in 30 seconds (`http://127.0.0.1:9000`, default creds, path-style, `aws s3` + boto3/JS snippet with `endpoint_url`, `forcePathStyle: true`); discover state with `bloodfs status|version|doctor|contract|logs --json`; safety rules (never edit `BLOODFS_DATA_DIR`, never run `migrate` while running, never downgrade a `too-new` dir, secrets via env only); profile gotchas; MCP tool list; troubleshooting (exit 3/4/5, `SignatureDoesNotMatch`, `NoSuchBucket`); references. Every command in `SKILL.md` is executed by a CI doc-test; generated references are checked with `--check`.

**`bloodfs-mcp` (0.4, optional, separate binary)** — an MCP **server** over stdio (`pkg/mcp` + `pkg/mcp/stdio`; protocol versions at Blood 0.0.24: `2025-06-18`, `2025-11-25`, `2026-07-28`; 4 MiB max frame) `[R01 §6, §8.5, R05 §2.9]`. It never opens the data dir or imports `store`; it calls only the public S3 endpoint (`BLOODFS_ENDPOINT`, default `http://127.0.0.1:9000`) through the `pkg/http` client with `allow_http: true` and `allow_private_ips: true` (client refuses cleartext/private by default). Env: `BLOODFS_ENDPOINT`, `BLOODFS_ACCESS_KEY`, `BLOODFS_SECRET_KEY`/`_FILE`, `BLOODFS_REGION`, `BLOODFS_PROFILE`, `BLOODFS_MCP_MAX_BYTES` (inline cap 1 MiB default, 2 MiB max), `BLOODFS_MCP_READ_ONLY=1`. Errors are tool results (`isError: true`, S3 code in text), not JSON-RPC errors.

| Tool | S3 call | Inputs (required *) | Output `structuredContent` | Hints |
|---|---|---|---|---|
| `list_buckets` | ListBuckets | — | `{buckets:[{name, creationDate}]}` | readOnly |
| `list_objects` | ListObjectsV2 | `bucket*`, `prefix`, `delimiter`, `maxKeys` ≤1000, `continuationToken`, `startAfter` | `{objects:[{key,size,etag,lastModified}], commonPrefixes, isTruncated, nextContinuationToken?}` | readOnly |
| `head_object` | HeadObject | `bucket*`, `key*` | `{contentType, contentLength, etag, lastModified, metadata, checksum?}` | readOnly |
| `get_object` | GetObject | `bucket*`, `key*`, `range`, `maxBytes` | `{contentType, etag, lastModified, size, bytesReturned, truncated, encoding:"utf8" or "base64", text?, base64?}`; >1 MiB → truncation error directing to `presign_get`/SDK | readOnly |
| `put_object` | PutObject | `bucket*`, `key*`, `body` or `bodyBase64`, `contentType`, `metadata`, `ifNoneMatch` | `{etag, size}` | destructive, idempotent |
| `delete_object` | DeleteObject | `bucket*`, `key*` | `{deleted:true}` | destructive, idempotent |
| `presign_get` | local SigV4 presign (no network) | `bucket*`, `key*`, `expiresIn` (default 3600) | `{url, method:"GET", expiresAt}` | not readOnly, idempotent |
| `presign_put` | local SigV4 presign | `bucket*`, `key*`, `expiresIn`, `contentType` | `{url, method:"PUT", headers, expiresAt}` | not readOnly, idempotent |

Deferred (additive): `create_bucket`, `delete_bucket`, `copy_object`, `delete_objects`. Discovery without MCP: `bloodfs status|version|doctor|contract --json`. There is no MCP client in Blood; MCP tests drive the stdio JSON-RPC framing directly.

### D.13 Concurrency model and known limitations (0.1)

- **Single-threaded reactor.** One request at a time executes `Handler.handle` on the reactor thread; the poll loop cannot accept/answer other connections while a handler blocks. Every `PUT` does a blob write + fsync and a full `index.json` rewrite (another fsync); `DELETE` and multipart ops also call `persist`. Concurrent clients queue behind these syscalls `[R01 §1.5]`.
- **Buffered bodies.** `Config.max_body` is 64 MiB; worst-case memory ≈ 64 MiB × concurrent in-flight uploads + response buffers. `max_head` 16384 and `max_headers` 64 accommodate presigned URLs and SDK header sets. Bodies are copied into `Req.body` (`copy_slice`), doubling peak briefly.
- **Traps kill the process (exit 101).** A trap (out-of-bounds `v[i]`, overflowing `+`, bad `str` slice, failed `assert`) aborts the whole server, skips `defer`, and drops connections. Wire parsing must use checked APIs (`get`, `checked_add`, `std.bytes.to_str`, `parse_*`), never `[]` on untrusted data. Fuzz corpus in CI; Docker `restart: unless-stopped` is a safety net, not a strategy `[R01 §7.4, R05 §2.1]`.
- **No streaming.** Request bodies are fully buffered; responses (including GETs) are built into `tx` and flushed after `handle` returns. Large-object memory is bounded by `max_body` (64 MiB default), and `CopyObject`/`CompleteMultipartUpload` assemble parts in memory.
- **No TLS, no HTTP/2, no sharding, no worker lane.** Plaintext HTTP/1.1 on loopback by default; `0.0.0.0` is explicit and discouraged. Planned 0.3: worker-lane offload (`Exchange` + `WorkerHandler`/`WorkerPool`) or `SO_REUSEPORT` shards, streaming uploads/downloads (custom `Conn` loop or `Outcome.Pull` with `Connection: close`), virtual-host suffixes, SSE.
- **Data-dir lock/migration not yet in `store.blood`** at the time of writing (§J.3).

---

## E. The public contract

A **contract surface** is anything a user's setup, script, CI job, or stored data can depend on. Contract artifacts: `contract/CONTRACT.md` (human-normative rules), `schemas/*.schema.json` (normative JSON shapes), and `bloodfs contract --json` (`bloodfs.contract/v1`, machine-readable capability list) `[R05 §1.3, §2.0]`. CI diffs the frozen previous release against the candidate.

| # | Surface | Stability class | Version unit | Enforcement |
|---|---|---|---|---|
| a | S3/R2 wire API on port 9000: listed operations, status/error codes, XML shapes, headers, SigV4/presign acceptance, limits, `s3`/`r2` profiles, no proprietary endpoints | **Stable forever** | product major | Contract suite, s3-tests subset, SigV4 vectors, invariant probes |
| b | CLI commands, flags, exit codes, stdout/stderr split, `--json` schemas | **Stable forever**; JSON additive within a major | product major / schema `v1` | JSON Schema tests, CLI golden tests, contract diff |
| b′ | Human-readable output, help wording, progress, log text | Internal (never parse) | — | Snapshot tests only |
| c | Env vars, config keys, defaults, precedence, secret handling | **Stable forever** | product major | Config matrix tests, `doctor` |
| d | Ports: 9000 API, 9001 UI; default bind host; container listen addresses | 9000 **stable forever**; 9001 and default host stable with deprecation policy | product major | E2E + Docker smoke |
| e | Docker image path, tag scheme, entrypoint/cmd, `/data` volume, image env defaults, healthcheck, non-root user, glibc base, OCI labels (labels additive) | **Stable forever** | product major | Image smoke, volume-upgrade test |
| f | Data directory: `format.json` schema, payload bytes as raw files, forward migration, downgrade refusal, backup rule | **Stable forever** (new versions read all older formats) | `formatVersion` | Golden fixtures, upgrade matrix, crash injection |
| f′ | Metadata index engine/layout, `index.json`/`tmp/`, lock file contents, `run/state.json`, control listener, journal | Internal (sealed by `formatVersion`) | — | Migration/rollback tests |
| g | Log envelope, event names, documented fields, redaction guarantee (`msg` text internal) | **Stable forever** (envelope frozen in 0.2) | product major / `bloodfs.log/v1` | Schema + golden tests |
| h | UI port 9001, `--no-ui`/`BLOODFS_UI=off` guarantees (nothing listens; no feature depends on UI) | Port + disable behavior stable with deprecation policy | — | E2E |
| h′ | UI routes, DOM, internal `/api/*`, SSR vs other, preview implementation | Internal | — | UI tests only |
| i | MCP tool names, input/output schemas, annotations, `serverInfo`, error model | **Stable forever** (additive within major) | product major / `mcp-tools/v1` | MCP schema tests, contract diff |
| j | `bloodfs contract --json` document | Stable with deprecation policy, additive within `bloodfs.contract/v1` | `bloodfs.contract/v1` | Contract-diff job |

**Wire rules that are contract** `[R05 §2.1, R03 §4–5]`: error codes, HTTP statuses, XML element/attribute names are stable; `<Message>` text is not. `x-amz-request-id` on every response (16 hex); value not stable, format is. Single-PUT ETags are quoted MD5 hex; multipart ETags are quoted `"<md5-of-md5s>-<N>"`; changing ETag derivation for existing data is breaking. XML timestamps are ISO-8601 UTC with milliseconds; HTTP dates are IMF-fixdate. Limits may only be **relaxed** in minors; the SigV4 acceptance set may only **grow**. No request-controlled input may reach a Blood trapping operation. Unsupported operations return XML `501 NotImplemented` (or the profile's documented code) — never HTML, never a hang, never silent success. Once an operation is Supported in a release, it stays Supported within the major.

**Contract rule for JSON.** Producers only add optional fields, enum members, events, tools, or commands within `v1`; they never remove, rename, retype, reuse, or repurpose a field, event, tool, or exit code. Consumers must ignore unknown fields and unknown event types.

### E.1 Baseline operations implemented in 0.1.0

| Area | Operations | Semantics highlights `[R06, R03]` |
|---|---|---|
| Service / buckets | `ListBuckets`, `CreateBucket` (200 + `Location`), `HeadBucket` (200 + `x-amz-bucket-region`), `DeleteBucket` (204; 409 `BucketNotEmpty` if objects or in-progress uploads), `GetBucketLocation` | Bucket naming 3–63 chars, lowercase/digits/dots/hyphens, no adjacent dots, not IPv4, no reserved prefixes/suffixes; existing bucket → 409 `BucketAlreadyOwnedByYou`; `LocationConstraint` per profile |
| Objects | `PutObject` (unconditional overwrite or conditional), `GetObject`, `HeadObject`, `DeleteObject` (204 idempotent; `If-Match`), `DeleteObjects` (XML batch, `Quiet`, per-key `Deleted`/`Error` inside 200, max 1000 keys, checksum required), `CopyObject` (`COPY`/`REPLACE` metadata, copy-source conditions, destination conditions) | `GetObject` supports `Range` (single range; 206/416; multi-range ignored), `partNumber` for multipart objects, conditional GET/HEAD (412/304 precedence), `response-*` overrides; `HeadObject` returns same headers as GET with empty body; zero-byte objects; user metadata reset on overwrite, never merged; `x-amz-version-id` omitted |
| Listing | `ListObjectsV2` (`list-type=2`; `prefix`, `delimiter`, `max-keys` clamped ≤1000, `continuation-token`, `start-after`, `encoding-type=url`, `fetch-owner`), `ListObjects` v1 (`marker`, `NextMarker` with delimiter) | Byte-wise UTF-8 key order; `CommonPrefixes` rolled up and counted once; `KeyCount = Contents + CommonPrefixes`; botocore's automatic `encoding-type=url` echoed and applied |
| Multipart | `CreateMultipartUpload`, `UploadPart`, `ListParts`, `CompleteMultipartUpload`, `AbortMultipartUpload`, `ListMultipartUploads` (prefix + pagination) | Parts 1..10000; non-last parts ≥5 MiB at Complete → `EntityTooSmall`; strictly ascending part numbers (`InvalidPartOrder`); ETag match ignoring quotes (`InvalidPart`, CRT sends unquoted ETags in Complete XML); re-upload replaces a part; unknown upload → `NoSuchUpload`; `UploadPartCopy` may be absent in 0.1 |
| CORS | `PutBucketCors`, `GetBucketCors`, `DeleteBucketCors`, `OPTIONS` preflight, `Access-Control-*` on actual requests with `Origin` | Rules: `AllowedOrigin` (single `*` wildcard), `AllowedMethod` ∈ GET/PUT/POST/DELETE/HEAD, `AllowedHeader`, `ExposeHeader`, `MaxAgeSeconds`, `ID`; preflight match → 200 with `Vary: Origin, Access-Control-Request-Headers, Access-Control-Request-Method`; no match → 403 `AccessForbidden`; missing `Origin` / `Access-Control-Request-Method` → 400; actual requests never fail because of CORS |
| Auth | SigV4 header auth; presigned query auth 1..604800 s | See §D.5 |
| Addressing | Path-style `/{bucket}/{key}` (guaranteed contract) + `<bucket>.localhost` virtual-host (additive) | Raw target never normalized; `//`, leading/trailing `/`, `.`/`..` segments are distinct keys; `+` literal in paths |
| Integrity | `Content-MD5`, `x-amz-checksum-{crc32,crc32c,crc64nvme,sha1,sha256}` (header or trailer), `x-amz-sdk-checksum-algorithm` pairing, `x-amz-checksum-mode: ENABLED` on GET/HEAD, `x-amz-mp-parts-count` | See §D.6 |

**Recognized and answered `501 NotImplemented` (both profiles unless noted)** `[R06, R03 §1.2]`: bucket/object ACLs (`?acl`), bucket policy (`?policy`, `?policyStatus`), versioning (`?versioning`, `?versions`), tagging (`?tagging`, object and bucket), lifecycle (`?lifecycle`), encryption (`?encryption`), website (`?website`), logging (`?logging`), notification (`?notification`), replication (`?replication`), requestPayment, accelerate, object-lock (`?object-lock`, `?retention`, `?legal-hold`), ownershipControls, publicAccessBlock, analytics/metrics/inventory/intelligent-tiering, torrent, restore, select (`?select`), attributes (`?attributes`), S3 Express/directory buckets (`?session`, `ListDirectoryBuckets`), 2025+ operations (renameObject, annotations, ABAC, metadata tables); headers SSE (`x-amz-server-side-encryption*`), `x-amz-object-lock-*`, `x-amz-bucket-object-lock-enabled`, `x-amz-tagging*`, `x-amz-website-redirect-location`, `x-amz-mfa`, `x-amz-bypass-governance-retention`, `x-amz-grant-*`, and `x-amz-acl` other than `private` on `s3`; on `r2` additionally `x-amz-acl`, `x-amz-expected-bucket-owner`, `x-amz-request-payer`, `x-amz-source-expected-bucket-owner`; presigned POST. R2's own implemented lifecycle/encryption bucket ops `[WEB]` are still `501` in 0.1 and listed as future profile-listed features.

### E.2 Environment variables (contract for 0.1.0)

| Variable | Default | Notes |
|---|---|---|
| `BLOODFS_PROFILE` | `s3` | `s3` \| `r2` |
| `BLOODFS_ACCESS_KEY` | `bloodfs` | Dummy dev credential; never a real credential |
| `BLOODFS_SECRET_KEY` | `bloodfs-dev-secret` | Redacted everywhere; `_FILE` variant is a 0.2 additive item |
| `BLOODFS_REGION` | profile default (`us-east-1` / `auto`) | Empty → profile default |
| `BLOODFS_DATA_DIR` | `~/.local/share/bloodfs` (falls back to `./bloodfs-data`) | `memory` = ephemeral in-memory mode; image sets `/data` |
| `BLOODFS_PORT` | `9000` | API port; `0` rejected (exit 2) |
| `BLOODFS_HOST` | `127.0.0.1` | Image sets `0.0.0.0`; only `127.0.0.1`, `localhost`, `0.0.0.0`, empty accepted |
| `BLOODFS_BUCKETS` | empty | Comma-separated buckets created idempotently at startup; never deletes |
| `BLOODFS_LOG_FORMAT` | `text` | `text` \| `json` |
| `BLOODFS_MAX_BODY_BYTES` | `67108864` | 64 MiB |
| `BLOODFS_MAX_HEAD_BYTES` | `16384` | Headers block cap |
| `BLOODFS_MAX_HEADERS` | `64` | Header line cap |
| `BLOODFS_CLOCK_SKEW_SECONDS` | `900` | SigV4 clock window |
| `BLOODFS_AUTO_MIGRATE` | `1` | `0` ≡ `--no-migrate` → exit 5 when migration is needed |
| `BLOODFS_UI` | `on` | `on`/`off`; `off` ≡ `--no-ui` (guarantees nothing listens on 9001) |
| `BLOODFS_UI_PORT` | `9001` | UI loopback listener when the UI is enabled |

Only `BLOODFS_*` plus `NO_COLOR`, `XDG_*`, `HOME` are read; BloodFS never reads `AWS_*`, `MINIO_*`, or `R2_*` (those belong to clients) `[R05 §2.3]`.

### E.3 JSON documents

| Schema id | Command | 0.1 status |
|---|---|---|
| `bloodfs.version/v1` | `bloodfs version --json` | required in 0.1; fields include `version`, `blood.version`, `dataFormat {min,max}`, `dataDir.state` |
| `bloodfs.doctor/v1` | `bloodfs doctor --json` | required in 0.1; stable check IDs (`config.valid`, `credentials.defaults`, `network.api-port`, `network.exposure`, `data.format`, `data.migration`, `data.lock`, …) `[R05 §4.2]` |
| `bloodfs.contract/v1` | `bloodfs contract --json` | required in 0.1; surfaces, ports, exit codes, schemas, log events, MCP tools, data format, deprecations |
| `bloodfs.migrate/v1` | `bloodfs migrate [--check] --json` | required in 0.1 |
| `bloodfs.status/v1` | `bloodfs status --json` | 0.2 (running state via loopback control channel + `run/state.json`) |
| `bloodfs.log/v1` | `serve --log-format json`, `logs --json` | envelope frozen in 0.2 |

---

## F. The BloodFS Promise and versioning

> **The BloodFS Promise.** A user who upgrades from any released BloodFS `X` to any later released BloodFS `Y` keeps the same wire API (S3/R2 on the configured API port), the same CLI commands/flags/exit codes and `--json` shapes, the same env vars, defaults and precedence, the same ports, the same Docker image usage, and the same data directory. Existing data remains readable and writable. No action is required beyond replacing the binary/image; the only automatic action is a backed-up, crash-safe metadata migration. `[R05 §1]`

This is stronger than SemVer 2.0.0 requires in `0.x`. It is the product's main differentiator and is made **mechanically enforceable** through the contract artifact, the contract-diff release gate, and golden data-dir fixtures.

### F.1 Independent version axes

| Axis | Values | Bumped when | Visible in |
|---|---|---|---|
| Product version | SemVer `MAJOR.MINOR.PATCH[-rc.N]` | Any release (table below) | `bloodfs version`, git tag `vX.Y.Z`, image tags, `CHANGELOG.md` |
| Compatibility line | `0.<MINOR>` in 0.x; `<MAJOR>.<MINOR>` after 1.0 (`0.4`, later `1.3`) | Every minor | `version --json.compatibilityLine`, image tag `X.Y` |
| Data format | `formatVersion` integer, starts at `1`, forward-only; `[min, max]` exposed | Only when an older BloodFS can no longer safely open the directory (index engine/schema or payload layout change, stored-semantics change). Never in a patch | `format.json`, `version --json.dataFormat`, OCI labels `dev.bloodfs.data-format.{min,max}` |
| JSON schema ids | `bloodfs.<name>/v1` | Only at a product major; additive within `v1` | Every `--json` document |
| Blood toolchain | Blood `X.Y.Z` (e.g. `0.0.24`) | Whenever a release adopts a different pinned compiler | `version --json.blood.version`, OCI label `dev.bloodfs.blood.version`, `workspace.blood`, `package.lock` |

Two rules keep axes from leaking into each other: (1) **Blood version never orders BloodFS releases** — two BloodFS releases may share a Blood pin, and Blood `0.0.25` may back BloodFS `0.5.0`; `blood-<ver>` tags are convenience aliases with no ordering guarantee. (2) **Data format moves only forward and only in minor releases**; patch releases never change `formatVersion` `[R05 §1.1]`.

### F.2 What is breaking

A change is **breaking** if a reasonable existing user's setup, script, or data would need modification `[R05 §1.2]`: removing/renaming a CLI command, flag, env var, config key, MCP tool, log event, JSON field, exit code meaning; changing a default (port, host, credential, region, data dir, log format); changing Docker entrypoint/volume/user/healthcheck contract; reducing the SigV4 acceptance set; turning a previously successful request into an error (**except** fixing a deviation from the documented S3/R2 spec, which is a *parity fix*); tightening a documented limit; changing stored semantics. Additive changes — new optional flag, JSON field, log event, MCP tool, S3 operation, env var, relaxed limit, new profile, new checksum algorithm acceptance — are not breaking. **No contract surface is removed or changed incompatibly in any 0.x release**; `1.0.0` is the first release where deprecated surfaces may be removed.

### F.3 Image tags, channels, cadence, support

| Tag | Kind | Notes |
|---|---|---|
| `X.Y.Z` | Immutable, multi-arch index (`linux/amd64`, `linux/arm64`) | Pin this or the `@sha256:` digest |
| `X.Y` | Moving line tag | Newest stable patch of the line; never crosses compatibility lines; compose default |
| `latest` | Moving stable | Newest stable, never rc/nightly; quickstart only |
| `X.Y.Z-rc.N` | Prerelease | Same source as final; may introduce the next `formatVersion`; fixtures come only from finals |
| `nightly` | Moving, from `main` | Daily; no contract; may carry next `formatVersion`; never for durable data |
| `blood-<ver>` (e.g. `blood-0.0.24`) | Convenience moving tag | Newest stable built on that Blood version; not reproducible; OCI labels are authoritative |
| Not used | `0`, `stable`, `0.5.0-blood-0.0.24` | Avoid tag sprawl and ambiguous ordering |
| MCP alias (0.4) | `ghcr.io/<owner>/bloodfs-mcp:{X.Y.Z, X.Y, latest}` | Thin image over the same rootfs, entrypoint `bloodfs-mcp` |

| Channel | Artifact | Cadence | Stability |
|---|---|---|---|
| stable | `X.Y.Z`, `X.Y`, `latest` | Patches as needed (critical ≤ 1 week); minors for features or Blood adoption (target ≤ 10 business days after a Blood stable) | Contract applies in full |
| rc | `X.Y.Z-rc.N` | At least 3 days before each minor stable | Contract applies; may carry next `formatVersion` |
| nightly | `nightly` | Daily from `main` | No contract |

**Support window.** Security fixes, data-loss/corruption fixes, and critical parity fixes are backported to the latest stable compatibility line and the immediately previous line, for at least **6 months** after the newer line's release. Older lines get no fixes but keep the full forward-upgrade guarantee. Each line pins one Blood version; a Blood security fix reaches BloodFS through the minor that adopts it (a backport to an older line must stay on that line's Blood pin) `[R05 §3.4]`. **Adoption rule:** each BloodFS minor adopts the newest Blood stable; a patch may adopt a new Blood toolchain only for an urgent security/correctness fix with no contract or `formatVersion` change; old BloodFS lines are never re-based. **Release immutability:** a published git tag, image digest, archive, contract snapshot, or fixture is never modified; fixes ship as a new patch.

### F.4 What bumps what

| Change | Product version | `formatVersion` | Gate |
|---|---|---|---|
| S3/R2 parity bug fix (now matches spec) | patch | — | Contract diff vs previous stable must be empty or approved; label `parity` |
| Bug fix, perf, docs, internal refactor, UI-only change | patch | — | Unit + contract suite |
| New S3/R2 operation or profile-listed feature; relaxed limit; broader SigV4 acceptance | minor | — | Additive `contract --json` diff; new contract cases |
| New CLI command/flag, env var, config key, JSON field, log event, MCP tool, profile | minor | — | Additive JSON Schema diff |
| New Blood toolchain adoption | minor (patch only for urgent fix) | — or +1 | Surface diff, ripple report, contract diff empty, fixtures replay |
| Metadata index engine/schema or payload layout change | minor | **+1** | Backup + staged migration + fixtures + upgrade matrix + crash injection |
| Stored-semantics change (e.g. ETag derivation for existing objects) | minor | **+1** | Migration recomputes/records; fixtures |
| Deprecation announcement | minor | — | Warnings, docs, `contract --json.deprecations[]` |
| Removal of a deprecated contract surface | **major only** (first possible `1.0.0`) | maybe +1 | After deprecation window |
| Change to a default, exit code, Docker contract | **major only** | — | Never in 0.x |

### F.5 Deprecation policy

- **Window:** deprecated in minor `X.Y.0`; removal no earlier than the **later** of (a) the next major release and (b) **2 minor releases and 12 months** after the deprecation release. In 0.x nothing is removed; earliest removal is `1.0.0` (or `2.0.0` for things deprecated after 1.0).
- **While deprecated:** the old surface keeps working identically; the new surface exists alongside.
- **Warning surfaces:** first use per process emits stderr `warning: <surface> <name> is deprecated since <ver>; use <replacement>; removal no earlier than <ver>` and log event `deprecation.used`; `bloodfs doctor` reports `config.deprecated` (warn; `--strict` fails); `bloodfs contract --json.deprecations[]` lists `{surface, name, replacement, deprecatedSince, removalNoEarlierThan}`; `CHANGELOG.md` `### Deprecated`; `docs/COMPATIBILITY.md` marks the row.
- **S3 wire:** no deprecations planned; the wire only grows; accepted auth/inputs are never removed outside a major. **MCP:** deprecated tools stay callable, marked "(deprecated; use X)" in `description`, with `tools/list_changed`.
- **Allowed contract changes:** only through `contract/changes/v<target>.md` (case id, old/new result, rationale, `approved-by`) plus CODEOWNERS approval and the `contract-change` label; an unapproved difference fails the gate (§G.3).

---

## G. Upgrade mechanics

### G.1 User upgrades: binary and Docker, migration, exit codes

**Binary upgrade (nothing to do beyond replacing the binary):**

```sh
bloodfs doctor                 # optional read-only preflight
bloodfs serve --data-dir DIR   # auto-migrates (backed up) if needed, then serves
```

Expected output when a migration runs `[R05 §4.1]`: version + `built with Blood X.Y.Z`; `data dir DIR: data format vN → vM`; `backup: DIR/backups/<UTC>-vN-to-vM (metadata index, size)`; `migration vN → vM: complete (<id>, <ms>)`; endpoint/UI/buckets lines; `ready`. With `--log-format json`, emit `server.migrating`, `migration.completed`, `server.ready`.

**Docker upgrade flows.** Patch upgrade (same line, same `formatVersion`): `docker compose pull && docker compose up -d` — nothing to migrate; healthcheck goes green. Line upgrade (may migrate): read `CHANGELOG.md` from the image (`docker run --rm --entrypoint cat IMAGE /usr/share/bloodfs/CHANGELOG.md`), bump the tag, `docker compose pull`, optional `docker compose stop` + `docker compose run --rm bloodfs doctor` + `migrate --check`, then `docker compose up -d` and watch logs for `server.migrating`, `migration.completed`, `server.ready`. The backup appears under `/data/backups`; `curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:9000/` returns 403 (S3 XML), not connection refused. Compose publishes `127.0.0.1:9000:9000` and `127.0.0.1:9001:9001`, named volume `bloodfs-data:/data`, `restart: unless-stopped`, healthcheck `bloodfs healthcheck` `[R05 §4.3]`.

**Migration algorithm (normative; implemented in `store`, surfaced by `serve`/`migrate`)** `[R05 §4.1]`:

1. Resolve config (flags → env → config → defaults). Invalid → exit 2 before touching anything.
2. Acquire the data-dir lock (`<data>/bloodfs.lock`, exclusive flock held for process lifetime; OS releases it on exit/crash, so there is no stale lock). Busy → exit 4 naming the data dir.
3. Inspect `format.json`: absent + empty/absent dir → initialize at `max`, write `format.json` atomically, create directories; absent + non-empty dir → exit 5 (`not_a_data_dir`, nothing written); `formatVersion > max` → exit 3; `== max` → clean stale `tmp/`/`run/` if no live holder → serve; `< max` → step 4.
4. Migration decision: `--no-migrate` or `BLOODFS_AUTO_MIGRATE=0` → exit 5 with `bloodfs migrate` instructions (`startup.failed.reason = "migration_required"`). Otherwise migrate.
5. Preflight: writable dir, free space ≥ 2× index + 10% (or 2× payloads + 10% when `layout` changes), backup destination writable, no conflicting journal (if present, recover first).
6. Backup: `backups/<UTC-compact>-v<from>-to-v<to>/` with `manifest.json` (checksums, sizes, from/to, binary versions), `format.json`, and a consistent copy of the index tree (payloads only when `layout` changes, via copy or hardlink). fsync files and directory. Backups are never auto-deleted.
7. Stage & commit: write `migration.journal` (atomic, fsynced). For each step `from+1..=to` (one idempotent step per integer, permanent step ID), build the new tree in a **new directory** (`meta.v2/`, `objects.v2/` if needed), fsync. Then atomically replace `format.json` (tmp + fsync + rename + dir fsync) pointing at the new `index.path`/`layout` and appending `migrations[]`. **This single rename is the commit point.**
8. Crash recovery on next open: journal present + `format.json` still old → old tree intact; delete staged trees (or leave under `tmp/`), remove journal, re-run migration (idempotent). Journal present + `format.json` already new → commit succeeded; remove journal and old tree. Journal without backup or checksum mismatch → exit 5, never guess.
9. Post-commit: remove/move old index tree, keep backup, log `migration.completed`, serve.

**Data-dir compatibility matrix**

| Data dir state | `serve` | `migrate` | `version` | `doctor` |
|---|---|---|---|---|
| absent or empty | initialize at max, serve | `--check` 0 up-to-date; apply initializes | exit 0, state `empty`/`absent` | pass |
| `formatVersion == max` | open, serve | 0 up-to-date | `current` | pass |
| `formatVersion < max` | auto-migrate (backup) then serve; `--no-migrate` → exit 5 | `--check` exit 1; apply migrates | exit 0, `migration-required` | warn `data.migration` |
| `formatVersion > max` | **exit 3, zero writes** | exit 3 | exit 0, `too-new` | exit 3 |
| missing `format.json`, non-empty dir | **exit 5**, never guess | exit 5 | exit 0, `not-a-data-dir` | fail `data.format` |
| `migration.journal` present | recover first, then proceed | recover first | `recovery-pending` (informational) | warn |
| lock held by another process | exit 4 | exit 4 | exit 0 (read-only) | reports lock holder |

**Exit codes:** `0` OK; `1` failed / negative answer (`status` not running, `doctor` errors, `migrate --check` says required); `2` usage/config; `3` data too new (downgrade refused, **zero writes** — no lock content change, no tmp cleanup, no state file; tested by hashing the whole data dir before/after); `4` data locked; `5` migration blocked/failed/not a data dir `[R06, R05 §2.2]`.

**Downgrade refusal** prints the newer writer (`bloodfs X.Y.Z (Blood A.B.C), timestamp`), this binary's supported range, "nothing was modified", and the rollback pointer, then exits 3. With JSON logs, a single `startup.failed` event carries `reason:"data_too_new"`, `exitCode:3`, `dataFormat`, `supportedMax`. On Docker, changing the tag back after a format bump produces a restart loop whose logs show exit 3 and write nothing; recovery is upgrading forward or restoring the backup.

**Rollback caveats.** Rollback is manual, documented, and same-format-restorable only across **index-only** migrations: stop the server; restore the backup's `format.json` and index tree under the names `format.json` declares; remove the new tree and the `migrations` entry; payloads are untouched. It works only until the old server has written data under the new format — after that, rollback loses newer writes. `UPGRADING.md` recommends upgrading forward instead. Purely additive on-disk fields that old binaries ignore do **not** bump `formatVersion`; index-engine/schema changes, layout changes, and stored-semantics changes do.

**0.1 scope.** Data format 1 is the only format at 0.1.0. The lock, `format.json` version check, `migrate --check`, backup/journal scaffolding, and fixture harness are **0.1.0 release requirements** (§J.3) so the promise is testable from the first release; the first real 1→2 step ships with the 0.3 index engine.

### G.2 Maintainer Blood-upgrade runbook

```mermaid
flowchart TD
  B["New Blood tag vX.Y.Z (near-daily)"] --> C["blood-canary: install toolchain side-by-side, branch upgrade/blood-X.Y.Z"]
  C --> RD["Read share/migrations/UPGRADE.md + api-diff.txt; filtered surface diff from std.sig/pkg.sig"]
  RD --> LK["BLOOD_TOOLCHAIN=local blood pkg update; blood pkg fetch"]
  LK --> RW["blood rewrite --to X.Y.Z --from OLD preview, then --apply (clean git tree)"]
  RW --> LF["blood lint --fix; fix platform/* first; then whole workspace"]
  LF --> VF["blood --frozen check; blood --frozen test; BLOOD_CPU=generic release builds"]
  VF --> RP["Ripple report: files changed outside platform/ + contract diff + fixture replay"]
  RP --> G{"Contract diff vs previous stable empty (or approved) and fixtures pass?"}
  G -->|"no"| F["Fix adapter, not contract; a behavior change is a BloodFS bug"]
  F --> VF
  G -->|"yes"| R["Release PR: pin + package.lock + migrations + surface diff + ripple + results"]
  R --> T["Tag vA.B.C: images, fixtures, contract snapshot, CHANGELOG, compat.json"]
```

**Steps (exact commands)** `[R02 §E.4, R05 §5.4]`

| # | Step | Command / check | Notes |
|---|---|---|---|
| 0 | Preconditions | clean git tree; branch `upgrade/blood-$NEW`; install target compiler side-by-side: `sh tools/install/install.sh --version "$NEW" --root "$HOME/.blood" --no-default` (or `blood toolchain install "$NEW"`; never `blood update` in CI) | Do not change the default toolchain. v0.0.24 ignores `BLOOD_OFFLINE=1` in `toolchain install` (fixed post-tag); isolate by network, not that variable |
| 1 | Read release metadata | `$HOME/.blood/toolchains/v$NEW/share/migrations/UPGRADE.md`, `api-diff.txt`, `to-$NEW.blood`, `share/skill/SKILL.md` | Upstream has no RCs; `HEAD` is never a target (version string collides) |
| 2 | Filtered API-surface diff | Filter old/new `std.sig` + `pkg.sig` by `ci/blood-surface.txt` (prefixes actually imported today: `http`, `tls`, `tls.io`, `html`, `schedule`, `xml`, `std.sys`, `std.os`, `std.enc`, `std.crypto`, `std.hash`, `std.json`, `std.time`; add `toml`, `config`, `time`, `verify` etc. as dependencies are adopted); run `blood-dev release-diff --old surface-$OLD.sig --new surface-$NEW.sig` | Do **not** gate on raw `api-diff.txt`: 553/711 removals are `ui.*`, 727 changed pairs cosmetic, 609 `{ .. }`, 901 real changes `[R02 §D.2]`. Also diff used packages' `package.blood` for `caps`/`deps`/`ffi` (not in `api-diff.txt`) |
| 3 | Update Blood deps | `BLOOD_TOOLCHAIN=local "$NEW_BLOOD" pkg update --dry-run`, then `pkg update`; `"$NEW_BLOOD" pkg fetch` | `pkg update` rewrites `package.lock` only, moving `.Blood` deps to `refs/tags/v$NEW`. Add new packages manually (`blood pkg add <name>`); `blood rewrite` never edits `package.blood` |
| 4 | Bundled migrations + pin bump | `BLOOD_TOOLCHAIN=local "$NEW_BLOOD" rewrite --to "$NEW" --from "$OLD"` (preview), then `--apply` | Requires a clean tree (`--allow-dirty` only on a throwaway canary). `--to` bumps `toolchain:` in `workspace.blood`. Check `requested_to` in `--json`: stops before `bridge: true`/`.Replace` boundaries and must be re-run from the reached version |
| 5 | Lint autofix | `"$NEW_BLOOD" lint --fix --dry-run`, then `lint --fix` | Not allowed with `--frozen`; abort on failed re-check |
| 6 | Verify with the pin in force | `blood --version` (must show `$NEW`); `blood --frozen check`; `blood --frozen test`; `blood lint`; builds with `BLOOD_CPU=generic` for `linux-x86_64`, `linux-arm64`, `macos-arm64` (Linux built on Linux with Clang ≥16 + lld) | `--frozen` = locked + offline + read-only package cache; cold cache needs `blood pkg fetch` first |
| 7 | Fix forward | `blood check platform/` first; any error outside `platform/` is ripple — restore the wrapper contract instead of editing domain/wire | Expected wrap surface: `platform/src/server.blood` (Handler/Options/BridgeHandler), later `platform.*` splits |
| 8 | Ripple + contract + fixtures | `tools/ripple-report.sh OLD NEW`; contract suite vs previous stable; golden fixtures replay + upgrade matrix; Docker volume upgrade smoke | A Blood bump must not change wire behavior; a behavioral change is fixed in the adapter, not by blessing a contract diff |
| 9 | PR + release | One PR: pin + `package.lock` + migrations + lint + surface diff + ripple report + contract results + data-dir statement ("unchanged" or migration plan); release notes record new pin, archive SHA-256s, `blood --json --version` store vintage | Rollback before merge: delete branch. After release: publish a new patch reverting pin/lock/migrations; never rewrite a released tag |

**Ripple metric.** `ripple = files changed outside platform/` in a Blood-upgrade PR (excluding `workspace.blood`, `package.lock`, tests/fixtures added for the bump). Target **0** for typical bumps; each exception is reviewed and recorded in the "Blood upgrade health" table in `docs/UPGRADING.md` (BloodFS version, Blood version, platform files changed, ripple count, notes). If ripple grows, strengthen `platform/` `[R02 §E.3–E.4, R05 §5.4]`.

**Pitfalls to encode in scripts/CI** `[R02 §D, Surprising findings]`: (1) `blood --version` alone does not identify a commit between releases — build only from tagged release archives verified by SHA-256 against `ci/blood-toolchain.json`; (2) `OLDEST_CHECKOUT_PIN` is a moving wall (`0.0.20 → 0.0.23 → 0.0.24` in five days) — raise the pin in the same PR; (3) `blood check/test/build` never auto-fetch — run `blood pkg fetch --frozen` first; (4) `blood update` uses a different channel/rollout cohort and never edits the pin — do not use it on runners; (5) `package.lock` changes only in dependency/upgrade PRs; (6) `.Blood` sources for releases, `.Git { rev }` only on canary branches for a between-release fix; (7) vendoring a slice of MIT `pkg/*` under the same `pkg/<name>` layout is the escape hatch only if upstream churn blocks a release, with MIT headers and notices preserved; (8) do not rely on Blood caches/`std-store` across versions (sealed to the exact binary).

**CI jobs** `[R02 §E.5]`: `pin-and-lock` (install pinned toolchain from cache verified by SHA-256; `blood pkg fetch --frozen`; `blood --frozen check`; `blood --frozen test`; `blood lint`; unset `BLOOD_TOOLCHAIN` so the manifest pin is exercised); `build-matrix`; `contract`; `surface-diff` (upgrade PRs; CODEOWNERS approval if any Removed/Changed fn/enum in the surface); `blood-canary` (weekly + on Blood release: resolve newest published tag explicitly, install, run steps 2–6 on a branch, open/update `upgrade/blood-<ver>` PR or issue with ripple report; a red canary is an upstream bug report with minimal repro); `upstream-watch` (record version + store vintage + archive SHA-256; alert when upstream's `OLDEST_CHECKOUT_PIN` reaches ours). `docs/blood-compat.md`/`compat.json` records for each BloodFS version: Blood compiler version, toolchain archive SHA-256 per platform, `package.lock` digest, data-dir format.

### G.3 Release gate: contract diff + data fixtures

1. Run the black-box contract suite (`tests/contract/`, suite under `contract/suite/`) against the **previous stable** release (pulled by image digest) and the **candidate** on identical inputs, for both `s3` and `r2` profiles, on separate data dirs. Every case emits `{case, profile, status, httpStatus?, s3Code?, normalizedDigest?}` (XML element order as emitted; `<Message>` elided; volatile `RequestId`/`Date`/`LastModified`/random-body `ETag` placeholdered).
2. Diff canonical results. **Pass only if the diff is empty**, or every difference matches an approved entry in `contract/changes/v<target>.md` (case id, old/new result, rationale, `approved-by`), with the `contract-change` label and CODEOWNERS approval on `contract/**`, `schemas/**`, `profiles/**` `[R05 §4.5]`. During 0.x no contract-removing change can be approved; the mechanism is exercised only for parity fixes that change observable behavior (labelled `parity`).
3. Diff `bloodfs contract --json` against the frozen `contract/releases/<previous>.json`: semver-aware checker permits only additions; any removal/rename/retype fails.
4. Diff every `schemas/*.schema.json`: additive-only within `v1` (no removed/renamed/retyped properties, no new `required` fields on outputs, no removed enum values).
5. Replay golden data-dir fixtures from every released version (§H.5) read-only → candidate auto-migration → manifest verification.
6. On success, freeze the candidate contract snapshot, generate `compat-<version>.json`, regenerate `docs/COMPATIBILITY.md`, publish fixtures for the new release, and move `latest`/`X.Y`/`blood-<ver>` only after all gates pass.

---

## H. Testing, parity and verification

### H.1 Unit tests (present and planned)

| Layer | Present in repo `[REPO]` | Notes |
|---|---|---|
| `core/wire` | `sigv4_tests` (5): vectors V1 header auth, V2 `UNSIGNED-PAYLOAD`, V3 presigned GET, V4 query canonicalization, malformed header rejection — V1/V3 confirmed byte-identical with botocore's `S3SigV4Auth`/`S3SigV4QueryAuth` `[R03 §3.6]`; `crypto_tests` (5): hash/HMAC vectors, base64/hex, CRC check values, CRC64NVME vs captured AWS CLI trailer, checksum names; `xml_tests` (3); `dates_tests` (5); `uri_tests` (3) | 21 tests |
| `core/domain` | `domain_tests` (6): listing, conditions, ranges, validation, etags; `model_tests` (1) | 7 tests → **core total 28**, zero host capabilities required |
| `store` | `store_tests` (3) via `provide { std.sys.MemFs }` (the test layer, C2): memory store (buckets, objects, listing), disk store atomic persist + reopen (`/data`; asserts `format.json`, `index.json`, hashed blob slot), multipart parts (replace, list, drop) | `std.sys.MemFs` is used for tests only, never as the product's memory mode |
| `app` | In progress alongside the API layer (config precedence, request parsing, aws-chunked decode, SigV4 auth paths, header policy, response writer, XML ops) | Must cover every trap-prone parser with adversarial inputs |

### H.2 Contract suite (`tests/contract/`) — being written in parallel

Black-box, endpoint + credentials + profile as inputs; no internal access `[R05 §4.5, R03 §9]`:

- **Raw HTTP / SigV4 vectors**: canonical request/string-to-sign/signature V1–V4, header + query auth, `UNSIGNED-PAYLOAD`, skewed clock, wrong region, tampered headers, presign expiry (profile-specific code), SigV2 rejection, `Expect: 100-continue`.
- **AWS CLI v2.40.3 scripts**: `aws s3 mb/ls/cp/sync/rm` via `--endpoint-url` (CRT path: aws-chunked + CRC64NVME trailer), `aws s3api` ops (Python path: header checksums, real SHA-256 payload, `Expect`), multipart threshold >8 MiB, small/large/zero-byte objects, `presign`, error output.
- **curl + Python (boto3/botocore and stdlib)**: raw keys (`//`, leading `/`, `./`, `../`, trailing `/`, space, `+`, Unicode, `%`), bare `<Error>` parsing, `encoding-type=url`, conditional matrix, Range matrix, multipart errors (`EntityTooSmall`, `InvalidPart`, `InvalidPartOrder`, `NoSuchUpload`, re-upload, abort, complete-twice), `DeleteObjects` quiet/order/per-key errors, CORS preflight matrix, copy metadata COPY/REPLACE/self-copy.
- **Invariants**: no proprietary endpoints on 9000 (they answer as S3 paths); unknown ops → XML `NotImplemented`; every error body parses as S3 `<Error>`; no secrets in logs/responses; no trap/exit 101 on the fuzz corpus; `HEAD` never has a body; every response has `x-amz-request-id`, `x-amz-id-2`, `Date`.
- **Profiles**: same cases on `s3` and `r2` with expected deltas (region, metadata limit, checksum matrix, expired presign code, R2 header rejections, R2 pipe).
- **Differential tests**: run the same client suite against other emulators (e.g. S3Mock/local-s3 containers) to catch header/XML mismatches; optional in CI, findings reported in `docs/COMPARISON.md`.

### H.3 ceph/s3-tests scoped subset (planned, 0.4 matrix)

Pin a `ceph/s3-tests` commit; `[R03 §7]` is memory-only and must be verified when the repo is cloned. Config: single credential, `is_secure=false`, host/port = BloodFS; no multi-user/tenant/IAM sections. Selector (first pass): `bucket_listv2`, `bucket_list_`, `bucket_create`, `bucket_head`, `bucket_delete`, `bucket_location`, `object_write`, `object_read`, `object_head`, `object_delete`, `multi_object`, `object_copy`, `object_range`, `multipart`, `list_parts`, `cors`, excluding acl/policy/versioning/lifecycle/website/notification/logging/replication/request_payment/sse/encryption/lock/ownership/public_access/analytics/metrics/inventory/tiering/iam/tenant/sts. Maintain `contract/s3-tests/known-skips.json` (test id, reason, profile, since). Run with two pinned botocore eras (a 2024-era client for header-vs-trailer coverage and the 2.40.3-era bundled one). Publish pass/fail matrix in generated `docs/COMPATIBILITY.md` — never claim 100% parity for unimplemented ops.

### H.4 Property tests, model checking, trap-free/fuzz policy

- **`pkg/verify` in `test_deps` only**: `verify.property`/`verify.compare` for SigV4 canonicalization, URI percent round-trips, XML escape/parse, range parsing, ETag/multipart ETag rules, conditional-request matrices, checksum encoders; `Model`/`Spec.explore`/`linearizable` for the storage state machine (put/overwrite/delete/list/multipart complete/abort); `ReachTracker` for crash-consistency simulations (crash before/after blob write and index commit never produces a visible object with missing bytes); `verify.breaks` mutation gate on core properties `[R01 §6]`.
- **Fuzz corpus**: random and adversarial malformed requests (bad chunk sizes, bad headers, huge `Content-Length`, invalid UTF-8, deeply nested XML, absurd part numbers/range bounds) run against a live server; the process must stay up and answer 4xx/501 XML, never exit 101.
- **Trap-free coding rules**: no `v[i]`/`+`/`str` slicing on untrusted input; use `get`, `checked_add`, `std.bytes.to_str`/`validate_utf8`, `std.num.parse_*`, explicit bounds; iterate rather than recurse. Every `needs`-less parser in `core` is reviewed for traps.
- **Upgrade matrix fixtures** `[R05 §4.4]`: every stable release's job builds a deterministic fixture (`bloodfs-fixtures-<version>.tar.zst`, manifest `bloodfs.fixture/v1`) using only its released binary and black-box S3 calls: two buckets; zero-byte, text, binary, 6 MiB multipart (5+1 MiB); keys with spaces, `+`, `%`, non-ASCII (`héllo/世界.txt`), 1,024-byte key, `a/b` vs `a//b` vs `a/b/`, `A` vs `a`, leading/trailing dots; metadata mixed case → lowercase; `Content-Type`/`Cache-Control`/`Content-Disposition`/`Content-MD5`; a copy-created object; a deleted object; CORS config; listing expectations. `fixtures/registry.json` records `{version, dataFormat, bloodVersion, sha256, sizeBytes, createdAt, url}`. `fixtures/verify.sh --from <dir>` copies to temp, hashes tree, starts candidate on an ephemeral port, verifies every object (bytes sha256, ETag, headers, metadata, listings, ListParts), compares manifests, checks `formatVersion` and `migrations[]`.
- **Upgrade scenarios per (old, candidate) pair**: (1) auto-migrate + manifest verify; (2) `--no-migrate` on a format-bumping pair → exit 5, tree hash unchanged; (3) `migrate --check` exit codes; (4) `migrate` then `serve`; (5) idempotent second `serve`; (6) concurrent second `serve` → exit 4; (7) `SIGKILL` at injected failpoints (`BLOODFS_TEST_FAILPOINT=after_backup|after_step:N|before_commit|after_commit`, test builds only) → old format intact before commit, new format intact after; (8) old binary on migrated dir → exit 3 + tree hash unchanged; (9) Docker previous image → new image on the same named volume. Matrix: all registry versions on nightly/release; PRs run oldest, previous stable, and each `formatVersion` boundary.

### H.5 CI matrix

| Job | Runs on | Contents |
|---|---|---|
| `pin-and-lock` | ubuntu-latest | Pinned toolchain (SHA-256 verified), `blood pkg fetch --frozen`, `blood --frozen check`, `blood --frozen test`, `blood lint`, ripple-free pin check |
| `build-matrix` | linux-x64 (`BLOOD_CPU=generic`; Ubuntu 24.04/Debian 12 builder with Clang ≥ 16 + lld; oldest-distro smoke), linux-arm64 (native runner preferred, or cross + QEMU), macos-arm64 (macos-15) | Release builds, binary smoke (`version --json`, `doctor`), `ldd`/library check (libc/libm only) |
| `contract` | ubuntu-latest + inside shipped Docker image | `tests/contract`, both profiles, AWS CLI v2.40.3, curl, python; Docker smoke (non-root, `:ro` data dir, loopback ports) |
| `upgrade` | ubuntu-latest + Docker | Fixture replay + upgrade scenarios (CRUD on merge, full on nightly/release), Docker volume upgrade |
| `docker` | buildx | Multi-arch `linux/amd64` + `linux/arm64` (glibc base pinned by digest), OCI labels == `version --json`, SBOM, provenance, signing, image smoke |
| `surface-diff` | upgrade PRs only | Filtered Blood API-surface report + CODEOWNERS approval when Removed/Changed fn/enum present |
| `blood-canary` / `upstream-watch` | schedule / Blood release | See §G.2 |
| `license` / `dco` | all PRs | Allowlist, FFI guard (zero), SPDX headers, notices freshness; `Signed-off-by` on every commit |

### H.6 Tiers of parity tests `[R03 §9]`

Tier 0 protocol plumbing (SigV4 vectors, path/virtual-host, raw keys, bucket CRUD, 404/304/412/416); Tier 1 CLI round-trips over HTTP (CRT) and Python path (`cp`, `sync`, `ls` >1000 keys, `rm --recursive`, `s3api` checksum algorithms CRC32/CRC32C/CRC64NVME/SHA1/SHA256/SHA512, good/bad/composite checksum handling, `delete-objects --quiet`, `copy-object` COPY/REPLACE/self, `upload-part-copy`); Tier 2 semantics (multipart errors, ListObjectsV2 pagination/delimiters/max-keys 0/1/1000/2000, v1 markers, ListMultipartUploads/ListParts pagination, CORS matrix, conditional matrix); Tier 3 profile deltas; Tier 4 scoped s3-tests.

### H.7 Comparison benchmark vs `shyim/local-s3` (both as Docker images)

An in-repo harness is being written under `benchmarks/` by a parallel workstream; contract tests under `tests/contract/`. Outputs: `benchmarks/RESULTS.md` (raw numbers, environment, methodology) and `docs/COMPARISON.md` (GitHub-facing narrative + feature matrix). `[R06]`

| Scenario | Metric(s) | Method |
|---|---|---|
| Image size | Compressed + uncompressed bytes, layer count | `docker image inspect` / registry manifest for pinned digests (`linux/amd64` and `linux/arm64`) |
| Cold start | Time to first successful S3 response after container start | Same host, same CPU/memory limits, 10 runs, median + p95 |
| Idle footprint | RSS, CPU%, open FDs | 60 s idle after start, both tools, no requests |
| RSS under load | Peak + steady RSS | 64 MiB PUT/GET loop at fixed concurrency |
| PUT/GET throughput & latency | ops/s, MiB/s, p50/p95/p99 | Small 1 KiB, large 8 MiB and 64 MiB objects; pre-generated payloads; `aws s3 cp` and a raw SigV4 Python client (separate CRT vs Python-path results) |
| Multipart | Throughput/latency for 9 MiB and 64 MiB uploads; part counts | Default client thresholds; verify ETags/checksums |
| Concurrency | ops/s and error rate at 1, 4, 16, 64 concurrent clients | Mix of PUT/GET/HEAD; note BloodFS 0.1 serializes on its reactor |
| Listings | Latency for 1k / 10k keys, with prefix/delimiter, paginated | Seeded data set, identical keys for both tools |
| UI presence/responsiveness | Exists? port; load time; status codes | Only compared where the competitor has a UI (`/_ui`); label as presence check, not contract |
| Presigned URLs / CORS | Correctness + latency of presigned GET/PUT; preflight round-trip | Identical signed requests; note R2-style expiry behavior |
| R2 profile | Feature deltas exercised (region `auto`, expired presign code, header rejections) | BloodFS only; local-s3 has no R2 profile → documented as a capability gap |
| Feature matrix | Supported operations table from both tools' docs + live probes | No claims from docs alone; each cell probed |
| s3-tests subset | pass/fail counts with pinned tool versions | Same selector both tools; failures explained |

Reporting rules: same host, pinned image digests and tool versions, identical payload seeds, warmup runs excluded, median of ≥ 5 runs with p50/p95/p99, CPU/memory limits recorded, raw JSON in `benchmarks/results/`; **no marketing claims from a single run**; BloodFS's known 0.1 limitations (buffered bodies, single-threaded reactor) are named in the write-up; `docs/COMPARISON.md` updates only by re-running the harness. Until the harness runs, no performance or size numbers are claimed anywhere.

---

## I. License and brand strategy

**Decision: Apache License 2.0 for everything in the repository** — source, libraries, docs, `SKILL.md`, examples, Dockerfile, compose, CI, tests, web UI, MCP sidecar `[R04 §4.1]`. One license, one SPDX identifier (`Apache-2.0`), no open-core, no CLA. `package.blood` has no `license` field (the manifest schema is closed), so license metadata lives in `LICENSE`, `NOTICE`, `README`, SPDX headers, OCI labels, and SBOMs `[R04 §1]`.

| Alternative | Why not `[R04 §3, §7]` |
|---|---|
| MIT | No express patent grant/retaliation, no NOTICE machinery, silent on trademarks — under-protects a storage brand for marginal simplicity gain |
| MIT OR Apache-2.0 (dual) | A licensee may elect MIT and drop the patent grant, NOTICE, and trademark carve-out; two files, ambiguous SPDX for SBOMs; Rust-specific convention |
| BSD-3-Clause | No patent grant; no advantage over Apache-2.0 here |
| MPL-2.0 | File-level copyleft complicates a single-binary product and vendoring MIT files; rare in the S3 emulator niche |
| AGPL-3.0 / open-core | Corporate legal teams often ban AGPL; a local CLI triggers §13 rarely, so it buys little protection while costing adoption; dual licensing would require a CLA |
| BUSL-1.1 / FSL | Not OSI open source; blocks corporate use and packaging; only suits a vendor with a hosted product |
| Unlicense / 0BSD | No patent, attribution, or trademark protection |

**Contributions: DCO 1.1, no CLA, AI provenance policy** `[R04 §5.4, §6.8]`. Every commit carries `Signed-off-by: Real Name <email>` from a human certifying the Developer Certificate of Origin 1.1 (full text in `CONTRIBUTING.md`) and that the contribution is submitted under Apache-2.0 (§5 inbound = outbound). AI-assisted contributions are welcome with a human who reviews, understands, and signs off on every line; the PR template asks which tools/models were used and whether code was adapted from another project (name + license + URL). Deny-list: no code from GPL/AGPL/LGPL (unless isolated and approved), SSPL, BUSL, FSL, Elastic-2.0, Commons Clause, proprietary/unlicensed sources, or unknown provenance; no AWS/Cloudflare SDK internals; no Anomaly Blood files relicensed under Apache-2.0. CI runs a DCO check on every commit; maintainers may reject or revert provenance-uncertain contributions.

**Notices and files** `[R04 §6.1–6.5]`

| Artifact | Content |
|---|---|
| `LICENSE` | Full unmodified Apache-2.0 text |
| `NOTICE` | "BloodFS / Copyright 2026 BloodFS contributors"; Apache-2.0 reference; Blood (Anomaly, MIT) notice; third-party summary incl. Unicode License V3; non-affiliation with Anomaly; Amazon/AWS/S3 and Cloudflare/R2 trademark disclaimers ("describe API compatibility only"); crypto-in-Blood note; local-dev/CI-only pointer to SECURITY.md |
| `THIRD-PARTY-NOTICES.md` + `UNICODE-LICENSE.txt` | Blood MIT (© 2026 Anomaly, `github.com/anomalyco/blood`, commit/version, packages compiled in); Unicode License V3 (always in `std`); FDLIBM, Żmij (MIT), Dragonbox (Apache-2.0 WITH LLVM-exception), Zstandard/libdeflate deflate code (only if `std.compress` paths link); test-only vectors noted; full license texts in appendix. Generated by `scripts/gen-notices.sh` from `scripts/third-party.toml` + `package.lock`; `--check` fails CI when stale; diff Blood's notices on every toolchain bump |
| `TRADEMARK.md` | Apache-2.0 §6 grants no trademark rights; permitted nominative uses; permission required for product/company/domain/logo use; fork naming (rename modified forks, keep notices); compatibility claims limited to `docs/COMPATIBILITY.md`; no AWS/Cloudflare/R2/Anomaly/S3 logos; Blood is used only to refer to the Blood language |
| `SECURITY.md` | Local-dev/CI-only scope; loopback default; no production use; unaudited Blood `std.crypto`/TLS (`pkg/http` + `pkg/tls` are "early pre-alpha and UNAUDITED", `std.crypto` unaudited) `[R01, R04 §5.3]`; untrusted S3 input handling in scope; private reports via GitHub Security Advisories; supported versions |
| `CONTRIBUTING.md`, `CODE_OF_CONDUCT.md`, PR template | DCO 1.1 + sign-off flow, AI/provenance, adapted-code rules, testing expectations, security routing; Contributor Covenant (version to confirm) |
| SPDX headers | Project files: `SPDX-License-Identifier: Apache-2.0` + `SPDX-FileCopyrightText: 2026 BloodFS contributors` (already present in every `.blood` file in `[REPO]`). Vendored Blood files, if any: keep `MIT` + `© 2026 Anomaly` + provenance header under `vendor/blood/` |
| `scripts/license-allowlist.toml`, `license.yml` | Allowlist (`Apache-2.0`, `MIT`, `BSD-2/3-Clause`, `ISC`, `Unicode-3.0`, `Zlib`, `BSL-1.0`, `CC0-1.0`, `0BSD`, `HPND-sell-variant`, `LicenseRef-FDLIBM`, `Apache-2.0 WITH LLVM-exception`; deny GPL/AGPL/SSPL/BUSL/FSL/Elastic/Commons-Clause/UNLICENSED/unknown); FFI guard (currently empty allowlist); SPDX check; notices freshness |

**Release provenance** `[R04 §6.6]`: SBOM (CycloneDX + SPDX JSON) per artifact and image; GitHub OIDC provenance attestations; keyless Cosign signatures for images and `SHA256SUMS.txt`; source archives including license/notice files; OCI labels `org.opencontainers.image.{title,description,version,revision,created,source,url,documentation,licenses="Apache-2.0",vendor}` plus additive `dev.bloodfs.{blood.version,compatibility-line,data-format.min,data-format.max,contract.schema,target,channel}`; `LICENSE`, `NOTICE`, `THIRD-PARTY-NOTICES.md`, `UNICODE-LICENSE.txt` copied into `/licenses/` in images; `docs/VERIFY.md` with verification steps. Release checklist in `[R04 §6.9]` (notices check, SBOM, signatures, labels, toolchain-bump notice diff).

**Brand and name risk** `[R04 §5.1–5.2]`. Blood is MIT-licensed code (© 2026 Anomaly); MIT covers copyright in code, **not** names. Upstream has no trademark policy, no CLA, no CONTRIBUTING, and does not accept outside PRs. Actions: (1) ask Anomaly in writing (GitHub issue/email) for explicit blessing to use "BloodFS" and save the reply under `docs/legal/`; (2) always pair the name with the descriptor "S3/R2-compatible object-storage emulator for the Blood language" and a non-affiliation line in README/NOTICE; (3) never use Anomaly, Blood, AWS, or Cloudflare logos; (4) keep the product name in one brand constant so a respectful rename is mechanical if asked (code license unaffected); (5) trademark clearance with counsel before public launch. *S3-compatible* / *R2-compatible* are used only as adjectives describing API compatibility with the subset in `docs/COMPATIBILITY.md`; never claim certification, partnership, or endorsement; rephrase AWS/Cloudflare docs, do not copy prose.

**Clean-room discipline** (`docs/CLEAN-ROOM.md`): implement only from AWS S3 API documentation, Cloudflare R2's documented compatibility pages, and public protocol captures; record sources with dates/URLs; never read or copy server-side code from MinIO (AGPL), Garage (AGPL), Ceph RGW, LocalStack, S3Mock, Moto, gofakes3, s3rver, or any other implementation without license review; client SDKs used for conformance testing are dev/test dependencies only and their code is never copied into BloodFS `[R04 §5.2]`. **Security posture**: local-dev/CI only; loopback bind by default (`127.0.0.1`; image sets `0.0.0.0` but compose publishes loopback); startup warning on non-loopback; no TLS listener in 0.x (front with a mature proxy if ever needed, unsupported); no telemetry; never claim "secure", "hardened", or "production-ready"; SigV4 and checksum handling inherit `std.crypto`'s unaudited status; pinning/tracking Blood releases is part of security maintenance. Keep the FFI guard at zero: avoid `pkg/quic`, `pkg/http/h3` (OpenSSL + ngtcp2), `pkg/ui`, `pkg/tui` unless explicitly approved.

---

## J. Roadmap and current implementation status

### J.0 How the plan is executed (orchestrator + subagents)

The orchestrator owns scope, this plan, the public contract, and merge order, and keeps `06-build-decisions.md` as the shared implementation source of truth. Specialist subagents own disjoint workstreams and do not edit each other's files: research (done), core/wire, store, platform, app/S3 API, CLI/commands, UI (0.2), contract tests (`tests/contract/`), benchmark harness (`benchmarks/`), documentation (`README`, `UPGRADING`, `VERSIONING`, `COMPATIBILITY`, `SKILL.md`), license/brand artifacts. Rules: any change to a contract surface needs this plan + `contract/` updated and orchestrator approval; implementation deviations are recorded in `06-build-decisions.md` and reflected here; a workstream's "done" means code + tests + docs for its slice.

### J.1 Milestones 0.1 → 1.0

| Version | Theme | Scope | Definition of Done |
|---|---|---|---|
| **0.1.0** | Core emulator, local first | `core` (wire/domain/profile), `store` (format v1: blobs + `index.json`, memory mode), `platform` adapter, full baseline S3/R2 API (§E.1), SigV4 + presign, checksum/aws-chunked pipeline, profiles, CLI `serve`, `version`, `doctor`, `contract`, `migrate`, `help`, data-dir lock + `format.json` guard + migrate skeleton (exit 3/4/5), Dockerfile + compose (multi-arch, `BLOOD_CPU=generic`, non-root, healthcheck), unit + contract tests, README/LICENSE/NOTICE/TRADEMARK/SECURITY/docs, `SKILL.md` draft | `aws s3 cp` small + 9 MiB multipart succeed against both profiles with zero custom flags on AWS CLI v2.40.3; contract tests pass for the baseline; Docker image runs as non-root with a named volume; exit codes 0–5 verified; Apache-2.0 files and notices present; `blood --frozen check/test` green with the pinned toolchain |
| **0.2.0** | Observable and friendly | `status`, `logs [--follow]`, `healthcheck`, `bloodfs.log/v1` JSON event envelope + event catalog (structured lifecycle events beside the request entries), loopback control channel + `run/state.json`, config file (TOML, optional), `_FILE` secrets, `--ui-port` flag, SSE live-log option, generated `docs/COMPATIBILITY.md` + CI doc-tests for `SKILL.md` | UI disabled ⇒ nothing on 9001 and all features identical; redaction tests green; `status/doctor/version/contract --json` validate against schemas; docs generated and drift-checked |
| **0.3.0** | Scale and format v2 | `pkg/kv` or `pkg/sql`+`sql.sqlite` index behind the `store` boundary; `formatVersion` 2 with backup + staged copy-on-write migration + atomic `format.json` swap + crash-recovery journal; worker-lane offload (`Exchange` + `WorkerHandler`/`WorkerPool`) or sharded servers (`SO_REUSEPORT`); streaming uploads/downloads where `pkg/http` permits; configurable virtual-host suffixes; SSE for the live log; conditional-write atomicity tests; optional profile-listed R2 ops (lifecycle/encryption `[WEB]`) evaluated | Full upgrade matrix v1→v2 including failpoint crash tests and downgrade refusal (exit 3, zero writes); RSS no longer O(index) per write; concurrency benchmark shows non-stalling GETs during fsync-heavy PUTs (or documented reason); contract diff empty |
| **0.4.0** | Agents and evidence | `bloodfs-mcp` (8 tools, `pkg/mcp` + stdio, read-only mode, inline cap), `SKILL.md` polish, scoped ceph/s3-tests matrix in CI, `benchmarks/RESULTS.md` + `docs/COMPARISON.md` published, differential runs, `tui` evaluated (optional), fixture registry populated from every stable release | `tests/contract` + s3-tests subset pass with published pass/fail table; MCP schema tests + stdio framing tests; benchmark reproducible from the repo; agent walkthrough (SKILL-only) completes bucket/object/presign flows |
| **1.0.0** | Contract freeze | Full baseline matrix over both profiles, full compatibility docs, removal mechanism exercised for anything deprecated, data format ≥ 2 stable for ≥ 2 minor lines, fixtures from every prior release replayed by 1.0, support/cadence finalized, name/trademark clearance documented, external security review of BloodFS-owned code (and tracked status of Blood crypto) | `contract/CONTRACT.md` frozen; `contract/releases/1.0.0.json` frozen; contract gate permits only additive changes thereafter; upgrade from every 0.x fixture verified; release checklist signed off |

### J.2 Current implementation status (0.1.0), final

| Member | Present in the repo | State |
|---|---|---|
| Workspace | `workspace.blood` (`toolchain: "0.0.24"`, members `core`, `store`, `platform`, `app`, 3 grants); `package.lock` (html, http, schedule, tls, tls.io, xml at v0.0.24 tag `41b020de…`); `blood-lint.json`; SPDX headers on all project files | In place |
| `core/` (caps: `[]`) | `version.blood` (`BUILD_VERSION "0.1.0"`, `BLOOD_VERSION "0.0.24"`, `DATA_FORMAT_VERSION 1`, `compatibility_line()`); `profile/profile.blood` (s3/r2 policy: regions, limits, presign expiry/errors, unimplemented-header tables); `wire/{uri,dates,crypto,xml,headers,sigv4}.blood` (CRC32/CRC32C via `std.hash`, own CRC64NVME, XML DOM on `pkg/xml` scanner, SigV4 header/presign canonicalization); `domain/{model,errors,validation,conditions,range,etag,listing}.blood`; 8 test files — **29 tests** (SigV4 V1–V4 cross-checked against botocore, CRC64NVME check value `0xAE8B14860A799888` + real AWS CLI trailer vector, XML, listing/pagination, conditions, ranges, dates, URI) | Complete; `blood test` green |
| `store/` | `store.blood`: in-memory `Map`s, `open(root)` (init `format.json`, load `index.json`), atomic `persist`, blob slots `objects/<bucket>/<h2>/<h2>/<sha256(key)>` and `uploads/<bucket>/<uploadId>/part-<N>.part`, bucket CRUD + CORS config, object put/read/delete/list (sorted), multipart create/put_part (replace)/read/drop/list; memory mode (`root == ""`); **3 tests** on `std.sys.MemFs` | Complete for format 1 |
| `platform/` | `src/server.blood`: `Options { max_body 67108864, max_head 16384, max_headers 64, idle_ms 60000, drain_ms 5000 }`; `service Handler`; `BridgeHandler: http.ConnHandler needs { Handler }`; `listen(host, port)`; `serve_service(listener, signals, options)` (signal drain via `http.SignalCycle` + `Reactor.dispatch_handler_service_sockets`); `serve_until_cancelled(listener, options)` (UI task). Only file in the tree that imports `pkg/http` | Complete |
| `app/` (package `bloodfs`, entry `bloodfs.main`) | `config.blood` (defaults + `BLOODFS_*` + flags incl. `--name=value`, `--check`, `HELP_TEXT`); `request.blood` (headers, raw target, percent-decoded key, `<bucket>.localhost` virtual-host, aws-chunked + decoded-length check); `chunked.blood`; `auth.blood` (SigV4 header + presign, clock skew); `response.blood` (raw HTTP/1.1 writer, HEAD/204/304 rules, request ids); `state.blood` (`ServerState`, `LogEntry`, 1,000-entry ring); `util.blood`; `api_common.blood` (header policy, metadata, checksum extract/verify, error XML patch); `api_buckets.blood` (ListBuckets, Create/Head/DeleteBucket, GetBucketLocation, ListObjects v1 + v2); `api_objects.blood` (Put/Get/Head/Delete/DeleteObjects/Copy, Range, partNumber, conditional reads + atomic conditional writes, response overrides); `api_multipart.blood` (Create/UploadPart/ListParts/Complete/Abort/ListMultipartUploads, full-object + composite checksums); `api_cors.blood` (Put/Get/DeleteBucketCors, OPTIONS preflight, `Access-Control-*` on actual requests); `dispatch.blood` (preflight → auth → header policy → route → 501 subresources → CORS); `server.blood` (`S3Handler` layer, logging, request id); `commands.blood` (version, doctor, contract, migrate; `--json` schemas); `ui.blood` + `ui_pages.blood` + `ui_assets.blood` (`UiHandler` layer, SSR shell + embedded CSS/JS, internal JSON API, presign generator, CORS editor, live log polling); `main.blood` (CLI dispatch, too-new guard → exit 3, flock → exit 4, buckets bootstrap, S3 server + forked UI task, graceful shutdown). Tests: `app_tests.blood` (7), `commands_tests.blood` (13), `ui_tests.blood` | Complete for 0.1.0 |
| Contract & tests | `contract/CONTRACT.md`, `contract/changes/README.md`, `schemas/*.schema.json` (version, doctor, contract, log-entry, format-json); `tests/cli/run.sh` (15 black-box CLI checks); `tests/contract/` (runner + 13 groups: invariants, auth, buckets, objects, listing, range/conditionals, copy/delete, multipart, checksums, cors, profiles, sdk, persistence) | In tree; see J.3 for the latest run results |
| Governance, docs, delivery | `README.md`, `LICENSE` (Apache-2.0), `NOTICE`, `THIRD-PARTY-NOTICES.md`, `UNICODE-LICENSE.txt`, `TRADEMARK.md`, `CONTRIBUTING.md` (DCO 1.1), `CODE_OF_CONDUCT.md`, `SECURITY.md`, `CHANGELOG.md`, `ROADMAP.md` (Blood release watch note + upgrade checklist), `PLAN.md`; `docs/{ARCHITECTURE,VERSIONING,UPGRADING,COMPATIBILITY,CLEAN-ROOM,RELEASE}.md` + `docs/research/`; `skills/bloodfs/SKILL.md` + 4 references; `scripts/{gen-notices.sh,check-spdx.sh,license-allowlist.toml}`; `Dockerfile` (Ubuntu 24.04 builder + Blood 0.0.24 + `BLOOD_CPU=generic`, distroless nonroot runtime, ports 9000/9001), `docker-compose.yml`; `.github/workflows/{ci,docker,release,dco,license,contract,upgrade,blood-canary}.yml`; `benchmarks/` (harness + RESULTS + COMPARISON draft + local-s3 profile) | Complete |

### J.3 Verification status and deferred work

Verified on 2026-12-27 with Blood 0.0.24 on macOS arm64 (Apple M1 Pro, 16 GiB, Docker Desktop 29.10.2):

- `blood --frozen check`, `blood lint` (0 findings with the documented allow list in `blood-lint.json`), `blood --frozen test` — **72 unit tests** across `core` (29), `store` (3) and `app` (40: request/chunked/response helpers, 13 CLI-command tests, UI helper tests).
- `tests/cli/run.sh` — **15/15** pass (help, version/doctor/contract/migrate JSON schemas, exit codes 2/3, invalid buckets, port conflicts, too-new data dir, unreadable format).
- `tests/contract/run.sh` (binary mode, `PROFILE=both`) — **227/227 pass, 0 failed, 0 skipped** (~110 s): 114 `s3` + 113 `r2` cases across invariants (no proprietary endpoints on 9000, bare `<Error>` XML, request-id headers, XML namespace), auth (header + presigned, skew, tamper), buckets, objects (binary 1 MiB, special keys, system/user metadata, key/metadata limits, leading-slash/dot-segment fidelity), AWS CLI v2.40.3 paths (`s3 cp` small + 9 MiB multipart + `sync`/`ls`/`rm`, stdin body, default CRC64NVME checksum mode), checksums (CRC32/CRC32C/CRC64NVME/SHA1/SHA256, wrong digest, checksum-mode gating, DeleteObjects checksum requirement), listing (v1/v2, delimiter, pagination, encoding-type=url, fetch-owner, max-keys=0), ranges + date/conditional reads + conditional writes, copy/delete batch, multipart (upload, list, complete, abort, error codes EntityTooSmall/InvalidPart/InvalidPartOrder/NoSuchUpload, composite/full-object checksums), CORS (config, preflight, actual-request headers, delete), profiles (R2 ACL/SSE/object-lock/expected-owner 501s, region aliases, unsupported subresources 501), and disk persistence across restart.
- Docker: `docker build -t bloodfs:dev .` succeeds (linux/arm64 locally; CI builds amd64 + arm64); the container serves `aws s3 cp`/`ls` against `BLOODFS_PROFILE=r2` and the web console on published port 9001 (`GET /api/state` 200), while `/_ui` on the API port stays a 403 S3 path.
- Web console: `_ui` checks in Chrome against a running binary — all four sections, upload/download/delete, create bucket/object, CORS save/errors/delete, presign generation, log pause/resume, keyboard tab navigation, dark/light/system theme, 360 px layout, zero console errors; rendered in the Anomaly/OpenCode design language (Helvetica Neue editorial masthead, hairline grids, numbered `[1]`–`[4]` mono nav, square inverted controls, no border radius).
- Data-directory safety: too-new `format.json` → `serve` exits 3 with zero writes (directory unchanged); second server on the same data dir → exits 4 via flock (`.bloodfs.lock`); `migrate` on too-new → exit 3.
- Benchmark: `benchmarks/run.sh --quick` (Docker vs Docker, `ghcr.io/shyim/local-s3:latest`) — results in `benchmarks/RESULTS.md`, `benchmarks/COMPARISON-DRAFT.md`, `docs/COMPARISON.md` (see J.4).

Deferred to later releases (deliberately not in 0.1.0):

1. `status` / `logs` CLI commands, loopback control channel, structured lifecycle log events, optional TOML config file, `_FILE` secret variants, SSE live log (0.2).
2. Format-version migrations, backup/journal machinery, `--no-migrate` → exit 5 path (first needed when `formatVersion` 2 ships; 0.3).
3. Streaming request bodies / worker-lane offload, HTTP/2 on the serve path, `pkg/kv`/`sql.sqlite` index engine, virtual-host suffixes beyond `.localhost`, resumed index snapshotting (the 8 MiB PUT path currently rewrites `index.json` per mutation) (0.3).
4. `bloodfs-mcp` sidecar, scoped `ceph/s3-tests` matrix in CI, `UploadPartCopy`, profile-listed R2 extras (lifecycle/encryption) (0.4).
5. AWS SigV4 chunk-signature verification (`STREAMING-AWS4-HMAC-SHA256-PAYLOAD`); unsigned `aws-chunked` bodies are decoded and trailers verified, chunk signatures are tolerated only.

---

### J.4 Head-to-head benchmark summary (vs shyim/local-s3, Docker images, quick suite)

Final recorded run: `benchmarks/results/20261227-181329.json` (2026-12-27, Apple M1 Pro, Docker Desktop 29.10.2,
limit `--cpus 2 --memory 1g` per container, identical stdlib-Python SigV4 client; full tables in
`benchmarks/RESULTS.md`, narrative in `docs/COMPARISON.md`).

| Metric | BloodFS `bloodfs:dev` (0.1.0) | local-s3 `latest` (0.2.0) | BloodFS ÷ local-s3 |
|---|---|---|---|
| Image compressed / uncompressed | 9.91 MB / 50.28 MB | 7.56 MB / 25.65 MB | 1.31× / 1.96× |
| Cold start to first signed request (median of 5) | 184.6 ms | 152.9 ms | 1.21× |
| Idle memory (`docker stats` working set) | 1.90 MiB | 5.63 MiB | 0.34× |
| Peak memory under load (working set) | 400.10 MiB | 113.90 MiB | 3.51× |
| Peak CPU under load | 75.8 % | 94.3 % | 0.80× |
| PUT 1 KiB c=1 / 8 / 32 (ops/s) | 163 / 235 / 174 | 257 / 481 / 412 | 0.64× / 0.49× / 0.42× |
| GET 1 KiB c=1 / 8 / 32 (ops/s) | 600 / 1,921 / 2,246 | 446 / 1,580 / 1,860 | 1.34× / 1.22× / 1.21× |
| PUT 8 MiB c=1 / 8 / 32 (MiB/s) | 89.9 / 122.0 / 123.3 | 68.1 / 161.0 / 132.6 | 1.32× / 0.76× / 0.93× |
| GET 8 MiB c=1 / 8 / 32 (MiB/s) | 128.0 / 173.2 / 168.2 | 162.9 / 139.3 / 139.4 | 0.79× / 1.24× / 1.21× |
| Multipart (3 × 5 MiB, sequential) | 60.9 MiB/s | 69.2 MiB/s | 0.88× |
| ListObjectsV2 1,000 keys c=1 / 8 (ops/s) | 265 / 376 | 75 / 187 | 3.55× / 2.01× |
| DELETE 1 KiB c=8 (ops/s) | 260 | 1,104 | 0.24× |
| Feature/correctness checks | **19 / 20** | 17 / 20 | — |

Reading: BloodFS wins reads, listings and idle memory (in-memory sorted index, tiny idle footprint); local-s3
wins tiny PUT/DELETE (BloodFS fsyncs blob + full index rewrite per mutation — snapshotting/compaction is a 0.3
item) and peak RSS under concurrent 8 MiB traffic (BloodFS buffers bodies/responses until streaming/offload
lands in 0.3). BloodFS's only failed check is `/_healthz` on the S3 port, by design (console lives on 9001);
it passes conditional PUT, virtual-host addressing and the R2 profile that local-s3 does not. Both images pass
the core AWS CLI paths, presigned URLs, ranges, multipart and CORS in its own configuration model.

## K. Risks, mitigations, decisions, open questions, references

### K.1 Risks and mitigations

| Risk | Likelihood / impact | Mitigation |
|---|---|---|
| Blood pre-alpha churn (near-daily tags, ~1,000 commits/release, moving `OLDEST_CHECKOUT_PIN`, API renames, new enum variants, cap/grant changes) | High / Medium | Pin one toolchain + `package.lock`; build only from tagged archives (SHA-256); `platform/` adapter boundary + ripple metric; filtered surface diff (incl. `package.blood` caps/deps); `blood-canary` + `upstream-watch`; `.Git { rev }` canary escape hatch; vendoring option; never build from `HEAD` |
| Unaudited `std.crypto` and SigV4/checksum implementation bugs | Medium / High (correctness) | Local-dev/CI-only posture; loopback default; documented compatibility boundary; static AWS SigV4 vectors cross-checked with botocore; CRC64NVME cross-checked against captured AWS CLI trailer; constant-time compare; fuzz corpus; SECURITY.md; contract tests with real clients |
| Buffered bodies (`max_body` 64 MiB × in-flight uploads) → memory spikes / OOM in CI containers | Medium / High | Document memory model; 64 MiB default cap; 413 before body arrives; recommend `--max-body-bytes` tuning for constrained CI; streaming + worker lane in 0.3; benchmark RSS under load |
| Single-threaded reactor: blocking FS/fsync stalls other connections; slow fsync hosts degrade tail latency | High in 0.1 / Medium | Accepted and documented in 0.1; 0.3 worker lane (`Exchange`+`WorkerPool`) or shards (`SO_REUSEPORT`); benchmarks report latency under concurrency honestly; index engine swap reduces per-write cost |
| Traps kill the whole process (exit 101), skipping `defer`/drain | Medium / High | Trap-free wire rules; checked APIs only; adversarial unit tests + fuzz corpus in CI; Docker `restart: unless-stopped` as a safety net; contract invariant "no 101 on fuzz corpus" |
| Claim drift ("100% S3 parity", "production-ready", undocumented behavior) | Medium / Medium | Generated `docs/COMPATIBILITY.md` from test/contract data; no hand-edited claims; operation table + 501 list in the contract; README non-goals; benchmark claims only from harness output; release checklist reviews docs |
| Competitor maturity (`shyim/local-s3` and others have more features and users today) | High / Medium | Do not claim superiority; differentiate on dual `s3`/`r2` profiles, zero proprietary endpoints on 9000, upgrade promise, single binary/memory mode, agent-native docs; measure via benchmark harness; publish honest comparison |
| Name/brand risk ("Blood" is Anomaly's language brand; AWS/Cloudflare marks) | Low–Medium / Medium | Written blessing request to Anomaly; descriptor + non-affiliation disclaimers; no logos; nominative compatibility statements only; brand strings centralized for rename; counsel clearance before launch |
| Scope creep (UI, MCP, streaming, versioning, more S3 ops) | High / Medium | Explicit non-goals; milestone gates; additive-only later; contract change requires orchestrator + CODEOWNERS; 0.x is for implementation maturity, not contract expansion |
| R2 facts drift (Cloudflare changes compatibility, checksums, limits) | Medium / Medium | `[WEB]` snapshot dated 2026-12-27 in research notes; re-verify before each R2-profile release; profile policy tables in `core/profile` + generated docs; R2 deltas (NFC, checksum matrix, conditional copy) tracked as parity items |
| Data loss/corruption on crash (blob vs index ordering, index.json rewrite, future migrations) | Low–Medium / High | Blob-durable-before-index-commit invariant; atomic `Fs.write`; hash-the-dir tests for refusal paths; backup + journal + `format.json` commit point for v2; failpoint crash tests; fixtures from every release |
| Supply chain (toolchain archive, base image, GitHub Actions) | Low / High | SHA-256-pinned toolchain in `ci/blood-toolchain.json`; digest-pinned base images; actions pinned by SHA; `--frozen` package fetch; SBOM, provenance attestations, keyless signing; `package.lock` blake3 tree hashes |
| AI-generated contributions with incompatible provenance | Medium / Medium | DCO 1.1 human sign-off; provenance disclosure in PR template; deny-list; allowlist/notices CI; maintainer right to reject/revert; clean-room log |
| 0.1 index (`index.json` full rewrite per mutation + in-memory maps) slows at scale | Medium / Medium | Documented as internal/0.1 limitation; 0.3 replaces with kv/sqlite index and `formatVersion` 2; benchmarks show the limit honestly |

### K.2 Decisions log

| # | Decision | Rationale |
|---|---|---|
| D1 | Apache-2.0 for everything, single license, no open-core | Patent grant, NOTICE, trademark carve-out, corporate allowlist, MIT-upstream compatible `[R04]` |
| D2 | DCO 1.1, no CLA, human-accountable AI provenance | Apache-2.0 §5 inbound = outbound; low contribution friction; provenance safety `[R04 §5.4]` |
| D3 | Product name "BloodFS" with descriptor + non-affiliation disclaimer; ask Anomaly for blessing; centralized brand strings | Honest nominative use; rename is mechanical if asked `[R04 §5.1]` |
| D4 | S3 data plane on the raw `pkg/http` `ConnHandler` seam behind `platform.Handler` service | Router normalizes/rejects S3-valid paths; raw seam preserves keys and buffers bodies under our limits `[R01 §1.2–1.3]` |
| D5 | Profiles `s3`/`r2` are policy tables in `core/profile`, not forks | One wire API, testable deltas, compiler-enforced purity `[R05 §2.1]` |
| D6 | 0.1 storage: in-memory maps + atomic `index.json` + hashed plain payload files; kv/sqlite index deferred to 0.3 with `formatVersion` 2 | Simple, crash-safe ordering, fast to ship; the index is internal and swappable `[R06]` |
| D7 | `format.json` is the sole commit point; payload bytes are raw files named by `sha256(key)` | Enables index migrations, arbitrary S3 keys on case-insensitive filesystems, inspectability `[R05 §2.6]` |
| D8 | Zero proprietary endpoints on port 9000; optional UI on 9001 only | Client compatibility and trust; UI never required for any operation `[R05 §2.8]` |
| D9 | Contract-stable 0.x: zero breaking contract changes; first removals at 1.0.0 | The differentiator; SemVer 0.x freedom applies only to internals `[R05 §3.1]` |
| D10 | Independent version axes: product SemVer, compatibility line, `formatVersion`, JSON schema `v1`, Blood version as build metadata | Prevents Blood cadence from leaking into user-visible versioning `[R05 §1.1]` |
| D11 | Image tags `X.Y.Z`, `X.Y`, `latest`, `X.Y.Z-rc.N`, `nightly`, `blood-<ver>`; no `0`/`stable`; OCI labels authoritative | Clear immutability and ordering semantics `[R05 §3.3]` |
| D12 | Auto-migrate on by default with mandatory backup, forward-only, exit codes 3/4/5, zero writes on refusal | Crash-safe upgrades with no user action `[R05 §4.1]` |
| D13 | UI is SSR HTML (`pkg/html`), polling/SSE; no `ui.web` Wasm | Cheap, no JS toolchain, a11y-friendly, internal and replaceable `[R01 §8.4]` |
| D14 | `bloodfs-mcp` is an MCP server over stdio calling only public S3 via `pkg/http` client (`allow_http` + `allow_private_ips`) | `pkg/mcp` has no client; same binary works against BloodFS, S3, R2; never touches data dir `[R01 §8.5]` |
| D15 | Single credential pair; SigV2 rejected; presigned POST out of scope | Local-dev scope; avoids IAM surface |
| D16 | Release binaries built with `BLOOD_CPU=generic`; glibc Docker base pinned by digest; static musl evaluated later | Runs on pre-AVX2 CI runners; compiler cannot run on musl; program stack is FFI-free so musl stays possible `[R02 §B–C]` |
| D17 | Pin Blood toolchain in `workspace.blood`, commit `package.lock`, build only from tagged release archives with SHA-256 | Version strings do not identify commits; `.Blood` deps track compiler tags `[R02 §E.1]` |
| D18 | Gate Blood upgrades on a filtered API-surface diff + ripple metric + contract/fixtures, not raw `api-diff.txt` | Raw diff is noisy (553/711 removals `ui.*`); compile + contract tests are ground truth `[R02 §D.3]` |
| D19 | CRC64NVME implemented in `core/wire`; aws-chunked decode + trailer checksums + checksum-mode headers in 0.1 | Otherwise AWS CLI 2.40.3 uploads/downloads fail `[R03 §0, §2]` |
| D20 | No TLS/HTTP/2/HTTP/3 listener in 0.x; HTTP/1.1 plaintext only | `pkg/http` high-level server is HTTP/1.1; crypto/TLS unaudited; S3 SDKs default to HTTP/1.1 `[R01 §8.6]` |
| D21 | Benchmark vs `shyim/local-s3` as Docker images; outputs `benchmarks/RESULTS.md` + `docs/COMPARISON.md`; no numbers before the harness runs | Evidence over claims `[R06]` |
| D22 | Bounded 1000-entry log ring + mandatory secret redaction; `bloodfs.log/v1` envelope frozen in 0.2 | Live log UI/CLI with flat RAM and safe logs `[R05 §2.7]` |
| D23 | Copyright holder text "Copyright 2026 BloodFS contributors" (placeholder pending Q6) | Matches current SPDX headers and DCO model `[R06, REPO]` |
| D24 | Contract-change authority: CODEOWNERS on `contract/**`, `schemas/**`, `profiles/**`; `contract/changes/` record required for any non-empty diff | Makes "nothing breaks" enforceable, not aspirational `[R05 §4.5]` |

### K.3 Open questions for the user

| # | Question | Recommended default |
|---|---|---|
| Q1 | GitHub owner/namespace for the repo, `ghcr.io/<owner>/bloodfs`, OCI `vendor` — personal `lohitcode` (current per `[R06]`) or a dedicated org? | Keep `lohitcode` until launch; a dedicated org is easier to hand over and matches "BloodFS contributors" |
| Q2 | Name/trademark: proceed with "BloodFS" and request written comfort from Anomaly before public launch? | Yes; keep descriptor + disclaimers + centralized brand strings; lawyer clearance before launch |
| Q3 | Default credentials: fixed documented dev defaults (`bloodfs` / `bloodfs-dev-secret`), or generated/required secrets? | Fixed dev defaults for zero-config quickstart, with loud startup/`doctor` warnings on non-loopback and default-credential use; `_FILE` variants in 0.2 |
| Q4 | UI technology and default: SSR HTML + polling/SSE; should `BLOODFS_UI` default to `on` in 0.2 (as `[R05]` assumed) or stay opt-in? | SSR HTML; default `on` in the image/compose (loopback-published) and explicit `off`/`--no-ui` to disable; 0.1 stays off |
| Q5 | MCP packaging: ship `bloodfs-mcp` in the main image + alias image `ghcr.io/<owner>/bloodfs-mcp`, or a separate artifact only? | Same image (second entrypoint) + thin alias image; stdio only in 0.x; 0.4 |
| Q6 | Copyright holder for `NOTICE`/SPDX: "BloodFS contributors" (current), an individual, or a legal entity? | Decide before first public release; "BloodFS contributors" is safe until then |
| Q7 | Support window: latest + previous compatibility line for ≥ 6 months — confirm? | Yes; two lines, 6 months, critical patches ≤ 1 week |
| Q8 | Static musl binary release for Linux in addition to glibc Docker image? | Defer to 0.3+; evaluate after the FFI-free stack is confirmed by SBOM (keep `pkg/quic`/`pkg/ui` out) |
| Q9 | R2 checksum-type matrix and NFC normalization in 0.1 or 0.2? | Ship 0.1 S3 semantics; complete R2 matrix + NFC as 0.2 parity items, documented in `COMPATIBILITY.md` meanwhile |

### K.4 References

**Local research reports** (all under `/private/var/folders/43/mj2609mn39dc5021kn6s1hbh0000gn/T/opencode/bloodfs-research/`):
- `00-orchestrator-web-notes.md` — R2 docs verified via Browse/Chrome 2026-12-27 (S3 API compatibility, conditional operations, limits, presigned URLs, CORS, unicode interoperability).
- `01-blood-capabilities.md` — Blood v0.0.24 audit (HTTP seams, XML, crypto, Fs, MemFs, kv/sqlite, supporting packages, language traps).
- `02-blood-toolchain-upgrade.md` — pinning, release artifacts, cadence, `api-diff.txt` anatomy, upgrade runbook, CI matrix, musl/Docker feasibility.
- `03-s3-r2-protocol.md` — operation inventory, modern SDK behavior (AWS CLI 2.40.3 captures), SigV4, error model, edge cases, pitfalls, s3-tests mapping.
- `04-license-strategy.md` — Apache-2.0 recommendation, dependency/link audit, brand risk, artifacts, SBOM/provenance.
- `05-product-contract-ux.md` — contract surfaces, versioning, upgrade mechanics, release gate, architecture boundaries, agent UX.
- `06-build-decisions.md` — as-implemented decisions for this repo (source of truth for docs/tests/harness subagents).
- `_guides.txt`, `_scripts/` (`capture_server.py`, `sigv4_vectors.py`, `cap/*.jsonl`), `scratch/` — Blood guide dumps, local captures, experimental workspaces.

**Repository files consulted** (`/Users/lohit/Desktop/BloodFS`): `workspace.blood`, `package.lock`, `.gitignore`, `core/package.blood`, `core/version.blood`, `core/profile/profile.blood`, `core/wire/*.blood`, `core/domain/*.blood` (incl. tests), `store/package.blood`, `store/store.blood`, `store/store_tests.blood`, `platform/package.blood`, `platform/src/server.blood`, `app/package.blood`, `app/main.blood`, `app/src/*.blood`. Draft plan: `/Users/lohit/.gemini/antigravity/brain/50ccb1c4-318b-415c-86cb-304c26ad382f/bloodfs-plan.md`.

**External URLs — web-verified 2026-12-27** (via `00-orchestrator-web-notes.md`):
- `https://developers.cloudflare.com/r2/api/s3/api/` (last updated Nov 10, 2026)
- `https://developers.cloudflare.com/r2/api/s3/conditional-operations/`
- `https://developers.cloudflare.com/r2/platform/limits/` (dateModified 2026-12-15)
- `https://developers.cloudflare.com/r2/api/s3/presigned-urls/`
- `https://developers.cloudflare.com/r2/buckets/cors/`
- `https://developers.cloudflare.com/r2/reference/unicode-interoperability/` (2026-04-21)

**External URLs — UNVERIFIED in this cycle** (verify before citing publicly):
- AWS S3 docs: `https://docs.aws.amazon.com/AmazonS3/latest/API/ErrorResponses.html`, `.../API/API_GetObject.html`, `.../API/API_CopyObject.html`, `.../API/API_DeleteBucket.html`, `.../userguide/conditional-requests.html`, `.../userguide/checking-object-integrity.html`, `.../userguide/qfacts.html`, `.../userguide/UsingMetadata.html`, `.../userguide/ManageCorsUsing.html`, `.../userguide/bucketnamingrules.html`, `.../API/sig-v4-header-based-auth.html`, `.../API/sigv4-query-string-auth.html`, `.../API/sigv4-streaming.html`, `.../API/sigv4-streaming-trailers.html`
- `https://github.com/aws/aws-sig-v4-test-suite`
- `https://github.com/ceph/s3-tests` and `.../blob/master/s3tests.conf.SAMPLE`
- `https://github.com/anomalyco/blood` (Blood, MIT, © 2026 Anomaly) and `https://blood-lang.org`
- `https://developers.cloudflare.com/r2/api/s3/extensions/`, `https://developers.cloudflare.com/r2/how-r2-works/`
- Competitor repositories/licenses: `shyim/local-s3`, `adobe/S3Mock`, `johannesboyne/gofakes3`, `jamhall/s3rver`, `getmoto/moto`, `minio/minio`, `rustfs/rustfs`, Garage, SeaweedFS
- Tooling named in `[R04 §6.6]`: Syft, Cosign, `actions/attest-build-provenance`, `reuse lint`; DCO 1.1 canonical text at `https://developercertificate.org`; Contributor Covenant version; AWS/Cloudflare trademark guidelines; export-control notes (informational, confirm with counsel).

---

*End of plan. Changes to contract surfaces (§E, §F) require orchestrator approval and a `contract/changes/` record; implementation facts are updated in `06-build-decisions.md` first.*
