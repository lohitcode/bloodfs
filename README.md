# BloodFS Test Suite

Standalone orphan branch containing the CLI and S3/R2 contract tests for [BloodFS](https://github.com/lohitcode/bloodfs). Keeps `main` minimal while letting you run full end-to-end tests against any local binary, Docker image, or running endpoint.

- `tests/cli/` — CLI smoke and JSON schema checks (`version`, `doctor`, `contract`, `migrate`, flags) — see [tests/cli/README.md](tests/cli/README.md)
- `tests/contract/` — S3 & R2 wire/protocol contract tests (`auth`, `buckets`, `checksums`, `copy_delete`, `cors`, `invariants`, `listing`, `multipart`, `objects`, `persistence`, `profiles`, `range_conditionals`, `sdk`) — see [tests/contract/README.md](tests/contract/README.md)

## Quickstart

Check out this branch alongside your `main` working tree:

```sh
git worktree add ../bloodfs-tests tests
cd ../bloodfs-tests
```

### Run against a local binary

```sh
BLOODFS_BIN=/path/to/bloodfs bash tests/cli/run.sh
BLOODFS_BIN=/path/to/bloodfs bash tests/contract/run.sh
```

### Run against a Docker image

```sh
BLOODFS_IMAGE=ghcr.io/lohitcode/bloodfs:dev bash tests/contract/run.sh
```

### Run against an already-running endpoint

```sh
KEEP=1 BLOODFS_ENDPOINT=http://127.0.0.1:9000 PROFILE=s3 bash tests/contract/run.sh
```

### Useful filters & flags

```sh
PROFILE=r2  BLOODFS_BIN=/path/to/bloodfs bash tests/contract/run.sh          # single profile (s3 or r2)
FILTER=multipart BLOODFS_BIN=/path/to/bloodfs bash tests/contract/run.sh     # substring filter on test id
FILTER=r2/cors   BLOODFS_BIN=/path/to/bloodfs bash tests/contract/run.sh     # profile-scoped filter
TIMING=1 VERBOSE=1 KEEP_TMP=1 BLOODFS_BIN=/path/to/bloodfs bash tests/contract/run.sh
```

Results are written to `tests/contract/out/results.json` by default (`OUT_DIR` overrides).

### Syntax check (no server needed)

```sh
for f in tests/contract/run.sh tests/contract/lib.sh tests/contract/tests/*.sh tests/cli/run.sh; do bash -n "$f"; done
python3 -m py_compile tests/contract/lib/*.py
```

### Cleanup

```sh
cd - && git worktree remove ../bloodfs-tests
```
