# BloodFS

**An S3/R2-compatible object-storage emulator for the Blood language** — one small
native binary or container image for local development and CI, written in
[Blood](https://github.com/anomalyco/blood).

> [!WARNING]
> **Local development and CI only — not production storage.**
> BloodFS is not affiliated with, endorsed by, or sponsored by Anomaly, Amazon, or
> Cloudflare. Do not expose it to untrusted networks. It has no replication, HA,
> durability SLA, TLS listener, or multi-tenant auth; it uses public development
> credentials by default; it implements a documented subset of S3/R2 (see
> [docs/COMPATIBILITY.md](docs/COMPATIBILITY.md)); and its SigV4 cryptography rests on
> Blood's `std.crypto`, which upstream marks unaudited. Provided "AS IS", without
> warranty. See [SECURITY.md](SECURITY.md).

## 30-second quickstart

**Docker** (image published by CI; `:dev` tracks `main`, releases use `:0.1`,
`:0.1.0`, `:latest`):

```sh
docker run --rm -p 9000:9000 \
  -e BLOODFS_PROFILE=r2 \
  -e BLOODFS_ACCESS_KEY=test \
  -e BLOODFS_SECRET_KEY=testsecret \
  -e BLOODFS_BUCKETS=app-uploads \
  ghcr.io/lohitcode/bloodfs:dev
```

Or build the image locally from this repository:

```sh
docker build -t bloodfs:dev .
docker run --rm -p 9000:9000 -e BLOODFS_PROFILE=r2 \
  -e BLOODFS_ACCESS_KEY=test -e BLOODFS_SECRET_KEY=testsecret \
  -e BLOODFS_BUCKETS=app-uploads bloodfs:dev
```

**From source** (Blood `0.0.24` pinned in `workspace.blood`; Clang 16+ and `lld` needed):

```sh
blood pkg fetch
BLOOD_CPU=generic blood build bloodfs.main -o bloodfs
./bloodfs serve --buckets app-uploads
```

**Talk to it with the AWS CLI** (region `auto` for the `r2` profile; use
`us-east-1` for `s3`):

```sh
export AWS_ACCESS_KEY_ID=test
export AWS_SECRET_ACCESS_KEY=testsecret
export AWS_DEFAULT_REGION=auto
echo "hello" > hello.txt
aws --endpoint-url http://localhost:9000 s3 cp hello.txt s3://app-uploads/
aws --endpoint-url http://localhost:9000 s3 ls s3://app-uploads/
```

Path-style addressing (`http://127.0.0.1:9000/<bucket>/<key>`) is the contract;
`<bucket>.localhost` virtual-host addressing is also accepted. Port 9000 serves **only**
the standard S3/R2 API — there are no custom health or admin endpoints.

**Web console (optional):** open [http://127.0.0.1:9001](http://127.0.0.1:9001) while
the server runs. It is server-rendered in Blood (no CDN, no JS build step) with four
sections — **Buckets & Objects**, **Keys & Snippets** (copyable CLI/SDK snippets and a
SigV4 presigned-URL generator), **Bucket Settings** (profile, region, CORS rules), and
**Live Request Log** — plus a **Preview as key** selector, an adaptive dark/light/system
theme, and keyboard/AA-contrast accessibility. The console binds loopback only, shares
the exact same state as the S3 data plane, and is an *internal* admin surface (not part
of the API contract). Disable it with `--no-ui` or `BLOODFS_UI=off`; port 9000 is never
used for UI traffic.

## Defaults

| Setting | Default | Override |
|---|---|---|
| Endpoint | `http://127.0.0.1:9000` (container: `0.0.0.0:9000`) | `--host`, `--port`, `BLOODFS_HOST`, `BLOODFS_PORT` |
| Access key | `bloodfs` | `--access-key`, `BLOODFS_ACCESS_KEY` |
| Secret key | `bloodfs-dev-secret` | `--secret-key`, `BLOODFS_SECRET_KEY` |
| Region | `us-east-1` (`s3`), `auto` (`r2`) | `--region`, `BLOODFS_REGION` |
| Profile | `s3` | `--profile s3\|r2`, `BLOODFS_PROFILE` |
| Data dir | `~/.local/share/bloodfs` (image: `/data`) | `--data-dir DIR\|memory`, `BLOODFS_DATA_DIR` |
| Buckets created at startup | none | `--buckets a,b`, `BLOODFS_BUCKETS` |
| Web console | `http://127.0.0.1:9001` (on) | `--no-ui`, `BLOODFS_UI=off`, `BLOODFS_UI_PORT` |

The default credentials are public development values — never use real secrets.

## Supported operations (0.1.0)

Both profiles unless noted; unsupported operations and subresources return XML
`501 NotImplemented`. The authoritative matrix, limits, and known differences are in
[docs/COMPATIBILITY.md](docs/COMPATIBILITY.md); scope, milestones, and non-goals are in
[PLAN.md](PLAN.md) and [ROADMAP.md](ROADMAP.md).

- **Buckets:** `ListBuckets`, `CreateBucket`, `HeadBucket`, `DeleteBucket`,
  `GetBucketLocation`.
- **Objects:** `PutObject`, `GetObject` (single `Range`, `partNumber`, conditional,
  `response-*` overrides), `HeadObject`, `DeleteObject` (idempotent, `If-Match`),
  `DeleteObjects`, `CopyObject` (`COPY`/`REPLACE` metadata, source/destination
  conditions).
- **Listing:** `ListObjectsV2` (prefix, delimiter, continuation tokens, start-after,
  `encoding-type=url`, fetch-owner) and `ListObjects` v1.
- **Multipart:** `CreateMultipartUpload`, `UploadPart`, `ListParts`,
  `CompleteMultipartUpload`, `AbortMultipartUpload`, `ListMultipartUploads`
  (`UploadPartCopy` is not implemented).
- **CORS:** `PutBucketCors`, `GetBucketCors`, `DeleteBucketCors`, `OPTIONS` preflight,
  `Access-Control-*` headers.
- **Auth:** SigV4 header auth and presigned query auth (1 s–604,800 s).
- **Checksums:** `Content-MD5` and `x-amz-checksum-{crc32,crc32c,crc64nvme,sha1,sha256}`
  verification (headers and trailers), including `aws-chunked` bodies from the AWS CLI
  CRT client.
- **Not implemented:** ACLs (except `private` no-op on `s3`), bucket policies,
  versioning, tagging, SSE, object lock, lifecycle, website, logging, notification,
  replication, and other subresources.

## Profiles: `s3` vs `r2`

A profile is a policy table, not an API fork.

| Behavior | `s3` | `r2` |
|---|---|---|
| Default region | `us-east-1` | `auto` (`""` and `us-east-1` alias to `auto`) |
| `GetBucketLocation` | configured region | `auto` |
| User metadata limit | 2,048 bytes | 8,192 bytes |
| `x-amz-acl: private` | accepted (no-op); others `501` | rejected `501 NotImplemented` |
| Expired presigned URL | `403 AccessDenied` | `403 ExpiredRequest` |
| SSE / tagging / object-lock / website / grants | `501 NotImplemented` | `501 NotImplemented` |

## CLI and environment

Commands: `serve` (default), `version`, `doctor`, `contract`, `migrate`, `help`.
`--name=value` and `--name value` are both accepted.

| Flag | Env var | Default |
|---|---|---|
| `--profile s3\|r2` | `BLOODFS_PROFILE` | `s3` |
| `--host` | `BLOODFS_HOST` | `127.0.0.1` |
| `--port` | `BLOODFS_PORT` | `9000` |
| `--data-dir DIR\|memory` | `BLOODFS_DATA_DIR` | `~/.local/share/bloodfs` |
| `--access-key` | `BLOODFS_ACCESS_KEY` | `bloodfs` |
| `--secret-key` | `BLOODFS_SECRET_KEY` | `bloodfs-dev-secret` |
| `--region` | `BLOODFS_REGION` | profile default |
| `--buckets a,b` | `BLOODFS_BUCKETS` | none |
| `--log-format text\|json` | `BLOODFS_LOG_FORMAT` | `text` |
| `--max-body-bytes` | `BLOODFS_MAX_BODY_BYTES` | `67108864` (64 MiB) |
| `--max-head-bytes` | `BLOODFS_MAX_HEAD_BYTES` | `16384` |
| `--max-headers` | `BLOODFS_MAX_HEADERS` | `64` |
| `--clock-skew-seconds` | `BLOODFS_CLOCK_SKEW_SECONDS` | `900` |
| `--no-migrate` | `BLOODFS_AUTO_MIGRATE=0` | auto-migrate on |
| `--no-ui` | `BLOODFS_UI=off` | UI on (`http://127.0.0.1:9001`) |
| — | `BLOODFS_UI_PORT` | `9001` |

Also: `--json` (machine-readable output for `version`, `doctor`, `contract`,
`migrate`), `--help`/`-h`, `--version`. Exit codes: `0` ok, `1` failed, `2`
usage/config, `3` data too new, `4` data locked, `5` migration blocked.

## Data directory and upgrades

A data directory contains `format.json` (`{format_version, product, created_with}`),
`index.json` (metadata index, atomically replaced on mutation), raw payload blobs
under `objects/<bucket>/<h2>/<h2>/<sha256(key)>`, and multipart parts under
`uploads/<bucket>/<uploadId>/part-<N>.part`. Use `BLOODFS_DATA_DIR=memory` for an
ephemeral run. Never edit files in the data directory by hand.

- **Data format 1** is the format written by BloodFS 0.1.0.
- **Upgrade promise:** later BloodFS releases will read and automatically upgrade
  older data directories (with a backup) and never silently corrupt them. Downgrades
  across a format bump are refused with exit code `3` and zero writes.
- See [docs/UPGRADING.md](docs/UPGRADING.md) for user upgrade steps and the maintainer
  runbook, [docs/VERSIONING.md](docs/VERSIONING.md) for the contract and versioning
  rules, and [CHANGELOG.md](CHANGELOG.md) for release notes.

## Development

```sh
blood pkg fetch
blood check
blood lint
blood test
BLOOD_CPU=generic blood build bloodfs.main -o bloodfs
docker build -t bloodfs:dev .
```

Contract tests live under `tests/contract/` and run in CI when present. The local-s3
comparison harness lives in [`benchmarks/`](benchmarks/) (scripts and results; the
write-up is in `docs/COMPARISON.md`). Contribution rules (DCO sign-off, AI provenance,
SPDX headers) are in [CONTRIBUTING.md](CONTRIBUTING.md); architecture is described in
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) and release process in
[docs/RELEASE.md](docs/RELEASE.md).

## AI agents

`skills/bloodfs/SKILL.md` is a compact agent skill for connecting to BloodFS, using
standard S3 tooling, and handling upgrades safely; detailed references are under
`skills/bloodfs/references/`. The skill ships in the container at
`/usr/share/bloodfs/skill/`. An MCP sidecar (`bloodfs-mcp`) is planned, not part of
0.1.0.

## License and disclaimers

BloodFS is licensed under the [Apache License 2.0](LICENSE). See [NOTICE](NOTICE),
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md) (Blood is MIT, Copyright (c) 2026
Anomaly; Unicode data under Unicode License V3, see
[UNICODE-LICENSE.txt](UNICODE-LICENSE.txt)), and [TRADEMARK.md](TRADEMARK.md).

> BloodFS is an independent project. It is not affiliated with, endorsed by, or
> sponsored by Anomaly. "Blood" refers to the Blood programming language
> (https://blood-lang.org), used under its MIT license.
>
> Amazon, AWS, Amazon S3, and S3 are trademarks of Amazon.com, Inc. or its affiliates.
> Cloudflare and R2 are trademarks of Cloudflare, Inc. "S3-compatible" and
> "R2-compatible" describe API compatibility only and do not imply endorsement.
>
> BloodFS includes cryptographic functionality implemented in the Blood language; it
> is publicly available open-source software. Local development and CI only — see
> [SECURITY.md](SECURITY.md).

## Project layout

```text
.
├── workspace.blood          Blood workspace: toolchain pin 0.0.24, members, grants
├── package.lock             Locked Blood package dependency tree
├── core/                    Pure logic (caps: []): wire (SigV4, XML, dates), domain, profiles
├── store/                   Storage engine: in-memory map + index.json + blob files
├── platform/                Adapter layer: pkg/http server (the only http import)
├── app/                     Package bloodfs, entry bloodfs.main: config, S3 API, CLI, web UI
├── tests/                   Unit/contract/integration tests
├── benchmarks/              Comparison harness vs shyim/local-s3
├── docs/                    ARCHITECTURE, VERSIONING, UPGRADING, COMPATIBILITY, ...
├── skills/bloodfs/          Agent skill (SKILL.md + references/)
├── scripts/                 License/notice/SPDX checks and allowlist
├── .github/                 CI/CD workflows, templates, CODEOWNERS
├── Dockerfile               Multi-stage build, pinned Blood, distroless nonroot
├── docker-compose.yml       Loopback-only compose example with named volume
├── LICENSE, NOTICE, THIRD-PARTY-NOTICES.md, UNICODE-LICENSE.txt, TRADEMARK.md
├── CONTRIBUTING.md, CODE_OF_CONDUCT.md, SECURITY.md, CHANGELOG.md
└── README.md
```

---

BloodFS is an independent project and is **not affiliated with, endorsed by, or
sponsored by Anomaly, Amazon, or Cloudflare**. "Blood" refers to the Blood programming
language; AWS, Amazon S3, S3, Cloudflare, and R2 are trademarks of their respective
owners and are used only to describe API compatibility.
