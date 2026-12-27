# Contributing to BloodFS

Thanks for your interest in BloodFS — an S3/R2-compatible object-storage emulator for
the Blood language, for local development and CI only. Contributions of code, tests,
docs, benchmarks, bug reports, and compatibility findings are welcome.

By participating, you agree to follow our [Code of Conduct](CODE_OF_CONDUCT.md). For
security issues, **never open a public issue** — follow [SECURITY.md](SECURITY.md).

## Quick start

Requirements: the pinned Blood toolchain (`0.0.24`, pinned in `workspace.blood`), and
Clang 16+ with a linker (`lld` or GNU `ld`) for building binaries. See
[docs/UPGRADING.md](docs/UPGRADING.md) for installing or changing the toolchain.

```sh
blood --version          # must report 0.0.24
blood pkg fetch          # populate/verify the package cache from package.lock
blood check              # typecheck all workspace members
blood lint               # lints (use `blood lint --fix` for mechanical fixes)
blood test               # unit tests
BLOOD_CPU=generic blood build bloodfs.main -o bloodfs
./bloodfs version
```

- `blood check`, `blood test`, and `blood build` do not auto-fetch packages: run
  `blood pkg fetch` first (or after `package.lock` changes, run `blood pkg update`).
- `blood pkg fetch --frozen` is read-only and offline and only works with a warm cache.
- Contract tests live under `tests/contract/` and are exercised by CI
  (`.github/workflows/ci.yml`, `contract.yml`, `upgrade.yml`) once present. Run them
  against your build when you change wire behavior.
- Container build: `docker build -t bloodfs:dev .` (multi-stage, pinned Blood 0.0.24).
- Do not commit build outputs, caches, or runtime data directories (see `.gitignore`).

## Commit sign-off (DCO 1.1)

BloodFS uses the Developer Certificate of Origin (DCO) 1.1 instead of a CLA. Every
commit in a pull request must carry a `Signed-off-by:` line:

```sh
git commit -s -m "your message"
# appends: Signed-off-by: Your Name <you@example.com>
```

- The sign-off name and email must match the commit author (GitHub `noreply` addresses
  are fine).
- Missed a commit? Fix the whole branch with `git rebase --signoff <base>` and
  force-push. For merge commits, sign off the merge commit or squash-merge with
  sign-off.
- CI checks every commit's sign-off (`.github/workflows/dco.yml`); unsigned commits
  block merge.

By signing off, you certify the DCO 1.1 text reproduced in full at the end of this
file.

## License of contributions

BloodFS is licensed under the Apache License, Version 2.0. Under Apache-2.0 §5, any
contribution you intentionally submit for inclusion is submitted under Apache-2.0
**inbound = outbound**, with no additional terms unless you explicitly state otherwise.
There is no CLA and no copyright assignment: you keep copyright in your contributions,
and your sign-off certifies your right to submit them.

## AI-assisted contributions

AI-assisted and agent-authored contributions are welcome, with human accountability:

- A **human contributor must review, understand, and sign off** on every line you
  submit. You must be able to explain the change and stand behind its provenance.
- **Disclose the tools** you used (assistant, model, agent) in the pull request
  template.
- **Do not submit code you suspect was reproduced from a copyleft, proprietary, or
  unknown-provenance source.** You are responsible for the license provenance of what
  you sign off.
- Maintainers may reject, request rework of, or revert contributions whose provenance
  is uncertain.

## Adapted third-party code

Prefer writing original code from public specifications. If you adapt third-party code:

- Allowed licenses are listed in [`scripts/license-allowlist.toml`](scripts/license-allowlist.toml)
  (permissive licenses such as Apache-2.0, MIT, BSD-2/3-Clause, ISC, Unicode-3.0,
  Zlib, BSL-1.0, 0BSD, CC0-1.0, and `LicenseRef-FDLIBM`).
- Denied: GPL, AGPL, LGPL (without explicit isolated approval), SSPL, BUSL, FSL,
  Elastic-2.0, Commons Clause, proprietary or unlicensed code, and code of unknown
  provenance.
- Do not copy code from AWS/Cloudflare SDK internals, or from other S3/R2 server
  implementations. BloodFS is developed clean-room from public API documentation; see
  [docs/CLEAN-ROOM.md](docs/CLEAN-ROOM.md). Client SDKs and CLIs may be used in tests.
- Update [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) in the **same pull request**
  with the source URL, license, copyright holder, and the files involved. Keep the
  original license headers on adapted files.
- Vendored Blood files: files copied from upstream Blood stay under MIT
  (`SPDX-License-Identifier: MIT`, `SPDX-FileCopyrightText: 2026 Anomaly`) with a
  provenance note; never relicense them as Apache-2.0.

## SPDX headers

Project-owned source files carry two SPDX lines at the top:

- Blood (`.blood`): `// SPDX-License-Identifier: Apache-2.0` and
  `// SPDX-FileCopyrightText: 2026 BloodFS contributors`
- Shell scripts, YAML, TOML, Dockerfile: `# SPDX-License-Identifier: Apache-2.0` and
  `# SPDX-FileCopyrightText: 2026 BloodFS contributors`
- Markdown and JSON keep clean (no headers needed).
- Third-party files keep their original headers.

`scripts/check-spdx.sh` and `scripts/gen-notices.sh --check` enforce headers and
notice presence in CI; run both before opening a pull request.

## Development rules

- **Do not add FFI or native libraries** (`ffi:` blocks, `allow_ffi: true`, C sources)
  without prior maintainer approval and a license review. The `license` workflow guards
  against it.
- **Keep the workspace boundaries.** `core/` is pure (`caps: []`) — no filesystem,
  network, clock, or env access. `platform/` is the only layer that imports Blood
  `std`/`pkg` host APIs. Host access in `app/` and `store/` goes through declared
  capabilities and workspace grants.
- **Contract discipline.** Wire behavior (operations, status/error codes, XML shapes,
  headers), CLI flags/exit codes, env vars, and data-directory compatibility are
  contract surfaces. Additive changes are preferred; document behavior changes in
  `CHANGELOG.md` and `docs/COMPATIBILITY.md` in the same PR. See
  [docs/VERSIONING.md](docs/VERSIONING.md).
- **Never edit the data directory in tests or tools** except through the storage
  engine; do not hand-edit `format.json`.
- **Tests:** add or update tests under the owning package (`*_tests.blood`) or
  `tests/`; keep `blood check`, `blood lint`, and `blood test` green.
- **Docs:** update `README.md`/`docs/` and the agent skill (`skills/bloodfs/`) when
  user-visible behavior changes. Commands shown in docs must work with the built
  binary.

## Pull requests

1. Open an issue first for large features or behavior changes so scope can be agreed.
2. Branch from `main`, keep commits focused and signed off.
3. Fill in the pull request template: sign-off confirmation, AI/provenance disclosure,
   tests run, and license/notices checklist.
4. Ensure CI is green (`ci`, `dco`, `license`, and `contract`/`upgrade` once available).
5. Maintainers review; a maintainer approval is required for changes touching
   contract surfaces.

## Developer Certificate of Origin 1.1

```text
Developer Certificate of Origin
Version 1.1

Copyright (C) 2004, 2006 The Linux Foundation and its contributors.

Everyone is permitted to copy and distribute verbatim copies of this
license document, but changing it is not allowed.


Developer's Certificate of Origin 1.1

By making a contribution to this project, I certify that:

(a) The contribution was created in whole or in part by me and I
    have the right to submit it under the open source license
    indicated in the file; or

(b) The contribution is based upon previous work that, to the best
    of my knowledge, is covered under an appropriate open source
    license and I have the right under that license to submit that
    work with modifications, whether created in whole or in part
    by me, under the same open source license (unless I am
    permitted to submit under a different license), as indicated
    in the file; or

(c) The contribution was provided directly to me by some other
    person who certified (a), (b) or (c) and I have not modified
    it.

(d) I understand and agree that this project and the contribution
    are public and that a record of the contribution (including all
    personal information I submit with it, including my sign-off) is
    maintained indefinitely and may be redistributed consistent with
    this project or the open source license(s) involved.
```

## Questions

Open a GitHub issue or start a discussion in the repository. For conduct concerns,
see [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md).
