# Security Policy

BloodFS is a **local development and CI tool** — an S3/R2-compatible object-storage
emulator for the Blood language. It is **not** a production storage system and must not
be exposed to untrusted networks. See the README for positioning and non-goals.

## Supported versions

| Version | Supported |
|---|---|
| 0.1.x (latest 0.x line) | Yes — fixes land on the latest release |
| Older 0.x releases | No fixes; forward upgrade supported |

BloodFS 0.1.0 is built with Blood toolchain `0.0.24` (pinned in `workspace.blood`).
BloodFS inherits Blood's security status: Blood's cryptography and TLS are marked
**early pre-alpha and unaudited** by upstream. Fixes for Blood-level issues reach
BloodFS through the minor release that adopts a newer Blood toolchain.

## Security posture and scope

**Intended use:** local development machines, developer laptops, CI jobs, and
ephemeral containers on a trusted network segment.

- **Loopback by default.** The binary binds `127.0.0.1:9000` unless you explicitly pass
  `--host 0.0.0.0` (the container image sets `BLOODFS_HOST=0.0.0.0` so Docker port
  publishing works; publish ports to `127.0.0.1` only, as `docker-compose.yml` does).
- **Dev credentials.** The default access key `bloodfs` and secret
  `bloodfs-dev-secret` are public development defaults, not secrets. Anyone who can
  reach the port can use them.
- **Single credential, no account model.** All requests authenticate with one
  configured access/secret key pair. There is no IAM, ACL, policy, or multi-tenant
  isolation; ACL and similar operations return `501 NotImplemented`.
- **No TLS listener in 0.x.** BloodFS 0.x serves plain HTTP. If you need TLS, put a
  mature reverse proxy in front of a loopback-only instance; that setup is unsupported
  and not part of the contract.
- **Unaudited cryptography.** SigV4 verification (HMAC-SHA256), presigned URLs, and
  checksums use Blood's `std.crypto` and `pkg/http`/`pkg/tls`, which upstream marks
  unaudited and "do not use in production". SigV4 support exists for client
  compatibility, not as a hardened authorization boundary.
- **No durability SLA.** The in-memory index is persisted to `<data>/index.json` on
  mutation, and payload bytes are plain files; this is a development store, not a
  replicated or fault-tolerant database. Use `--data-dir memory` for throwaway runs.
- **No telemetry.** BloodFS does not phone home or check for updates.

### Threat model

In scope (we want reports):

- A malicious or malformed S3 request or client against a running BloodFS server:
  request smuggling, header/URL/XML parsing bugs, path traversal or escaping the data
  directory with crafted bucket names, keys, upload IDs, or part numbers, unbounded
  memory/CPU from a single request beyond configured limits
  (`--max-body-bytes`, `--max-head-bytes`, `--max-headers`), crashes or trapping
  behavior triggered by input, and data corruption caused by crafted requests.
- Signature verification bypasses that let a request authenticated with the configured
  credentials be accepted without valid credentials, or presigned URL parsing bugs.
- Leakage of the configured secret key in responses, logs, error messages, or the
  repository/CI configuration.
- Supply-chain issues in the repository's own build scripts, CI workflows, or
  container image definition (secrets exfiltration, unsafe artifact handling).

Out of scope:

- Running BloodFS on an exposed or untrusted network, or using it as production
  storage, a backup target, or a security boundary. Such deployments are unsupported;
  findings that only affect them are generally not accepted, though we welcome a
  private note if a bug also breaks the local model.
- Missing features that are documented as unsupported (see `docs/COMPATIBILITY.md`),
  including no TLS, no ACL/IAM model, no encryption at rest, no rate limiting.
- Denial of service against a deliberately public instance, or resource exhaustion
  within limits you configured.
- Bugs in upstream Blood itself (please also report to Anomaly via its security
  process; we still want to know).

## Reporting a vulnerability

**Do not open a public issue.** Use GitHub Security Advisories:

1. Go to <https://github.com/lohitcode/bloodfs/security/advisories/new> (repository
   **Security** tab → **Report a vulnerability**).
2. Include: affected version (`bloodfs version`), platform/container tag, a minimal
   reproduction (request or command), observed vs. expected behavior, and impact.
   Redact any non-default secrets.

What to expect: acknowledgement within 7 days, a private discussion and fix, and
coordinated disclosure after a fixed release is available. We credit reporters in the
advisory and release notes unless you prefer otherwise. There is no bug bounty.

## No warranty

BloodFS is provided "AS IS", without warranty of any kind, under the Apache License
2.0 (see `LICENSE`). Use at your own risk; do not store anything you cannot lose.
