# BloodFS CLI tests

Black-box tests for the non-server BloodFS commands (`help`, `--version`/`version`,
`doctor`, `contract`, `migrate` and CLI usage errors). They run the compiled binary as a
user would, assert exit codes and output, and validate every `--json` document with
`python3` (no `jq` required).

## Requirements

- `bash` (3.2+), `python3`
- A built BloodFS binary (Blood toolchain 0.0.24):

```sh
blood build bloodfs.main -o ./bloodfs
```

## Run

```sh
bash tests/cli/run.sh
```

- By default the script tests `./bloodfs` at the repository root (it `cd`s there itself,
  so it can be invoked from anywhere).
- Set `BLOODFS_BIN=/path/to/bloodfs` to test another binary. Relative paths are resolved
  from your current directory before the script changes to the repository root.
- If the binary is missing, the script prints a build hint and exits `127`.
- Each test prints `PASS <name>` or `FAIL <name>: <details>`; the script exits non-zero
  if any test failed and prints a `N passed, M failed` summary.

## Isolation

- The script clears all `BLOODFS_*` environment variables first and points `HOME` at a
  fresh temporary directory, so it never reads or writes your real
  `~/.local/share/bloodfs` data directory.
- Every fixture data directory and output capture lives under one `mktemp -d` directory
  that is removed on exit (including a background listener used by the port-in-use test).
- The script runs from the repository root so `doctor` can cross-check `workspace.blood`
  for the toolchain pin.

## What is covered

| Test | Asserts |
| --- | --- |
| `help` | `help` and `--help` exit 0 and print usage with every command. |
| version | `--version`, `version` and `version --json`; JSON schema `bloodfs.version/v1`, product, version `0.1.0`, Blood `0.0.24`, compatibility line `0.1`, data format range, `dataDirState`. |
| usage errors | Unknown command, unknown flag, `--port abc`, invalid profile and missing flag value all exit `2` with a message on stderr. |
| doctor (memory) | `doctor --json` exits 0, schema `bloodfs.doctor/v1`, `ok: true`, `dataDirState: "memory"`, expected checks present, all statuses in `ok`/`warn`/`fail`, default-credential warning, human output readable. |
| doctor (env) | `BLOODFS_PROFILE=r2`, `BLOODFS_REGION`, custom credentials, `BLOODFS_HOST=0.0.0.0`, `BLOODFS_BUCKETS`: profile/region note (r2 ignores `BLOODFS_REGION`), credentials ok, public-host warning, valid buckets ok. |
| doctor (buckets) | Invalid bucket names in `--buckets` produce a `buckets` failure and exit `1`; valid names pass. |
| doctor (port) | With a local listener holding the requested port, the `port` check warns but `doctor` still exits `0`. |
| doctor (ok data dir) | A valid `format.json` (`formatVersion 1`, product `bloodfs`) yields `dataDirState: "ok"`, a `data-format` check reporting `created_with`/`format_version`, a passing `writable` check, and the directory is unchanged (no probe files left behind). |
| doctor (product mismatch) | A `format.json` with a non-`bloodfs` product fails the `data-format` check and exits `1`. |
| contract | `contract` (and `contract --json`) prints one-line JSON schema `bloodfs.contract/v1` with operations (`ListObjectsV2`, `PutObject`, ...), profiles/formats, CLI commands, env vars, exit codes, data format max, MCP tools, unsupported operations, features, limits, JSON schema names and log fields. |
| migrate (memory) | `migrate`, `migrate --check`, `migrate --json`, `migrate --check --json` exit `0`; JSON schema `bloodfs.migrate/v1` with `changed: false` and `exitCode: 0`. |
| migrate (uninitialized) | An empty data directory reports `not-initialized`; `migrate` and `migrate --check` exit `0` and create no files (`format.json` is not created). Also checks the default `$HOME` data dir is not created by informational commands. |
| migrate (ok dir) | A `formatVersion 1` data directory reports `ok`; `migrate` and `--check` exit `0`, leave the directory and `format.json` untouched. |
| too-new fixture | `format.json` with `format_version: 99` → `doctor --json` exits `1` with `ok: false` and `dataDirState: "too-new"` (failing `data-dir` check), `migrate` exits `3` (plain, `--check`, `--json`, `--check --json`), `version --json` exits `0` and reports `dataDirState: "too-new"`. Nothing modifies `format.json`. |
| unreadable fixture | A corrupt `format.json` → `doctor --json` exits `1` (`dataDirState: "unreadable"`), `migrate` exits `1` (plain and `--json`), `version --json` exits `0` with `dataDirState: "unreadable"`. |

## JSON schema checks

Every `--json` assertion first verifies the captured stdout is exactly one JSON value on a
single line, then evaluates the field assertions in Python. The schemas are additive-only:

- `bloodfs.version/v1` — `schema`, `product`, `version`, `compatibilityLine`, `blood`,
  `dataFormatMin`, `dataFormatMax`, `dataDirState`
- `bloodfs.doctor/v1` — `schema`, `version`, `ok`, `dataDirState`,
  `checks: [{name, status, message}]` with status `ok` | `warn` | `fail`
- `bloodfs.contract/v1` — `schema`, `product`, `version`, `compatibilityLine`, `blood`,
  `profiles`, `operations`, `cliCommands`, `envVars`, `exitCodes`, `dataFormatMax`,
  `mcpTools`, `unsupportedOperations`, `features`, `limits`, `jsonSchemas`, `logFields`,
  `formats`
- `bloodfs.migrate/v1` — `schema`, `version`, `dataDirState`, `changed`, `exitCode`

## Exit codes exercised

`0` success/informational, `1` doctor failure or unreadable data directory, `2` usage or
configuration error, `3` data directory too new for this binary.
