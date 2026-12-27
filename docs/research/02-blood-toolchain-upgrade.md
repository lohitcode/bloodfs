# BloodFS Research 02 — Blood Toolchain Pinning, Build/Release Reality, and the Upgrade Pipeline

Date: 2026-12-27
Method: local-only. Sources: `/Users/lohit/Documents/blood` (Git checkout, `HEAD = 5e11782fa` "v0.0.23-1560-g5e11782fa", version string still `0.0.24`), installed toolchain `/Users/lohit/.blood/toolchains/v0.0.24`, `blood`/`blood-dev` 0.0.24 CLIs, `blood guide *`, and local scratch experiments under `.../bloodfs-research/scratch/`. One accidental network attempt is noted in §A.2/F (it failed). No web pages were fetched.

Citation convention: paths without a leading `/` are relative to the Blood repo (`/Users/lohit/Documents/blood`). `installed share/...` means `/Users/lohit/.blood/toolchains/v0.0.24/share/...`. Line numbers are from `HEAD` unless marked as a tag.

---

## Executive summary (for BloodFS planning)

1. **Pin with `toolchain: "X.Y.Z"` in the root `workspace.blood`** (no leading `v`), commit it, and treat it as the single source of truth. `blood` auto-dispatches to `~/.blood/toolchains/v<ver>/blood` before loading anything. `OLDEST_CHECKOUT_PIN` is `0.0.24` in current `HEAD` (and was `0.0.23` at tag `v0.0.23`): a manifest pin older than this fails closed unless overridden with `BLOOD_TOOLCHAIN`. So **the pin must be raised in the same PR as the toolchain upgrade**.
2. **Blood releases almost daily, with ~1,000 commits per release** (v0.0.19 Dec 22 → v0.0.24 Dec 26 2026; v0.0.23→v0.0.24 = 1,026 commits in 34h35m; 565 more commits had landed within ~3h43m after the v0.0.24 tag, with the version file still saying `0.0.24`). Release binaries and source builds between releases share the same version string, so **released BloodFS must build only from tagged release archives, verified by SHA-256**.
3. **No musl compiler archive, no official Docker images.** The compiler ships 4 artifacts: `linux-x86_64`, `linux-arm64`, `macos-arm64` (all glibc/darwin) and experimental `windows-x86_64`. Linux compiler archives need **glibc ≥ 2.27** (linked against AlmaLinux 8 glibc 2.28 with a compat shim), do not run on Alpine/musl, and `linux-x86_64` requires x86-64-v3 (AVX2). The compiler is a native binary that needs **Clang 16+** and a linker to build Blood programs.
4. **Compiled programs are ordinary native binaries**: default CPU baseline is x86-64-v3 (AVX2) / `armv8.2-a+dotprod+lse` / `apple-m1`; **`BLOOD_CPU=generic` drops the optional CPU flag** and is the right default for a distributed local-dev/CI emulator. Programs link against the build machine's libc. `pkg/http` + `pkg/tls` + `pkg/xml` + `pkg/toml` + `pkg/config` + `pkg/html` are **pure Blood with no FFI/OpenSSL** — so a **static musl BloodFS binary (`--target x86_64-unknown-linux-musl` / `aarch64-unknown-linux-musl`) is feasible** and removes the glibc-version matrix; `pkg/quic`/`http.h3` would pull OpenSSL/ngtcp2 via FFI and break that.
5. **Dependencies:** `.Blood` deps pin to `refs/tags/v<compiler version>`; `package.lock` records `url`, `ref`, `rev` (40-hex SHA), `path` and `blake3:…` tree hash. Commit `package.lock`. In CI run `blood pkg fetch --frozen` (cache read-only + offline) before `blood check --frozen`/`blood test --frozen` — check/build do not auto-fetch. For released reproducibility, pre-seed `BLOOD_PKG_CACHE` or mirror via `BLOOD_PKG_OFFICIAL_REPO`.
6. **Upgrades are mechanically assisted**: `blood pkg update` (lock only, new tag) → `blood rewrite --to X.Y.Z --from OLD [--apply]` (bundled `share/migrations/to-*.blood`, bumps the pin, stops at `bridge: true`/`.Replace`) → `blood lint --fix` → `check/test/build`. `--apply` requires a clean Git tree. Migrations do **not** edit `package.blood` deps and only rename symbols that resolve in the workspace/lock.
7. **`api-diff.txt` is too noisy for a raw gate**: v0.0.24 diff = 711 removed / 2,237 changed / 210 added, but 553 of 711 removals are `ui.*`, 727 "changed" pairs are cosmetic (`pub` elision/trailing comma), and 609 are structs whose private fields became `{ .. }`; 901 are real signature changes. BloodFS should gate on a **filtered API surface** (its own imported package prefixes from `api-sigs.tar.gz` or `blood-dev gen-std-sig`) plus the authoritative compile/test/contract gates.
8. **Vendoring a slice of MIT-licensed `pkg/*` is a viable escape hatch**, but keep the `pkg/<name>/...` layout (manifest `batches`/`unloaded` globs are workspace-root-relative) and expect to re-sync on compiler upgrades because `std` APIs move.

---

## A. Version pinning & upgrade mechanics

### A.1 The `toolchain:` pin and pre-load dispatch

**Where the pin lives.** `blood` reads the optional `toolchain: "X.Y.Z"` from the root manifest, preferring `workspace.blood` over `package.blood`, climbing from the current directory (`compiler/drive_core/toolchain/dispatch.blood:235` `tc_read_manifest_pin`; `:1-35` overview). Without a workspace it belongs in the standalone `package.blood`. It is validated by `pkg_toolchain_extract_pin` (`compiler/drive_core/workspace/manifest/parse.blood:994`); duplicate/invalid pins fail closed. Format is `X.Y.Z` with no leading `v` (`dispatch.blood:348`). `blood new --workspace ws` emits only:

```blood
Workspace {
    members: []
}
```

(observed; generator `compiler/drive/cli/new.blood:141-143`), so the pin is added by hand or with `blood toolchain use X.Y.Z`.

**Dispatch model** (Go `GOTOOLCHAIN`-style, `dispatch.blood:1-44`, `toolchain_maybe_dispatch` at `:542`):

- Precedence: `BLOOD_TOOLCHAIN=local` → run invoked binary; `BLOOD_TOOLCHAIN=X.Y.Z` → that version (source recorded as `Env`); else root manifest pin; else run in place.
- `BLOOD_TOOLCHAIN_ACTIVE=1` is set for child processes so nested `blood` calls stay on the selected toolchain.
- `blood toolchain …` and `blood update …` are *self verbs* and always run in place (`dispatch.blood:212-215`).
- A manifest pin **older than `OLDEST_CHECKOUT_PIN`** is rejected unless `BLOOD_TOOLCHAIN` is set explicitly or the running binary is already that exact version (`dispatch.blood:40-53, 377-382`). In `HEAD`, `OLDEST_CHECKOUT_PIN = "0.0.24"` (`dispatch.blood:42`); release notes show it moving every release (`0.0.20` → `0.0.23` → `0.0.24`; `releases/v0.0.23.md` "Minimum checkout pin").
- `blood --version`/`-V` and `blood lsp` exec a complete installed pinned toolchain if present, but **never prompt or download**; a missing/too-old pin falls back to running in place silently (LSP prints a notice) (`dispatch.blood:24-32`).
- `blood rewrite --to` runs **in place on the invoked binary** for manifest pins ≥ `OLDEST_CHECKOUT_PIN` that are strictly older than the invoked binary, so an upgrade does not exec the old pinned compiler (`dispatch.blood:28-31`).

**Missing toolchain policy** (`toolchain_install_policy`, `compiler/drive_core/toolchain/manage.blood:2754`; docs `docs/guide/packages.md:77`):

| Condition | Behaviour when pinned version is not installed |
|---|---|
| Interactive TTY, `BLOOD_TOOLCHAIN_AUTO` unset/blank | Prompt on stderr; user may accept download |
| `BLOOD_TOOLCHAIN_AUTO=1` (also `true/on/yes`, `compiler/drive_core/host.blood:105-108`) | Download and exec silently (non-interactive OK) |
| Any other non-blank `BLOOD_TOOLCHAIN_AUTO` value (e.g. `=0`) | Refuse |
| No terminal / CI / agents | Refuse (fails closed) |
| `BLOOD_OFFLINE=1`, `--offline`, `--frozen` | Always refuse |

Observed in scratch (installed `0.0.24`):

```
# package.blood toolchain: "0.0.23"
$ blood check
blood: ./package.blood pins Blood 0.0.23, which is older than the minimum allowed checkout pin 0.0.24; raise the pin, or set BLOOD_TOOLCHAIN=0.0.23 (or BLOOD_TOOLCHAIN=local) if you trust this checkout

# package.blood toolchain: "0.0.25" (not installed, non-TTY)
$ blood check
blood: toolchain 0.0.25 is not installed; run `blood toolchain install 0.0.25` (or set BLOOD_TOOLCHAIN_AUTO=1 or BLOOD_TOOLCHAIN=local)
$ BLOOD_TOOLCHAIN_AUTO=1 BLOOD_OFFLINE=1 blood check
blood: toolchain 0.0.25 is not installed; run `blood toolchain install 0.0.25` (or set BLOOD_TOOLCHAIN=local)
$ blood --frozen check
blood: toolchain 0.0.25 is not installed; run `blood toolchain install 0.0.25` (or set BLOOD_TOOLCHAIN=local)
$ BLOOD_TOOLCHAIN=local blood check
ok: check
```

`BLOOD_STD_STORE` (path-valued) is unset before exec'ing another toolchain so it mounts its own sibling `std-store/`; explicit opt-outs (`0`, `off`, `none`, blank) are preserved (`dispatch.blood:219-231`; `docs/guide/packages.md:87`).

### A.2 `blood toolchain` verbs and install mechanics

`blood toolchain install <ver> | list | default <ver> | use <ver>` (`docs/guide/packages.md:68-79`; implementation `manage.blood:2553,2778-2837`). Layout under `~/.blood` (`manage.blood:1-11`, observed):

```
~/.blood/default -> toolchains/v0.0.24
~/.blood/bin/blood -> ../default/blood
~/.blood/bin/blood-dev -> ../default/blood-dev
~/.blood/toolchains/v0.0.24/{blood, blood-dev, std-store/, share/{migrations,skill}, LICENSE, README.md, THIRD-PARTY-NOTICES.md, UNICODE-LICENSE.txt, .archive-sha256, .source-repo}
~/.blood/update-stable.etag
```

- `blood toolchain list` → `* 0.0.24 (default)` (observed).
- **Download source for `toolchain install`** is GitHub Releases: `https://github.com/<repo>/releases/download/v<ver>/<archive>` plus `SHA256SUMS.txt`, where `<archive>` is `blood-<ver>-<platform>.tar.gz` (`blood-<ver>-windows-<arch>.zip` on Windows) and `platform ∈ {macos-arm64, linux-x86_64, linux-arm64}` (`manage.blood:57-105,361`). `curl` first, `gh release download` fallback; SHA-256 verified fail-closed against `SHA256SUMS.txt` before unpacking, staged on the same volume and atomically renamed (`manage.blood:8-13,116,2080-2260`). It **never modifies `~/.local/bin/blood`** (that shim is created only by `install.sh`).
- Repo override: `BLOOD_TOOLCHAIN_REPO=owner/repo` > `BLOOD_RELEASE_REPO` > `anomalyco/blood` (`manage.blood:16-18,56-68`).
- **Windows:** no `install`, auto-download, or `default`; use `tools/install/install.ps1 -InstallRoot $env:LOCALAPPDATA\Blood\toolchains\v<ver> -NoPathUpdate` (`docs/releasing.md:136-142`; `manage.blood:80-94`).
- **`blood toolchain use X.Y.Z`** writes the pin into the root manifest (atomically, under a workspace lock), refuses versions below `OLDEST_CHECKOUT_PIN` (`manage.blood:2611-2660`), and prints next-step hints (observed):

```
pinned toolchain 0.0.24 in .../package.blood
Upgrade guide: /Users/lohit/.blood/toolchains/v0.0.24/share/migrations/UPGRADE.md
API diff: /Users/lohit/.blood/toolchains/v0.0.24/share/migrations/api-diff.txt
Agent skill: /Users/lohit/.blood/toolchains/v0.0.24/share/skill/SKILL.md
Migrate: preview changes with 'blood rewrite --pass <name>' ... and run 'blood lint --fix'.
Note: to update project dependencies, run 'blood pkg update'.
```

- **`blood update` / `blood update --check`** is a *different* channel: the Anomaly Releases **stable** manifest at `https://anoma.ly/release/blood/cli/stable.json` (`update.blood:5-7,898`), overridable with `BLOOD_RELEASE_URL` (https only; plain http allowed only for localhost) (`update.blood:51-90`). It caches an ETag in `~/.blood/update-stable.etag`, honors `release.rollout_percent` (0 = paused, 1–99 = deterministic local cohort bucket keyed by `sha256("blood.update.rollout.v1\0<tc_root>:<version>") % 100`, 100 = full) (`update.blood:10-25,261-268,1020-1051`). `--check` exits 0 (current / paused / outside cohort / newer-than-stable), 1 (update available), 2 (error) (`docs/guide/upgrading.md:8,13`; `update.blood:1046-1075`). `--offline` or `BLOOD_OFFLINE=1` exits 2: `blood: cannot check for updates while offline (--offline or BLOOD_OFFLINE=1)` (observed; `update.blood:1178-1181`). POSIX `blood update` only updates managed installs under `~/.blood/toolchains/` (refuses otherwise), installs + sets default, **never edits `toolchain:`**, and prints the pin notice (`update.blood:1085-1140`; `docs/guide/upgrading.md:13`). README: "Blood sends no usage data and never checks for updates by itself" (`README.md:64`).
- Target-key naming differs between the two channels: `blood update` uses `linux-x64`/`linux-arm64`/`macos-arm64`/`windows-x64` (`update.blood:29-37`) while release archive names use `linux-x86_64`/`linux-arm64`/`macos-arm64`/`windows-x86_64` (`manage.blood:97-103`; `docs/releasing.md:26-31,83-84`).
- ⚠️ **Post-release fix observed:** the installed `v0.0.24` binary *ignored* `BLOOD_OFFLINE=1` in `blood toolchain install`: `BLOOD_OFFLINE=1 blood toolchain install 0.0.99` printed `downloading toolchain 0.0.99 (macos-arm64)…` and tried `curl` (failed, no network). `git show v0.0.24:compiler/drive_core/toolchain/manage.blood` only has the env constant; the check at `manage.blood:2125-2126` (`cannot install toolchain $ver while offline (BLOOD_OFFLINE=1)`) comes from commit `12e54b520` "fix(toolchain): honor BLOOD_OFFLINE in toolchain install (#6931)", which is **not an ancestor of `v0.0.24`**. Do not rely on `BLOOD_OFFLINE` to sandbox `toolchain install` in v0.0.24; use `--frozen`/absence of network instead.

### A.3 What ships with each release: UPGRADE.md, api-diff.txt, migrations, skill

`docs/releasing.md:81-84,101-110`; `docs/guide/upgrading.md:16-25`. Release assets are the 4 archives + `UPGRADE.md` + `api-diff.txt` + `api-sigs.tar.gz` + `SHA256SUMS.txt`; the POSIX archives additionally embed `share/migrations/{UPGRADE.md,api-diff.txt,to-*.blood}` and `share/skill/{SKILL.md,references/,examples/,std.sig,pkg.sig,.version}`.

Installed v0.0.24 `share/migrations/UPGRADE.md` (v0.0.24 notes):

- Pre-alpha warning: "no backward compatibility before 1.0"; crypto/TLS unaudited (`UPGRADE.md:3-6`).
- Upgrade procedure (`UPGRADE.md:8-17`):
  ```sh
  export BLOOD_TOOLCHAIN=local
  blood pkg update
  blood rewrite --to 0.0.24 --from 0.0.23
  blood rewrite --to 0.0.24 --from 0.0.23 --apply
  ```
  with "run the 135 included rules (57 `.Rename`, 78 `.Note`) in `releases/migrations/to-0.0.24.blood`".
- Breaking notes (`UPGRADE.md:26-35`): ownership tightening (owning/linear parts from borrowed values need `.clone()`; writes through returned read-only slices refused); external `@derive` wrappers need grants; raw `std.tasks.Tasks` lifecycle ops restricted; `--frozen` means `--locked` + `--offline` with caching on (use `--read-only-store` for a read-only store); `blood lint --json` schema v1 (`findings`), unknown `blood-lint.json` keys exit 2; `Self`/`r#Self`/root-namespace primitive type names rejected; API removals/renames (`http.Pool`/`FetchRequest` removed; `otel` uses `std.log` trace IDs; `ui` uses `pkg/motion`, `pkg/color`, `pkg/gpu`; `binfmt.IsaKind` split; `std.sim.SimFs` sealed; `Config` TOML array layers; …); cache/format bumps `CACHE_FORMAT` 37 (was 36), `seal` v35, `selection` v29, `facts-sig` v16, `solved-unit` v21, `hot_state_abi` v10; Stage-1 `blood --version` omits `(#hash)`.

I verified `diff -q releases/migrations/to-0.0.24.blood ~/.blood/toolchains/v0.0.24/share/migrations/to-0.0.24.blood` → identical. `to-0.0.24.blood` begins with operational comments: external packages naming `motion.*`/`gpu.*`/`color.*`/`ui.tokens.*` "must add `Dep { name: "motion", source: .Blood }` … (or run `blood pkg add motion`); **`blood rewrite` does not edit `package.blood`**". Rule counts: 57 `.Rename`, 78 `.Note`, 0 `.Replace`, 0 `.Pass`, no `bridge`.

### A.4 `blood rewrite` semantics (the migration engine)

CLI: `blood rewrite (--to VERSION [--from VERSION] | --pass NAME | RULES.blood [--from VERSION]) [--apply] [--allow-dirty] [--in DIR]... | --list` (`compiler/drive/cli_parse.blood:105-106`; `blood guide upgrading`). Implementation: `compiler/drive/cli/rewrite.blood:1-12` (overview), `compiler/drive/cli/rewrite/release.blood` (bundled release migrations), `compiler/rewrite/migration.blood:1-50` (schema).

- **Bundled migrations** are found relative to the running binary at `<dir>/share/migrations` (POSIX archives) or `<dir>/../share/blood/migrations` (Windows/FHS) (`release.blood:103-120,160-200`). `blood rewrite --list` prints the 6 enabled passes: `namespace-semicolon`, `explicit-visibility`, `bare-match-variant`, `leading-dot`, `callable-type`, `attribute-syntax` (observed). `flip-visibility` is disabled and refused (exit 2) (`rewrite.blood:18,868`).
- **`--to X.Y.Z`** loads bundled `to-*.blood` for `(from, to]` in ascending SemVer, composing `.Rename`/`.Note` chains per origin (`.Std/.Blood/.Workspace/.Git`), **stopping before the first `bridge: true` release below the target** and isolating any `.Replace` step (`release.blood:526,543-640`; `migration.blood:32-48`). `.Replace` cannot compose with other steps. `--to` is refused if target > running compiler version (`release.blood:563-566`) or backwards (`:604`), and requires `--from` when the manifest has no pin (`:594`); it **bumps the root `toolchain:` pin to the effective target unless `--in` is passed** (`release.blood:632-670`; `docs/guide/upgrading.md:47`). It previews unified diffs by default.
- **`RULES.blood`** accepts `Migration { schema_version?: 1, to?, bridge?, rules: [...] }` with `.Rename { from, to, origin? }`, `.Replace { pattern, to }`, `.Note { symbol, message, origin? }`, `.Pass { name, from_before? }` (`migration.blood:17-48`; `docs/guide/upgrading.md:62-77`). Rules execute in phase order: `.Rename`/`.Note`, then typed `.Replace`, then resolve-backed `.Pass` (incl. `leading-dot`), then syntax passes (`docs/guide/upgrading.md:74`).
- **`--apply` requires a clean Git tree** (untracked files count; `--allow-dirty` overrides; one untracked `RULES.blood` is allowed). Observed: `rewrite: working tree has uncommitted changes; commit them or pass --allow-dirty`.
- Windows: `--to`/`--pass`/`RULES.blood` exit 2 (Linux/macOS live FS only) (`docs/guide/upgrading.md:46`).
- **Migrations are not a full upgrade tool:** they do not edit `package.blood` (new deps must be added with `blood pkg add`/by hand), they only rewrite `.Rename` sources that actually resolve; when a removed external symbol is absent (e.g., deps already bumped), `--to` overlays removed externals for `.Rename`/`.Note` only, using the lock to classify origins (`compiler/drive/cli/rewrite/migration.blood:118-131,189-257`). Unbound names also get migration hints from bundled `to-*.blood` on cold load failures (`compiler/drive/cli/rewrite/hints.blood:1-11`).
- **Local experiments** (scratch, `BLOOD_TOOLCHAIN=local`):
  - Workspace-rename `RULES.blood` (`lib.old_fn` → `lib.new_fn`, origin `.Workspace`): preview showed a 2-file diff; `--apply` rewrote both files; pin was *not* bumped (ad-hoc `RULES.blood`).
  - `blood rewrite --to 0.0.24 --from 0.0.23 --apply` on a workspace pinned `0.0.23`: `1 file changed`, `workspace.blood` pin became `"0.0.24"`; subsequent `blood check` with no env succeeded (dispatch to installed 0.0.24).
  - `blood rewrite --to 0.0.24` on a `0.0.23`-pinned workspace **without** env failed at dispatch (`…older than the minimum allowed checkout pin 0.0.24…`); with `BLOOD_TOOLCHAIN=0.0.24` it previewed only the pin bump. On an already-`0.0.24` workspace, `--to 0.0.24` without `--from` reported `0 files would change` (no error), and `--from 0.0.23` likewise.
  - A `ui.motion.Spring` reference in a package without a `ui` dep failed `blood rewrite --to 0.0.24 --from 0.0.23` with `[load] rejected unbound_name: ui.motion.Spring` — the overlay only applies to symbols of locked external packages, so `package.blood` deps must exist (and be current in the lock).

### A.5 Packages: `.Blood` vs `.Git` vs `.Path`, `package.lock`, fetch/cache

**Dependency sources** (`compiler/drive_core/workspace/manifest/parse.blood:139-163`; `docs/guide/packages.md:27-34`):

- `.Blood` — fetches Blood's own package at the compiler's release tag. Lock validation requires `url = https://github.com/anomalyco/blood.git` (the canonical official URL), `ref == "refs/tags/v<compiler version>"`, `rev` = 40-hex commit, `path` like `pkg/http`, optional `commit == rev`, and `hash` (`compiler/drive_core/workspace/lock.blood:833-847`; canonical URL at `compiler/drive_core/workspace/pkg_mount.blood:181`). `@ref`/`--tag`/`--branch`/`--rev` are refused for `.Blood` (`docs/guide/packages.md:62`). If the lock is stale: `the ref pin (expected refs/tags/v<X> for toolchain <X>; run blood pkg update)`.
- `.Git { url, tag | branch | rev, path?, version?, hash? }` — arbitrary repo/subdir. With `rev` no `ref` is stored; a 40-hex rev is checked against `commit` (`lock.blood:866-875`). `blood pkg add github:owner/repo@v1.0.0` accepts a tag or **40-hex SHA** (`docs/guide/packages.md:50,60`). Guide advice for a source build between releases: replace each direct `.Blood` dep with `.Git { url: "https://github.com/anomalyco/blood.git", rev: "<full lowercase SHA>", path: "pkg/http" }`, keep `caps`/`grants`, run `blood pkg lock` (`docs/guide/packages.md:62`).
- `.Path { path: "../shared" }` — local workspace folder; bare `name` resolves to a workspace member. Workspace `members` supports `pkg/*` (one level) and `pkg/**` (recursive) (`docs/guide/packages.md:39-42`).
- `grants`/`allow_ffi`/`allow_callbacks` (root-only, `docs/guide/packages.md:30-32`; `docs/blood-defaults.md:102-124`; validated against the lock in `lock.blood:785-925`). Fetched `grants` are ignored and fetched packages' `test_deps` are not fetched.

**`package.lock`** schema (`compiler/drive_core/workspace/lock.blood:1-65`): `Lock { schema_version?: 1, root_digest?, deps: [LockedDep { name, url?, version?, ref?, rev|commit, hash, path?, deps, test_only, caps, allow_ffi, allow_callbacks }] }`. `hash` is `blake3:<64 hex>` of the selected package tree; MVS-style minimum-version fold resolves diamonds (`lock.blood:1-12,546`). A lock may narrow an edge, never widen caps/FFI (`lock.blood:779-797`).

**Command effects** (`docs/guide/upgrading.md:27-35`; `docs/guide/packages.md:47-60`; `compiler/drive/packages/graph_dispatch.blood:651-820`):

| Command | Effect |
|---|---|
| `blood pkg add NAME` / `github:owner/repo@tag|sha` / `../local` | Edits `package.blood`; prints required `Grant`s; then `blood pkg lock`. |
| `blood pkg update [NAME] [--dry-run] [--offline]` | **Rewrites `package.lock` only** (for `.Blood`, moves to the current compiler version's tag). No `--frozen`. |
| `blood pkg lock [--offline]` (`--frozen`) | Compute/write the lock; under `--frozen` never rewrites and fails if stale. |
| `blood pkg fetch [--offline]` (`--frozen`) | Fetch/verify everything in `package.lock` into the cache; keeps the lock. `--frozen` = check cache **read-only and offline** (no git, no writes). |
| `blood check` / `build` / `test` | **Do not auto-fetch.** With a cold cache they fail with `… run blood pkg fetch` (`compiler/drive_core/workspace/locked_cache.blood:72,337,385,585`). |

- **Cache:** `~/.cache/blood/v1/pkgs` (default), override `BLOOD_PKG_CACHE` (must be absolute, outside checkout; `compiler/drive_core/paths.blood:2026-2045`); `%LOCALAPPDATA%\blood\cache\v1\pkgs` on Windows (`docs/blood-defaults.md:119-121`; `docs/guide/packages.md:85`). Locked packages are read directly from the read-only cache and verified against the lock; they are not copied into the checkout (`docs/blood-defaults.md:117-121`). Git fetches are hardened (isolated env, HTTPS transport only, no hooks/submodules/symlinks) (`compiler/drive/packages/fetch.blood:62-65`).
- **Mirrors:** `BLOOD_PKG_OFFICIAL_REPO=https://…` or a clone's full path changes the official repo URL while keeping the release tag (`pkg_mount.blood:194-212`; `docs/guide/packages.md:84`); `BLOOD_TOOLCHAIN_REPO=owner/repo` also derives `https://github.com/<repo>.git`; `BLOOD_PKG_ALLOW_LOCAL=1` lets fetched packages depend on local `file://` repos (testing only).
- **Observed:** `blood pkg fetch --frozen` with no lock → `pkg: cannot fetch with --frozen: manifest missing: package.lock`; `blood pkg update` in a dependency-free package → `pkg: updated lockfile (0 change(s))` and writes `Lock {\n  deps: []\n}`; `blood pkg fetch --frozen` then → `pkg: 0 verified dependencies`.
- There is **no `blood pkg vendor`** and no central registry; publishing is plain Git + tag (`docs/guide/packages.md:64`).

**Keeping Blood packages in BloodFS's own repo, or vendoring a slice (MIT).** The Blood repo is MIT (`LICENSE`, "Copyright (c) 2026 Anomaly"), and `pkg/*` are directories in that repo. Options:

1. **Vendor copies as workspace members** under the same relative layout (`pkg/http`, `pkg/tls`, `pkg/html`, `pkg/schedule`, `pkg/xml`, `pkg/toml`, `pkg/config`, …). Because their `package.blood` `batches`/`unloaded` globs are workspace-root-relative (e.g., `pkg/http/package.blood` uses `include: ["pkg/http/*.blood"]`, `unloaded: ["pkg/http/refusals/*.blood"]`), keeping `pkg/<name>/…` avoids rewriting manifests. Inter-package deps are bare `Dep { name: "tls" }` (workspace member lookup), so the slice resolves internally; remember `test_deps` such as `verify` must also be vendored to run their tests, and root `caps`/`grants`/`allow_ffi` stay in BloodFS's root manifest.
2. **Vendor only when upstream churn blocks a release.** Vendored code is frozen at the Blood version it was copied for; every compiler upgrade must re-sync or at least recompile it, because `std` APIs move too. It also stops receiving upstream security fixes (e.g., HTTP/2, TLS hardening) silently.
3. **Pre-seeded package cache / mirror** avoids vendoring: ship `~/.cache/blood/v1/pkgs` (or set `BLOOD_PKG_CACHE`) plus committed `package.lock`; contents are verified against the lock (blake3), so it is tamper-evident. `BLOOD_PKG_OFFICIAL_REPO` can point at an internal mirror holding the `vX.Y.Z` tags.

---

## B. Release artifacts & how Blood itself releases

### B.1 Release train and cadence

Two GitHub Actions workflows publish releases, both manual-dispatch driven, neither modifying a published file (`docs/releasing.md:3-4,6-43,45-100`):

- **Compiler:** version lives only in `compiler/ir/version.blood` (`BLOOD_VERSION_{MAJOR,MINOR,PATCH}`, currently `0.0.24` in both tag and `HEAD`); tag `v<version>`. Release flow: bump version → `sh tools/release-diff.sh` drafts `releases/pending/v<version>.md` (≤ 4,096 bytes, validated by `blood-dev release-diff --check`) → merge → `gh workflow run compiler-release.yml --ref dev -f publish=true -f tag=v<version>` → review/merge the `ci/seed-v<version>` PR that updates `.github/release/seed.json` and `skills/blood/SKILL.md` (`docs/releasing.md:45-66`; `releases/v0.0.22.md` has the exact release template). Releases can be published once; assets/tags are immutable (`docs/releasing.md:66-68,86-90`).
- **Tools:** each CLI tool in `apps/` is a separate product on `https://anoma.ly/release/<tool>` with its own version, `dev`/`stable` channels, AUR + Homebrew tap on stable (`docs/releasing.md:6-43`; `.github/release/tools.json`).

Tags in the local clone (all Dec 2026):

| Tag | Date (commit time) | Commits since previous tag | Elapsed |
|---|---|---|---|
| `v0.0.19` | 2026-12-22 11:47 -0800 | — (first public pre-alpha) | — |
| `v0.0.20` | 2026-12-23 02:53 -0800 | 34 | 15h05m |
| `v0.0.21` | 2026-12-23 21:35 +0000 | 1,146 | 10h41m |
| `v0.0.22` | 2026-12-24 05:02 +0000 | 194 | 7h27m |
| `v0.0.23` | 2026-12-25 07:44 +0000 | 1,159 | 26h42m |
| `v0.0.24` | 2026-12-26 18:20 +0000 | 1,026 | 34h35m |
| `HEAD` (`5e11782fa`) | 2026-12-26 22:03 +0000 | 565 | 3h43m after `v0.0.24` tag |

(`git log -1 --format=%ci <tag>`, `git rev-list --count a..b`.) Pre-1.0 policy is explicit: "no backward compatibility before 1.0"; "APIs, syntax, and local cache formats may change between 0.x releases" (`releases/v0.0.19.md:7-9,22`).

Also `HEAD` still declares version `0.0.24` while its `compiler/drive_core/toolchain/manage.blood` already contains post-tag fixes not in the v0.0.24 binary (e.g., #6931). **Version strings do not identify a commit between releases.**

### B.2 Release artifacts and platform matrix

Compiler release assets (verified from `docs/releasing.md:83-84`, `.github/release/compiler-publish.sh:126-133`, `releases/v0.0.23.md` "Assets"):

| Asset | Built on | Notes |
|---|---|---|
| `blood-<ver>-linux-x86_64.tar.gz` | Ubuntu 24.04 builder container, AlmaLinux 8 glibc 2.28 sysroot | x86-64-v3 (AVX2) default; requires glibc ≥ 2.27; no DT_RELR; QEMU/binutils gated |
| `blood-<ver>-linux-arm64.tar.gz` | cross-built from Linux x86_64 (`--target linux-arm64`), QEMU-smoked | `BLOOD_CPU=generic` (armv8.2+dotprod+lse not forced for compiler build); glibc ≥ 2.27 |
| `blood-<ver>-macos-arm64.tar.gz` | macOS 15 arm64 runner | ad-hoc signed, thin-LTO + PGO; requires macOS 15+ |
| `blood-<ver>-windows-x86_64.zip` | `windows.yml` cold bootstrap, experimental | `bin/blood.exe`, `bin/bdev.exe`, `share/blood/...` |
| `UPGRADE.md`, `api-diff.txt`, `api-sigs.tar.gz` (exactly `std.sig` + `pkg.sig`), `SHA256SUMS.txt` | — | metadata assets |

**No `linux-musl` compiler archive exists.** `docs/releasing.md:118-121`: "The archive doesn't run on musl systems such as Alpine. Programs you build link against your own machine's C library." `releases/v0.0.19.md:18`: "Both Linux builds need glibc 2.27+ and Clang 16+; musl is not supported." CLI tools (apps/) built for `linux-x64`/`linux-x64-baseline`/`linux-arm64` target **glibc 2.34+** (`docs/releasing.md:26-29`; `tools/build-linux-tarballs.sh:12-16`).

**No official Docker images exist** in the repo: no `Dockerfile`, no `ghcr.io/anomalyco/blood`, no image publishing in workflows; `docker` only appears for the AlmaLinux sysroot preparation (`tools/prepare-almalinux8-sysroot.sh:1-110`) and security tooling docs. BloodFS's image is its own artifact.

### B.3 What is inside a release archive

From `tools/build-linux-compiler-release.sh:1-50,962-1000,1055-1075` and the macOS job `.github/workflows/compiler-release.yml:1123-1310`:

- Top-level flat layout: `blood`, `blood-dev` (developer utility `bdev`), `std-store/` (sealed precompiled `std`), `share/{migrations,skill}/`, `README.md`, `LICENSE`, `THIRD-PARTY-NOTICES.md`, `UNICODE-LICENSE.txt`, auth/provenance dotfiles (`.archive-sha256`, `.source-repo`; observed installed).
- `std-store/` is produced by the *new* compiler: `blood build --std-store <dir>` after stripping/signing `blood`; it is **sealed against one exact binary** (`docs/releasing.md:106`), is ~184 MiB locally (`du -sh`), and `blood --version` prints its hash: `blood 0.0.24 (store vintage #e480e909)`; `blood --json --version` → `{"ok":true,"version":"0.0.24","compiler":"","store_vintage":"e480e909ff3ee1f9b5d59b2ac315f2281f30f8afe0da5bac00010e0267188aee"}`. The vintage is derived from format constants; `CACHE_FORMAT = 37` in `pkg/core/identity.blood:131`.
- The compiler trusts the bundled `std` proof by file **mtimes**; tar uses pax to keep them, and if lost the user's first check re-verifies `std` (`docs/releasing.md:107-109`; verified by `tools/check-packaged-std.sh`). `std-store/` ships user-writable (0755/0644) so plain `rm -rf` works, but `docs/releasing.md:110` advises keeping an installed one read-only (`chmod -R u+rwX` before deleting).
- Archive normalization: `tar --sort=name --owner=0 --group=0 --numeric-owner --format=posix`, pax timestamps, `gzip -n -9`, `SOURCE_DATE_EPOCH` (default 0) (`build-linux-compiler-release.sh:49,1059-1063`); macOS tar `--format=pax --no-xattrs` (`compiler-release.yml:1252-1254`).
- `share/skill` is generated from `skills/blood/` with `.version`, `std.sig` (7,086 lines, 5,292 `fn` lines) and `pkg.sig` (19,649 lines, 13,856 `fn` lines) indexed by `blood-dev gen-std-sig std|pkg` (`tools/stage-compiler-share.sh`; observed counts). `api-diff.txt` is generated by diffing the previous release's `std.sig`/`pkg.sig` with the new ones (`tools/stage-compiler-share.sh:1399-1440`; `apps/bdev/release/diff.blood`).

### B.4 Runtime dependencies of binaries

**Compiler (`blood`/`blood-dev`):**
- Linux x86_64: dynamic ELF, **glibc ≥ 2.28 runtime with no symbol newer than 2.27** (linked through AlmaLinux 8 sysroot + `tools/linux-glibc228-compat.c` `--wrap` for `posix_spawn_file_actions_addchdir_np`, which also covers static musl callers of the compiler) (`tools/build-linux-compiler-release.sh:11-28`; `docs/releasing.md:115-119`; gate `max_glibc=2.27` at `build-linux-compiler-release.sh:138,1068-1082`). No `DT_RELR` / `GLIBC_ABI_DT_RELR` (gate rejects; loader before glibc 2.36 can't run them; `tools/check-release-tarball.sh:29-36`). Needs Clang 16+ and GNU `ld.bfd` (or `ld.lld`) at build time; the compiler invokes them to compile/link user programs.
- Linux arm64: same glibc floor, cross-built with `ld.lld` + QEMU-smoked on Debian 12/Ubuntu 22.04/AlmaLinux 9/8 (`compiler-release.yml:650-760`).
- `linux-x86_64` declares x86-64-v3 (AVX2/BMI2); machines without AVX2 cannot run it (`tools/check-release-tarball.sh:39-47`; `docs/blood-defaults.md:55-62`). (Only the *tools* line has a `linux-x64-baseline` fallback; the compiler has no baseline archive.)
- macOS arm64: Mach-O arm64, `otool -L` shows **only `/usr/lib/libSystem.B.dylib`** for both `blood` and `blood-dev` (observed on installed v0.0.24); minimum macOS 15.0; ad-hoc signed (`codesign --force --sign - --timestamp=none`).
- Windows x86_64: experimental, `blood.exe` + `bdev.exe` in zip.
- `docs/releasing.md:118-121`: on glibc ≤ 2.28 `std.sys.Command` starting a child in another directory uses `fork`/`chdir`/`execve` fallback because `posix_spawn_file_actions_addchdir_np` is missing; direct `std.sys.actions_dir` callers get `ENOSYS`.

**Programs BloodFS builds:**
- `blood build` emits a normal ELF/Mach-O executable linked by Clang against the host's libc and CRT on the build machine; `docs/releasing.md:121`: "Programs you build link against your own machine's C library." So an Ubuntu 24.04 build (glibc 2.39) will not run on Debian 12 (2.36) or Ubuntu 22.04 (2.35). Build on the oldest supported distro (e.g., `debian:12`/`ubuntu:22.04`) or link statically with musl.
- No OpenSSL or other shared libs unless FFI pulls them. `pkg/tls` is **pure-Blood TLS 1.3 + X.509** ("sans-I/O, over std alone", `pkg/tls/package.blood:1-7`; unaudited, no TLS 1.2, no revocation checks — `docs/blood-defaults.md:141-147`). `pkg/http` depends on `html`, `schedule`, `tls`, `tls.io` only (`pkg/http/package.blood`), so plain HTTP/1.1+HTTP/2 with TLS 1.3 stays FFI-free. OpenSSL + ngtcp2 only enter via `pkg/quic` (`libs: ["ngtcp2", "ngtcp2_crypto_ossl", "ssl", "crypto"]`, `pkg/quic/package.blood:1-12,63`) and `http.h3`. `pkg/bls`/`kzg` link `libblst`, `secp256k1` links its own lib.
- macOS arm64 binaries: `otool -L ./demo` → only `/usr/lib/libSystem.B.dylib` (observed; `tools/build-macos-tarball.sh:14-16` gate).

### B.5 `grants` / `allow_ffi` and linking

- Fetched packages start with **no capabilities and no C calls**: direct deps get only `Dep { caps: [...] }`; transitive needs need a root `Grant { via: ["http","tls"], caps: [...] }`; C code needs `allow_ffi: true` on the `Dep`/`Grant`, and fetched `@export`/`@c_fn` callbacks must be named in `allow_callbacks` (`docs/blood-defaults.md:102-124`; `docs/guide/packages.md:29-32`). This runs trusted native code with full process rights — not a sandbox (`docs/blood-defaults.md:113-114`).
- `package.lock` must not exceed the manifest's grants; `validate_locked_deps`/`validate_locked_callbacks` enforce at check time (`lock.blood:785-925`).
- C build config lives in `ffi: Ffi { symbols: [...], common/macos/linux/windows: Link { c_sources, include_dirs, c_flags, libs, lib_dirs, frameworks, ld_flags } }` (`docs/guide/ffi.md:1-10`; `blood guide ffi`). `rpath`: relative paths refused; `-Wl,-rpath,@loader_path/lib` allowed on macOS; Linux `$ORIGIN` refused (`docs/guide/ffi.md:8`; `releases/v0.0.23.md`). `std.os.Libc` alone still requires `Ffi {}`.
- Adding/removing `caps` in an upstream package is a breaking change for consumers: e.g., v0.0.22 notes `pkg/quic` gained `.Fs`, consumers had to add it to their `Dep` grant (`releases/v0.0.22.md` "Breaking changes"); v0.0.24 notes external `@derive` wrappers need grants and raw `std.tasks.Tasks` ops need `std`/compiler or a local `ffi` package with `needs { std.Unsafe }`.

---

## C. Building in Docker / CI

### C.1 What a build environment must provide

To compile and link BloodFS programs with a pinned Blood toolchain:

- **Blood compiler release archive** matching host platform (`linux-x86_64`, `linux-arm64`, `macos-arm64`) — prebuilt, glibc ≥ 2.27.
- **Clang ≥ 16** (`README.md:56-62`; release build script rejects `< 16` at `build-linux-compiler-release.sh:428-434`; Ubuntu 24.04's clang-18 and `clang-23` from apt.llvm.org are used in Blood's own CI; macOS 15+ Xcode CLT works — Apple clang 21 verified locally for a native build). macOS 15.0 deployment floor (`docs/blood-defaults.md:83-89`).
- **Linker/CRT/headers**: on Linux typically `clang lld binutils libc6-dev` (plus `libclang-rt-dev` only for PGO); Blood's release build container installs `clang lld llvm libclang-rt-dev binutils file gzip tar coreutils ca-certificates` (`.github/workflows/compiler-release.yml:714-741`). `blood` checks/probes Clang's default configuration files (`compiler/drive_core/toolchain/clang_config.blood`), so a clean Clang install is best.
- For cross targets: glibc cross sysroot + `ld.lld` (`docs/targets.md:42`); for musl: `musl-dev`/`musl-tools` or `BLOOD_MUSL_SYSROOT` (`docs/targets.md:15-16,43`).
- Memory: building *Blood itself* needs big runners ("build peaks near 10 GB and focused tests near 12.4 GB", `.github/workflows/ci.yml:21-24`); BloodFS is small. `BLOOD_JOBS` controls compiler workers, `BLOOD_THREADS` runtime pool width (`docs/guide/perf.md:38`).

### C.2 Installing the pinned compiler in CI/Docker without browsing

Three supported mechanisms, all HTTP(S)-to-GitHub/release-service only (CI network is fine; no web-page scraping needed):

1. **`tools/install/install.sh`** (POSIX sh; `--version X.Y.Z` exact, `--repo owner/repo`, `--root DIR` default `$HOME/.blood`, **`--archive FILE` + `--checksums FILE` for a local/offline tarball**, `--no-default` to install without moving default/`bin` symlinks) (`tools/install/install.sh:5-41`). It verifies SHA-256 against `SHA256SUMS.txt` fail-closed **before extracting any bytes**, rejects unsafe archive members (absolute paths, `..`, symlinks/hardlinks/device nodes), extracts into a same-volume staging dir preserving pax nanosecond mtimes, smoke-runs `blood --version`, and publishes atomically under a lock; guard-safe against clobbering `~/.local/bin/blood` (`install.sh:5-27,563-645`). Pinned CI example:
   ```sh
   curl -fsSLO https://raw.githubusercontent.com/anomalyco/blood/v0.0.24/tools/install/install.sh  # or vendor this ~25 KB script in BloodFS
   sh install.sh --version 0.0.24 --root "$HOME/.blood" --no-default
   export PATH="$HOME/.blood/toolchains/v0.0.24:$HOME/.blood/bin:$PATH"
   ```
   For air-gapped/Docker builds, download the archive + `SHA256SUMS.txt` once, commit their SHA-256 (or the archive) to BloodFS, and run `install.sh --version 0.0.24 --archive blood-0.0.24-linux-x86_64.tar.gz --checksums SHA256SUMS.txt --no-default`.
2. **`anomalyco/blood/.github/actions/setup-blood@v<version>`** GitHub Action (`docs/releasing.md:144-150`; `.github/actions/setup-blood/action.yml`). It reads `toolchain:` from root `workspace.blood`/`package.blood` when `version` is omitted, caches `~/.blood/toolchains/v<version>`, and runs `install.sh`. **Caveats found:** it only supports **macOS arm64 and Linux x86_64** (no Linux arm64, `action.yml:163-168`); its package-cache paths are `~/.cache/blood/pkgs` (`action.yml:5,20,181-187`) — **stale** versus the actual default `~/.cache/blood/v1/pkgs` (`docs/blood-defaults.md:119-120`; `docs/guide/packages.md:85`), so package-cache hits are probably misses; and pinning the action by `@v<version>` ties it to the Blood version being installed.
3. **Hand-rolled (what Blood's own release workflow does):** download `https://github.com/anomalyco/blood/releases/download/v<ver>/blood-<ver>-<platform>.tar.gz`, verify its SHA-256 against a digest **committed in BloodFS** (the `.github/release/seed.sh:1-62` pattern; `seed.json` stores tag + per-platform SHA-256), and unpack. This is the most reproducible for BloodFS: a small `ci/blood-toolchain.json` with `{version, sha256: {linux-x86_64, linux-arm64, macos-arm64}}`.

**Multi-stage Dockerfile sketch (glibc build → small runtime):**

```dockerfile
# ---- builder -------------------------------------------------------------
FROM ubuntu:24.04@sha256:<pinned-digest> AS builder
# Clang 16+ and linker/CRT; ca-certificates & git for fetching Blood packages
RUN apt-get update && apt-get install -y --no-install-recommends \
      clang lld binutils libc6-dev ca-certificates git curl \
    && rm -rf /var/lib/apt/lists/*
# Pinned Blood compiler, verified by a digest committed in the BloodFS repo
ARG BLOOD_VERSION=0.0.24
ARG BLOOD_SHA256_X86_64=<sha256 from ci/blood-toolchain.json>
ADD https://github.com/anomalyco/blood/releases/download/v${BLOOD_VERSION}/blood-${BLOOD_VERSION}-linux-x86_64.tar.gz /tmp/blood.tar.gz
ADD https://github.com/anomalyco/blood/releases/download/v${BLOOD_VERSION}/SHA256SUMS.txt /tmp/SHA256SUMS.txt
RUN echo "${BLOOD_SHA256_X86_64}  blood-${BLOOD_VERSION}-linux-x86_64.tar.gz" > /tmp/want \
 && grep -F "blood-${BLOOD_VERSION}-linux-x86_64.tar.gz" /tmp/SHA256SUMS.txt | diff - /tmp/want \
 && mkdir -p /opt/blood && tar -xzf /tmp/blood.tar.gz -C /opt/blood \
 && chmod -R u+rwX /opt/blood/std-store \
 && /opt/blood/blood --version
ENV PATH=/opt/blood:$PATH \
    BLOOD_CPU=generic \
    BLOOD_OBJ_CACHE=0 \
    BLOOD_TOOLCHAIN_REPO=anomalyco/blood
WORKDIR /src
COPY . .
# Need network here unless the build context ships a pre-seeded package cache
RUN blood pkg fetch && blood --frozen check && blood test --release \
 && blood build --release --target x86_64-unknown-linux-gnu bloodfs.main -o /out/bloodfs
# ---- runtime -------------------------------------------------------------
FROM debian:12-slim@sha256:<pinned-digest>   # or gcr.io/distroless/cc-debian12 for glibc builds
COPY --from=builder /out/bloodfs /usr/local/bin/bloodfs
EXPOSE 9000
ENTRYPOINT ["/usr/local/bin/bloodfs"]
```

Notes: `ADD <url>` needs BuildKit network; for hermetic builds copy the archive from the build context and `sha256sum -c`. If you choose **static musl**, the runtime stage can be `FROM scratch` (plus `/etc/ssl/certs` only if the emulator ever makes outbound TLS calls; it should not need to) and the builder stage adds `musl-tools`/a musl sysroot and builds `--target x86_64-unknown-linux-musl`. Beware `COPY`/layer round-trips losing `std-store` proof mtimes: harmless (first check re-verifies std, slower) but test for it; `install.sh --archive` preserves them.

### C.3 `BLOOD_CPU` semantics and defaults

`docs/blood-defaults.md:6-13,55-80`; `compiler/emit/cc/flags.blood:26-66`:

| Target | Default CPU flag | With `BLOOD_CPU=generic` |
|---|---|---|
| x86-64 (Linux, Windows, macOS) | `-march=x86-64-v3` (AVX2, Haswell/Zen+) | no optional flag (baseline x86-64) |
| Linux arm64 | `-march=armv8.2-a+dotprod+lse` (Graviton2/Pi 5+) | no optional flag |
| Windows arm64 | `-march=armv8-a+lse+crypto` | no optional flag |
| macOS arm64, simulators | `-mcpu=apple-m1` | no optional flag |
| WebAssembly | `-msimd128` | omits `-msimd128` (keeps bulk-memory, mutable-globals, sign-ext, saturating-conv) |

Other values: `none` = same as `generic`; a leading `-` (e.g., `-march=armv8-a+crypto`, `-mno-sha`) passes verbatim to Clang; otherwise `-march=<x>` on x86-64, `-mcpu=<x>` on arm64, `-m<x>` on wasm. Cross-architecture builds ignore `BLOOD_CPU` except `generic` and wasm features (`docs/blood-defaults.md:64-72`). In practice: a BloodFS binary built with defaults on x86-64 Linux **will not start on pre-AVX2 CPUs** (e.g., older CI runners, `qemu64`), so release binaries for a local-dev/CI emulator should use `BLOOD_CPU=generic` (observed on macOS: default build 152,897 bytes vs generic 135,545 bytes; both run).

### C.4 Cross-compiling

- `--target` accepts short names or LLVM triples (`docs/targets.md:1-31`): `linux-x64`, `linux-arm64`, `macos-arm64`, `macos-x64` (cross-only, no staticlib), `windows-x64/arm64` (experimental), `wasm32-*`, Apple mobile, `android-arm64`; **musl targets are triple-only** (`x86_64-unknown-linux-musl`, `aarch64-unknown-linux-musl`).
- **From macOS to Linux: does not work out of the box.** Local test on this Mac (Apple clang 21, no `ld.lld`, no Linux sysroot): `blood build app_demo.main --target linux-x64` failed at link because the compiler used Apple's `ld` (`ld: unknown options: --hash-style=gnu …`); `--target x86_64-unknown-linux-musl` failed (`error: native link failed … errno 1`). The documented route is a Linux sysroot plus a `BLOOD_CC` wrapper named `clang`/`<triple>-clang` passing `--target=<triple> --sysroot=<dir>` (and lld) (`docs/targets.md:42`). In practice Blood's own `linux-arm64` archive is cross-built **on Linux x86_64** with `clang`, `lld`, `qemu-user`, `libc6-arm64-cross` (`compiler-release.yml:1006-1095`; `build-linux-compiler-release.sh:10-28`). **Recommendation:** build Linux binaries on Linux (Docker/buildx with an arm64 builder, or native arm64 runners), macOS binaries on macOS.
- `macos-x64` cross-compilation from arm64 succeeded locally (`ok: built app_demo.main -> ./demo-x64`), consistent with `docs/targets.md:12`.
- Wasm needs `wasm-ld`; Apple mobile targets emit only `staticlib`/`ir` (SDK env vars like `BLOOD_IOS_SDK`) (`docs/guide/ffi.md:45-55`).

### C.5 Static / musl feasibility for BloodFS

- Targets `x86_64-unknown-linux-musl` and `aarch64-unknown-linux-musl` emit `exe`, `staticlib`, `ir`, are cross-compile targets, and need `musl-dev` headers/libc or `BLOOD_MUSL_SYSROOT` (`docs/targets.md:15-16,43`). Linker invocation pins the musl CRT/libc and passes **`-static`**; non-executable link kinds on musl fail with `musl targets support static executables only` (`compiler/drive_core/toolchain/link_exec.blood:133-156`). Missing CRT/libc error: `missing musl CRT or static libc for <triple>: install musl-dev … or set BLOOD_MUSL_SYSROOT to a musl sysroot containing usr/lib/$arch-linux-musl/crt1.o and libc.a`. C sources are isolated with `-nostdlibinc -isystem <musl include>` (`musl.blood:1-3,688`). Our macOS attempt failed before compiling (no musl headers/sysroot), as expected.
- Because the compiler archive itself is glibc-only, **build the musl binary from a glibc Linux builder** (e.g., `ubuntu:24.04` or `debian:12` with `musl-tools`/`musl-dev`, or an official musl cross sysroot via `BLOOD_MUSL_SYSROOT`), not inside Alpine.
- **Caveats:** (1) any FFI dependency that links dynamic C libraries (`pkg/quic` → OpenSSL/ngtcp2, `pkg/bls/kzg` → libblst, `ui` → X11/GTK/etc.) breaks a pure static link unless those libs are available as static musl archives; BloodFS's needed stack — `pkg/http`, `pkg/tls`, `pkg/tls.io`, `pkg/html`, `pkg/schedule`, `pkg/xml`, `pkg/toml`, `pkg/config`, `pkg/time`, `std.crypto`, `std.enc`, `std.json` — is **pure Blood, zero FFI** (`pkg/tls/package.blood`, `pkg/http/package.blood`, `pkg/xml/package.blood`, `pkg/toml/package.blood`, `pkg/config/package.blood` "No FFI", `pkg/time/package.blood` "Zero unsafe, zero FFI"). (2) Static musl binaries have no glibc NSS/nsswitch; DNS uses musl's resolver reading `/etc/resolv.conf` (fine in containers), and time-zone loading needs tzdata files if used. (3) `BLOOD_CPU=generic` still recommended unless you gate on x86-64-v3. (4) BloodFS's own acceptance tests should run the musl binary under CI (and under `qemu-aarch64` when cross-built from x86_64, as Blood does for its arm64 tarballs).
- **Verdict:** FFI-free BloodFS + pure-Blood HTTP/TLS stack ⇒ a single static musl binary per arch (`scratch`/`distroless/static` runtime image, no glibc version matrix) is the cleanest Docker story; keep a glibc build as a fallback/for FFI experiments.

### C.6 Caching, network needs, build-time env vars

- **Cache layout (v0.0.23+):** `~/.cache/blood` (`$XDG_CACHE_HOME/blood`; Windows `%LOCALAPPDATA%\blood\cache`), override `BLOOD_CACHE_DIR` (absolute, outside checkout); `v1/ws/<key>/f<CACHE_FORMAT>/` per-checkout store, `v1/pkgs/` read-only package cache, `objs/` object cache, `v1/bin-id`, `locks`, `toolchain/{k2-cc,derived,pgo}`. Auto-prune keeps 10 GiB (`BLOOD_CACHE_MAX_GB`; `0/off/none` disables) and does **not** prune `v1/ws/` or external `BLOOD_PKG_CACHE`/`BLOOD_OBJ_CACHE` (`docs/compiler-workflow.md:113-140`; v0.0.23 notes). `rm -rf .blood` no longer frees cache; `.gitignore` generated by `blood new` still lists `.blood/` (observed) — do **not** cache `.blood/` in CI. Cache `BLOOD_CACHE_DIR` (or at least `~/.cache/blood/v1/pkgs`) keyed on toolchain version + `package.lock` hash.
- **Network at build time:** `blood pkg fetch` talks to GitHub over HTTPS via `git` (hardened; no hooks/submodules; `replace` refs disabled since v0.0.23); `blood pkg fetch --frozen`/`--offline` never touches network and requires a warm cache; `blood check/test/build` never auto-fetch. `blood toolchain install`/`blood update` are the only other network users, and `blood update` is opt-in only. No telemetry (`README.md:64`). CI can therefore be made offline after toolchain install + `blood pkg fetch`.
- **Build-time env vars (BloodFS-relevant; Blood classifies 94 `BLOOD_*` knobs in `compiler/drive/env_knobs.blood:83-170`):**

| Variable | Role |
|---|---|
| `BLOOD_TOOLCHAIN` (`X.Y.Z` / `local`), `BLOOD_TOOLCHAIN_ACTIVE`, `BLOOD_TOOLCHAIN_AUTO`, `BLOOD_TOOLCHAIN_REPO`, `BLOOD_RELEASE_REPO` | Toolchain dispatch/install (`docs/guide/packages.md:83`) |
| `BLOOD_OFFLINE`, `BLOOD_RELEASE_URL` | Update/install offline + release endpoint override |
| `BLOOD_CPU`, `BLOOD_CC`, `BLOOD_LD`, `BLOOD_DIRECT_LD`, `BLOOD_LIBLLVM`, `BLOOD_LLVM_BIN`, `BLOOD_MUSL_SYSROOT`, `BLOOD_NATIVE_TARGET`, `BLOOD_MACOSX_SDK` (ignored by linker), `ANDROID_NDK_HOME`/`ANDROID_HOME`/`BLOOD_WASM_LD` | Codegen/link target selection (`compiler/emit/env_knobs`, `docs/targets.md`) |
| `BLOOD_LTO`, `BLOOD_NO_LTO`, `BLOOD_PGO_GENERATE`, `BLOOD_PGO_USE`, `BLOOD_NO_RELR`, `BLOOD_OBJ_CACHE`, `BLOOD_JOBS`, `BLOOD_THREADS`, `BLOOD_JOBSERVER` | Optimization/parallelism/link behavior (release script exports `BLOOD_OBJ_CACHE=0` for cross-ISA artifacts) |
| `BLOOD_CACHE_DIR`, `BLOOD_CACHE_MAX_GB`, `BLOOD_PKG_CACHE`, `BLOOD_PKG_OFFICIAL_REPO`, `BLOOD_PKG_ALLOW_LOCAL` | Caches/registry mirror |
| `BLOOD_STD_STORE` | Path/disabled prefab std; a path is cleared when dispatch execs another toolchain |
| `BLOOD_CODESIGN`, `BLOOD_KEEP_SYMS`, `BLOOD_BACKTRACE`, `BLOOD_RT_{SCRUB,NOCACHE,GUARD}`, `BLOOD_ASAN/…` | Debug/signing/runtime diagnostics |
| `MACOSX_DEPLOYMENT_TARGET`, `CLANG_NO_DEFAULT_CONFIG` | macOS floor override (≥ 14.4, default 15.0), Clang config probe control |
| `BLOOD_VERIFY`, `BLOOD_VERIFY_INCREMENTAL`, `BLOOD_SEED_BATCH`, `BLOOD_TEST_*` | Testing/proving knobs |

  For hermetic CI, set `BLOOD_OFFLINE=1` after fetching and avoid unknown `BLOOD_*` variables (daemon routing treats unknown ones as bypass; test verdict caching ignores unrelated `BLOOD_*` only if listed).

- **How Blood's own CI builds/caches** (for ideas, not copyable wholesale): `compiler-release.yml` builds Linux in a digest-pinned `ubuntu:24.04` container with `clang lld llvm libclang-rt-dev`, using the pinned seed from `.github/release/seed.json` fetched by `seed.sh` (curl → SHA-256 check); macOS on `macos-15` with thin-LTO + PGO; arm64 cross-built with qemu; `ci.yml` restores exact-key caches of Stage-1 binaries and LLVM 23 apt packages only on same-repo PRs, builds cold on `dev`/schedule, and runs a public API-diff gate on every PR (`ci.yml:1232-1290`). Release jobs hold no secrets; publish jobs read only `.github/release/` and treat build artifacts as data, checking all digests before/after upload (`compiler-release.yml:17-24`; `docs/releasing.md:124-130`).

### C.7 Reproducibility concerns

- Blood itself states its builds "are not byte-for-byte reproducible" (`releases/v0.0.19.md:14`). Release archives are normalized (sorted members, 0/0 owners, pax mtime = `SOURCE_DATE_EPOCH`, `gzip -n`, stripped, single `NT_GNU_BUILD_ID` checked at `build-linux-compiler-release.sh:929-958`), but PGO profiles are recorded from multi-threaded runs — "no two are alike: it's the only build input that can't be recreated" (`:876`), and the build work directory path feeds every object's cache key (`:492`).
- For BloodFS the practical reproducibility unit is: **pinned toolchain archive SHA-256 + pinned base image digest + committed `package.lock` (blake3 tree hashes) + fixed `BLOOD_CPU` + `BLOOD_OBJ_CACHE=0` + pinned Clang/linker (container digest)**. A tiny native macOS test (`blood build` twice in the same directory) produced byte-identical binaries (`shasum` prefix `393a78699d7a64ea2b8790ea`); changing `BLOOD_CPU=generic` changed bytes and size as expected. Do not promise bit-for-bit across machines without pinning the C toolchain; verify by comparing SHA-256 across two builders in CI if you want that claim.
- The compiler–`std-store` pair is sealed; never copy a `std-store` between toolchain versions or machines expecting a match, and don't mix `share/` from one version with the binary of another.
- `blood --version` alone is insufficient to pin provenance for non-release builds (same version string after tag). Record the release tag + archive SHA-256 (and `blood --json --version`'s `store_vintage`) in BloodFS build metadata.

---

## D. What actually changes between Blood releases

### D.1 Observed cadence and change types

- Cadence: daily-or-faster tags (see §B.1), ~200–1,150 commits per release. `releases/v0.0.24.md` was not present as a file in the working tree's `releases/` at `HEAD` (only `v0.0.19`–`v0.0.23` plus `migrations/to-0.0.24.blood`; the v0.0.24 tag tree has `releases/pending/` and `releases/migrations/to-0.0.24.blood`, and `git ls-tree v0.0.24 releases/` lists no `v0.0.24.md`), while the installed `share/migrations/UPGRADE.md` is the authoritative 0.0.24 note (its SHA-256 is listed in the release assets once published).
- Breaking-change categories seen across `UPGRADE.md` and `releases/v0.0.19..23.md`:
  - **Language/ownership/visibility enforcement**: `priv` field reads enforced across packages (0.0.22); owning parts from borrowed values need `.clone()`, read-only slice writes refused (0.0.24); `Self`/primitive type names rejected (0.0.24); non-place `mut` args refused (0.0.23); external namespaces must declare `namespace <pkg>` (0.0.23); sealed `priv` enums/traits, verified witness impls (0.0.24); `flip-visibility` (private-by-default cutover) reserved (0.0.23 notes).
  - **Effect/grant model tightening**: derived wrappers needing grants; `std.tasks.Tasks` lifecycle ops restricted; `pkg/quic` gained `.Fs` (0.0.22); C callbacks restricted to root `allow_callbacks`.
  - **std/pkg API churn**: removals and renames (0.0.21 removed `std.sync.Mutex.with_try`, `std.meta.value_stack`, 10 low-level pkg items; 0.0.23 moved HTML builder to `pkg/html`; 0.0.24 removed `http.Pool`/`FetchRequest`/`http.HTML` types, moved `ui.motion` → `pkg/motion`, `otel.TraceId` → `std.log.TraceId`, split `binfmt.IsaKind`, added `PrivateAddress` to `http.RequestError`, added `NotPermitted` to `std.sys.IoKind`, added `Bin` variants to `mermaid.Diagram` — exhaustive `match` breaks).
  - **Tooling/CLI contract**: `blood lint --json` schema changed to `{schema_version: 1, findings}`; unknown `blood-lint.json` keys exit 2; `--frozen` redefined as `--locked` + `--offline` with caching (0.0.24); `blood rewrite --to` introduced (0.0.24), `--pass` (0.0.23); `blood --version` hash omission (0.0.24).
  - **Cache/store formats & pins**: `CACHE_FORMAT` 33→34 (0.0.22) →36 (0.0.23) →37 (0.0.24); `SIG_HASH_DOMAIN` v15→v16 (0.0.22); `seal` v35; workspace cache moved from `<repo>/.blood/` to `~/.cache/blood/v1/ws/` (0.0.23); Git dependency receipt domains bumped (0.0.23); `OLDEST_CHECKOUT_PIN` 0.0.20→0.0.23→0.0.24.
  - **Platform floors**: Apple deployment targets rose (iOS/tvOS/Catalyst 17.4, 0.0.23); macOS floor 15.0 with `MACOSX_DEPLOYMENT_TARGET` minimum 14.4.
  - **Runtime behavior**: uncaught `main` failures print only error type name (0.0.23); relative rpaths refused (0.0.23).
- Upstream also fixes previously released behavior in-tree without a version bump: #6931 (`BLOOD_OFFLINE` in `toolchain install`) is in `HEAD` but not in the v0.0.24 binary (§A.2). This is the core reason to build releases only from tags and to treat `HEAD` as "next version, unreleased".

### D.2 Anatomy of `api-diff.txt` (v0.0.24 installed)

- Generated by `blood-dev release-diff --old <prev std.sig> --old <prev pkg.sig> --new <new std.sig> --new <new pkg.sig>` (`tools/stage-compiler-share.sh:1410-1430`; `apps/bdev/release/diff.blood:1-11,205-290`). Signature lines are the one-line public index produced by `blood-dev gen-std-sig std|pkg` (e.g., `fn std.Map.union_with<K: std.Eq + std.Hash, V>(move a: Map<K, V>, …) -> Map<K, V>`).
- Format (`apps/bdev/release/diff.blood:159-180`):
  ```
  # api-diff: 711 removed, 2237 changed, 210 added

  ## Removed (711)
  - const http.FETCH_REDIRECTS: u8 = 5
  …
  ## Changed (2237)
  - struct http.Config { pub max_body: u64 = 1048576, … }
  + struct http.Config { max_body: u64 = 1048576, … }
  …
  ## Added (210)
  + fn …
  ```
  Identity key = declaration kind + qualified name (or full `impl` line); modifiers `pub/linear/shareable/extern` stripped; lines grouped by key, so enum variants/fields changing show as a `-`/`+` pair under **Changed**.
- **Measured composition of the 0.0.24 diff** (local analysis):

| Section | Count | Breakdown |
|---|---|---|
| Removed | 711 | 553 `ui.*`; 42 `verify.*`; 39 `otel.*`; 28 `kmeans.*`; 23 `http.*`; 11 impls; 7 `image.*`; 4 `vt.*`; 2 `std.sys.*`; … — by kind: 493 `fn`, 97 `const`, 78 `struct`, 32 `enum`, 11 `impl` |
| Changed | 2,237 pairs | 2,160 `struct`, 61 `fn`, 14 `enum`, 2 `const`; **727 pairs are cosmetic only** (`pub ` elision in rendered structs / trailing commas); **609 structs became `{ .. }`** (private fields hidden); **901 real signature changes** (top: `ui` 256, `audio` 100, `binfmt` 51, `math` 37, `proto` 29, `mermaid` 27, `http` 24, `git` 23, `mcp` 23, `otel` 19, `gpu` 18, `diff` 16, `tls` 16, `std.perf` 15, `std.sys` 13, `bsqlite` 12) |
| Added | 210 | `terminal` 76, `ui` 55, `log` 21, `mermaid` 11, `std.log` 5, `std.meta` 4, `http` 2, `color` 2, `gpu` 2, … — 115 `fn`, 41 `const`, 17 `struct`, 17 `enum`, 14 `impl` |

- Real changes that would hit an S3/R2 emulator built on Blood, as examples:
  - `enum http.RequestError` gained `PrivateAddress { host: str, addr: str }`; `enum http.FetchError` dropped `Downgrade`/`TooManyRedirects` variants; `http.Pool`, `http.FetchRequest`, `http.FetchReply`, `http.from_fetch_headers` removed. Exhaustive `match` on these enums breaks; callers of `http.Pool` break.
  - `enum std.sys.IoKind` gained `NotPermitted`; `std.sys.TELEMETRY_CLOCK_*` consts removed.
  - `http.ServerConfig`, `http.Config`, `http.ClientRequest`, `http.ClientResponse`, `http.RequestMeta`, `http.With<T>` show as *Changed* but mostly only the rendering changed (fields remain public; private parts collapsed to `..`). `http.ServerHandle`/`TestServer` etc. show `{ .. }` because they hold only private state.
  - `tls.*` 31 removals/16 real changes (mostly `tls.io`/HPKE/keyshare internals; most remain API-level churn for TLS-using code).
- `api-sigs.tar.gz` carries the full `std.sig` + `pkg.sig` for each release, so BloodFS can diff *any two releases'* filtered signatures offline without building Blood.

### D.3 Can `api-diff.txt` drive an automated breaking-change gate?

**Blood's own gate** (worth copying the idea): every PR runs "Gate 4 — Public API diff (std/pkg)": `blood-dev gen-std-sig std|pkg` on base and head → `blood-dev ci api-diff --old-std … --new-std … --old-pkg … --new-pkg … [--upgrade UPGRADE.md releases/pending/*.md] [--strict]` (`.github/workflows/ci.yml:1232-1290`). `ci api-diff` requires that every removed/changed symbol from `## Removed`/`## Changed` be mentioned in the upgrade notes (identifier-boundary search; qualified name required when leaf names collide), exits 1 for undocumented breaking symbols in `--strict` mode, 2 on usage/parse errors (`apps/bdev/ci/api_diff.blood:1-10,268-328`). The release notes drafting helper (`blood-dev release-diff --draft --from vTAG --root . --out DIR`) auto-tags removed items, changed enums ("breaks exhaustive match"), and other changed signatures as `Breaking:` lines and extracts `Breaking:` git trailers (`apps/bdev/release/diff.blood:181-200,347-380`).

**For BloodFS:** do **not** gate on the global `api-diff.txt` directly: 553/711 removals are `ui.*`, 727/2237 changed are cosmetic, and BloodFS doesn't use most packages. Instead:

1. Define the **BloodFS surface** = package prefixes it actually imports (expected: `std.enc`, `std.crypto`, `std.hash`, `std.json`, `std.time`?, `std.sys`/`std.os`/`std.fs`, `std.log`, plus `http`, `tls`, `tls.io`, `html`, `schedule`, `xml`, `toml`, `config`, `time`; test-only `verify`). A checked-in list in BloodFS (e.g., `ci/blood-surface.txt`).
2. On each candidate release, fetch that release's `api-sigs.tar.gz` (or read the installed toolchain's `share/skill/{std,pkg}.sig`), filter lines whose qualified name starts with one of those prefixes, and diff old vs new with the **new toolchain's `blood-dev release-diff --old … --new …`** (the same engine; deterministic keying). Optionally normalize cosmetic `pub`/trailing-comma noise before classifying.
3. Classify each Removed/Changed entry for the surface: removals and changed `enum`/`fn` signatures ⇒ **hard review gate** (CODEOWNERS + upgrade note). Changed structs from `pub`-elision or `{ .. }` hiding private fields ⇒ informational. Missing `Grant`/cap changes don't appear in `api-diff.txt` at all (they are in `package.blood`), so also diff `package.blood` of each used package between tags (esp. `caps`, `ffi`, `deps`) — another automated check.
4. Always run the authoritative gates: `blood --frozen check`, `blood test`, `blood build` on the candidate compiler with the candidate lock; compile errors are the ground truth for renames/removals, and the contract suite catches behavioral breaks `api-diff` cannot see (e.g., `http` server behavior, TLS changes, header/limit defaults).

---

## E. Concrete recommendations for the BloodFS upgrade pipeline

### E.1 Pinning (what BloodFS commits and how CI installs it)

1. **Root `workspace.blood`** (single source of truth; members as small workspace packages, e.g., `["bloodfs", "platform"]` or just `["bloodfs"]`):
   ```blood
   Workspace {
       members: ["bloodfs"]
       toolchain: "0.0.24"        // bump only in upgrade PRs; no leading "v"
   }
   ```
   Add `BLOOD_TOOLCHAIN`/auto-download nowhere in the repo. Developers with a global `blood` get automatic dispatch to `~/.blood/toolchains/v0.0.24/blood` (prompting once if interactive); CI never prompts.
2. **`ci/blood-toolchain.json`** (mirrors upstream `seed.json`): `{ "version": "0.0.24", "sha256": { "linux-x86_64": "…", "linux-arm64": "…", "macos-arm64": "…" } }`. Every CI job/builder installs via `install.sh --version <v>` (or `--archive`+`--checksums` from a cached artifact) and verifies the archive SHA-256 against this file. Never install `latest`, never `blood update` in CI, never build from a Blood source checkout for a BloodFS release.
3. **`package.blood`** uses `source: .Blood` for upstream packages (`http`, `tls`, `tls.io`, `html`, `schedule`, `xml`, `toml`, `config`, `time`; `verify` in `test_deps`), declares per-dep `caps` and root `grants`, and **commits `package.lock`**. CI: cache `~/.cache/blood/v1/pkgs` keyed on `hash(package.lock)`; run `blood pkg fetch --frozen` first (fails closed if cache/lock mismatch), then `blood --frozen check`, `blood --frozen test`. `--frozen` = locked + offline + read-only on packages, so a stale lock or missing cache fails instead of silently fetching.
4. **Lock policy:** `package.lock` changes only in dependency/upgrade PRs; a separate `lock-check` job runs `blood pkg lock --frozen` (or `blood pkg update --dry-run`) to prove the lock matches the manifest and toolchain tag; no other PR may touch it. Never use `blood pkg update --frozen` (refused).
5. **`.Git` vs `.Blood`:** default `.Blood` (lockstep with the compiler tag; works with `blood rewrite --to`/`api-sigs`). Use `.Git { url, rev: "<40-hex>", path: "pkg/<name>" }` only for a deliberately pre-release fix (canary branch), never in released tags. Use `.Path`/workspace members only for vendored code (below) or BloodFS's own modules.
6. **Platform matrix for the pinned version:** pin only versions that ship all three POSIX archives (`linux-x86_64`, `linux-arm64`, `macos-arm64`) — currently yes for v0.0.20+; check `SHA256SUMS.txt` presence before adopting a tag. Do not plan to run the compiler on Alpine; build musl outputs from a glibc builder.
7. **Container/tooling pin:** builder image pinned by digest (e.g., `ubuntu:24.04@sha256:…` or `debian:12@sha256:…`) providing Clang ≥ 16 + lld/binutils/libc6-dev; don't float `apt-get install clang` (Clang major bumps can change codegen/link behavior); if using PGO/LTO, pin `llvm`/`libclang-rt` too. Note the toolchain archive's glibc floor (2.27) allows Debian 12/Ubuntu 22.04/24.04/AlmaLinux 8+ builders.

### E.2 Dependency strategy (own repo, mirror, or vendor)

| Strategy | When | How | Risks |
|---|---|---|---|
| `.Blood` + committed `package.lock` + pre-seeded `BLOOD_PKG_CACHE` | **Default** for releases | CI fetches once on a cache miss (`blood pkg fetch`), archives `~/.cache/blood/v1/pkgs`; offline jobs run `blood pkg fetch --frozen` | Needs network on first build of a new toolchain; lock bumps every Blood upgrade |
| Internal mirror via `BLOOD_PKG_OFFICIAL_REPO=https://…/blood.git` (or `file://` clone in image) | Air-gapped CI or supply-chain control | Mirror must carry `vX.Y.Z` tags; lock still pins commits+blake3 | Mirror sync lag; lock's `url` stays canonical official URL (good) |
| `.Git { rev }` per-dep pin | Canary/tracking a between-release fix | Replace `.Blood` sources for those deps with full lowercase SHA + `path`; `blood pkg lock` | `blood rewrite --to` / `pkg update` won't move them automatically; must track upgrades by hand; not for releases |
| **Vendor a slice** of MIT `pkg/*` into BloodFS repo as workspace members (keep `pkg/<name>/…` layout) | Only if upstream churn or removal blocks a BloodFS release (e.g., `http.Pool` removal, `tls` redesign, or package deletion) | Copy needed packages + their transitive deps + `verify` (for tests) into BloodFS; keep `pkg/<name>` paths so manifest `batches`/`unloaded` globs still match; root `caps`/`grants` stay in BloodFS; add `THIRD-PARTY-NOTICES` entry | Frozen at one Blood version; must re-sync/recompile every compiler upgrade; loses upstream security fixes; packages are pre-alpha and may depend on exact std internals |

Concretely for BloodFS, the pure-Blood slice `http`, `tls`, `tls.io`, `html`, `schedule`, `xml`, `toml`, `config`, `time` is small enough to vendor if ever needed; avoid `quic`/`ui`/`bls` (FFI/native/OpenSSL) so the static-musl option stays open.

### E.3 A thin "compat/platform" boundary inside BloodFS

Keep upstream-churn surface tiny and owned:

- `platform/http_server.blood` — wraps `http` server accept/loop, request/response types, header limits, body readers/writers, graceful shutdown. Everything S3 needs from `http` goes through ~a dozen `pub fn`s with BloodFS-owned request/response structs.
- `platform/codec.blood` — wraps `std.crypto` (HMAC-SHA256, SHA-256, MD5 if AWS-compat needs it), `std.enc` (hex, base64, percent-encoding), `std.json`/`pkg/xml` for the few JSON/XML needs (R2 XML is bespoke; consider hand-rolled emitters on `std.bytes.Bytes`), HTTP date formatting (wrap `std.time`).
- `platform/fs.blood`, `platform/env.blood`, `platform/clock.blood` — small wrappers around `std.sys.Fs`, `std.sys.Env`, `std.time`, `std.sys.Random`; inject via `needs {}`/`provide` so tests use `MemFs`, `Clock.Test`, `Env.Test` (`docs/guide/testing.md`), and so upstream signature changes touch one file.
- `platform/errors.blood` — **map every foreign error enum with exhaustive `match` here**, never elsewhere (e.g., `std.sys.IoKind`, `http.RequestError`, `tls.Error`). Foreign enums gaining variants is the most common mechanical break (`NotPermitted`, `PrivateAddress`, `FetchError` changes in v0.0.24).
- Put the API-surface gate list (`ci/blood-surface.txt`) next to it and generate it from actual imports via `rg '^(use|std\.|http\.|tls\.)'` or `blood map`.
- BloodFS-owned invariants stay independent of Blood types: S3/R2 wire XML, SigV4, key/metadata validation, ETag/multipart semantics, on-disk data-dir format (write it with `std.bytes`/explicit little-endian packing and your own version header), CLI parsing/output.

### E.4 Upgrade runbook (exact commands) and rollback

Create `scripts/blood-upgrade.sh` implementing this on a clean branch; every step is checkable in CI.

```sh
# 0. Preconditions: clean git tree; branch cut from main; know OLD and NEW (X.Y.Z, no "v")
git switch -c upgrade/blood-$NEW
# (network allowed here) install the target compiler side-by-side; do not change default yet
sh tools/install/install.sh --version "$NEW" --root "$HOME/.blood" --no-default
NEW_BLOOD="$HOME/.blood/toolchains/v$NEW/blood"
export BLOOD_TOOLCHAIN_REPO=anomalyco/blood

# 1. Read the release notes and metadata shipped in the toolchain
less "$HOME/.blood/toolchains/v$NEW/share/migrations/UPGRADE.md"
less "$HOME/.blood/toolchains/v$NEW/share/migrations/api-diff.txt"
ls   "$HOME/.blood/toolchains/v$NEW/share/migrations/"     # to-$NEW.blood, ...
less "$HOME/.blood/toolchains/v$NEW/share/skill/SKILL.md"

# 2. API-surface gate: filter old/new std.sig+pkg.sig to BloodFS's package list and diff
#    (use the new release's blood-dev; old sigs from the old toolchain's share/skill)
SURF=ci/blood-surface.txt   # e.g. grep -E '^(fn|struct|enum|const|trait|service|impl) (http|tls|tls\.io|html|schedule|xml|toml|config|time|std\.(sys|os|enc|crypto|hash|json|time))\.'
for v in "$OLD" "$NEW"; do
  d="$HOME/.blood/toolchains/v$v/share/skill"
  { grep -E "$(cat "$SURF")" "$d/std.sig"; grep -E "$(cat "$SURF")" "$d/pkg.sig"; } > "/tmp/surface-$v.sig"
done
"$HOME/.blood/toolchains/v$NEW/blood-dev" release-diff --old /tmp/surface-$OLD.sig --new /tmp/surface-$NEW.sig \
  | tee docs/upgrades/blood-$NEW.surface-diff.txt     # review every Removed / Changed enum/fn

# 3. Upgrade Blood deps first (new compiler version -> new release tag in package.lock)
BLOOD_TOOLCHAIN=local "$NEW_BLOOD" pkg update --dry-run     # inspect; must have no --frozen
BLOOD_TOOLCHAIN=local "$NEW_BLOOD" pkg update
"$NEW_BLOOD" pkg fetch                                      # populate cache with new tag trees
#    If new packages were introduced by migrations (e.g. motion/gpu/color-style moves), add them:
#    "$NEW_BLOOD" pkg add <name> ; "$NEW_BLOOD" pkg lock

# 4. Bundled migrations + pin bump (preview, then apply on clean git tree)
BLOOD_TOOLCHAIN=local "$NEW_BLOOD" rewrite --to "$NEW" --from "$OLD"
BLOOD_TOOLCHAIN=local "$NEW_BLOOD" rewrite --to "$NEW" --from "$OLD" --apply
#    (--to bumps toolchain: in workspace.blood unless --in is passed; refuses bridge/Replace boundaries early)

# 5. Lint autofixes (writes immediately; abort on failed re-check; not allowed with --frozen)
"$NEW_BLOOD" lint --fix --dry-run
"$NEW_BLOOD" lint --fix

# 6. Verify with the pin in force (dispatch now selects $NEW automatically)
blood --version                                   # must print blood $NEW (...)
blood --frozen check
blood --frozen test
blood lint
#    Build matrix (host + release targets):
BLOOD_CPU=generic blood build --release bloodfs.main -o /tmp/bloodfs-linux-amd64            # on Linux x86_64
BLOOD_CPU=generic blood build --release bloodfs.main --target aarch64-unknown-linux-gnu -o /tmp/bloodfs-linux-arm64   # on Linux x86_64 w/ cross sysroot + lld (or native arm64 runner)
BLOOD_CPU=generic blood build --release bloodfs.main --target x86_64-unknown-linux-musl -o /tmp/bloodfs-linux-amd64-static   # optional static
#    Contract gate: S3/R2 wire suite, CLI golden tests, data-dir compat fixtures (old dir -> new binary, new dir -> old binary in rollback test), Docker smoke.

# 7. Commit in one reviewable PR (pin + lock + migrations + lint + surface diff report)
git add -A && git commit -m "upgrade(blood): $OLD -> $NEW"
```

Notes and pitfalls:
- Run step 3 with the **new** binary and `BLOOD_TOOLCHAIN=local` (or `BLOOD_TOOLCHAIN=$NEW`), because invoking bare `blood` while the manifest still pins `$OLD` dispatches to the old compiler — and if `$OLD < OLDEST_CHECKOUT_PIN` (very likely: upstream just raised it to 0.0.24) it refuses outright. This mirrors upstream `UPGRADE.md`'s `export BLOOD_TOOLCHAIN=local` sequence.
- `blood rewrite --to` applies `(from, to]` bundled migrations and **stops early** at a `bridge: true` release or a `.Replace` step (`RewriteSummaryJson.requested_to` in `--json`); check the output for `requested_to` and repeat from the reached version once you've validated, or target the bridge version first. Warnings/notes (`.Note`) are printed and should be triaged, not blindly ignored; `--json` gives `blocked: [...]`, `notes: [...]`, `files: [...]` for parsing (`compiler/drive/cli/rewrite.blood:45-70`).
- If `rewrite --to` fails with `unbound_name` for an external symbol, the package isn't in `package.blood`/lock yet (add the dep first) or the migration expects a manual edit; the error carries migration hints.
- If your supply-chain policy requires offline, hash-locked inputs, prefer `install.sh --archive` + `--checksums` (archive committed to or cached by BloodFS) over letting the tool fetch.

**Rollback:**
- Before merging: `git switch main` (nothing published). After merging/tagging: publish a new BloodFS patch that reverts the pin/lock/migrations (never rewrite a released BloodFS tag unless policy allows). Toolchains are side-by-side under `~/.blood/toolchains/v<old>`, so developers can immediately run `BLOOD_TOOLCHAIN=<old> blood …` or `blood toolchain default <old>`.
- `package.lock` revert restores the exact old package trees from cache (or `blood pkg fetch`), and `blood check` rebuilds caches because `CACHE_FORMAT` differs per Blood version.
- BloodFS's **data-dir format must be versioned independently of Blood**: a Blood upgrade must never rewrite user data; add a data-dir compatibility fixture set (empty dir, current format, old formats, unsupported future format → refuse without writing) and run it in every upgrade PR and against the rollback build. Rollback is safe only if the new BloodFS did not migrate the data dir; if a BloodFS release introduces a data-dir migration, gate it behind its own versioned step with a downgrade guard.
- Do not rely on Blood's caches/stores across versions (std-store sealed to the exact binary; workspace cache keyed by format; `blood --version` vintage changes).

### E.5 CI job matrix, release train, deprecation windows

**PR jobs (required):**
1. `pin-and-lock` — install pinned toolchain via cache/`ci/blood-toolchain.json` (verify SHA-256); `blood pkg fetch --frozen`; `blood --frozen check`; `blood --frozen test`; `blood lint`. Set `BLOOD_OFFLINE=1` after fetch to catch accidental network use, and unset `BLOOD_TOOLCHAIN` so the manifest pin is exercised.
2. `build-matrix` — `BLOOD_CPU=generic` release builds: `linux-x86_64` (Ubuntu 24.04 or Debian 12 container + pinned Clang), `linux-arm64` (native arm runner preferred; or cross via Clang+lld+QEMU as Blood does), `macos-arm64` (macos-15 runner); optionally `x86_64-unknown-linux-musl` + `aarch64-unknown-linux-musl` static builds; run `blood-dev release-check`/`check-release-tarball.sh`-style smoke on archives, run the binary under `qemu-aarch64`/container.
3. `contract` — adversarial S3/R2 wire tests (raw HTTP, SigV4 vectors, chunked/aws-chunked, conditional requests, multipart, error XML), CLI golden tests, data-dir compatibility fixtures; run on native + inside the shipped Docker image (`:ro` data dir, loopback ports).
4. `surface-diff` — on upgrade PRs only: the filtered `api-diff` report must be attached; CODEOWNERS approval required if any Removed/Changed-fn/enum in the surface.

**Scheduled / canary jobs:**
5. `blood-upgrade-canary` (daily or on `repository_dispatch`/workflow_dispatch; do **not** rely on `blood update` on runners — rollout cohorts/ETag cache can hide a new version; resolve the newest published tag explicitly from the release feed, e.g., GitHub `releases/latest` or `anoma.ly/release/blood/cli/stable.json` in CI): install the candidate toolchain, run steps 2–6 of the runbook on a branch, open/update a PR `upgrade/blood-<ver>` with the surface-diff report + `UPGRADE.md` excerpt + contract results. Treat a red canary as an upstream bug report with a minimal repro, not as a BloodFS blocker.
6. `upstream-watch` — record `blood --version --json` (version + `store_vintage`) and archive SHA-256 in release metadata; alert if `OLDEST_CHECKOUT_PIN` announced in upstream notes reaches BloodFS's current pin (it moved 0.0.20→0.0.23→0.0.24 in five days; plan to upgrade when upstream bumps it or immediately if a security release requires it).

**Matrix policy:** test *current pinned* (required) + *candidate newest release* (canary). Testing "next RC" isn't a thing yet — releases are direct `0.0.x` tags with no RCs; the candidate is whatever tag the release feed publishes, and `HEAD` is not a test target for BloodFS (version string collides, `OLDEST_CHECKOUT_PIN`/std-store churn, no release archive). If you need a between-release fix, the `.Git { rev }` dep route on a canary branch is the only supported path; do not ship it.

**Release train / support table:** keep `docs/blood-compat.md` (or `compat.json`) in the repo:

| BloodFS version | Blood compiler | Toolchain archive SHA-256 (linux-x86_64 / linux-arm64 / macos-arm64) | `package.lock` digest | Data-dir format |
|---|---|---|---|---|
| x.y.z | 0.0.24 | `…` | blake3/sha256 | v1 |

- Each BloodFS release is built and tagged from a single Blood version; the GitHub Release notes state it (`Built with Blood 0.0.24, toolchain sha256 …`). The Docker image is built from the same pinned toolchain in CI and referenced by digest.
- **Deprecation window:** support the previous Blood minor line via the prior BloodFS release only (no dual-compiler builds of one BloodFS version). When upstream raises `OLDEST_CHECKOUT_PIN` above BloodFS's pin, the next BloodFS release must upgrade; if upstream removes a package/feature BloodFS depends on (e.g., `http.Pool` in 0.0.24), the upgrade PR either adapts BloodFS or invokes the vendoring escape hatch. Announce "BloodFS X requires Blood ≥ Y" in release notes and keep the `compat.json` history so users can reproduce any release.
- **Upgrade PR template** (` .github/PULL_REQUEST_TEMPLATE/blood-upgrade.md`): old/new versions + archive SHA-256s; `UPGRADE.md` summary of Breaking items; surface diff (filtered) attached; list of migrations applied (`migrations:` from `rewrite --json`) and manual edits; new packages added; lock diff summary; contract-test results; data-dir compatibility statement ("unchanged" or migration plan); rollback note; Docker image digest.

**Cost/time:** upgrading BloodFS should be a ~30–60 minute mechanical PR when the surface diff is empty (bump pin/lock, rewrite/lint, run tests), and a half-day when `http`/`tls`/`std.sys` changed. The dominant risk is not the mechanics — it's behavioral change hidden under "Changed" enums/structs and cap/grant changes, which the contract suite and the surface diff catch.

---

## Surprising / uncertain findings

1. **Version string is not a commit identifier.** `HEAD` (565 commits after the v0.0.24 tag) still reports `0.0.24`, yet contains behavior v0.0.24 lacks (`BLOOD_OFFLINE` in `toolchain install`, #6931). Any "pin 0.0.24" that builds from a source checkout can produce different `std`/`pkg` than the release archive.
2. **`BLOOD_OFFLINE=1` does not stop `blood toolchain install` in the installed v0.0.24 binary** (observed: it printed "downloading…" and attempted `curl` for `SHA256SUMS.txt`). Fixed only in `HEAD` (`manage.blood:2125`, commit `12e54b520`, not an ancestor of `v0.0.24`). Use `--frozen`/no-network sandboxes instead.
3. **`OLDEST_CHECKOUT_PIN` is a moving wall**: 0.0.20 → 0.0.23 → 0.0.24 over five days. A project pinned to 0.0.23 stopped being runnable by new compilers by default within two days.
4. **`api-diff.txt` is heavily noisy**: 727/2,237 "changed" entries are only `pub` elision/trailing commas, 609 are structs turning into `{ .. }`, and 553/711 removals are `ui.*`. Using it raw as a breaking-change gate would be mostly false alarms.
5. **No `blood pkg vendor`, no lockfile for workspace packages, no central registry.** `.Blood` deps resolve to `refs/tags/v<compiler version>` and are verified per-tree by blake3; there is no `--frozen` for `pkg update` (only `lock`/`fetch` accept `--frozen`).
6. **`blood check`/`test`/`build` do not auto-fetch packages**; a cold CI cache fails with "run blood pkg fetch". `setup-blood`'s cache path (`~/.cache/blood/pkgs`) does not match the actual default (`~/.cache/blood/v1/pkgs`), so that part of the action likely never hits; and the action rejects Linux arm64 runners (`action.yml:163-168`).
7. **No official Docker image and no musl compiler archive.** The compiler cannot run on Alpine; a musl static BloodFS must be cross-compiled from a glibc builder (`BLOOD_MUSL_SYSROOT` or `musl-dev`). Programs you build dynamically link against the build machine's glibc, so the builder image determines your runtime glibc floor.
8. **Default CPU baseline is AVX2 (`x86-64-v3`) on x86-64 and `armv8.2-a+dotprod+lse` on Linux arm64** — even the compiler archive needs AVX2. For a dev/CI emulator meant to run anywhere, set `BLOOD_CPU=generic`; this also shrinks binaries (observed 152,897 → 135,545 bytes on macOS arm64).
9. **`pkg/http` + `pkg/tls` are pure Blood, no OpenSSL.** OpenSSL/ngtcp2 only enter through `pkg/quic`/`http.h3`. `pkg/tls` is TLS 1.3 only, no revocation checking, unaudited ("do not use in production") — fine for an emulator, but BloodFS's release notes should say so.
10. **`blood new --workspace`** creates `Workspace { members: [] }` (no pin, no example member) and a `.gitignore` still listing `.blood/` even though caches moved to `~/.cache/blood` in v0.0.23.
11. **`blood rewrite --to` cannot add dependencies or fix new-package references**, and fails at load if a renamed external symbol's package isn't declared/locked (`[load] rejected unbound_name: ui.motion.Spring` in our test). New deps introduced by a migration (e.g., `motion`, `gpu`, `color`) must be added manually with `blood pkg add`.
12. **`RewriteSummaryJson` reports `requested_to`** when `--to` stops early at a `bridge: true` or `.Replace` step; automation must check it rather than assuming `to == requested`.
13. **`std-store` is sealed to one exact binary and trusts pax mtimes**; if mtimes are lost (e.g., some Docker/artifact layers), the first check re-verifies `std` (correct but slower). `std-store` is ~184 MiB per toolchain, and `blood --version` prints a `store vintage` hash derived from format constants that change almost every release.
14. **Release metadata is hand-curated but CI-enforced**: `UPGRADE.md` must be ≤ 4,096 bytes and `blood-dev ci api-diff --strict` fails PRs when removed/changed symbols aren't mentioned in upgrade notes; `api-sigs.tar.gz` gives full `std.sig`/`pkg.sig` per release so BloodFS can compute its own filtered diff without building Blood.
15. **`blood update` and `blood toolchain install` are different channels with different target names** (`anoma.ly/release` stable manifest with rollout % + ETag vs GitHub Releases with `SHA256SUMS.txt`; `linux-x64` vs `linux-x86_64`). Only `toolchain install`/`install.sh` should be used for pinned CI.
16. **Uncertain / to verify with upstream later:** (a) whether `blood update`/rollout manifest will ever publish Windows/Linux-arm64 consistently (it lists `linux-arm64` and `windows-x64` targets in `update.blood:29-37`, but Windows self-update prints `install.ps1` instructions); (b) whether `std-store` mtime-proof survives `docker build` `ADD <url>`/`COPY` in all BuildKit versions (smoke-test first-check latency or set `BLOOD_STD_STORE` only if needed); (c) whether upstream intends to keep `share/skill` schema stable (guide says refresh local copies); (d) exact glibc symbol floor of *BloodFS-built* binaries when using Ubuntu 24.04 builders (the compiler archive's floor 2.27 does not transfer to your program — verify with `readelf -V` in CI and prefer `debian:12`/musl); (e) Linux arm64 GitHub-hosted runner availability for your plan (Blood's own `setup-blood` action doesn't support it yet).
17. **Our scratch artifacts** (safe to delete): `.../bloodfs-research/scratch/{app-demo,pin-old,pin-new,pin-bad,rw-demo,rw2,rw3,rw4,rw5,ws-demo}` were created only under the research directory for the observations above; nothing outside it was modified.

---

### Appendix: one-page command cheatsheet

```sh
# Inspect state
blood --version ; blood --json --version ; blood toolchain list
blood update --check                       # exit 0 current/no rollout, 1 available, 2 error; never edits pin
blood update --check --offline             # exit 2 (no network)
BLOOD_OFFLINE=1 blood update --check       # same

# Pin / install
blood toolchain install 0.0.24             # GitHub release archive + SHA256SUMS.txt -> ~/.blood/toolchains/v0.0.24
blood toolchain use 0.0.24                 # write toolchain: "0.0.24" into root manifest (refuses < OLDEST_CHECKOUT_PIN)
blood toolchain default 0.0.24             # point ~/.blood/bin/blood at it
sh tools/install/install.sh --version 0.0.24 --root "$HOME/.blood" --no-default   # CI-safe pinned install
sh install.sh --version 0.0.24 --archive blood-0.0.24-linux-x86_64.tar.gz --checksums SHA256SUMS.txt --no-default  # offline

# Packages
blood pkg add http                         # -> Dep { name: "http", source: .Blood } (+ grants hints)
blood pkg lock                             # write lock; --frozen validates without writing
blood pkg update --dry-run                 # show lock-only changes to refs/tags/v<compiler version>
blood pkg update                           # rewrite package.lock only
blood pkg fetch                            # fetch+verify into ~/.cache/blood/v1/pkgs
blood pkg fetch --frozen                   # read-only cache + offline (CI gate)

# Upgrade
BLOOD_TOOLCHAIN=local blood pkg update
BLOOD_TOOLCHAIN=local blood rewrite --to 0.0.24 --from 0.0.23            # preview (stops at bridge/.Replace)
BLOOD_TOOLCHAIN=local blood rewrite --to 0.0.24 --from 0.0.23 --apply    # clean git tree required; --allow-dirty to override
blood rewrite --list ; blood rewrite --pass leading-dot [--apply] ; blood rewrite RULES.blood --from 0.0.23 [--apply]
blood lint --fix --dry-run ; blood lint --fix
blood --frozen check ; blood --frozen test ; blood test --release

# Build / targets
BLOOD_CPU=generic blood build --release bloodfs.main -o bloodfs
blood build bloodfs.main --target x86_64-unknown-linux-gnu   # Linux host w/ Clang 16+ and sysroot/ld.lld
blood build bloodfs.main --target aarch64-unknown-linux-gnu  # cross from Linux x86_64 w/ lld + aarch64 sysroot or native arm64
BLOOD_MUSL_SYSROOT=/path/to/musl blood build bloodfs.main --target x86_64-unknown-linux-musl -o bloodfs-static
blood build --std-store DIR  # only when testing edits to std/ itself

# API surface gate (release assets api-sigs.tar.gz contain std.sig + pkg.sig)
tar -xzf api-sigs.tar.gz -C /tmp/vNEW
blood-dev release-diff --old old-surface.sig --new new-surface.sig
```
