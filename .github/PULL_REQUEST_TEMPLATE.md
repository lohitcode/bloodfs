## Summary

<!-- What does this change and why? Link related issues. -->

## Type of change

- [ ] Bug fix / parity fix
- [ ] New feature (additive)
- [ ] Documentation / skill only
- [ ] Build, CI, or governance
- [ ] Breaking change (requires discussion — see docs/VERSIONING.md)

## Contract impact

<!-- Does this touch wire behavior, CLI flags/exit codes, env vars, JSON output, or
data-directory compatibility? If yes, describe the change and update CHANGELOG.md,
docs/COMPATIBILITY.md, and docs/VERSIONING.md as needed. -->

## DCO sign-off

- [ ] I certify the Developer Certificate of Origin 1.1 (see CONTRIBUTING.md), and
      **every commit in this PR has a `Signed-off-by:` line matching its author**
      (`git commit -s` / `git rebase --signoff`).

## Provenance and AI assistance

- [ ] I have the right to submit this code under Apache-2.0 (inbound = outbound).
- [ ] I did **not** copy code from GPL/AGPL/LGPL/SSPL/BUSL/FSL/proprietary/unlicensed
      sources, AWS/Cloudflare SDK internals, or other S3/R2 server implementations.
- [ ] If this adapts third-party code: it is on `scripts/license-allowlist.toml`,
      original headers are preserved, and `THIRD-PARTY-NOTICES.md` is updated.

Did you use an AI assistant or agent? (optional but encouraged)

- Tools/models:
- Anything adapted from another project (name, license, URL, files):

## Testing

- [ ] `blood pkg fetch`
- [ ] `blood check`
- [ ] `blood lint`
- [ ] `blood test`
- [ ] `BLOOD_CPU=generic blood build bloodfs.main -o bloodfs`
- [ ] Contract tests (`tests/contract/`) if present
- [ ] `bash scripts/gen-notices.sh --check` and `bash scripts/check-spdx.sh`

Notes / commands run:

```text
```
