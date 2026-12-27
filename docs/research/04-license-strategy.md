# 04 — License Strategy for BloodFS

**Status:** Research report / recommendation for approval
**Date:** 2026-12-27
**Author:** Research subagent (license strategy workstream)
**Evidence basis:** Local-only inspection of `/Users/lohit/Documents/blood` at commit `5e11782fa` (`v0.0.23-1560-g5e11782fa`, committed 2026-12-26). No network access was used.
**Nature of this document:** General guidance and business/engineering analysis, **not legal advice**. No attorney-client relationship. Final legal questions (trademark clearance, name permission, export classification, contribution policy wording, disclaimers) should be confirmed by qualified counsel in the project's jurisdiction.

---

## 0. Bottom line up front

1. **Adopt Apache License 2.0 for everything** — source, `std`/`pkg`-style libraries, docs, `SKILL.md`, examples, Dockerfiles, CI scripts, web UI, MCP sidecar. One license, one SPDX identifier (`Apache-2.0`), no open-core for v1.
2. **Do not dual-license MIT/Apache-2.0.** Dual licensing is a Rust-ecosystem convention that here would let a licensee take under MIT terms and drop the patent grant, NOTICE propagation, and trademark carve-out — the exact protections that justify moving off MIT. It also adds a second license file and an interpretation boundary for no material adoption gain for a local-dev/CI tool.
3. **Ship a NOTICE, a THIRD-PARTY-NOTICES.md, and a TRADEMARK.md** (brand policy) even though Apache-2.0 only requires NOTICE. The Blood upstream tree uses `THIRD-PARTY-NOTICES.md` + `UNICODE-LICENSE.txt` in every release archive; mirror that pattern.
4. **Use DCO 1.1 (`Signed-off-by`), no CLA**, with an explicit AI-assistance/provenance policy. Apache-2.0 §5 is already inbound = outbound; the DCO is a certification, not a license, and is enough.
5. **Name risk is the highest legal/brand risk, not code licensing.** The local Blood repo has **no trademark policy**, **no CLA**, **no CONTRIBUTING**, **no SPDX headers**, and its README and PR template say **"We're not taking outside pull requests"**. Ask Anomaly in writing (issue or email) for explicit blessing to use the "Blood" name in "BloodFS", keep a clear descriptor ("an S3/R2-compatible object-storage emulator for the Blood language"), and include a non-affiliation disclaimer. Be prepared to rename the brand if asked; the code license is unaffected.
6. **A binary built only from `pkg/http`, `pkg/xml`, `pkg/html`, `pkg/log`, `pkg/config`, `pkg/kv`, `pkg/bsqlite`, `std.crypto`, `std.sys` is pure Blood** — no OpenSSL, no zlib, no SQLite, no LLVM at runtime. It links only the platform C library and `libm` (plus `libdl`/`libpthread` on GNU/Linux as-needed). Obligations therefore come almost entirely from Blood's embedded third-party notices (Unicode License V3 data in `std`, possibly FDLIBM math and Żmij/Dragonbox float formatting, deflate code if used), not from native libraries.
7. **Avoid `pkg/http/h3`** (pulls `pkg/quic` → `ngtcp2` + OpenSSL via `ffi`/`c_sources`) unless HTTP/3 is a hard requirement; if used, it adds native libraries and notice obligations.
8. **No `license` field exists in `package.blood`** and unknown fields are rejected by the compiler. License metadata belongs in `LICENSE`, `NOTICE`, README, SPDX headers, OCI image labels, SBOMs, and Windows `windows: Windows { company, copyright }` metadata.
9. **Security posture must be loud:** Blood upstream marks its crypto/TLS "early pre-alpha, unaudited, do not use in production." BloodFS should restrict itself to local-dev/CI, bind loopback by default, and state no-warranty/security-scope in `SECURITY.md` and README.
10. **Keep everything open.** A local emulator's value is adoption and trust; AGPL/BSL/FSL would break the "open source" claim (BUSL/FSL are not OSI-approved), trigger corporate license-policy blocks, and buy little protection because a local CLI is not a network service.

---

## 1. What the Blood upstream tree actually says (local evidence)

I inspected `/Users/lohit/Documents/blood` at commit `5e11782fa` (2026-12-26). Findings:

| Item | Finding | Evidence |
|---|---|---|
| License | MIT, "Copyright (c) 2026 Anomaly" | `LICENSE` |
| `NOTICE` file | **None** at repo root | `find` for `NOTICE*` returned nothing |
| SPDX headers | **None anywhere** in the repo | `grep -rIl "SPDX-License-Identifier"` returned no files |
| Third-party notices | `THIRD-PARTY-NOTICES.md` (26 KB), `UNICODE-LICENSE.txt` (1,995 B); release archives carry `LICENSE`, `THIRD-PARTY-NOTICES.md`, `UNICODE-LICENSE.txt` | `THIRD-PARTY-NOTICES.md`; `tools/release-tarball-lib.sh:169-190`; `docs/releasing.md` §Before you change an archive; `.github/release/build.sh:22` |
| `CONTRIBUTING` | **None** | `find -iname '*contribut*'` returned nothing |
| CLA / DCO / sign-off | **None** | No CLA/DCO config or docs; git history has no sign-off requirement found |
| Outside contributions | **Not accepted**: "We're not taking outside pull requests" (README) and PR template line 1 repeats it. Issues are welcome. | `README.md:240`; `.github/PULL_REQUEST_TEMPLATE.md:1` |
| Security policy | Early pre-alpha; crypto and TLS **unaudited**; "Do not use them in production"; private reports via GitHub Security Advisories; `std.crypto`, `pkg/tls`, `pkg/tls/io`, `pkg/http/tls`, `pkg/bls`, `pkg/jwt`, `pkg/kzg`, `pkg/merkle`, `pkg/secp256k1` listed as unaudited | `.github/SECURITY.md` |
| Code of conduct | Literally "don't suck" | `CODE_OF_CONDUCT.md` |
| Trademark policy | **None** in repo. No mention of trademark/brand policy in docs, README, or site. Marks seen: "Blood", "Anomaly", `anomalyco/blood`, website `blood-lang.org`, `anoma.ly` release host | grep for "trademark" across repo found only font OFL texts and unrelated substrings |
| Project website / org | `https://blood-lang.org`, GitHub org `anomalyco` | `README.md` header; `git remote -v` |
| Apps licensing | No per-app `LICENSE` or headers anywhere under `apps/`, `examples/`, `pkg/`, `std/`; everything is covered by the root MIT license | `find apps -iname '*license*'` = none; no SPDX headers |
| Release docs | Release archives include `LICENSE`, README, `THIRD-PARTY-NOTICES.md`, `UNICODE-LICENSE.txt`; AUR `license=('MIT')`; Homebrew `license "MIT"`; tools publish `SHA256SUMS.txt`; publishing jobs use short-lived OIDC tokens and verify digests | `docs/releasing.md`; `.github/release/stage-aur.sh:48`; `.github/release/stage-homebrew.sh:56`; `.github/release/build.sh:22` |
| Release tooling accepts dual license | `rt_notices()` accepts either a single `LICENSE` or `LICENSE-APACHE` + `LICENSE-MIT` (concatenated). The current repo uses only `LICENSE` (MIT); the dual branch is dormant/untested by the current tree | `tools/release-tarball-lib.sh:182-186`; `tools/release-readme-test.sh:434-465` |
| Manifest metadata | `Package { .. }` allowed fields are **closed**: `name, trust, version, src, entry, caps, test_caps, ffi, windows, batches, unloaded, deps, test_deps, grants, toolchain`. **No `license` field.** Unknown fields are refused. `windows: Windows { icon, product, description, company, copyright }` exists. `blood new` does not generate a LICENSE or README license section. | `compiler/drive_core/workspace/manifest/parse.blood:1049`; `docs/guide/packages.md:34`; `compiler/drive/cli/new.blood` |
| Compiler / LLVM | The Blood compiler is a self-hosted Blood program; it uses in-process `libLLVM`/`LLVM-C` if present or falls back to `clang`, and links via `clang`/`lld`. LLVM/Clang are **build-time** tools; a produced Blood executable does not link or embed LLVM. | `compiler/codegen/sanitizer.blood:9,72`; `compiler/emit/libllvm/*`; `compiler/drive_core/link_policy.blood:1700-1730` |

**Implication:** BloodFS is a separate project, so it must supply its own `CONTRIBUTING.md`, DCO policy, SPDX headers, NOTICE, and brand policy — Blood upstream has none of these to copy, and upstream's "no outside PRs" means BloodFS cannot assume it can upstream patches via PR. Upstreaming should go through issues, or BloodFS should pin/vendor Blood sources under MIT terms.

---

## 2. What actually gets linked into a BloodFS binary

### 2.1 Link baseline of any `blood build` output

From `compiler/drive_core/link_policy.blood:1710-1725`:

- Every native executable links the platform C runtime implicitly.
- Linux/Android: `-lm`; GNU/Linux additionally `-ldl` and `-lpthread` wrapped in `-Wl,--as-needed` for glibc < 2.34 compatibility (folded into libc on modern glibc). Comment: "Scope as-needed to our implicit base libraries."
- macOS: `-lm` (system libm); frameworks such as libSystem are implicit.
- Windows: system import libraries (per `compiler/drive_core/toolchain/win_lld.blood`, e.g. `/DEFAULTLIB:oldnames` etc.); no bundled C runtime beyond what the toolchain links (UNVERIFIED which exact CRT flavor for MSVC targets).
- Release builds strip symbol tables on executables (`-Wl,-s` / `-Wl,-x`) per `link_policy.blood` comments.
- No `LLVM`, `clang`, or compiler runtime is linked into user binaries. `compiler/llvm/runtime/*` contains only `.blood` files (no `.c`/`.S`), and there are no C runtime sources under `compiler/` or `std/`.

From `docs/releasing.md`: "The archive doesn't run on musl systems such as Alpine. Programs you build link against your own machine's C library." So a BloodFS binary distributed from a glibc build host depends on glibc; container images built `FROM scratch` with a static target would need a musl/static build path (not verified locally), and `FROM alpine`/`debian`/`distroless` brings base-image license obligations (glibc LGPL-2.1; musl MIT; Alpine base includes BusyBox GPL-2.0 — UNVERIFIED specifics, verify at container-build time).

### 2.2 Package-by-package audit of the planned BloodFS dependency set

| Package | Implementation | `ffi` / native code | Notes |
|---|---|---|---|
| `pkg/http` | Pure Blood. HTTP/1.1, HTTP/2, HPACK, routing, forms, cookies, SSE, WebSocket. TLS 1.3 via `pkg/tls` + `pkg/tls/io`. | None | Deps: `html`, `schedule`, `tls`, `tls.io`. `package.blood` warning: crypto/TLS early pre-alpha, unaudited; WebSocket handshakes use `std.crypto` even without TLS. **No OpenSSL.** (`pkg/http/package.blood:1-13`) |
| `pkg/http/h3` (optional, **not** in core `http`) | Pure Blood HTTP/3 + QPACK; transport via `pkg/quic`. | **Yes**: depends on `quic` with `allow_ffi: true`; `pkg/quic` compiles `quic_shim.c` and links `ngtcp2`, `ngtcp2_crypto_ossl`, `ssl`, `crypto` (OpenSSL). | Avoid unless HTTP/3 is required; if included, add OpenSSL + ngtcp2 notices and a native-dependency review. (`pkg/http/h3/package.blood`; `pkg/http/h3/README.md:38`; `pkg/quic/package.blood`) |
| `pkg/tls` | Pure Blood, sans-I/O TLS 1.3 + X.509; "over `std` alone." Declares `caps: [.Fs]` only for `TrustStore.system()`. | None | Unaudited per package docs and `SECURITY.md`. |
| `pkg/tls/io` | Pure Blood non-blocking handshakes/streams over `std` networking. | None | Depends on `tls`. |
| `pkg/html` | Pure Blood. | None | `caps: []`, "no FFI, no C." |
| `pkg/xml` | Pure Blood XML 1.0 scanner. | None | "no FFI and no external entity load." |
| `pkg/log` | Pure Blood; `std`-only. | None | `pkg/log/otlp` uses `std.compress` (see compress note below). |
| `pkg/config` | Pure Blood `.env` + TOML; depends on `pkg/toml`. | None | `toml`: "no capabilities, no C and no FFI." |
| `pkg/kv` | Pure Blood `B2SST01` SSTables, Bloom filters, block cache, MVCC. | None | "No C, no FFI, no unsafe." Uses `std.compress` (SST block compression → deflate/zstd-derived code; see below). |
| `pkg/bsqlite` | Pure Blood SQLite 3 reader/transaction engine/WAL writer. | None in the core package | `pkg/bsqlite/package.blood` has no `ffi`. C/ABI layers are separate: `pkg/bsqlite/cabi` (`ffi: Ffi { symbols: ["bsqlite_*"] }`, an exported C ABI *of* pure Blood code, doesn't link libsqlite), `pkg/bsqlite/compat/` (C11 `libsqlite3` shim, built separately), `pkg/bsqlite/oracle/` (test oracle uses SQLite `libsqlite3.a` only for tests, per `oracle/bench_acid_README.md`: "The engine has no C or FFI"). **No libsqlite linked** into a normal app. |
| `pkg/schedule` | Pure Blood retry/backoff utilities. | None | Dep of `http`. |
| `std.crypto` | Pure Blood (no `ffi` in `std/crypto`). | None | Unaudited per `SECURITY.md`; Argon2 outside constant-time checks. |
| `std.sys` | Blood declarations over libc/Win32 syscalls via the compiler's extern services; runtime code is Blood (`compiler/llvm/runtime/*.blood`). | Baseline libc only | Nothing beyond the link baseline in §2.1. |
| `std` generally | Unicode data (`std/unicode.blood`, `std/url/idna/data.blood`), numeric formatting (`std/text/f32/f64.blood`), math (`std/math/special.blood`), compression (`std/compress/*`) | None | These carry the embedded third-party attributions listed in `THIRD-PARTY-NOTICES.md`. |

**Other Blood packages that do use `ffi` and should be treated as opt-in native dependencies:** `pkg/quic` (OpenSSL + ngtcp2), `pkg/bls`, `pkg/kzg`, `pkg/secp256k1` (native `libblst`/`libsecp256k1`), `pkg/ui` (Wayland/X11/wgpu, macOS Metal/AppKit, Windows D3D12 via `.c`/`.m`), `pkg/pty`, `pkg/terminal`, `pkg/watch`, `pkg/walk`, `pkg/diff`, `pkg/grammar`, `pkg/jni`, `pkg/objc`, `pkg/tui` (per grep of `package.blood` files). BloodFS should enforce a CI guard: no new `ffi:` block or `allow_ffi: true` in its dependency graph without license review.

### 2.3 Third-party obligations that travel with Blood's `std`/`pkg` code

From `THIRD-PARTY-NOTICES.md` headings and entries:

| Component | License | Where in Blood | Relevant to a BloodFS binary? |
|---|---|---|---|
| Unicode character data / IDNA tables | Unicode License V3 | `std/unicode.blood`, `std/url/idna/data.blood`, `pkg/regex/` | **Yes** (Unicode data is in `std`; `UNICODE-LICENSE.txt` must ship) |
| FDLIBM `erf`/`erfc`/`expm1` coefficients | Sun permissive notice (`LicenseRef-FDLIBM`) | `std/math/special.blood`, `std/math/exp.blood` | Likely if math functions linked; keep notice |
| Żmij float formatting | MIT | `std/text/f32.blood`, `std/text/f64.blood` | Likely if float formatting is linked; keep notice |
| Dragonbox | Apache-2.0 WITH LLVM-exception or BSL-1.0 | `std/text/f32.blood`, `std/text/f64.blood` | Same |
| Zstandard deflate planner | BSD (selected from dual) | `std/compress/deflate/encode/dp.blood`, `dispatch.blood` | If `std.compress.deflate` is used (e.g., HTTP decompression, KV compression) |
| libdeflate | MIT | `std/compress/deflate/encode/mid.blood` | Same |
| Brotli RFC 7932 static dictionary | MIT | `pkg/brotli/brotli.blood` | Only if `pkg/brotli` used |
| musl / libdeflate-derived bits | MIT | various `std` | Keep notice |
| Project Wycheproof vectors | Apache-2.0 | `pkg/tls/*_tests.blood`, `std/crypto/*_tests.blood` | **Test files only** — not in shipped binary, but source repo/tarball should keep notices if tests are distributed |
| notcurses octant table | Apache-2.0 | `pkg/terminal/subcell.blood` | Not used unless `pkg/terminal` |
| Ghostty tables | MIT | `pkg/vt`, `pkg/ui`, `pkg/terminal` | Not used unless those packages |
| image-rs, tree-sitter-javascript, jsdiff, OpenCode, OpenTUI, 1BRC, Zoekt, wayland-protocols, wlr-protocols, FDLIBM | MIT / Apache-2.0 / BSD-3 / HPND | benches, tests, `pkg/image`, `pkg/diff`, `pkg/tree_sitter`, `pkg/ui/linux/third_party` | Only if those packages are compiled in; otherwise repo-only attribution |

**Consequence:** a BloodFS built from the planned packages has a small, fully permissive obligation set: Unicode V3 + a handful of MIT/BSD/Apache-2.0-style notices inherited via Blood's `std` (and `pkg/kv`/`pkg/http` compression paths). There is no GPL/AGPL/SSPL/OpenSSL dependency in that path. `THIRD-PARTY-NOTICES.md` in BloodFS can start from Blood's file (trimmed to what is actually compiled) plus Blood's own MIT license for the `std`/`pkg` code.

---

## 3. License options analysis

### 3.1 Comparison matrix

Ratings are relative to BloodFS's context (local-dev/CI S3/R2 emulator, single binary + container images, optional web UI, `SKILL.md`, MCP sidecar; MIT-licensed Blood upstream; open source; no revenue model yet).

| Option | Corporate adoption / legal friction | Patent grant & retaliation | Trademark treatment | MIT-upstream compatibility | Embedding/linking into other products | Copyleft implications | Simplicity | Fit for infra/S3 tooling |
|---|---|---|---|---|---|---|---|---|
| **MIT** | Very low friction; universally allowlisted | **None express** (at most implied license, unreliable) | Silent; no grant, no carve-out | Identical (same license as Blood) | Maximum; can be taken closed-source | None | Highest (1 file, 1 paragraph) | Common for small libs/tools; Blood itself; but single-vendor relicensing risk |
| **Apache-2.0** | Very low friction; universally allowlisted; legal teams know it | **Explicit** patent grant (§3) + retaliation termination | Explicit: no trademark rights granted (§6); NOTICE and changed-file notices required | Compatible: MIT code can be included in an Apache-2.0 work with MIT notice preserved; not GPLv2-only compatible | Maximum (permissive; patent peace helps corporate embedders) | None | High (full license text + NOTICE + SPDX) | **Standard for infra**: Kubernetes, etcd, Caddy, CoreDNS, Prometheus, LocalStack, RustFS, SeaweedFS, S3Mock, Moto, S3Proxy (many UNVERIFIED, see §3.2) |
| **MIT OR Apache-2.0 (dual)** | Very low; familiar from Rust | Patent grant only if licensee chooses Apache-2.0; **licensee may elect MIT and drop it** | Same: optional | Compatible; matches Rust ecosystem convention | Maximum; also GPLv2-only compatible via MIT option | None | Medium (two license files, election ambiguity, notices tooling) | Used by Rust ecosystem (Rust, tokio, serde) for GPLv2 compatibility/patent peace; less common for Go/Blood infra |
| **BSD-3-Clause** | Very low; Go ecosystem | None express | Explicit non-endorsement clause (good), no name license | Compatible | Maximum | None | High | Go standard library, gofakes3, Valkey; older, less patent-aware than Apache-2.0 |
| **MPL-2.0** | Moderate friction; allowlisted at most large companies but flagged for weak copyleft | Yes (§§ explicit patent grant/retaliation, GPLv2 secondary-license compatibility) | No trademark grant | Compatible (file-level); can combine with MIT and Apache-2.0 | Weaker: modified MPL files must stay MPL and publish source; larger works can be proprietary | **File-level copyleft** — hard boundary per file; awkward for a single-binary product with vendored Blood files | Medium | OpenTofu, Firefox; rarely the norm for S3 emulators |
| **AGPL-3.0** (incl. open-core/dual) | **High friction**: many corporate policies ban AGPL outright; common in MinIO/Garage | Yes | No trademark grant | Compatible with MIT/Apache-2.0 code as part of a combined AGPL work (not with GPLv2-only) | Blocked for most proprietary embedders | **Strong network copyleft**: offering the modified service over a network triggers source disclosure | Low for adopters | MinIO, Garage (memory, UNVERIFIED); protects hosted-service moat, but BloodFS is a local tool — weak fit and large adoption tax |
| **BUSL-1.1 / FSL** (source-available) | **Very high friction**: not OSI "open source"; many companies ban BUSL/FSL entirely; package repos may reject | Drafted in | Drafted in | **Not MIT-compatible in spirit**; "open source" claim must be dropped | Restricted use (non-production for BUSL until change date; FSL restricts competing use) | Time-delayed/use-case restrictions | Medium | HashiCorp Terraform/Vault, Sentry, MariaDB MaxScale, CockroachDB (memory, UNVERIFIED); suitable only for a commercial company monetizing a hosted product |
| **Unlicense / 0BSD** | Very low friction in practice, but some corporate policies ban public-domain dedications/Unlicense; 0BSD is allowlisted | **None** | None | Compatible | Maximum | None | Highest | Almost never used by infrastructure projects; no patent/trademark/notice protection; bad fit for a brand you want to protect |

### 3.2 Comparable projects (memory-only; UNVERIFIED offline)

I could not verify these online. They are from model memory and should be spot-checked before being cited externally.

| Project | License (memory, UNVERIFIED) | Takeaway |
|---|---|---|
| MinIO (server) | AGPL-3.0 (earlier releases Apache-2.0); `minio-go` SDK Apache-2.0 | Strong copyleft protects a commercial vendor; corporate users still adopt it, so AGPL is not fatal, but it narrows legal approval |
| RustFS | Apache-2.0 | Newer MinIO alternative chose permissive Apache-2.0 for adoption |
| Garage (Deuxfleurs) | AGPL-3.0 | Self-hosted community project, copyleft chosen on principle |
| SeaweedFS | Apache-2.0 | Permissive S3-compatible store |
| LocalStack (community) | Apache-2.0 core; paid Pro features under separate proprietary terms | Open-core boundary for a local AWS emulator; core stays permissive |
| Moto (`getmoto/moto`) | Apache-2.0 | Permissive local AWS mock; huge corporate test usage |
| Adobe S3Mock | Apache-2.0 | Permissive S3 mock (Java) |
| `johannesboyne/gofakes3` | BSD-3-Clause | Permissive Go S3 fake |
| `jamhall/s3rver` | MIT | Permissive Node S3 server |
| `gaul/s3proxy` | Apache-2.0 | Permissive S3 proxy |
| Versity S3 Gateway (`versitygw`) | Apache-2.0 | Permissive S3 gateway |
| Zenko CloudServer (Scality) | Apache-2.0 | Permissive S3 server |
| `jubos/fake-s3` | MIT | Older Ruby fake |
| Ceph RADOS Gateway | Ceph is mostly LGPL-2.1 with some GPL-2.0 parts | Infrastructure storage often accepts LGPL; RGW licensing is mixed |
| "local-s3" | Identity/license not verifiable offline | UNVERIFIED; do not cite without checking |
| Rust language / crates | MIT OR Apache-2.0 | Source of the dual-license convention |
| Go language | BSD-3-Clause | Explains Go ecosystem's BSD norm |
| Kubernetes, etcd, Caddy, Prometheus, CoreDNS, OpenTofu | Apache-2.0 (OpenTofu: MPL-2.0) | Modern cloud-native infrastructure norm is Apache-2.0 |
| Terraform, Vault (since 2023) | BUSL-1.1 | Illustrates backlash and forks (OpenTofu, OpenBao) when permissive projects switch to BUSL |
| Redis (2024) → Valkey | Redis: AGPL-3.0 (after RSALv2/SSPLv1); Valkey: BSD-3-Clause | License changes on a permissive project trigger forks and community distrust |
| Elasticsearch → OpenSearch | Elastic: AGPL-3.0 + Elastic-2.0 + SSPL; OpenSearch: Apache-2.0 | Same lesson |
| MongoDB → FerretDB | MongoDB: SSPLv1; FerretDB: Apache-2.0 | Same lesson |

**Pattern:** S3 emulators are split between Apache-2.0/BSD/MIT for adoption (Moto, S3Mock, SeaweedFS, LocalStack core, RustFS, gofakes3, s3rver) and AGPL-3.0 for a commercial vendor protecting a service moat (MinIO, Garage). The local-dev/CI testing niche leans strongly permissive, and among permissive licenses **Apache-2.0 is the majority choice** for infrastructure. Nearly every model destined for broad corporate CI use is Apache-2.0 or MIT/BSD; none of the popular local S3 fakes use BUSL/FSL.

### 3.3 Specific option notes

- **MIT.** Simplest and aligns exactly with Blood upstream. But: no express patent grant (object storage has patent activity around multipart, erasure coding, dedup, tiering, metadata indexing; contributors' patents would not be licensed to users); no NOTICE machinery (attribution depends on preserving the license text in every copy); silent on trademarks; no patent-retaliation defense. A company can take an MIT project closed-source (allowed under all permissive licenses, but MIT gives downstream users the fewest assurances). For a project whose brand and contributor base are new, MIT gives the least protection for only a marginal simplicity gain over Apache-2.0.
- **Apache-2.0.** Explicit patent grant (§3), patent-retaliation termination, mandatory NOTICE propagation (§4(d)), modified-file notices (§4(b)), inbound = outbound contribution license (§5, unless explicitly stated otherwise — compatible with DCO), trademark carve-out (§6), warranty disclaimer (§7), limitation of liability. One thing to know: Apache-2.0 is **not compatible with GPLv2-only** (GPLv3, LGPLv3, MPL-2.0, and all permissive licenses are fine). For a local-dev S3 emulator, GPLv2-only embedders are a negligible population. Corporate legal review is about as frictionless as it gets because Apache-2.0 is a pre-approved license at nearly every company.
- **MIT OR Apache-2.0.** The Rust convention exists mainly because (a) Rust's own standard library was dual-licensed, (b) it keeps GPLv2-only compatibility via the MIT option, and (c) Rust tooling (`cargo-about`, `cargo-deny`) expects `LICENSE-MIT`/`LICENSE-APACHE`. Costs: the recipient may select MIT and thereby avoid the Apache-2.0 patent grant, NOTICE obligations, and trademark carve-out; the project must maintain two license files and decide which applies to docs/scripts; `license = "MIT OR Apache-2.0"` in package metadata is ambiguous for SBOM consumers who want a single identifier; and "which license am I receiving this under?" is a recurring question from legal reviewers. If patent peace and NOTICE are worth having (I think they are here), they should not be optional. **Pick Apache-2.0 alone.**
- **BSD-3-Clause.** Fine, no patent grant; non-endorsement clause is good for brand but Apache-2.0 §6 is clearer. No reason to prefer over Apache-2.0 here.
- **MPL-2.0.** File-level copyleft: any modified MPL file must remain MPL and source must be made available; combined work can be proprietary. This creates friction for downstreams embedding/modifying BloodFS and complicates vendoring Blood's MIT files (those would stay MIT while your files are MPL, requiring per-file tracking). Patent grant and GPLv2 compatibility are nice-to-haves, but it is not the norm in the S3-emulator niche. Not recommended.
- **AGPL-3.0 (open-core / dual).** The MinIO model (AGPL core + commercial license) works for a company selling a storage product; for a local-dev tool it has little leverage: a CLI running on a laptop is not offering a network service to third parties, so §13 rarely triggers for users, while corporate legal teams (which are BloodFS's users) often have bright-line bans on AGPL. Dual licensing also usually requires a CLA (copyright consolidation) so the vendor can sell commercial licenses — an extra contribution barrier. Not recommended unless the business plan is explicitly "sell commercial license exceptions to enterprises," which conflicts with the local-dev/CI positioning.
- **BUSL-1.1 / FSL.** Source-available, not open source by OSI's definition; the project's own positioning as "open source" would be false unless carefully hedged. Many companies block these licenses outright, Docker Hub/GitHub packaging may flag them, and Linux distro/package maintainers reject them. Only makes sense for a venture-backed vendor with a hosted product. Not recommended.
- **Unlicense / 0BSD.** Maximum permissiveness with no patent grant, no attribution (0BSD), no trademark protection; some corporate policies reject public-domain dedications. Bad fit for something you intend to brand and steward.

### 3.4 Ecosystem norms for infrastructure / S3 tooling

- Cloud-native infrastructure (Kubernetes, etcd, CNCF projects, Caddy, Prometheus, LocalStack, Moto, S3Mock, RustFS, SeaweedFS) is dominated by **Apache-2.0**.
- Go tooling often uses **BSD-3-Clause** or **MIT**; Rust tooling uses **MIT OR Apache-2.0**; modern storage vendors protecting a service use **AGPL-3.0**; relicensing to **BUSL/SSPL** is the pattern that creates forks and community distrust.
- BloodFS is a Blood project (MIT upstream) aiming at CI/local-dev usage in companies that are not necessarily Blood shops. **Apache-2.0 is the strongest "default yes" license for that buyer**: permissive, patent-aware, notice-aware, trademark-safe, and one of the two licenses (with MIT) that essentially never requires an exception from a legal team.

---

## 4. Recommendation and rationale

### 4.1 Primary recommendation: Apache-2.0, single license, everything in the repo

**Adopt Apache License 2.0 for the whole repository** — implementation, libraries, web UI, MCP sidecar, `SKILL.md`, docs, examples, Dockerfiles, container build scripts, CI workflows, tests, and artwork/logo files unless a separate brand policy says otherwise. Include the standard `LICENSE`, a `NOTICE`, a generated `THIRD-PARTY-NOTICES.md`, and a `TRADEMARK.md` brand policy (brand policy is not a license; it clarifies that Apache-2.0 §6 gives no trademark rights).

**Why Apache-2.0 over MIT OR Apache-2.0:**

1. **Non-optional protections.** The patent grant, retaliation clause, NOTICE propagation, and trademark carve-out should apply to every user, not only those who happen to select Apache-2.0 at the fork in a dual-license tree. Under dual licensing, a licensee can simply elect MIT and the patent grant never attaches.
2. **One license, one identifier, one rule.** `Apache-2.0` in SPDX headers, `org.opencontainers.image.licenses=Apache-2.0`, SBOM `licenseConcluded`, and README; inbound = outbound via Apache-2.0 §5 + DCO. No "which file is under which license?" questions from reviewers or tooling.
3. **Corporate familiarity.** Apache-2.0 is the default license for cloud-native infrastructure and is on every major allowlist; its patent and contribution terms pre-answer the questions legal teams usually ask (patents? contributions? trademarks? notices?). MIT is also frictionless, but it leaves those questions open or unanswered.
4. **Compatibility is not a blocker.** MIT (Blood) code can be included in and distributed with an Apache-2.0 work provided the MIT copyright and permission notices are preserved in NOTICE/THIRD-PARTY-NOTICES. Apache-2.0's GPLv2-only incompatibility is irrelevant for this product category.
5. **Stronger against copying into proprietary/closed products?** Apache-2.0 does not prevent that (it is permissive), but it preserves attribution through NOTICE and grants a patent license from contributors — the standard balance for infrastructure tooling. If the goal were to prevent closed-source forks, AGPL or MPL would be the candidates, but that trade-off is not worth the adoption cost here (see §4.3).

**Why not just MIT:**

- Upstream compatibility is a benefit only in the narrow sense that Blood itself is MIT; BloodFS is a different project and can choose Apache-2.0 while using Blood. Keeping MIT would forfeit the express patent grant, patent retaliation, mandatory NOTICE, modified-file marking, and explicit trademark carve-out — meaningful for a storage system with a brand to protect.
- If absolute minimalism were the only goal, MIT would be acceptable; but the user's stated inclination to Apache-2.0 is well-founded and I recommend it.

### 4.2 Should anything be licensed differently?

| Part | Recommendation | Rationale |
|---|---|---|
| Source code (`.blood`, scripts, build/CI) | Apache-2.0 | Default |
| Docs (`docs/**/*.md`, `README.md`) | **Apache-2.0** (recommended) | One license keeps inbound = outbound simple; docs contain code samples and `SKILL.md` is read by agents and shipped with the binary; CC-BY-4.0 has no patent grant and creates a licensing boundary |
| `SKILL.md` | Apache-2.0 | It ships with the product and is meant to be copied/embedded into agents; Apache-2.0 is safe for that, gives a patent grant, and avoids a separate CC-BY attribution format |
| Examples / fixtures | Apache-2.0 | Code |
| Dockerfile, CI scripts, Compose files | Apache-2.0 | Code/config; no reason to split |
| Brand assets (name, logo) | Not licensed for trademark use; `TRADEMARK.md` explains permitted referential uses | Apache-2.0 §6 already withholds trademark rights; the policy sets expectations |
| Vendored Blood `std`/`pkg` files | **Keep MIT headers** (`SPDX-License-Identifier: MIT`, `SPDX-FileCopyrightText: 2026 Anomaly`) and document in NOTICE/THIRD-PARTY-NOTICES | Don't relicense upstream files; MIT permits inclusion in the Apache-2.0 combined work with notices preserved |
| If the team insists on CC-BY-4.0 for prose | Restrict to `docs/**/*.md` and `README.md`; keep `SKILL.md`, code blocks, examples under Apache-2.0; state the boundary in README/CONTRIBUTING (docs contributions inbound under CC-BY-4.0) | Adds complexity; acceptable only if docs are marketed separately |

**Recommendation:** one license, Apache-2.0, everything. If a docs-specific license is politically desired later, CC-BY-4.0 for `docs/**/*.md` only is the least-bad split — but not for v1.

### 4.3 Open-core boundary

**Keep everything open under Apache-2.0 for v1. No open-core, no CLA, no dual commercial license.**

- A local-dev/CI emulator's moat is adoption, trust, and the brand; nothing in a paid tier is needed to sustain it at this stage.
- Open-core with AGPL or BUSL would contradict the "open source" framing, scare off corporate legal reviewers, and add CLA administration for zero current revenue.
- If a commercial model emerges later, keep the core Apache-2.0 and sell **separate services** (hosted CI dashboards, team policy packs, support/SLA, managed cloud emulator endpoints) or separately-licensed optional plugins — without relicensing the core. History (Terraform/Vault/Redis/Elastic) shows relicensing a permissive core is the single most reliable way to lose community trust and spawn forks.

---

## 5. Project-specific legal and brand risks, with mitigations

### 5.1 "Blood" name and "BloodFS" mark

**Facts from local tree:** Blood is MIT-licensed code © 2026 Anomaly; there is **no trademark policy, no brand guidelines, no registered-mark notice** in the repo (`README.md`, `site/`, docs searched). MIT's license covers copyright in code, **not** names or logos; §6-equivalent carve-out does not exist in MIT because MIT says nothing about trademarks, which means no permission to use "Blood" as a mark is granted by the license. Use of "Blood" in a project name for software targeting the Blood language is **descriptive/nominative** in intent, and "Blood" is a common English word with many third-party uses in unrelated classes — but whether Anomaly has registered or claimed rights, and whether "BloodFS" would be confusingly similar in the relevant software classes, is a legal question I cannot verify offline.

**Assessment (general guidance):** risk is low-to-moderate for an open-source, non-commercial companion tool that truthfully describes itself as "for the Blood language" with a clear disclaimer, and higher if BloodFS is promoted as an official Anomaly product, uses Anomaly's logos or wordmarks as a brand, or becomes commercial.

**Mitigations:**

1. **Ask Anomaly for written permission/blessing early.** Open a GitHub issue or email the maintainers: state what BloodFS is, that it is MIT/Apache-2.0 open source, ask whether they are comfortable with "BloodFS" and a "for the Blood language" descriptor, and whether they want a specific disclaimer (and whether they'd welcome a link from Blood's docs/site). Save the reply in `docs/legal/name-permission.md` (or similar). The README says issues are welcome even though PRs are not.
2. **Name + descriptor strategy:** primary name "BloodFS", always followed by a descriptive tagline: "BloodFS — an S3/R2-compatible object-storage emulator for the Blood language." Include in README footer and `NOTICE`: "BloodFS is an independent project. It is not affiliated with, endorsed by, or sponsored by Anomaly. 'Blood' refers to the Blood programming language (https://blood-lang.org), © Anomaly, used under its MIT license."
3. **No Anomaly/Blood logos.** Use the Blood wordmark in plain text only to refer to the language; do not use Anomaly's `docs/assets/blood.svg` logo or site assets in BloodFS branding, README hero images, or container images (UNVERIFIED whether the logo is covered by a separate license; safest is not to use it; ask if desired).
4. **Adjective use.** Use "Blood" as a descriptor of language compatibility, not as the product's own mark; do not register domains/social handles that imitate Anomaly or Blood's official properties (e.g., avoid `blood-lang.*`, `anomalyco-*`, or names likely to be mistaken for official).
5. **Clearance before launch (counsel):** run USPTO (and EUIPO/UKIPO if distributing in EU/UK) searches for "Blood" in Nice classes 9 (software) and 42 (SaaS/software services) to see Anomaly or third parties' filings; check domain/handle availability; counsel can advise on registrability of "BloodFS" itself (likely weak as a mark due to descriptive/ornamental components, which is acceptable for an open-source project).
6. **Fallback plan.** Keep the product name in one config/brand constant (`NOTICE`, README, `--version` string, image labels) so a respectful rename (e.g., to a non-Blood name with a "for Blood" descriptor) is a mechanical change if Anomaly objects. Code license unaffected.

### 5.2 S3/R2 API compatibility and AWS/Cloudflare marks

**Facts / assumptions:** BloodFS is a clean-room reimplementation of the publicly documented S3 API and the Cloudflare R2 S3-compatible API surface. I saw no evidence of AWS or Cloudflare code in the Blood tree (only a Cloudflare release-token helper script, `.github/release/cloudflare-token.sh`, which is upstream release infrastructure and irrelevant to BloodFS).

**Assessment (general guidance):** copyright does not protect functional APIs/protocols; independent reimplementation from public documentation is the standard, accepted approach (as with the many S3-compatible servers listed in §3.2). Trademark risk comes from *how the marks are used*, not from implementing the protocol: "S3" and "Amazon S3" are Amazon trademarks; "Cloudflare" and "R2" are Cloudflare trademarks; AWS has published trademark guidelines and has objected to names that incorporate "AWS/S3" in product names or imply certification (UNVERIFIED specifics; do not rely on memory for wording). The safe path is **nominative fair use** for compatibility statements plus clear disclaimers.

**Mitigations:**

1. **Clean-room discipline:** implement only from AWS S3 API documentation (and Cloudflare R2's documented S3-compatibility differences). Do not read or copy server-side code from MinIO (AGPL), Garage (AGPL), Ceph RGW (LGPL/mixed), LocalStack, S3Mock, Moto, gofakes3, s3rver, or any other implementation without a license review. Client SDKs for conformance testing are fine as dev/test dependencies (AWS SDKs are Apache-2.0 — UNVERIFIED; boto3/AWS CLI are Apache-2.0/other permissive), but do not copy SDK code into BloodFS. Record the documentation sources you used in `docs/clean-room.md` (dates/URLs) and note that implementers did not consult third-party server source.
2. **Naming and claims:** never put "S3", "AWS", "R2", "Cloudflare", or "MinIO" in the product name, logo, domain, or binary name. Use "S3-compatible" / "R2-compatible" as adjectives in descriptive text ("works with S3-compatible clients and tools"; "R2-compatible API surface for the subset documented in `docs/compat.md`"). Avoid "S3-certified", "official", "partner", "AWS-verified", "powered by AWS", "drop-in replacement for S3" without qualification, and any implication of endorsement.
3. **No third-party logos:** do not include AWS, Amazon, Cloudflare, R2, or S3 logos or brand icons in the README, web UI, or container images. Use plain text names. A plain-text compatibility statement like "Implements the AWS S3 API subset listed in docs/compat.md" is the norm.
4. **Disclaimer block (README, NOTICE, `--version` or `--help` footer):**
   > Amazon, AWS, Amazon S3, and S3 are trademarks of Amazon.com, Inc. or its affiliates. Cloudflare and R2 are trademarks of Cloudflare, Inc. BloodFS is an independent project and is not affiliated with, endorsed by, or sponsored by Amazon or Cloudflare. "S3-compatible" and "R2-compatible" describe API compatibility only.
5. **Web UI and MCP sidecar:** same rules; generic icons, no vendor logos, no "AWS Console" lookalike branding that could imply official status.
6. **Docs:** don't copy AWS docs text or tables verbatim into BloodFS docs; rephrase and link instead (AWS documentation is copyrighted; the API descriptions needed to implement are facts, but wholesale copying of prose is unnecessary risk).
7. **Trademark usage policy page** (link in README) is optional for v1; `TRADEMARK.md` can carry the disclaimers and permitted reference uses. If BloodFS ever offers hosted/managed services or a paid product, re-check compliance with AWS's and Cloudflare's trademark and acceptable-use guidelines via counsel.

### 5.3 Unaudited `std.crypto` / TLS (and Blood's pre-alpha status)

**Facts:** Blood upstream says: "Blood is early pre-alpha... The cryptography and TLS are unaudited. Do not use them in production" (`.github/SECURITY.md`); `pkg/http` repeats this; `pkg/tls` says "EARLY PRE-ALPHA and UNAUDITED. Do not use in production. APIs will change." `std.crypto` has known gaps documented (Arm64 constant-time test gaps, `--dev` builds lack constant-time tests, Argon2 outside checks). `std.crypto`, BLAKE3, `pkg/bls`, `pkg/jwt`, `pkg/kzg`, `pkg/merkle`, `pkg/secp256k1`, `pkg/tls`, `pkg/tls/io`, `pkg/http/tls` are listed as unaudited. BloodFS built on `pkg/http` + `pkg/tls` inherits those properties, and its own SigV4 (HMAC-SHA256) and presigned URL handling would rest on `std.crypto` (pure Blood).

**Mitigations:**

1. **Product scope in README, `SECURITY.md`, `--help`, and container labels/annotations:** "BloodFS is a local development and CI tool. Do not expose it to untrusted networks or run it in production. TLS support is experimental and built on unaudited cryptography; terminate TLS with a mature proxy (Caddy/nginx/HAProxy) if you need it." Add a startup warning when binding to a non-loopback address (e.g., "WARNING: listening on 0.0.0.0; BloodFS is for local development only").
2. **Safe defaults:** bind `127.0.0.1` (and `::1`) by default; require an explicit `--host 0.0.0.0` (or config) to listen externally; default credentials generated per run or documented dummy keys (S3 requires access/secret key; default to a random secret or explicit `BLOODFS_ACCESS_KEY`/`BLOODFS_SECRET_KEY`, but never real credentials); non-root in container; read-only root filesystem supported; no telemetry.
3. **No warranty, limitation of liability:** Apache-2.0 §7-8 already provides this; reinforce in README ("provided as-is, no warranty; not for production") and `SECURITY.md`. Do not claim "secure", "hardened", "production-ready", or "audited".
4. **Vulnerability handling:** private reports via GitHub Security Advisories; define scope (local-only threat model: handling malicious S3 requests/clients is in scope because developers point test suites at BloodFS; exposed-network deployments are out of scope but still accepted if they break the local model); credit reporters; disclose after fix; no bug bounty initially.
5. **Pin the Blood toolchain version** in `workspace.blood` (`toolchain: "X.Y.Z"`), track Blood release notes for security fixes, and document that BloodFS inherits Blood's security status; include a "Dependencies / security status" section pointing at Blood's `SECURITY.md`.
6. **Crypto export note (informational; UNVERIFIED specifics):** BloodFS includes encryption/hashing (SigV4 HMAC, optional TLS via pure-Blood `std.crypto`/`pkg/tls`). Open-source publicly available cryptographic software is generally treated as not subject to U.S. EAR "export" controls for standard publicly available releases (and the BIS/ENC notification is not required for publicly available open source), with exceptions for embargoed/sanctioned destinations; EU dual-use rules similarly exempt "generally available" software. Add a short `NOTICE` line: "This product includes cryptographic functionality implemented in the Blood language. It is publicly available open-source software; classification is informational only." Confirm with counsel before shipping binaries in restricted markets or to embargoed parties.

### 5.4 LLM / agent contributions and provenance

**Context:** Blood's own repo is largely agent-developed (`AGENTS.md`, `skills/blood/SKILL.md`, OpenCode contributions noted in `THIRD-PARTY-NOTICES.md`). BloodFS will likely receive AI-assisted and agent-authored contributions. Risks: (a) contributors submitting code copied from incompatible sources (AGPL MinIO/Garage, BUSL, SSPL, proprietary, or leaked sources); (b) AI outputs reproducing memorized copyleft code; (c) copyright ownership of purely AI-generated material is uncertain (U.S. Copyright Office requires human authorship — general knowledge, UNVERIFIED specifics/current guidance); (d) patent/attribution gaps for ported code.

**Mitigations:**

1. **DCO 1.1 with human accountability:** every commit must carry `Signed-off-by: Real Name <email>` from a human who certifies the Developer Certificate of Origin: they have the right to submit the contribution under Apache-2.0 and it is their own work or properly licensed. If an agent authored the code, the human operator signs and takes responsibility. Add an explicit line to `CONTRIBUTING.md`: "AI-assisted contributions are welcome, but a human contributor must review, understand, and sign off on every line; do not paste code from sources whose license is incompatible with Apache-2.0."
2. **Provenance declaration in PR template:** "Did you use an AI assistant? Which tools/models? Was any code adapted from another project (name + license + URL)?" optional but encouraged; adapted code must go into `THIRD-PARTY-NOTICES.md` with source, license, and files.
3. **Deny-list in CONTRIBUTING:** no code from GPL, AGPL, LGPL (unless isolated and approved), SSPL, BUSL, FSL, Elastic-2.0, Commons Clause, proprietary/unlicensed sources, or code of unknown provenance; no code from AWS/Cloudflare SDK internals; no Anomaly Blood files relicensed under Apache-2.0 (keep MIT headers when vendoring).
4. **CI checks:** DCO workflow (check `Signed-off-by` matches commit author on every commit in the PR); optional duplicate/license-header scanner; human reviewer checklist for external-adapted code; maintain `THIRD-PARTY-NOTICES.md` updated in the same PR when code is adapted.
5. **Maintainer right to reject or revert** provenance-uncertain contributions; document that in CONTRIBUTING.

### 5.5 Upstream Blood is MIT: retaining notices in derivative works

- MIT requires the copyright and permission notice to be included in "all copies or substantial portions of the Software." BloodFS compiles Blood's `std`/`pkg` code into its binary and may vendor patches; therefore:
  - Include **Blood's MIT license text and "Copyright (c) 2026 Anomaly"** in `NOTICE` and `THIRD-PARTY-NOTICES.md`, and in release archives and container images (`/licenses/`).
  - If any Blood source files are copied/vendored into the BloodFS repo (for pinned std patches), keep their original MIT license and copyright; add a provenance header (`// Vendored from anomalyco/blood@<sha> <path>; MIT; Copyright (c) 2026 Anomaly`) and keep them clearly segregated (e.g., `vendor/blood/`). Do not relicense those files as Apache-2.0. The combined work can be distributed under Apache-2.0 with the MIT parts remaining MIT and noticed.
  - Blood's `THIRD-PARTY-NOTICES.md` and `UNICODE-LICENSE.txt` cover components folded into Blood's std (Unicode V3, FDLIBM, Żmij, Dragonbox, Zstandard, libdeflate, etc.). Reproduce the entries that correspond to code actually shipped in the BloodFS binary (start from the full file; trim with the generator script and review). Do not remove the Unicode license: `std/unicode.blood` and IDNA data are compiled into effectively every Blood binary.
  - If BloodFS fixes bugs in Blood code, upstream them via a GitHub issue/patch (Blood does not accept outside PRs, per README). Keep patches small and documented.
- Note: a compiled Blood binary statically embeds Blood std/pkg functions (whole-program codegen); that is "copies or substantial portions" in the copyright sense even though no source files are copied at runtime → notices still required.

---

## 6. Concrete artifacts and strategy to implement

### 6.1 File-by-file artifact list

| Path | Required? | Content / notes |
|---|---|---|
| `LICENSE` | **Yes** | Full unmodified Apache License 2.0 text. No copyright line needed here (Apache-2.0 doesn't use one); optional appendix boilerplate may be filled with "Copyright 2026 <BloodFS copyright holder>" |
| `NOTICE` | **Yes (strongly recommended)** | Short. Outline in §6.2. Must be propagated by redistributors under §4(d) |
| `THIRD-PARTY-NOTICES.md` | **Yes** | Generated + curated; content outline in §6.3. Mirror Blood's format (component heading, files, copyright, license, source URL, full license texts in appendix) |
| `UNICODE-LICENSE.txt` (or copy inside THIRD-PARTY) | **Yes** (via Blood std) | Copy from Blood; Unicode License V3 text |
| `TRADEMARK.md` / `BRAND.md` | **Yes** | Short brand/trademark policy: name, permitted uses, no logo license, fork naming expectations, compatibility-claim rules, AWS/Cloudflare/Anomaly disclaimers. Draft outline in §6.4 |
| `CONTRIBUTING.md` | **Yes** | How to contribute, DCO 1.1 full text + `git commit -s` instructions, inbound = outbound under Apache-2.0 §5, AI-assistance/provenance policy, adapted-code rules, review/testing expectations, code of conduct reference, security-report routing |
| `SECURITY.md` | **Yes** | Local-dev/CI-only scope, loopback default, no production use, unaudited Blood crypto/TLS warning inherited, untrusted-input threat model (malicious S3 requests/clients are in scope), private reporting via GitHub Advisories, supported versions (latest 0.x), disclosure process |
| `README.md` License section | **Yes** | "Apache-2.0. See LICENSE, NOTICE, THIRD-PARTY-NOTICES.md." Disclaimers (Anomaly, Amazon/AWS/S3, Cloudflare/R2). Link to TRADEMARK.md and SECURITY.md. "Local dev/CI only; not for production." |
| `.github/PULL_REQUEST_TEMPLATE.md` | **Yes** | DCO checkbox ("I sign off under DCO 1.1; commits have Signed-off-by"), AI-assistance/provenance question, tests run, "no copied code from incompatible licenses" checkbox |
| `.github/workflows/dco.yml` | **Yes** | Check every commit in a PR has `Signed-off-by: ...` matching its author (use a DCO GitHub Action or a ~20-line script) |
| `.github/workflows/license.yml` | **Yes** | (a) allowlist check over vendored code + UI/sidecar deps + SBOM; (b) `ffi`/`allow_ffi` guard on the dependency graph; (c) SPDX header presence on project-owned source files (REUSE or simple script); (d) third-party notices freshness (`scripts/gen-notices.sh --check`) |
| `scripts/license-allowlist.toml` (or `.txt`) | **Yes** | Allowed SPDX IDs: `Apache-2.0`, `MIT`, `BSD-2-Clause`, `BSD-3-Clause`, `ISC`, `Unicode-3.0`, `Zlib`, `BSL-1.0`, `CC0-1.0`, `0BSD`, `HPND-sell-variant`, `LicenseRef-FDLIBM`, `Apache-2.0 WITH LLVM-exception`, `MPL-2.0` (optional, strong-copyleft flag), `CC-BY-4.0` (docs only if used). Deny: `GPL-*`, `AGPL-*`, `LGPL-*` (flag), `SSPL-1.0`, `BUSL-1.1`, `FSL-*`, `Elastic-2.0`, `Commons-Clause`, `UNLICENSED`, unknown |
| `scripts/gen-notices.sh` | **Yes** | Deterministic generator: reads `package.lock` + `vendor/` + UI/sidecar lockfiles; emits `THIRD-PARTY-NOTICES.md` sections and CycloneDX/SPDX SBOM fragment; `--check` mode fails if out of date |
| `docs/compat.md` + `docs/clean-room.md` | Recommended | Documented S3/R2 API subset (drives compatibility claims) and clean-room sources record |
| `docs/licenses.md` or `/licenses/` in images | Recommended | Copies of LICENSE, NOTICE, THIRD-PARTY-NOTICES.md, UNICODE-LICENSE.txt in image |
| `REUSE.toml` / `.reuse/dep5` | Optional | If adopting full REUSE compliance; otherwise SPDX headers + script |
| `.github/workflows/release.yml` updates | **Yes** | SBOM + attestations + signing + image labels (see §6.6-6.7) |
| `Dockerfile` | **Yes** | OCI labels, non-root user, loopback default, `/licenses/` copy, pinned base image digest |
| Windows metadata in `package.blood` | Optional | `windows: Windows { company: "...", copyright: "...", product: "BloodFS", description: "..." }` — note: no `license` field exists in the manifest schema |

### 6.2 `NOTICE` outline (draft)

```text
BloodFS
Copyright 2026 <BloodFS copyright holder>

This product is licensed under the Apache License, Version 2.0 (see LICENSE).

This product includes software developed by Anomaly as part of the Blood
programming language (https://github.com/anomalyco/blood), Copyright (c) 2026
Anomaly, licensed under the MIT License (text in THIRD-PARTY-NOTICES.md).

This product also includes or is derived from third-party works listed in
THIRD-PARTY-NOTICES.md, including Unicode character data (Unicode License V3,
see UNICODE-LICENSE.txt).

BloodFS is an independent project. It is not affiliated with, endorsed by, or
sponsored by Anomaly. "Blood" refers to the Blood programming language.

Amazon, AWS, Amazon S3, and S3 are trademarks of Amazon.com, Inc. or its
affiliates. Cloudflare and R2 are trademarks of Cloudflare, Inc. Use of these
names describes API compatibility only and does not imply endorsement.

This product includes cryptographic functionality implemented in the Blood
language. It is publicly available open-source software. BloodFS is intended
for local development and CI use only; see SECURITY.md.
```

Notes: Apache-2.0 §4(d) requires that if the Work includes a NOTICE file, derivative distributions include the NOTICE contents (or a copy/link). Blood upstream has no NOTICE file, so BloodFS's NOTICE is its own; keep it accurate and short (NOTICE is not the place for full license texts).

### 6.3 `THIRD-PARTY-NOTICES.md` generation and content

Structure (mirroring Blood's file, which is a good template):

1. Header: "BloodFS is released under the Apache License 2.0 (see LICENSE). It incorporates or derives from the following third-party works…"
2. **Blood** — MIT — Copyright (c) 2026 Anomaly — source `https://github.com/anomalyco/blood`, commit/tag — files: std/pkg used (or "compiled into the BloodFS binary via the Blood toolchain `std` and packages `http`, `tls`, `html`, `xml`, `log`, `config`, `kv`, `bsqlite`, …").
3. **Unicode License V3** — Unicode character data and property tables in `std/unicode.blood`, `std/url/idna/data.blood`, `pkg/regex/` — full text in `UNICODE-LICENSE.txt`.
4. **FDLIBM** (`LicenseRef-FDLIBM`) — `std/math/special.blood` etc. — include Sun notice if linked.
5. **Żmij** (MIT) and **Dragonbox** (Apache-2.0 WITH LLVM-exception) — `std/text/f32.blood`, `f64.blood` — if linked (almost certainly).
6. **Zstandard** (BSD) and **libdeflate** (MIT) — `std/compress/deflate/encode/...` — if `std.compress.deflate` linked (HTTP decompression, KV compression).
7. **Other Blood-bundled components actually linked** (e.g., Brotli dictionary if `pkg/brotli`; Ghostty/notcurses only if terminal/UI packages used; tests-only vectors noted as test-only).
8. **BloodFS's own added third-party code**: web UI static JS (if a build step pulls React/Vite/etc.), MCP sidecar deps (if any beyond Blood), vendored fonts/icons (prefer none or SIL OFL with notice), base image contents (if not `scratch`: e.g., musl/glibc, CA certificates (`ca-certificates` MPL-2.0/GPL-2.0 dual? verify), tzdata, BusyBox if Alpine — document via SBOM and include notices where required).
9. Appendix: full license texts (MIT, Apache-2.0, BSD, Unicode already separate, FDLIBM notice, etc.).

Generation strategy:

- **No Blood-native `cargo-about` exists.** Write a small deterministic `scripts/gen-notices.sh` (or a Blood tool later) that: (a) enumerates packages from `package.lock`/vendored tree and reads each `package.blood` for deps + `ffi`; (b) combines a curated YAML/TOML registry (`scripts/third-party.toml`: component → files → copyright → SPDX → source → license text key) with auto-scanning for dependencies; (c) renders notices and fails in CI when stale; (d) emits an SBOM (see §6.6).
- For the Blood-inherited portion, the source of truth is Blood's `THIRD-PARTY-NOTICES.md` at the pinned Blood commit; copy entries for what is actually linked and bump on toolchain updates (add a CI step that diffs Blood's notices when the pinned toolchain changes).
- For JS/TS (if the web UI uses any npm packages), use the ecosystem tool (`license-checker`/`licensee` or `pnpm licenses list`) and feed the registry. UNVERIFIED tool names/versions; pick during implementation.

### 6.4 `TRADEMARK.md` / brand policy outline (not a license)

- "The Apache-2.0 license covers code and documentation; it does not grant rights to the BloodFS name or logo (Apache-2.0 §6)."
- Permitted without asking: truthful, nominative references ("uses BloodFS", "compatible with BloodFS", "BloodFS is an S3/R2 emulator for the Blood language"), linking to the repo, unmodified redistribution under the project name with the license and notices intact, factual statements that your product works with BloodFS.
- Requires asking/permission: using "BloodFS" in a product name, company name, domain, or logo; implying endorsement, sponsorship, partnership, or official status; using project logos.
- Forks: forks are welcome under Apache-2.0; if you distribute a modified fork, rename it (do not present it as "BloodFS" or an official build) and keep the notices; you may say "fork of BloodFS".
- Compatibility claims: "S3-compatible" / "R2-compatible" describe API compatibility only. Do not use AWS, Amazon, Cloudflare, R2, S3, or Anomaly logos. Do not claim certification, partnership, or endorsement. Only claim compatibility for the documented subset in `docs/compat.md`; keep claims current.
- Blood language/Anomaly: "BloodFS is not affiliated with or endorsed by Anomaly. 'Blood' refers to the Blood programming language. No Anomaly or Blood logos are used."
- Contact for permissions/questions.

### 6.5 SPDX headers and vendored files

- Project-owned `.blood` files: first lines `// SPDX-License-Identifier: Apache-2.0` and `// SPDX-FileCopyrightText: 2026 <Copyright Holder>` (Blood uses `//` comments; files already start with `///` doc comments, so a leading `//` line is natural). Verify the compiler accepts leading comments before `namespace` (yes — existing files start with `///`).
- Shell/YAML/TOML/Dockerfile (where practical): `# SPDX-License-Identifier: Apache-2.0` + `# SPDX-FileCopyrightText: ...`.
- Markdown/JSON: use `REUSE.toml`/`.reuse/dep5` to annotate prose and fixtures if seeking REUSE compliance; otherwise not required.
- Vendored Blood files (`vendor/blood/...`): do **not** overwrite with Apache-2.0; put `// SPDX-License-Identifier: MIT` + `// SPDX-FileCopyrightText: 2026 Anomaly` + provenance line (upstream commit, original path). Record them in `THIRD-PARTY-NOTICES.md`.
- Third-party files copied verbatim keep their original headers (never strip).
- Decide the copyright holder now (person or legal entity); SPDX `FileCopyrightText` and `NOTICE` must match. DCO means contributors keep copyright in their contributions while licensing them under Apache-2.0.

### 6.6 SBOM, provenance attestations, release signing, container labels

- **OCI image labels** (`Dockerfile` / buildx `--label`):
  - `org.opencontainers.image.title="BloodFS"`
  - `org.opencontainers.image.description="S3/R2-compatible object-storage emulator for local development and CI, written in Blood"`
  - `org.opencontainers.image.licenses="Apache-2.0"`
  - `org.opencontainers.image.source="https://github.com/<org>/bloodfs"`
  - `org.opencontainers.image.url=...`, `.documentation=...`, `.version=<semver>`, `.revision=<git sha>`, `.created=<rfc3339>`, `.vendor="<holder>"`, `.authors="..."`, `.base.name=...`
  - Copy `LICENSE`, `NOTICE`, `THIRD-PARTY-NOTICES.md`, `UNICODE-LICENSE.txt` into `/licenses/` (and `/usr/share/licenses/bloodfs/` if packaging). For non-`scratch` bases, include base-image notices per its license (e.g., `/usr/share/doc/...`) and list in SBOM.
- **SBOM:** CycloneDX 1.5+ JSON and/or SPDX 2.3 JSON per release artifact (source archive, binaries per arch, container images per platform + multi-arch index). Generate with Syft in CI (UNVERIFIED command specifics) plus a BloodFS-authored SBOM fragment for Blood std/pkg components from `scripts/gen-notices.sh`. Include `purl`s, SPDX IDs, hashes. Attach to GitHub Releases and as OCI referrers (`cosign attach sbom`) if registry supports.
- **Provenance:** GitHub Actions OIDC (`permissions: id-token: write, attestations: write, contents: read, packages: write`) + `actions/attest-build-provenance` (SLSA Build L1/L2-ish on GitHub-hosted runners) for binaries and images; sign container images keyless with Cosign/Sigstore and publish signatures/attestations to the registry and transparency log; sign `SHA256SUMS.txt` (cosign sign-blob or minisign) and publish the public key/fingerprint in README. Document verification steps in `docs/verify.md`. Pin GitHub Actions by commit SHA and use `permissions:` least privilege; keep build jobs read-only (Blood's release docs already model this: `.github/release` security section).
- **Source release archives:** include `LICENSE`, `NOTICE`, `THIRD-PARTY-NOTICES.md`, `UNICODE-LICENSE.txt`, `README.md`; name them `bloodfs-<version>-src.tar.gz`; attach SBOM and checksums.
- **Checksums:** `SHA256SUMS.txt` with `sha256sum -c` verification instructions.

### 6.7 Dependency license allowlist, CI check, and `ffi` guard

- `scripts/license-allowlist.toml`: SPDX IDs allowed for vendored/runtime code (see table above) with per-license notes; anything else fails CI unless added with a maintainer-approved exception line and rationale in `THIRD-PARTY-NOTICES.md`.
- CI (`license.yml`) triggers on PRs touching `vendor/`, `package.blood`, `package.lock`, `web/` or UI lockfiles, `Dockerfile`, `scripts/third-party.toml`:
  1. Parse `package.blood` files in the repo and dependency tree for `ffi:` blocks and `allow_ffi: true`; fail on any not in `scripts/ffi-allowlist.tsv` (currently empty; `pkg/http` and friends have none; adding `pkg/http/h3`/`pkg/quic` would require an entry with OpenSSL/ngtcp2 notices).
  2. Run license scanner (Syft / scancode-toolkit / `licensee` — UNVERIFIED which is available in CI; Syft is simplest for dirs and images) to produce an SBOM and check every license against allowlist.
  3. Run `scripts/gen-notices.sh --check` to ensure `THIRD-PARTY-NOTICES.md` matches the registry/lockfiles.
  4. SPDX header check on project files (`reuse lint` or script).
  5. Optional: `git grep -nE "SPDX-License-Identifier: (AGPL|GPL|SSPL|BUSL|FSL)"` guard and a deny-list keyword check in added files.
- Renovate/Dependabot for pinned Blood toolchain / JS deps, with license labels reviewed by maintainers.

### 6.8 Contribution workflow (DCO + provenance)

`CONTRIBUTING.md` skeleton:

1. Welcome; project scope; local-dev-only positioning. Note: BloodFS has its own contribution process and does not require Blood upstream's "issues only" policy.
2. Sign-off: `git commit -s` adds `Signed-off-by: Name <email>`; by signing you certify the Developer Certificate of Origin 1.1 (include full text, verbatim). All commits in a PR must be signed off; fixups can be squashed with `git rebase --signoff`. DCO check runs in CI.
3. License of contributions: inbound = outbound under Apache-2.0 §5; no CLA; no copyright assignment. (Apache-2.0 §5 covers contributions unless explicitly stated otherwise; state in CONTRIBUTING that contributions are submitted under Apache-2.0.)
4. AI-assisted contributions: allowed; human must review and understand, certify provenance, sign off, and disclose tools in the PR template. Don't submit AI output you suspect is copied from a copyleft or unknown source; maintainers may reject/revert.
5. Adapted code: allowed only from allowlisted licenses, with a `THIRD-PARTY-NOTICES.md` entry (source, license, files) in the same PR; no GPL/AGPL/SSPL/BUSL/FSL/proprietary/unlicensed code; no AWS/Cloudflare/Anomaly code copied.
6. Code of conduct: reference upstream's? Better: adopt Contributor Covenant 2.1 (UNVERIFIED current version) or keep it short; Blood's "don't suck" is not a usable CoC for a separate community. Counsel/maintainer choice.
7. Testing and style: follow Blood's `docs/style.md` spirit, `blood check`, `blood test`, `blood lint`, add regression tests, sign-off, PR template.
8. Security issues: never in public issues; follow `SECURITY.md`.

### 6.9 Release checklist (license-related)

- [ ] `LICENSE`, `NOTICE`, `THIRD-PARTY-NOTICES.md`, `UNICODE-LICENSE.txt` present at repo root and in every archive/image (`/licenses/`).
- [ ] `scripts/gen-notices.sh --check` passes at the tagged commit.
- [ ] SBOM (CycloneDX + SPDX) generated per artifact and attached.
- [ ] Provenance attestation present; images signed; `SHA256SUMS.txt` signed.
- [ ] OCI labels correct (`org.opencontainers.image.licenses=Apache-2.0`, version, revision, source).
- [ ] README license/disclaimer text current; `TRADEMARK.md` linked.
- [ ] If Blood toolchain version bumped: diff Blood's `THIRD-PARTY-NOTICES.md` against the previous pin, update notices, re-run license allowlist.
- [ ] No new `ffi`/native libs without allowlist entry + notices.
- [ ] `SECURITY.md` "Supported versions" updated.

---

## 7. Decision table

### 7.1 License choice

| Criterion (weight) | MIT | Apache-2.0 | MIT OR Apache-2.0 | BSD-3 | MPL-2.0 | AGPL-3.0 / open-core | BUSL/FSL | Unlicense/0BSD |
|---|---|---|---|---|---|---|---|---|
| Corporate adoption / low legal friction (high) | 5 | 5 | 5 | 5 | 3 | 1 | 1 | 3 |
| Patent grant + retaliation (high for storage) | 1 | **5** | 3 (optional) | 1 | 5 | 5 | 2 | 0 |
| Trademark clarity (medium; brand) | 1 | **4** (§6) | 4 | 4 (non-endorsement) | 3 | 3 | 3 | 0 |
| MIT/Blood upstream compatibility (high) | 5 | 5 (with notices) | 5 | 5 | 4 | 3 | 1 | 5 |
| Embeddable in proprietary products (high) | 5 | 5 | 5 | 5 | 4 | 0 | 1 | 5 |
| Copyleft burden for local tool (high) | 5 | 5 | 5 | 5 | 3 | 1 | 2 | 5 |
| Simplicity / inbound = outbound (medium) | 5 | 4 | 2 | 4 | 3 | 3 | 2 | 5 |
| Infra/S3 ecosystem norm (medium) | 3 | **5** | 3 | 3 | 1 | 3 (MinIO) | 1 | 1 |
| Open-source claim defensible (high) | 5 | 5 | 5 | 5 | 5 | 5 | 1 | 5 |
| **Overall (recommendation)** | Viable but under-protected | **Recommended** | Close second; dilutes protections | No advantage | No | No | No | No |

(1–5, 5 = best fit for BloodFS. My qualitative assessment, not legal advice.)

### 7.2 Scope decisions

| Question | Decision |
|---|---|
| Single license or split (docs CC-BY-4.0)? | **Single Apache-2.0** for everything, including docs, `SKILL.md`, examples, Dockerfile, CI. Revisit only if docs are productized separately. |
| Dual MIT OR Apache-2.0? | **No** — Apache-2.0 only. |
| CLA? | **No** — DCO 1.1 + Apache-2.0 §5. |
| Open-core / paid tier in v1? | **No** — everything open; future monetization via separate services/plugins without relicensing core. |
| `package.blood` license field? | Not possible — schema is closed and has no `license` field. Use LICENSE/NOTICE/SPDX/README/OCI labels/SBOM; use `windows: Windows { copyright, company }` metadata. |
| Name | Keep "BloodFS" with descriptor + disclaimer; ask Anomaly for written blessing; trademark clearance with counsel before launch; documented fallback rename plan. |
| Logo/brand assets | Create an original BloodFS logo (no Anomaly/AWS/Cloudflare marks); state in `TRADEMARK.md` that no trademark rights are granted; optionally offer brand-use permission by email. |
| Vendoring Blood code | Allowed under MIT with headers + notices; segregate `vendor/blood/`; prefer pinning a released Blood toolchain via `toolchain: "X.Y.Z"` rather than copying std/pkg unless patches are needed. |

---

## 8. Final recommended "License Strategy v1"

**One-paragraph rationale (for approval):**

> BloodFS will be released under the **Apache License, Version 2.0** for the entire repository — code, libraries, web UI, MCP sidecar, `SKILL.md`, docs, examples, Dockerfiles, and CI scripts — with a `NOTICE`, a generated `THIRD-PARTY-NOTICES.md` (inheriting Blood's MIT and embedded third-party notices such as Unicode V3), and a `TRADEMARK.md` brand policy. Apache-2.0 gives every user an explicit patent grant with retaliation protection, requires attribution through NOTICE, preserves a clear trademark carve-out, and is the default pre-approved license for cloud-native infrastructure and corporate legal teams — while remaining fully compatible with Blood's MIT-licensed `std`/`pkg` code (notices preserved, vendored files kept under MIT). We deliberately do not dual-license MIT/Apache-2.0 (a licensee could elect MIT and drop the patent/NOTICE protections), do not split docs to CC-BY-4.0 (one license keeps inbound = outbound simple and covers `SKILL.md` and code samples), and do not use AGPL/BSL/FSL or open-core (a local-dev CI tool gains little from copyleft while paying a large adoption penalty, and BUSL/FSL are not open source). Contributions are accepted under DCO 1.1 with human accountability and an AI/provenance policy, no CLA. Brand safety is addressed in parallel: ask Anomaly for written comfort on the "BloodFS" name, always pair the name with an "S3/R2-compatible object-storage emulator for the Blood language" descriptor and a non-affiliation disclaimer, avoid AWS/Cloudflare/Anomaly logos, and never claim certification or endorsement. Security posture is explicit: local-dev/CI only, loopback by default, unaudited Blood crypto/TLS disclosed, no warranty. Releases ship SBOMs, provenance attestations, signed artifacts, OCI labels (`org.opencontainers.image.licenses=Apache-2.0`), and license files in every archive and image.

**Exact file list to create (v1):**

```text
LICENSE                                  Apache-2.0 full text
NOTICE                                   BloodFS copyright, Blood MIT notice, third-party summary, disclaimers, crypto note
THIRD-PARTY-NOTICES.md                   generated + curated; Blood MIT + Unicode V3 + linked components; full license texts
UNICODE-LICENSE.txt                      copied from Blood (Unicode License V3)
TRADEMARK.md                             brand policy, compatibility claims, third-party mark disclaimers
CONTRIBUTING.md                          DCO 1.1 (full text), sign-off flow, inbound=outbound, AI/provenance policy, CoC
CODE_OF_CONDUCT.md                       Contributor Covenant (or maintainer-chosen) — optional but recommended
SECURITY.md                              local-only scope, loopback default, unaudited crypto, private reporting, supported versions
README.md                                add License, Disclaimers, Security status sections
.github/PULL_REQUEST_TEMPLATE.md         DCO checkbox + AI/provenance disclosure
.github/workflows/dco.yml                DCO sign-off enforcement
.github/workflows/license.yml            allowlist, ffi guard, SPDX headers, notices freshness
scripts/license-allowlist.toml           allowed/denied SPDX IDs
scripts/third-party.toml                 curated component registry (files, copyright, SPDX, source, license text key)
scripts/gen-notices.sh                   deterministic notices + SBOM fragment generator, with --check
docs/compat.md                           supported S3/R2 API subset (drives compatibility claims)
docs/clean-room.md                       sources consulted for clean-room implementation
Dockerfile                               OCI labels, /licenses copy, non-root, loopback default
.github/workflows/release.yml            SBOMs, provenance attestations, signing, checksums (update existing/new)
```

**Open questions for the user / follow-ups (not blockers for writing the files):**

1. Who is the copyright holder for `NOTICE`/SPDX headers — an individual, a company, or a foundation? (DCO means contributors keep their own copyright.)
2. Has anyone contacted Anomaly about the "BloodFS" name? If not, do it before public launch and file the reply under `docs/legal/`.
3. Will the web UI / MCP sidecar pull any non-Blood dependencies (npm, Python, Go)? If yes, add them to the allowlist registry and SBOM before first release.
4. Will BloodFS vendor Blood's `std`/`pkg` (needed only if patching upstream code), or rely on a pinned released Blood toolchain (`toolchain: "X.Y.Z"`)? Vendoring requires `vendor/blood/` MIT headers + notices.
5. Does BloodFS plan HTTP/3 (`pkg/http/h3` → `pkg/quic` → OpenSSL/ngtcp2)? If yes, add native-dependency and notice review; if no, keep the `ffi` guard at zero.
6. Have counsel review the trademark disclaimers, name risk, and crypto/export note before the first public release and again before any commercial offering.

---

## Appendix A — Evidence ledger (local files, exact citations)

| Claim | Source |
|---|---|
| MIT, Copyright (c) 2026 Anomaly | `/Users/lohit/Documents/blood/LICENSE` |
| "We're not taking outside pull requests"; issues welcome; "Blood is MIT licensed" | `README.md:240-242`; `.github/PULL_REQUEST_TEMPLATE.md:1` |
| Crypto/TLS unaudited, "Do not use them in production", components list | `.github/SECURITY.md` |
| Code of conduct text | `CODE_OF_CONDUCT.md` |
| Third-party notice headings and components | `THIRD-PARTY-NOTICES.md` (lines 7-215 headings and entries; license texts from line 244) |
| Unicode license text | `UNICODE-LICENSE.txt` |
| Release archives contain LICENSE, README, THIRD-PARTY-NOTICES.md, UNICODE-LICENSE.txt | `docs/releasing.md` §Before you change an archive; `tools/check-release-tarball.sh:1156-1200` |
| AUR/Homebrew metadata `MIT` | `.github/release/stage-aur.sh:48`; `.github/release/stage-homebrew.sh:56` |
| Release helper accepts `LICENSE-APACHE` + `LICENSE-MIT` or `LICENSE` | `tools/release-tarball-lib.sh:169-190`; `tools/release-readme-test.sh:434-465` |
| Manifest allowed fields and no `license` field | `compiler/drive_core/workspace/manifest/parse.blood:1049`; `docs/guide/packages.md:34` |
| Windows metadata fields (`company`, `copyright`, ...) | `compiler/drive_core/workspace/manifest/parse.blood:787-794`; `docs/guide/packages.md:33` |
| Link baseline (`-lm`, `-ldl`, `-lpthread`, as-needed) | `compiler/drive_core/link_policy.blood:1710-1725` |
| LLVM is in-process or clang/lld at build time | `compiler/codegen/sanitizer.blood:9,72`; `compiler/emit/libllvm/load.blood`; `compiler/drive_core/types.blood:64` |
| `pkg/http`: pure Blood, deps html/schedule/tls/tls.io, warns unaudited | `pkg/http/package.blood:1-13`; `pkg/http/README.md:3-8` |
| `pkg/http/h3` → `pkg/quic` (ngtcp2 + OpenSSL, `c_sources: ["quic_shim.c"]`, `allow_ffi: true`) | `pkg/http/h3/package.blood:17-25`; `pkg/http/h3/README.md:38`; `pkg/quic/package.blood:1-67` |
| `pkg/tls`: pure Blood, sans-I/O, unaudited | `pkg/tls/package.blood:1-8` |
| `pkg/html`, `pkg/xml`, `pkg/log`, `pkg/config`, `pkg/toml`, `pkg/kv`, `pkg/bsqlite`: pure Blood | each `pkg/*/package.blood`; `pkg/kv/package.blood:1-3`; `pkg/xml/package.blood:1-3`; `pkg/html/package.blood:1-4`; `pkg/bsqlite/package.blood:1-2` |
| bsqlite has no C/FFI; separate cabi/compat/oracle packages | `pkg/bsqlite/package.blood`; `pkg/bsqlite/cabi/package.blood`; `pkg/bsqlite/README.md:3`, `:73`; `pkg/bsqlite/oracle/bench_acid_README.md:11` |
| No C sources under `compiler/` or `std/` | `find compiler std -name '*.c' -o -name '*.m' -o -name '*.S'` → none |
| Apps/examples carry no separate license files | `find apps examples -iname '*license*'` → none |
| No NOTICE, SPDX, CONTRIBUTING, TRADEMARK found | repo-wide `find`/`grep` as described in §1 |
| Snapshot commit/date | `git log -1` → `5e11782fa`, Sat Dec 26 22:03:26 2026 +0000; `git describe` → `v0.0.23-1560-g5e11782fa` |

## Appendix B — UNVERIFIED items (memory-only; offline)

- All comparable-project license facts in §3.2 (MinIO, RustFS, Garage, SeaweedFS, LocalStack, Moto, S3Mock, gofakes3, s3rver, s3proxy, versitygw, Zenko, fake-s3, Ceph, "local-s3", Terraform/Vault/OpenTofu, Redis/Valkey, Elasticsearch/OpenSearch, MongoDB/FerretDB, Rust, Go, Kubernetes/etcd/Caddy/Prometheus/CoreDNS).
- AWS SDK / boto3 licenses and AWS/Cloudflare trademark-guideline details and current claim policies.
- U.S. Copyright Office current guidance on AI-generated works; exact wording of DCO 1.1 (use the canonical text from `developercertificate.org` when writing `CONTRIBUTING.md`; I did not have network access to copy it verbatim here).
- Contributor Covenant current version number.
- Export-control details (EAR §736.11 / 15 CFR 740.13, BIS/ENC notification, EU Dual-Use Regulation 2021/821 Annex I general software note); treat as informational and confirm with counsel.
- Which exact CRT/import libraries a Windows Blood build links; glibc/musl behavior for static builds; base-image contents (Alpine/Debian/distroless) and their notices.
- Availability/names of CI tools: Syft, Cosign, `actions/attest-build-provenance`, `reuse lint`, `scancode-toolkit`, `license-checker`; verify exact versions and action names when implementing.
- Whether `pkg/http/client/decompress.blood` pulls `std.compress.deflate` code (the file references `std.compress`; exact linkage verified by building and running the SBOM/notice generator, not by static inspection alone).
- Whether Anomaly has registered or claims any trademark rights in "Blood", "Anomaly", or the Blood logo; whether the logo/site assets are under a separate license.
