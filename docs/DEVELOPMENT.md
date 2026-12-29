# BloodFS Development & Extras

## Build and test from source

Requires Blood `0.0.24`, Clang 16+, and `lld`:

```sh
blood pkg fetch
blood check
blood lint
blood test
BLOOD_CPU=generic blood build bloodfs.main -o bloodfs
python3 tests/local_dev_suite.py --bin ./bloodfs
```

End-to-end CLI and S3/R2 contract tests also live on the standalone [`tests` branch](https://github.com/lohitcode/bloodfs/tree/tests).

Issues and pull requests are welcome — keep changes small and focused, and make sure the checks above pass. No formal contribution guide or DCO sign-off is required.

## Storage & diagnostics

Metadata mutations append to a CRC32C-framed `index.wal` (O(1) per mutation) and replay on startup; the WAL compacts into `index.json` when it reaches 500 entries / 2 MiB and on clean shutdown, keeping the data directory compatible with other readers of `index.json` at `formatVersion` 1.

- `--durability strict` uses `fsync` / macOS `F_FULLFSYNC`.
- `--durability ordered` (default) uses `fdatasync` / `F_BARRIERFSYNC`.
- `--durability relaxed` uses atomic rename only (no fsync; for throwaway CI/test runs).
- `BLOODFS_PROFILE_OPS=1` prints per-request stage timings for diagnostics.
