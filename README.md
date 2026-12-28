# BloodFS

<img src="assets/logo.svg" alt="BloodFS logo" width="84" height="84" align="right">

A small, single-binary S3/R2-compatible object-storage emulator for local development and CI, written in [Blood](https://github.com/anomalyco/blood).

![BloodFS — S3 & R2 emulator for local and CI environments, written in Blood](assets/social-preview.png)

> **Local development and CI only.** BloodFS binds loopback by default, ships public dev credentials, serves plain HTTP (no TLS), and uses Blood's unaudited `std.crypto` for SigV4. Do not expose it to untrusted networks or store data you cannot lose.

## Quickstart

**Docker Compose**

```yaml
services:
  bloodfs:
    image: ghcr.io/lohitcode/bloodfs:dev
    ports:
      - "127.0.0.1:9000:9000"  # S3 / R2 API
      - "127.0.0.1:9001:9001"  # Web console (set BLOODFS_UI: off to disable)
    environment:
      BLOODFS_PROFILE: r2
      BLOODFS_ACCESS_KEY: test
      BLOODFS_SECRET_KEY: testsecret
      BLOODFS_BUCKETS: app-uploads
    volumes:
      - bloodfs-data:/data

volumes:
  bloodfs-data:
```

**Docker**

```sh
docker run --rm -p 127.0.0.1:9000:9000 -p 127.0.0.1:9001:9001 \
  -e BLOODFS_PROFILE=r2 -e BLOODFS_ACCESS_KEY=test -e BLOODFS_SECRET_KEY=testsecret \
  -e BLOODFS_BUCKETS=app-uploads ghcr.io/lohitcode/bloodfs:dev
```

**From source** (requires Blood `0.0.24`, Clang 16+, and `lld`)

```sh
blood pkg fetch
BLOOD_CPU=generic blood build bloodfs.main -o bloodfs
./bloodfs serve --buckets app-uploads
```

**AWS CLI** (region `auto` for `r2`, `us-east-1` for `s3`)

```sh
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=testsecret AWS_DEFAULT_REGION=auto
echo "hello" > hello.txt
aws --endpoint-url http://127.0.0.1:9000 s3 cp hello.txt s3://app-uploads/
aws --endpoint-url http://127.0.0.1:9000 s3 ls s3://app-uploads/
```

Path-style (`http://127.0.0.1:9000/<bucket>/<key>`) and `<bucket>.localhost` virtual-host addressing are supported. Port `9000` serves only the standard S3/R2 API; the optional server-rendered web UI runs on `http://127.0.0.1:9001`.

## Defaults

| Setting | Default | Override |
|---|---|---|
| API endpoint | `http://127.0.0.1:9000` (container: `0.0.0.0:9000`) | `--host`, `--port`, `BLOODFS_HOST`, `BLOODFS_PORT` |
| Web UI | `http://127.0.0.1:9001` (on) | `--no-ui`, `BLOODFS_UI=off`, `BLOODFS_UI_PORT` |
| Profile | `s3` | `--profile s3\|r2`, `BLOODFS_PROFILE` |
| Region | `us-east-1` (`s3`) / `auto` (`r2`) | `--region`, `BLOODFS_REGION` |
| Access / secret key | `bloodfs` / `bloodfs-dev-secret` | `--access-key`, `--secret-key`, `BLOODFS_ACCESS_KEY`, `BLOODFS_SECRET_KEY` |
| Data directory | `~/.local/share/bloodfs` (container: `/data`) | `--data-dir DIR\|memory`, `BLOODFS_DATA_DIR` |
| Durability | `ordered` | `--durability strict\|ordered\|relaxed`, `BLOODFS_DURABILITY` |
| Startup buckets | none | `--buckets a,b`, `BLOODFS_BUCKETS` |

Metadata mutations append to a CRC32C-framed `index.wal` (O(1) per mutation) and replay on startup; the WAL compacts into `index.json` when it reaches 500 entries / 2 MiB and on clean shutdown, so the data directory stays compatible with other readers of `index.json` at `formatVersion` 1. `--durability strict` uses the strongest flush (`fsync` / macOS `F_FULLFSYNC`), `ordered` (default) uses `fdatasync` / `F_BARRIERFSYNC`, and `relaxed` uses atomic rename only (no fsync; for throwaway CI/test runs). `BLOODFS_PROFILE_OPS=1` prints per-request stage timings for diagnostics.

Run `./bloodfs help` for the full flag list (`--max-body-bytes`, `--log-format`, `--clock-skew-seconds`, etc.) and subcommands (`serve`, `version`, `doctor`, `contract`, `migrate`).

## `s3` vs `r2`

Profiles are policy tables over the same server, not separate APIs:

| Behavior | `s3` | `r2` |
|---|---|---|
| Default region | `us-east-1` | `auto` (`""` and `us-east-1` alias to `auto`) |
| `GetBucketLocation` | configured region | `auto` |
| User metadata limit | 2,048 bytes | 8,192 bytes |
| `x-amz-acl: private` | accepted (no-op); others `501` | rejected (`501 NotImplemented`) |
| Expired presigned URL | `403 AccessDenied` | `403 ExpiredRequest` |

See [docs/COMPATIBILITY.md](docs/COMPATIBILITY.md) for the full supported operations matrix, checksums, multipart uploads, limits, and known differences.

## Development

```sh
blood pkg fetch
blood check
blood lint
blood test
BLOOD_CPU=generic blood build bloodfs.main -o bloodfs
```

End-to-end CLI and S3/R2 contract tests live on the standalone [`tests` branch](https://github.com/lohitcode/bloodfs/tree/tests).

Issues and pull requests are welcome — keep changes small and focused, and make sure the checks above pass. No formal contribution guide or DCO sign-off is required.

## SDK examples & agent skill

- **SDK demos** (`Go`, `Python`, `JavaScript`, `Java`, `Rust`, `C++`, Docker-only): [examples/sdk/](examples/sdk/README.md) — run all six with `./examples/sdk/run-demos.sh`.
- **Agent skill**: [skills/bloodfs/SKILL.md](skills/bloodfs/SKILL.md) — concise CLI, profile, JSON contract, and troubleshooting reference for AI coding agents.

[![Listed on blood.so](https://blood.so/badges/lohitcode--bloodfs.svg)](https://blood.so/project/lohitcode--bloodfs/?utm_source=github&utm_medium=badge)

## License

Licensed under the [MIT License](LICENSE). Built with [Blood](https://github.com/anomalyco/blood). BloodFS is an independent project, not affiliated with Anomaly, Amazon, or Cloudflare.
