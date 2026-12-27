#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 BloodFS contributors
#
# Black-box CLI tests for BloodFS. See tests/cli/README.md.
#   bash tests/cli/run.sh
# BLOODFS_BIN overrides the binary under test (default: ./bloodfs from the repo root).
set -u

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

# Resolve the binary before changing directory so relative BLOODFS_BIN values work.
if [ -n "${BLOODFS_BIN:-}" ]; then
  case "$BLOODFS_BIN" in
    /*) BIN="$BLOODFS_BIN" ;;
    */*) BIN="$(pwd)/$BLOODFS_BIN" ;;
    *) BIN="$(command -v "$BLOODFS_BIN" 2>/dev/null || printf '%s/%s' "$(pwd)" "$BLOODFS_BIN")" ;;
  esac
else
  BIN="$ROOT_DIR/bloodfs"
fi

cd "$ROOT_DIR" || exit 1

if [ ! -x "$BIN" ]; then
  echo "error: BloodFS binary not found or not executable: $BIN" >&2
  echo "build it first: blood build bloodfs.main -o ./bloodfs" >&2
  exit 127
fi
if ! command -v python3 >/dev/null 2>&1; then
  echo "error: python3 is required for JSON assertions" >&2
  exit 127
fi

# Start from a clean BloodFS environment; every test opts into what it needs.
unset BLOODFS_PROFILE BLOODFS_ACCESS_KEY BLOODFS_SECRET_KEY BLOODFS_REGION BLOODFS_DATA_DIR \
      BLOODFS_PORT BLOODFS_HOST BLOODFS_BUCKETS BLOODFS_LOG_FORMAT BLOODFS_MAX_BODY_BYTES \
      BLOODFS_MAX_HEAD_BYTES BLOODFS_MAX_HEADERS BLOODFS_CLOCK_SKEW_SECONDS BLOODFS_AUTO_MIGRATE \
      BLOODFS_UI BLOODFS_UI_PORT BLOODFS_PUBLIC_ENDPOINT BLOODFS_DURABILITY BLOODFS_PROFILE_OPS

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/bloodfs-cli-tests.XXXXXX")" || exit 1
TMP_HOME="$TMP_DIR/home"
mkdir -p "$TMP_HOME"
export HOME="$TMP_HOME"

PORT_PID=""
SERVER_PID=""
stop_server() {
  if [ -n "$SERVER_PID" ]; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
    SERVER_PID=""
  fi
}
cleanup() {
  stop_server
  if [ -n "$PORT_PID" ]; then
    kill "$PORT_PID" 2>/dev/null || true
    wait "$PORT_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

PASS_COUNT=0
FAIL_COUNT=0
CURRENT_TEST=""
CURRENT_FAIL=""
TEST_FAILED=0

OUT_FILE="$TMP_DIR/stdout"
ERR_FILE="$TMP_DIR/stderr"
RC=0
OUT=""
ERR=""

begin_test() {
  CURRENT_TEST="$1"
  CURRENT_FAIL=""
  TEST_FAILED=0
}

note_fail() {
  TEST_FAILED=1
  if [ -z "$CURRENT_FAIL" ]; then
    CURRENT_FAIL="$1"
  else
    CURRENT_FAIL="$CURRENT_FAIL; $1"
  fi
}

end_test() {
  if [ "$TEST_FAILED" -eq 0 ]; then
    PASS_COUNT=$((PASS_COUNT + 1))
    printf 'PASS %s\n' "$CURRENT_TEST"
  else
    FAIL_COUNT=$((FAIL_COUNT + 1))
    printf 'FAIL %s: %s\n' "$CURRENT_TEST" "$CURRENT_FAIL"
  fi
}

one_line() {
  printf '%s' "$1" | tr '\n' ' ' | cut -c1-240
}

# run_bfs ARGS...  -> sets RC, OUT (stdout, trailing newlines stripped), ERR (stderr)
run_bfs() {
  : > "$OUT_FILE"
  : > "$ERR_FILE"
  "$BIN" "$@" > "$OUT_FILE" 2> "$ERR_FILE"
  RC=$?
  OUT="$(cat "$OUT_FILE")"
  ERR="$(cat "$ERR_FILE")"
}

expect_rc() {
  if [ "$RC" -ne "$1" ]; then
    note_fail "expected exit $1, got $RC (stdout: $(one_line "$OUT") | stderr: $(one_line "$ERR"))"
  fi
}

out_has() {
  case "$OUT" in
    *"$1"*) ;;
    *) note_fail "stdout missing '$1' (stdout: $(one_line "$OUT"))" ;;
  esac
}

out_lacks() {
  case "$OUT" in
    *"$1"*) note_fail "stdout unexpectedly contains '$1'" ;;
  esac
}

err_has() {
  case "$ERR" in
    *"$1"*) ;;
    *) note_fail "stderr missing '$1' (stderr: $(one_line "$ERR"))" ;;
  esac
}

# json_check DESC PYTHON_EXPR
# Parses $OUT_FILE as exactly one JSON value (single line) into `d` and evaluates the expression.
json_check() {
  local py_err
  if ! py_err="$(python3 -c '
import json, sys
try:
    raw = open(sys.argv[1], encoding="utf-8").read()
    lines = [l for l in raw.splitlines() if l.strip()]
    if len(lines) != 1:
        raise SystemExit("expected one JSON line, got %d line(s)" % len(lines))
    d = json.loads(lines[0])
except SystemExit:
    raise
except Exception as e:
    raise SystemExit("invalid JSON: %s" % e)
try:
    ok = eval(sys.argv[2], {"d": d})
except Exception as e:
    raise SystemExit("expression error: %s: %s" % (sys.argv[2], e))
if not ok:
    raise SystemExit("false: %s" % sys.argv[2])
' "$OUT_FILE" "$2" 2>&1)"; then
    note_fail "json check '$1' failed: $(one_line "$py_err")"
  fi
}

reset_env() {
  unset BLOODFS_PROFILE BLOODFS_ACCESS_KEY BLOODFS_SECRET_KEY BLOODFS_REGION BLOODFS_DATA_DIR \
        BLOODFS_PORT BLOODFS_HOST BLOODFS_BUCKETS BLOODFS_LOG_FORMAT BLOODFS_MAX_BODY_BYTES \
        BLOODFS_MAX_HEAD_BYTES BLOODFS_MAX_HEADERS BLOODFS_CLOCK_SKEW_SECONDS BLOODFS_AUTO_MIGRATE \
        BLOODFS_UI BLOODFS_UI_PORT BLOODFS_PUBLIC_ENDPOINT BLOODFS_DURABILITY BLOODFS_PROFILE_OPS
  export HOME="$TMP_HOME"
  export BLOODFS_DATA_DIR=memory
}

write_format() { # path format_version product created_with
  printf '{"format_version": %s, "product": "%s", "created_with": "%s"}\n' "$2" "$3" "$4" > "$1"
}

dir_is_empty() { # dir
  [ -z "$(ls -A "$1" 2>/dev/null)" ]
}

alloc_ports() { # prints two distinct free TCP ports on 127.0.0.1
  python3 -c '
import socket
s1 = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s1.bind(("127.0.0.1", 0))
s2 = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s2.bind(("127.0.0.1", 0))
print("%d %d" % (s1.getsockname()[1], s2.getsockname()[1]))
s1.close()
s2.close()
'
}

port_is_open() { # port
  python3 -c '
import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.settimeout(0.2)
try:
    rc = s.connect_ex(("127.0.0.1", int(sys.argv[1])))
finally:
    s.close()
raise SystemExit(0 if rc == 0 else 1)
' "$1" 2>/dev/null
}

wait_for_port() { # port pid
  local port="$1"
  local pid="$2"
  local i=0
  while [ "$i" -lt 100 ]; do
    if ! kill -0 "$pid" 2>/dev/null; then
      return 1
    fi
    if port_is_open "$port"; then
      return 0
    fi
    sleep 0.05
    i=$((i + 1))
  done
  return 1
}

# ---------------------------------------------------------------------------
# help / version
# ---------------------------------------------------------------------------

test_help() {
  begin_test "help prints usage and lists commands"
  reset_env
  run_bfs help
  expect_rc 0
  out_has "Usage"
  out_has "bloodfs version"
  out_has "bloodfs doctor"
  out_has "bloodfs contract"
  out_has "bloodfs migrate"
  out_has "bloodfs help"
  run_bfs --help
  expect_rc 0
  out_has "Usage"
  end_test
}

test_version() {
  begin_test "--version, version and version --json"
  reset_env
  run_bfs --version
  expect_rc 0
  out_has "0.1.0"
  out_has "Blood"

  run_bfs version
  expect_rc 0
  out_has "0.1.0"
  out_has "0.0.24"
  out_has "Data format:"
  out_has "data directory: memory"

  run_bfs version --json
  expect_rc 0
  json_check "version schema" 'd["schema"] == "bloodfs.version/v1" and d["product"] == "bloodfs"'
  json_check "version numbers" 'd["version"] == "0.1.0" and d["blood"] == "0.0.24" and d["compatibilityLine"] == "0.1"'
  json_check "data format range" 'd["dataFormatMin"] == 1 and d["dataFormatMax"] == 1'
  json_check "data dir state" 'd["dataDirState"] == "memory"'
  end_test
}

# ---------------------------------------------------------------------------
# usage errors
# ---------------------------------------------------------------------------

test_usage_errors() {
  begin_test "unknown command, unknown flag and bad --port exit 2"
  reset_env
  run_bfs frobnicate
  expect_rc 2
  err_has "unknown command"

  run_bfs version --frobnicate
  expect_rc 2
  err_has "unknown flag"

  run_bfs --port abc
  expect_rc 2
  err_has "invalid port"

  run_bfs doctor --port abc --json
  expect_rc 2
  err_has "invalid port"

  run_bfs version --profile nope
  expect_rc 2
  err_has "invalid profile"

  run_bfs version --port
  expect_rc 2
  err_has "missing value"
  end_test
}

# ---------------------------------------------------------------------------
# doctor
# ---------------------------------------------------------------------------

test_doctor_memory() {
  begin_test "doctor --json exits 0 in memory mode with a valid report"
  reset_env
  run_bfs doctor --json
  expect_rc 0
  json_check "doctor schema" 'd["schema"] == "bloodfs.doctor/v1" and d["version"] == "0.1.0"'
  json_check "doctor ok" 'd["ok"] is True and d["dataDirState"] == "memory"'
  json_check "doctor check names" '{"data-dir", "profile", "credentials", "network", "port", "buckets", "toolchain"} <= {c["name"] for c in d["checks"]}'
  json_check "doctor statuses" 'all(c["status"] in ("ok", "warn", "fail") for c in d["checks"]) and all(c["status"] != "fail" for c in d["checks"])'
  json_check "credentials warning" 'next(c for c in d["checks"] if c["name"] == "credentials")["status"] == "warn"'
  json_check "data-dir ok" 'next(c for c in d["checks"] if c["name"] == "data-dir")["status"] == "ok"'
  json_check "profile check" 'next(c for c in d["checks"] if c["name"] == "profile")["message"].find("profile s3") >= 0 and next(c for c in d["checks"] if c["name"] == "profile")["message"].find("us-east-1") >= 0'

  run_bfs doctor
  expect_rc 0
  out_has "[ok] data-dir"
  out_has "[warn] credentials"
  out_has "[ok] toolchain"
  out_has "summary:"
  end_test
}

test_doctor_environment_checks() {
  begin_test "doctor reflects env profile/region/credentials/host/buckets"
  reset_env
  export BLOODFS_PROFILE=r2
  export BLOODFS_REGION=eu-west-1
  export BLOODFS_ACCESS_KEY=env-access
  export BLOODFS_SECRET_KEY=env-secret
  export BLOODFS_HOST=0.0.0.0
  export BLOODFS_BUCKETS=alpha,beta-1
  run_bfs doctor --json
  expect_rc 0
  json_check "still ok with warnings" 'd["ok"] is True and d["dataDirState"] == "memory"'
  json_check "custom credentials" 'next(c for c in d["checks"] if c["name"] == "credentials")["status"] == "ok"'
  json_check "public host warns" 'next(c for c in d["checks"] if c["name"] == "network")["status"] == "warn" and "0.0.0.0" in next(c for c in d["checks"] if c["name"] == "network")["message"]'
  json_check "r2 region" 'next(c for c in d["checks"] if c["name"] == "profile")["message"].find("profile r2") >= 0 and next(c for c in d["checks"] if c["name"] == "profile")["message"].find("auto") >= 0 and next(c for c in d["checks"] if c["name"] == "profile")["message"].find("ignores BLOODFS_REGION") >= 0'
  json_check "valid buckets" 'next(c for c in d["checks"] if c["name"] == "buckets")["status"] == "ok" and "alpha" in next(c for c in d["checks"] if c["name"] == "buckets")["message"] and "beta-1" in next(c for c in d["checks"] if c["name"] == "buckets")["message"]'
  end_test
}

test_doctor_buckets_invalid() {
  begin_test "doctor fails on invalid bucket names"
  reset_env
  run_bfs doctor --json --buckets good-bucket,Bad_Name
  expect_rc 1
  json_check "invalid bucket report" 'd["ok"] is False and d["dataDirState"] == "memory"'
  json_check "buckets check fails with name" 'next(c for c in d["checks"] if c["name"] == "buckets")["status"] == "fail" and "Bad_Name" in next(c for c in d["checks"] if c["name"] == "buckets")["message"]'

  run_bfs doctor --json --buckets good-bucket,ok-bucket2
  expect_rc 0
  json_check "valid buckets ok" 'd["ok"] is True and next(c for c in d["checks"] if c["name"] == "buckets")["status"] == "ok"'
  end_test
}

test_doctor_port_in_use() {
  begin_test "doctor warns (still exits 0) when the port is in use"
  reset_env
  local port_file="$TMP_DIR/port"
  rm -f "$port_file"
  python3 - "$port_file" >/dev/null 2>&1 <<'PY' &
import socket, sys, time
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(1)
with open(sys.argv[1], "w", encoding="utf-8") as f:
    f.write(str(s.getsockname()[1]))
    f.flush()
time.sleep(20)
PY
  PORT_PID=$!
  local i=0
  while [ ! -s "$port_file" ] && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  local port
  port="$(cat "$port_file" 2>/dev/null || true)"
  if [ -z "$port" ]; then
    note_fail "could not start local listener for port-in-use test"
  else
    run_bfs doctor --json --port "$port"
    expect_rc 0
    json_check "port busy is a warning" 'd["ok"] is True and next(c for c in d["checks"] if c["name"] == "port")["status"] == "warn" and "'"$port"'" in next(c for c in d["checks"] if c["name"] == "port")["message"]'
  fi
  kill "$PORT_PID" 2>/dev/null || true
  wait "$PORT_PID" 2>/dev/null || true
  PORT_PID=""
  end_test
}

test_doctor_ok_data_dir() {
  begin_test "doctor accepts a formatVersion 1 data dir and leaves it untouched"
  reset_env
  local dir="$TMP_DIR/data-ok"
  mkdir -p "$dir"
  write_format "$dir/format.json" 1 bloodfs 0.1.0
  local before
  before="$(cat "$dir/format.json")"
  export BLOODFS_DATA_DIR="$dir"
  run_bfs doctor --json
  expect_rc 0
  json_check "ok data dir" 'd["ok"] is True and d["dataDirState"] == "ok"'
  json_check "format details" 'next(c for c in d["checks"] if c["name"] == "data-format")["status"] == "ok" and "created_with=0.1.0" in next(c for c in d["checks"] if c["name"] == "data-format")["message"] and "format_version=1" in next(c for c in d["checks"] if c["name"] == "data-format")["message"]'
  json_check "writable check" 'next(c for c in d["checks"] if c["name"] == "writable")["status"] == "ok"'
  if [ "$(ls -A "$dir")" != "format.json" ]; then
    note_fail "doctor left files behind in the data dir: $(ls -A "$dir" | tr '\n' ' ')"
  fi
  if [ "$(cat "$dir/format.json")" != "$before" ]; then
    note_fail "doctor modified format.json"
  fi
  end_test
}

test_doctor_product_mismatch() {
  begin_test "doctor fails when format.json product is not bloodfs"
  reset_env
  local dir="$TMP_DIR/data-other"
  mkdir -p "$dir"
  write_format "$dir/format.json" 1 other-product 0.1.0
  export BLOODFS_DATA_DIR="$dir"
  run_bfs doctor --json
  expect_rc 1
  json_check "product mismatch" 'd["ok"] is False and d["dataDirState"] == "ok" and next(c for c in d["checks"] if c["name"] == "data-format")["status"] == "fail" and "other-product" in next(c for c in d["checks"] if c["name"] == "data-format")["message"]'
  end_test
}

# ---------------------------------------------------------------------------
# contract
# ---------------------------------------------------------------------------

test_contract() {
  begin_test "contract prints the bloodfs.contract/v1 JSON document"
  reset_env
  run_bfs contract
  expect_rc 0
  json_check "contract identity" 'd["schema"] == "bloodfs.contract/v1" and d["product"] == "bloodfs" and d["version"] == "0.1.0" and d["blood"] == "0.0.24" and d["compatibilityLine"] == "0.1"'
  json_check "profiles and formats" 'd["profiles"] == ["s3", "r2"] and d["formats"] == ["s3", "r2"]'
  json_check "operations" '"ListObjectsV2" in d["operations"] and "PutObject" in d["operations"] and "CompleteMultipartUpload" in d["operations"] and "PutBucketCors" in d["operations"]'
  json_check "cli commands" 'set(d["cliCommands"]) == {"serve", "version", "doctor", "contract", "migrate", "help"}'
  json_check "env vars" '"BLOODFS_DATA_DIR" in d["envVars"] and "BLOODFS_PROFILE" in d["envVars"]'
  json_check "exit codes" 'd["exitCodes"] == ["0", "1", "2", "3", "4", "5"] and d["dataFormatMax"] == 1'
  json_check "mcp tools" 'd["mcpTools"] == []'
  json_check "unsupported operations" '{"ACLs", "tagging", "versioning", "lifecycle", "encryption", "website", "logging", "notification", "replication", "object-lock", "policy", "publicAccessBlock", "ownershipControls", "restore", "select", "attributes", "torrent", "analytics", "metrics", "inventory", "accelerate", "requestPayment", "session", "renameObject"} <= set(d["unsupportedOperations"])'
  json_check "features" 'set(d["features"]) == {"sigv4-header", "sigv4-presign", "aws-chunked", "checksums-crc32", "checksums-crc32c", "checksums-crc64nvme", "checksums-sha1", "checksums-sha256", "cors", "virtual-host-localhost", "multipart", "conditional-writes", "range"}'
  json_check "limits" 'd["limits"] == {"maxKeyBytes": 1024, "maxListKeys": 1000, "maxPartNumber": 10000, "minPartSizeBytes": 5242880, "presignMaxExpiresSeconds": 604800, "s3MetadataBytes": 2048, "r2MetadataBytes": 8192, "maxBodyBytesDefault": 67108864}'
  json_check "json schemas" 'd["jsonSchemas"] == {"version": "bloodfs.version/v1", "doctor": "bloodfs.doctor/v1", "contract": "bloodfs.contract/v1", "log": "bloodfs.log/v1"}'
  json_check "log fields" 'd["logFields"] == ["seq", "time", "requestId", "method", "path", "status", "bytesSent", "durationMs", "errorCode"]'

  run_bfs contract --json
  expect_rc 0
  json_check "contract --json accepted" 'd["schema"] == "bloodfs.contract/v1"'
  end_test
}

# ---------------------------------------------------------------------------
# migrate
# ---------------------------------------------------------------------------

test_migrate_memory() {
  begin_test "migrate exits 0 in memory mode (plain, --check, --json)"
  reset_env
  run_bfs migrate
  expect_rc 0
  out_has "memory mode"
  out_has "nothing to do"

  run_bfs migrate --check
  expect_rc 0
  out_has "bloodfs migrate --check"
  out_has "memory mode"

  run_bfs migrate --json
  expect_rc 0
  json_check "migrate json memory" 'd["schema"] == "bloodfs.migrate/v1" and d["version"] == "0.1.0" and d["dataDirState"] == "memory" and d["changed"] is False and d["exitCode"] == 0'

  run_bfs migrate --check --json
  expect_rc 0
  json_check "migrate check json memory" 'd["schema"] == "bloodfs.migrate/v1" and d["dataDirState"] == "memory" and d["changed"] is False and d["exitCode"] == 0'
  end_test
}

test_migrate_not_initialized() {
  begin_test "migrate reports an uninitialized data dir without creating files"
  reset_env
  unset BLOODFS_DATA_DIR
  run_bfs version --json
  expect_rc 0
  json_check "default HOME data dir is not initialized" 'd["dataDirState"] == "not-initialized"'
  if [ -e "$TMP_HOME/.local/share/bloodfs" ]; then
    note_fail "version created the default data directory"
  fi

  local dir="$TMP_DIR/data-not-init"
  mkdir -p "$dir"
  export BLOODFS_DATA_DIR="$dir"
  run_bfs version --json
  expect_rc 0
  json_check "empty dir is not initialized" 'd["dataDirState"] == "not-initialized"'

  run_bfs migrate
  expect_rc 0
  out_has "not initialized yet"
  out_has "no files were created"
  if ! dir_is_empty "$dir"; then
    note_fail "migrate created files: $(ls -A "$dir" | tr '\n' ' ')"
  fi

  run_bfs migrate --check
  expect_rc 0
  if ! dir_is_empty "$dir"; then
    note_fail "migrate --check created files: $(ls -A "$dir" | tr '\n' ' ')"
  fi

  run_bfs migrate --json
  expect_rc 0
  json_check "migrate json not-initialized" 'd["schema"] == "bloodfs.migrate/v1" and d["dataDirState"] == "not-initialized" and d["changed"] is False and d["exitCode"] == 0'
  run_bfs migrate --check --json
  expect_rc 0
  json_check "migrate check json not-initialized" 'd["dataDirState"] == "not-initialized" and d["changed"] is False and d["exitCode"] == 0'
  if ! dir_is_empty "$dir"; then
    note_fail "migrate --json created files: $(ls -A "$dir" | tr '\n' ' ')"
  fi
  end_test
}

test_migrate_ok_dir() {
  begin_test "migrate on a formatVersion 1 data dir exits 0 and changes nothing"
  reset_env
  local dir="$TMP_DIR/data-migrate-ok"
  mkdir -p "$dir"
  write_format "$dir/format.json" 1 bloodfs 0.1.0
  local before
  before="$(cat "$dir/format.json")"
  export BLOODFS_DATA_DIR="$dir"

  run_bfs migrate
  expect_rc 0
  out_has "no migration required"

  run_bfs migrate --check
  expect_rc 0
  out_has "bloodfs migrate --check"
  out_has "no migration required"

  run_bfs migrate --json
  expect_rc 0
  json_check "migrate json ok" 'd["dataDirState"] == "ok" and d["changed"] is False and d["exitCode"] == 0'

  run_bfs migrate --check --json
  expect_rc 0
  json_check "migrate check json ok" 'd["schema"] == "bloodfs.migrate/v1" and d["dataDirState"] == "ok" and d["changed"] is False and d["exitCode"] == 0'

  if [ "$(ls -A "$dir")" != "format.json" ]; then
    note_fail "migrate changed the data dir contents: $(ls -A "$dir" | tr '\n' ' ')"
  fi
  if [ "$(cat "$dir/format.json")" != "$before" ]; then
    note_fail "migrate modified format.json"
  fi
  end_test
}

# ---------------------------------------------------------------------------
# too-new / unreadable fixtures
# ---------------------------------------------------------------------------

test_too_new_data_dir() {
  begin_test "too-new data dir: doctor 1, migrate 3, version 0 (too-new)"
  reset_env
  local dir="$TMP_DIR/data-too-new"
  mkdir -p "$dir"
  printf '{"format_version": 99, "product":"bloodfs","created_with":"9.9.9"}\n' > "$dir/format.json"
  local before
  before="$(cat "$dir/format.json")"
  export BLOODFS_DATA_DIR="$dir"

  run_bfs doctor --json
  expect_rc 1
  json_check "doctor too-new" 'd["schema"] == "bloodfs.doctor/v1" and d["ok"] is False and d["dataDirState"] == "too-new"'
  json_check "data-dir fail" 'next(c for c in d["checks"] if c["name"] == "data-dir")["status"] == "fail" and "upgrade" in next(c for c in d["checks"] if c["name"] == "data-dir")["message"].lower()'

  run_bfs doctor
  expect_rc 1
  out_has "[fail] data-dir"

  run_bfs migrate
  expect_rc 3
  err_has "newer"
  err_has "upgrade"

  run_bfs migrate --check
  expect_rc 3
  err_has "bloodfs migrate --check"

  run_bfs migrate --json
  expect_rc 3
  json_check "migrate json too-new" 'd["schema"] == "bloodfs.migrate/v1" and d["version"] == "0.1.0" and d["dataDirState"] == "too-new" and d["changed"] is False and d["exitCode"] == 3'

  run_bfs migrate --check --json
  expect_rc 3
  json_check "migrate check json too-new" 'd["schema"] == "bloodfs.migrate/v1" and d["dataDirState"] == "too-new" and d["changed"] is False and d["exitCode"] == 3'

  run_bfs version --json
  expect_rc 0
  json_check "version too-new still 0" 'd["schema"] == "bloodfs.version/v1" and d["dataDirState"] == "too-new" and d["version"] == "0.1.0" and d["blood"] == "0.0.24"'

  run_bfs version
  expect_rc 0
  out_has "too-new"

  if [ "$(cat "$dir/format.json")" != "$before" ]; then
    note_fail "a non-migrating command modified format.json"
  fi
  end_test
}

test_unreadable_data_dir() {
  begin_test "unreadable format.json: doctor 1, migrate 1, version 0"
  reset_env
  local dir="$TMP_DIR/data-unreadable"
  mkdir -p "$dir"
  printf 'this is not json\n' > "$dir/format.json"
  export BLOODFS_DATA_DIR="$dir"

  run_bfs doctor --json
  expect_rc 1
  json_check "doctor unreadable" 'd["ok"] is False and d["dataDirState"] == "unreadable" and next(c for c in d["checks"] if c["name"] == "data-dir")["status"] == "fail"'

  run_bfs migrate
  expect_rc 1
  err_has "could not be read"

  run_bfs migrate --json
  expect_rc 1
  json_check "migrate json unreadable" 'd["schema"] == "bloodfs.migrate/v1" and d["dataDirState"] == "unreadable" and d["changed"] is False and d["exitCode"] == 1'

  run_bfs version --json
  expect_rc 0
  json_check "version unreadable still 0" 'd["schema"] == "bloodfs.version/v1" and d["dataDirState"] == "unreadable"'
  end_test
}

# ---------------------------------------------------------------------------
# serve CLI, UI, lock, format refusal and JSON logs (BF-025)
# ---------------------------------------------------------------------------

test_serve_flag_and_env_errors() {
  begin_test "unknown --name=value flag, serve --check, and invalid BLOODFS_HOST"
  reset_env
  run_bfs --prot=9001
  expect_rc 2
  err_has "unknown flag"

  run_bfs serve --check
  expect_rc 2
  err_has "--check"

  export BLOODFS_HOST=not-a-valid-host
  run_bfs doctor --json
  if [ "$RC" -eq 0 ]; then
    note_fail "expected non-zero exit for invalid BLOODFS_HOST, got 0"
  fi
  expect_rc 2
  err_has "BLOODFS_HOST"
  end_test
}

test_serve_no_ui() {
  begin_test "serve --no-ui leaves the UI port closed"
  reset_env
  local ports api_port ui_port
  ports="$(alloc_ports)"
  api_port="${ports%% *}"
  ui_port="${ports#* }"
  if [ -z "$api_port" ] || [ -z "$ui_port" ]; then
    note_fail "could not allocate free ports"
    end_test
    return
  fi
  : > "$OUT_FILE"
  : > "$ERR_FILE"
  "$BIN" serve --data-dir memory --port "$api_port" --ui-port "$ui_port" --no-ui > "$OUT_FILE" 2> "$ERR_FILE" &
  SERVER_PID=$!
  if ! wait_for_port "$api_port" "$SERVER_PID"; then
    note_fail "server did not start listening on API port $api_port (stderr: $(one_line "$(cat "$ERR_FILE")"))"
  elif port_is_open "$ui_port"; then
    note_fail "UI port $ui_port unexpectedly accepted connections with --no-ui"
  fi
  stop_server
  end_test
}

test_serve_env_ui_off() {
  begin_test "BLOODFS_UI=off and BLOODFS_UI=OFF leave the UI port closed"
  local val
  for val in off OFF; do
    reset_env
    export BLOODFS_UI="$val"
    local ports api_port ui_port
    ports="$(alloc_ports)"
    api_port="${ports%% *}"
    ui_port="${ports#* }"
    if [ -z "$api_port" ] || [ -z "$ui_port" ]; then
      note_fail "could not allocate free ports for BLOODFS_UI=$val"
      continue
    fi
    : > "$OUT_FILE"
    : > "$ERR_FILE"
    "$BIN" serve --data-dir memory --port "$api_port" --ui-port "$ui_port" > "$OUT_FILE" 2> "$ERR_FILE" &
    SERVER_PID=$!
    if ! wait_for_port "$api_port" "$SERVER_PID"; then
      note_fail "server did not start with BLOODFS_UI=$val on API port $api_port (stderr: $(one_line "$(cat "$ERR_FILE")"))"
    elif port_is_open "$ui_port"; then
      note_fail "UI port $ui_port unexpectedly accepted connections with BLOODFS_UI=$val"
    fi
    stop_server
  done
  end_test
}

test_serve_too_new_data_dir() {
  begin_test "serve on a too-new data dir (formatVersion 99) exits 3"
  reset_env
  local dir="$TMP_DIR/data-serve-too-new"
  mkdir -p "$dir"
  write_format "$dir/format.json" 99 bloodfs 9.9.9
  local before
  before="$(cat "$dir/format.json")"
  local ports api_port
  ports="$(alloc_ports)"
  api_port="${ports%% *}"

  run_bfs serve --data-dir "$dir" --port "$api_port" --no-ui
  expect_rc 3
  err_has "newer"
  if [ "$(cat "$dir/format.json")" != "$before" ]; then
    note_fail "serve modified format.json in too-new data dir"
  fi
  end_test
}

test_serve_unreadable_data_dir() {
  begin_test "serve on an unreadable/corrupt format.json exits 1"
  reset_env
  local dir="$TMP_DIR/data-serve-unreadable"
  mkdir -p "$dir"
  printf 'this is not json\n' > "$dir/format.json"
  local ports api_port
  ports="$(alloc_ports)"
  api_port="${ports%% *}"

  run_bfs serve --data-dir "$dir" --port "$api_port" --no-ui
  expect_rc 1
  err_has "corrupt"
  end_test
}

test_serve_data_dir_lock() {
  begin_test "second concurrent serve on the same data dir exits 4"
  reset_env
  local dir="$TMP_DIR/data-serve-lock"
  mkdir -p "$dir"
  local ports port1 port2
  ports="$(alloc_ports)"
  port1="${ports%% *}"
  port2="${ports#* }"
  local lock1_out="$TMP_DIR/lock1.out"
  local lock1_err="$TMP_DIR/lock1.err"
  : > "$lock1_out"
  : > "$lock1_err"
  "$BIN" serve --data-dir "$dir" --port "$port1" --no-ui > "$lock1_out" 2> "$lock1_err" &
  SERVER_PID=$!
  if ! wait_for_port "$port1" "$SERVER_PID"; then
    note_fail "first server did not start listening on port $port1 (stderr: $(one_line "$(cat "$lock1_err")"))"
  else
    run_bfs serve --data-dir "$dir" --port "$port2" --no-ui
    expect_rc 4
    err_has "locked"
  fi
  stop_server
  end_test
}

test_serve_json_logs() {
  begin_test "serve --log-format json emits valid JSONL including special chars in --data-dir"
  reset_env
  local dir="$TMP_DIR/data dir \"quoted\" \\slash"
  mkdir -p "$dir"
  local ports api_port
  ports="$(alloc_ports)"
  api_port="${ports%% *}"
  : > "$OUT_FILE"
  : > "$ERR_FILE"
  "$BIN" serve --data-dir "$dir" --port "$api_port" --no-ui --log-format json > "$OUT_FILE" 2> "$ERR_FILE" &
  SERVER_PID=$!
  if ! wait_for_port "$api_port" "$SERVER_PID"; then
    note_fail "server did not start listening on port $api_port (stderr: $(one_line "$(cat "$ERR_FILE")"))"
    stop_server
    end_test
    return
  fi

  python3 - "$api_port" >/dev/null 2>&1 <<'PY' || true
import http.client, sys
conn = http.client.HTTPConnection("127.0.0.1", int(sys.argv[1]), timeout=2)
conn.request("GET", "/")
resp = conn.getresponse()
resp.read()
conn.close()
PY

  stop_server

  local py_err
  if ! py_err="$(python3 - "$OUT_FILE" "$dir" "$api_port" 2>&1 <<'PY'
import json, sys

path, expected_dir, expected_port = sys.argv[1], sys.argv[2], int(sys.argv[3])
raw = open(path, encoding="utf-8").read()
lines = [l for l in raw.splitlines() if l.strip()]
if not lines:
    raise SystemExit("no JSONL lines emitted on stdout")

objs = []
for idx, line in enumerate(lines, 1):
    try:
        obj = json.loads(line)
    except Exception as e:
        raise SystemExit("line %d is invalid JSON: %s (%r)" % (idx, e, line[:160]))
    if not isinstance(obj, dict):
        raise SystemExit("line %d is not a JSON object: %r" % (idx, obj))
    objs.append(obj)

starts = [o for o in objs if o.get("event") == "server.starting"]
if not starts:
    raise SystemExit("missing server.starting event in %d JSONL line(s)" % len(objs))
st = starts[0]
if st.get("schema") != "bloodfs.log/v1":
    raise SystemExit("unexpected startup schema: %r" % st.get("schema"))
if st.get("dataDir") != expected_dir:
    raise SystemExit("startup dataDir mismatch: got %r, expected %r" % (st.get("dataDir"), expected_dir))
if st.get("port") != expected_port:
    raise SystemExit("startup port mismatch: got %r, expected %r" % (st.get("port"), expected_port))
if st.get("ui") is not False:
    raise SystemExit("startup ui mismatch: got %r, expected False" % st.get("ui"))

reqs = [o for o in objs if "requestId" in o]
if not reqs:
    raise SystemExit("missing request log entry in %d JSONL line(s)" % len(objs))
r = reqs[0]
if r.get("method") != "GET" or r.get("path") != "/" or not isinstance(r.get("status"), int):
    raise SystemExit("unexpected request log entry: %r" % r)
PY
)"; then
    note_fail "JSONL validation failed: $(one_line "$py_err")"
  fi
  end_test
}

# ---------------------------------------------------------------------------
# run
# ---------------------------------------------------------------------------

test_help
test_version
test_usage_errors
test_doctor_memory
test_doctor_environment_checks
test_doctor_buckets_invalid
test_doctor_port_in_use
test_doctor_ok_data_dir
test_doctor_product_mismatch
test_contract
test_migrate_memory
test_migrate_not_initialized
test_migrate_ok_dir
test_too_new_data_dir
test_unreadable_data_dir
test_serve_flag_and_env_errors
test_serve_no_ui
test_serve_env_ui_off
test_serve_too_new_data_dir
test_serve_unreadable_data_dir
test_serve_data_dir_lock
test_serve_json_logs

printf '\n%d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
if [ "$FAIL_COUNT" -ne 0 ]; then
  exit 1
fi
exit 0
