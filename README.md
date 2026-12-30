# BloodFS

[![BloodPkg](https://bloodpkg.org/badge/lohitcode/bloodfs.svg)](https://bloodpkg.org/pkg/lohitcode/bloodfs/)

<img src="assets/logo.svg" alt="BloodFS logo" width="84" height="84" align="right">

A small, single-binary S3/R2-compatible object-storage emulator for local development and CI, written in [Blood](https://github.com/anomalyco/blood).

![BloodFS — S3 & R2 emulator for local and CI environments, written in Blood](assets/social-preview.png)

> **Local development and CI only.** BloodFS binds loopback by default, ships public dev credentials, serves plain HTTP (no TLS), and uses Blood's unaudited `std.crypto` for SigV4. Do not expose it to untrusted networks or store data you cannot lose.

## Quickstart

```yaml
services:
  bloodfs:
    image: ghcr.io/lohitcode/bloodfs:latest
    ports:
      - "127.0.0.1:9000:9000"  # S3 / R2 API
      - "127.0.0.1:9001:9001"  # Web console (set BLOODFS_UI: off to disable)
    environment:
      BLOODFS_PROFILE: r2
      BLOODFS_ACCESS_KEY: test
      BLOODFS_SECRET_KEY: testsecret
      BLOODFS_BUCKETS: app-uploads
      # Optional limits & tuning (defaults shown):
      # BLOODFS_MAX_BODY_BYTES: "67108864"        # 64 MiB per request
      # BLOODFS_MAX_INFLIGHT_BYTES: "268435456"   # 256 MiB aggregate cap (e.g. "2147483648" for 2 GiB)
      # BLOODFS_MAX_CONNS: "1024"                 # concurrent HTTP connections per listener
      # BLOODFS_DURABILITY: ordered               # strict | ordered | relaxed
      # BLOODFS_UI: "on"                          # off to disable web console on :9001
    volumes:
      - bloodfs-data:/data

volumes:
  bloodfs-data:
```

Path-style (`http://127.0.0.1:9000/<bucket>/<key>`) and `<bucket>.localhost` virtual-host addressing are supported. Port `9000` serves only the standard S3/R2 API; the optional server-rendered web UI runs on `http://127.0.0.1:9001`.

## Defaults

| Setting | Default | Env var (Docker Compose) | CLI flag |
|---|---|---|---|
| API endpoint | `127.0.0.1:9000` (container: `0.0.0.0:9000`) | `BLOODFS_HOST`, `BLOODFS_PORT` | `--host`, `--port` |
| Web UI | `127.0.0.1:9001` (on) | `BLOODFS_UI=off`, `BLOODFS_UI_PORT` | `--no-ui`, `--ui-port` |
| Profile | `s3` | `BLOODFS_PROFILE` | `--profile s3\|r2` |
| Region | `us-east-1` (`s3`) / `auto` (`r2`) | `BLOODFS_REGION` | `--region` |
| Access / secret key | `bloodfs` / `bloodfs-dev-secret` | `BLOODFS_ACCESS_KEY`, `BLOODFS_SECRET_KEY` | `--access-key`, `--secret-key` |
| Data directory | `~/.local/share/bloodfs` (container: `/data`) | `BLOODFS_DATA_DIR` | `--data-dir DIR\|memory` |
| Durability | `ordered` | `BLOODFS_DURABILITY` | `--durability strict\|ordered\|relaxed` |
| Max body size | `64 MiB` | `BLOODFS_MAX_BODY_BYTES` | `--max-body-bytes` |
| Max in-flight uploads | `256 MiB` (shared across `:9000`/`:9001`) | `BLOODFS_MAX_INFLIGHT_BYTES` | `--max-inflight-bytes` |
| Max connections / listener | `1024` | `BLOODFS_MAX_CONNS` | `--max-conns` |
| Startup buckets | none | `BLOODFS_BUCKETS` | `--buckets a,b` |

Excess concurrent uploads past `--max-inflight-bytes` (`aws-chunked` reserves `2×`) are rejected pre-body with `503 SlowDown` + `Retry-After: 1` while reads stay unblocked.

## `s3` vs `r2`

Profiles are policy tables over the same server, not separate APIs:

| Behavior | `s3` | `r2` |
|---|---|---|
| Default region | `us-east-1` | `auto` (`""` and `us-east-1` alias to `auto`) |
| `GetBucketLocation` | configured region | `auto` |
| User metadata limit | 2,048 bytes | 8,192 bytes |
| `x-amz-acl: private` | accepted (no-op); others `501` | rejected (`501 NotImplemented`) |
| Expired presigned URL | `403 AccessDenied` | `403 ExpiredRequest` |

## SDK examples & agent skill

- **SDK demos** (`Go`, `Python`, `JavaScript`, `Java`, `Rust`, `C++`, Docker-only): [examples/sdk/](examples/sdk/README.md) — run all six with `./examples/sdk/run-demos.sh`.
- **Agent skill**: [skills/bloodfs/SKILL.md](skills/bloodfs/SKILL.md) — concise CLI, profile, JSON contract, and troubleshooting reference for AI coding agents.

## Documentation

- [docs/COMPATIBILITY.md](docs/COMPATIBILITY.md) — supported operations, checksums, limits, and known differences.
- [docs/LOCAL_CLI.md](docs/LOCAL_CLI.md) — `docker run`, running from source, and AWS CLI examples.
- [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md) — building/testing and WAL/durability internals.

[![Listed on blood.so](https://blood.so/badges/lohitcode--bloodfs.svg)](https://blood.so/project/lohitcode--bloodfs/?utm_source=github&utm_medium=badge)

## License

Licensed under the [MIT License](LICENSE). Built with [Blood](https://github.com/anomalyco/blood). BloodFS is an independent project, not affiliated with Anomaly, Amazon, or Cloudflare.
