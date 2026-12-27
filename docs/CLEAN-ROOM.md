# Clean-Room Development Record

BloodFS is an independent, clean-room implementation of a subset of the S3 API and
Cloudflare R2's S3-compatible API. It is not derived from any third-party S3 server
codebase. This document records the sources used to define protocol behavior and the
rules maintainers follow when adding compatibility.

Last reviewed: 2026-12-27 (BloodFS 0.1.0, Blood 0.0.24).

## Sources consulted

| Source | What it was used for |
|---|---|
| AWS S3 API Reference — <https://docs.aws.amazon.com/AmazonS3/latest/API/Welcome.html> (operation pages, request/response syntax, error codes) | Core S3 operations, XML shapes, headers, status and error codes |
| AWS docs on SigV4 — <https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_sigv.html> and S3 request-signing documentation | Canonical request, string-to-sign, signing key, presigned URLs |
| AWS S3 User Guide — naming rules, limits, checksum and conditional-request documentation | Bucket/key validation, metadata limits, checksum algorithms (`CRC64NVME`, `CRC32`, `CRC32C`, `SHA1`, `SHA256`, composite vs full-object), conditional headers |
| Cloudflare R2 docs — <https://developers.cloudflare.com/r2/api/s3/api/> and related R2 S3-compatibility pages | R2 profile differences: region `auto` and aliases, metadata limit, unsupported headers, `ExpiredRequest`, multipart behavior, limits |
| AWS SDK for Python `botocore` S3 service model — `botocore/data/s3/2006-03-01/service-2.json` (Apache-2.0, client-side description of the AWS API) | Machine-readable operation, input, output, and error shapes for consistency checks |
| RFCs and public specifications (HTTP, XML, Unicode normalization) | Wire framing, XML, date formats |
| Blood language and package documentation — <https://github.com/anomalyco/blood> and its installed `share/skill` | Language, toolchain, and `pkg/http`, `pkg/xml` usage |

Client tools — the AWS CLI (`2.40.3`), SDKs such as boto3, and other S3 client
libraries — are used only as **test clients** to exercise an endpoint the way a user
would. Their code is not copied into BloodFS.

## Sources not consulted

No server-side source code from other S3/R2 implementations was read, copied, or used
as a reference while implementing or reviewing BloodFS. This includes, without
limitation: MinIO, Garage, Ceph RADOS Gateway, LocalStack, Adobe S3Mock, Moto,
gofakes3, s3rver, s3proxy, Versity S3 Gateway, Zenko CloudServer, SeaweedFS, RustFS,
and any proprietary or source-available implementation. No AWS, Cloudflare, or Anomaly
application source code was copied.

Public documentation prose from AWS or Cloudflare is not copied verbatim into BloodFS
documentation; behavior is described in our own words and links point to the primary
sources.

## How compatibility is established independently

- **Operation behavior** (methods, paths, query parameters, headers, status codes,
  XML element names, error codes) comes from the AWS S3 API Reference and the
  Cloudflare R2 S3 compatibility documentation. Behavior that is not documented is
  not guessed into the contract; it is either omitted or marked *unverified* in
  `docs/COMPATIBILITY.md`.
- **SigV4** is implemented from the published signing process (canonical request,
  string-to-sign, HMAC chain). Test vectors are derived from the specification and
  from first-principles computation, not copied from another server's test fixtures.
- **Checksums** (CRC32, CRC32C, CRC64NVME, SHA-1, SHA-256, MD5) are implemented from
  their public specifications; the CRC64NVME implementation is verified against its
  published check value (`0xAE8B14860A799888`).
- **Error precedence and edge cases** are decided by BloodFS maintainers from the
  documented rules and recorded in tests; where real S3/R2 behavior is unclear the
  difference is documented as a known difference or unverified item.
- **Client tests** use public clients (AWS CLI, boto3, AWS SDKs, raw HTTP scripts) as
  black-box callers against a running BloodFS endpoint. Test code is written in this
  repository; client source is not copied into BloodFS.

## Review and verification

- The pull request template asks contributors to confirm they did not copy code from
  incompatible sources or other S3/R2 server implementations.
- Reviewers ask for the documentation source when a new wire behavior is added
  without an existing reference in this file.
- Changes to `docs/COMPATIBILITY.md` "Known differences" and "Unverified" sections
  are reviewed with the code that changes them.
- Licensing checks (`scripts/gen-notices.sh --check`, `scripts/check-spdx.sh`, and
  `.github/workflows/license.yml`) run on every pull request.

## Rules for contributors

1. **Implement from public specifications.** Use the AWS S3 API Reference, R2's
   documented compatibility notes, RFCs, and the botocore service model. If you use an
   additional source, add it to the table above (URL, what it informed) in the same
   pull request.
2. **Do not open server source.** Do not consult or paste code from another S3/R2
   server implementation, including AGPL, source-available, or proprietary projects.
   This applies to AI-assisted work as well: do not prompt an assistant to reproduce
   such code.
3. **SDKs are clients only.** You may run AWS SDKs, the AWS CLI, or other clients in
   tests. Do not copy SDK internals into BloodFS.
4. **Preserve notices.** Dependencies compiled into BloodFS are recorded in
   `THIRD-PARTY-NOTICES.md` and must pass `scripts/license-allowlist.toml` and
   `scripts/gen-notices.sh --check`.
5. **Trademarks are nominative.** Refer to "Amazon S3", "AWS", "Cloudflare R2" only to
   describe the API being emulated or tested. Never use their logos or imply
   certification or endorsement (see `TRADEMARK.md`).
6. **Record deviations honestly.** Behavior that intentionally differs from S3/R2 must
   be listed under "Known differences" in `docs/COMPATIBILITY.md`; unverified behavior
   must be marked *unverified* rather than claimed.

## Scope of this record

This record documents process and sources; it is not a legal opinion or a guarantee
against independent creation of similar code. Because BloodFS implements a public
protocol, similar code (for example, SigV4 HMAC steps, XML element names, or error
codes) necessarily resembles the specification and other implementations. The
distinction is that the expression here was written independently from public
documentation. Questions or corrections: open an issue on the repository.
