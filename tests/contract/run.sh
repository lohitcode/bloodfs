#!/usr/bin/env bash
# BloodFS S3/R2 black-box contract test suite entrypoint.
#
# Usage:
#   BLOODFS_BIN=/path/to/bloodfs tests/contract/run.sh
#   BLOODFS_IMAGE=bloodfs:test tests/contract/run.sh
#   KEEP=1 BLOODFS_ENDPOINT=http://127.0.0.1:9000 PROFILE=s3 tests/contract/run.sh
#
# Environment:
#   BLOODFS_BIN / BLOODFS_IMAGE   server under test (see SERVER_MODE)
#   SERVER_MODE=auto|bin|docker   default auto (binary when BLOODFS_BIN is set, else docker)
#   PROFILE=s3|r2|both            default both
#   FILTER=<substring>            only run tests whose id contains substring
#   PARALLEL=1|0                  run the s3 and r2 profiles concurrently (default 1 when both)
#   KEEP=1                        reuse a server at BLOODFS_ENDPOINT (default http://127.0.0.1:9000)
#   KEEP_PROFILE=s3|r2            profile of the kept server when KEEP=1 and PROFILE=both (default s3)
#   BLOODFS_ENDPOINT=URL          endpoint for KEEP=1
#   PERSISTENCE=auto|1|0          run disk persistence/restart group (default 1 unless KEEP=1)
#   OUT_DIR=DIR                   output directory for results.json (default tests/contract/out)
#   KEEP_TMP=1                    keep per-test temp dirs and server logs for debugging
#   VERBOSE=1                     print test output for failures
#   TIMING=1                      print per-test TIME lines
#   AWS_BIN=/path/to/aws          AWS CLI v2 binary (auto-detected, fallback /opt/homebrew/bin/aws)

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB="$ROOT/lib"

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------
BLOODFS_BIN="${BLOODFS_BIN:-}"
BLOODFS_IMAGE="${BLOODFS_IMAGE:-}"
SERVER_MODE="${SERVER_MODE:-auto}"
PROFILE_REQ="${PROFILE:-both}"
FILTER="${FILTER:-}"
PARALLEL="${PARALLEL:-1}"
KEEP="${KEEP:-0}"
KEEP_PROFILE="${KEEP_PROFILE:-${BLOODFS_PROFILE:-s3}}"
ENDPOINT_KEEP="${BLOODFS_ENDPOINT:-http://127.0.0.1:9000}"
PERSISTENCE="${PERSISTENCE:-auto}"
OUT_DIR="${OUT_DIR:-$ROOT/out}"
KEEP_TMP="${KEEP_TMP:-0}"
VERBOSE="${VERBOSE:-0}"
TIMING="${TIMING:-0}"

ACCESS_KEY="${BLOODFS_CONTRACT_ACCESS_KEY:-test}"
SECRET_KEY="${BLOODFS_CONTRACT_SECRET_KEY:-testsecret}"

die() { printf 'run.sh: %s\n' "$*" >&2; exit 2; }

# python3 + curl are required.
command -v python3 >/dev/null 2>&1 || die "python3 is required"
command -v curl >/dev/null 2>&1 || die "curl is required"

# AWS CLI v2.
if [ -z "${AWS_BIN:-}" ]; then
  if command -v aws >/dev/null 2>&1; then
    AWS_BIN="$(command -v aws)"
  elif [ -x /opt/homebrew/bin/aws ]; then
    AWS_BIN=/opt/homebrew/bin/aws
  else
    die "AWS CLI v2 not found (set AWS_BIN)"
  fi
fi
[ -x "$AWS_BIN" ] || die "AWS CLI binary not executable: $AWS_BIN"

case "$PROFILE_REQ" in
  s3) SELECTED_PROFILES="s3" ;;
  r2) SELECTED_PROFILES="r2" ;;
  both) SELECTED_PROFILES="s3 r2" ;;
  *) die "PROFILE must be s3, r2 or both (got '$PROFILE_REQ')" ;;
esac

if [ "$KEEP" != "1" ]; then
  case "$SERVER_MODE" in
    auto)
      if [ -n "$BLOODFS_BIN" ]; then SERVER_MODE=bin
      elif [ -n "$BLOODFS_IMAGE" ]; then SERVER_MODE=docker
      else die "set BLOODFS_BIN or BLOODFS_IMAGE (or KEEP=1 with BLOODFS_ENDPOINT)"
      fi
      ;;
    bin)
      [ -n "$BLOODFS_BIN" ] || die "SERVER_MODE=bin requires BLOODFS_BIN"
      ;;
    docker)
      [ -n "$BLOODFS_IMAGE" ] || die "SERVER_MODE=docker requires BLOODFS_IMAGE"
      ;;
    *) die "SERVER_MODE must be auto, bin or docker" ;;
  esac
fi

if [ "$KEEP" != "1" ]; then
  if [ "$SERVER_MODE" = "bin" ]; then
    [ -x "$BLOODFS_BIN" ] || die "BLOODFS_BIN is not executable: $BLOODFS_BIN"
    SERVER_KIND="bin"
  else
    command -v docker >/dev/null 2>&1 || die "docker is required for BLOODFS_IMAGE"
    SERVER_KIND="docker"
  fi
else
  SERVER_KIND="keep"
  if [ "$PROFILE_REQ" = "both" ]; then
    printf 'note: KEEP=1 with PROFILE=both runs only KEEP_PROFILE=%s against %s\n' "$KEEP_PROFILE" "$ENDPOINT_KEEP"
    case "$KEEP_PROFILE" in
      s3|r2) SELECTED_PROFILES="$KEEP_PROFILE" ;;
      *) die "KEEP_PROFILE must be s3 or r2" ;;
    esac
  fi
fi

case "$PERSISTENCE" in
  auto) if [ "$KEEP" = "1" ]; then PERSISTENCE=0; else PERSISTENCE=1; fi ;;
  1|0) ;;
  *) die "PERSISTENCE must be auto, 1 or 0" ;;
esac

# ---------------------------------------------------------------------------
# Workspace + cleanup
# ---------------------------------------------------------------------------
RUN_ID="$(python3 -S "$LIB/tool.py" rand-hex 6)"
RUN_TMP="$(mktemp -d "${TMPDIR:-/tmp}/bloodfs-contract.XXXXXX")" || die "mktemp failed"
mkdir -p "$RUN_TMP/fixtures" "$RUN_TMP/tests" "$RUN_TMP/home" "$OUT_DIR"
RESULTS_RAW="$RUN_TMP/results.raw"
: > "$RESULTS_RAW"

SERVER_PID=""
SERVER_CONTAINER=""
SERVER_LOG=""
CHILD_PIDS=""

server_stop() {
  if [ -n "$SERVER_PID" ]; then
    kill "$SERVER_PID" 2>/dev/null || true
    local i=0
    while kill -0 "$SERVER_PID" 2>/dev/null && [ "$i" -lt 50 ]; do
      sleep 0.1
      i=$((i + 1))
    done
    if kill -0 "$SERVER_PID" 2>/dev/null; then
      kill -9 "$SERVER_PID" 2>/dev/null || true
    fi
    wait "$SERVER_PID" 2>/dev/null || true
    SERVER_PID=""
  fi
  if [ -n "$SERVER_CONTAINER" ]; then
    docker rm -f "$SERVER_CONTAINER" >/dev/null 2>&1 || true
    SERVER_CONTAINER=""
  fi
}

cleanup() {
  local p
  for p in ${CHILD_PIDS:-}; do
    kill "$p" 2>/dev/null || true
  done
  server_stop
  if [ "${KEEP_TMP:-0}" = "1" ]; then
    printf 'kept temp dir: %s\n' "$RUN_TMP"
  else
    rm -rf "$RUN_TMP"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# ---------------------------------------------------------------------------
# Load helpers + test groups
# ---------------------------------------------------------------------------
# shellcheck source=lib.sh
. "$ROOT/lib.sh"

for f in invariants auth buckets objects sdk checksums listing range_conditionals copy_delete multipart cors profiles persistence; do
  # shellcheck disable=SC1090
  . "$ROOT/tests/$f.sh"
done

# ---------------------------------------------------------------------------
# Fixtures (shared across profiles; read-only for tests)
# ---------------------------------------------------------------------------
generate_fixtures() {
  python3 -S "$LIB/tool.py" rand-bytes 5242880 "$RUN_TMP/fixtures/mp_part1.bin"
  python3 -S "$LIB/tool.py" rand-bytes 1048576 "$RUN_TMP/fixtures/mp_part2.bin"
  python3 -S "$LIB/tool.py" rand-bytes 9437184 "$RUN_TMP/fixtures/mp_big9.bin"
}

# ---------------------------------------------------------------------------
# Server lifecycle
# ---------------------------------------------------------------------------
server_log_tail() {
  local log="${1:-}"
  if [ -n "$SERVER_CONTAINER" ]; then
    docker logs --tail 30 "$SERVER_CONTAINER" 2>&1 | sed 's/^/  server: /' >&2 || true
  elif [ -n "$log" ] && [ -f "$log" ]; then
    tail -n 30 "$log" | sed 's/^/  server: /' >&2 || true
  fi
}

server_start() {
  # server_start <profile> <port> <data-spec: memory|host-dir> <logfile>
  local profile="$1" port="$2" data_spec="$3" log="$4"
  SERVER_LOG="$log"
  if [ "$SERVER_KIND" = "bin" ]; then
    BLOODFS_PROFILE="$profile" \
    BLOODFS_DATA_DIR="$data_spec" \
    BLOODFS_ACCESS_KEY="$ACCESS_KEY" \
    BLOODFS_SECRET_KEY="$SECRET_KEY" \
    BLOODFS_HOST="127.0.0.1" \
    BLOODFS_PORT="$port" \
    HOME="${SERVER_HOME:-$RUN_TMP/home}" \
    "$BLOODFS_BIN" serve --no-ui >"$log" 2>&1 &
    SERVER_PID=$!
  else
    local name="bloodfs-contract-$RUN_ID-$profile-$RANDOM"
    local cid
    if [ "$data_spec" = "memory" ]; then
      cid="$(docker run -d --name "$name" \
        -p "127.0.0.1:$port:9000" \
        -e "BLOODFS_PROFILE=$profile" \
        -e "BLOODFS_DATA_DIR=memory" \
        -e "BLOODFS_ACCESS_KEY=$ACCESS_KEY" \
        -e "BLOODFS_SECRET_KEY=$SECRET_KEY" \
        "$BLOODFS_IMAGE" serve --no-ui 2>"$log")" || {
          printf 'run.sh: docker run failed\n' >&2
          cat "$log" >&2 || true
          exit 1
        }
    else
      cid="$(docker run -d --name "$name" \
        -p "127.0.0.1:$port:9000" \
        -v "$data_spec:/data" \
        -e "BLOODFS_PROFILE=$profile" \
        -e "BLOODFS_DATA_DIR=/data" \
        -e "BLOODFS_ACCESS_KEY=$ACCESS_KEY" \
        -e "BLOODFS_SECRET_KEY=$SECRET_KEY" \
        "$BLOODFS_IMAGE" serve --no-ui 2>"$log")" || {
          printf 'run.sh: docker run failed\n' >&2
          cat "$log" >&2 || true
          exit 1
        }
    fi
    SERVER_CONTAINER="$cid"
  fi
}

wait_ready() {
  # wait_ready <port> [logfile]
  local port="$1" log="${2:-}"
  local endpoint="http://127.0.0.1:$port"
  local i=0 code state
  while [ "$i" -lt 200 ]; do
    if [ "$SERVER_KIND" = "bin" ] && [ -n "$SERVER_PID" ] && ! kill -0 "$SERVER_PID" 2>/dev/null; then
      printf 'run.sh: server process exited before becoming ready\n' >&2
      server_log_tail "$log"
      exit 1
    fi
    if [ "$SERVER_KIND" = "docker" ] && [ -n "$SERVER_CONTAINER" ]; then
      state="$(docker inspect -f '{{.State.Running}}' "$SERVER_CONTAINER" 2>/dev/null || true)"
      if [ "$state" = "false" ]; then
        printf 'run.sh: container exited before becoming ready\n' >&2
        server_log_tail "$log"
        exit 1
      fi
    fi
    code="$(curl -s --max-time 1 -o /dev/null -w '%{http_code}' "$endpoint/" 2>/dev/null || true)"
    if [ -n "$code" ] && [ "$code" != "000" ]; then
      return 0
    fi
    sleep 0.1
    i=$((i + 1))
  done
  printf 'run.sh: server at %s did not become ready in time\n' "$endpoint" >&2
  server_log_tail "$log"
  exit 1
}

# ---------------------------------------------------------------------------
# Test runner
# ---------------------------------------------------------------------------
PASS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0
TEST_TMP="$RUN_TMP/tests"

run_test_func() {
  # run_test_func <profile> <id> <function> [record=1]
  local profile="$1" id="$2" func="$3" record="${4:-1}"
  local safe tdir failfile out rc=0
  safe="$(printf '%s' "$id" | tr '/.' '__')"
  tdir="$RUN_TMP/tests/$safe"
  rm -rf "$tdir"
  mkdir -p "$tdir"
  TEST_TMP="$tdir"
  failfile="$tdir/.fail"
  out="$tdir/.out"
  : > "$failfile"
  local t0 t1 dt
  t0="$(date +%s)"
  (
    set +o pipefail
    set +u
    set -e
    cd "$TEST_TMP" || exit 1
    __FAIL_FILE="$failfile"
    "$func"
  ) >"$out" 2>&1 || rc=$?
  t1="$(date +%s)"
  dt=$((t1 - t0))
  if [ "$TIMING" = "1" ]; then
    printf 'TIME %ss %s\n' "$dt" "$id"
  fi
  if [ "$record" != "1" ]; then
    [ "$KEEP_TMP" = "1" ] || rm -rf "$tdir"
    return 0
  fi
  if [ "$rc" -eq 0 ]; then
    record_result "$profile" "$id" "pass" ""
    printf 'PASS %s\n' "$id"
    PASS_COUNT=$((PASS_COUNT + 1))
    [ "$KEEP_TMP" = "1" ] || rm -rf "$tdir"
  else
    local detail=""
    if [ -s "$failfile" ]; then
      detail="$(cat "$failfile")"
    else
      detail="$(tail -n 12 "$out")"
    fi
    detail="$(__trunc "$detail" 500)"
    record_result "$profile" "$id" "fail" "$detail"
    printf 'FAIL %s: %s\n' "$id" "$detail"
    if [ "$VERBOSE" = "1" ] || [ "$KEEP_TMP" = "1" ]; then
      printf '  --- %s output ---\n' "$id"
      tail -n 30 "$out" | sed 's/^/  /'
    fi
    FAIL_COUNT=$((FAIL_COUNT + 1))
    [ "$KEEP_TMP" = "1" ] || rm -rf "$tdir"
  fi
  return 0
}

filter_matches() {
  # filter_matches <test-id> -> 0 if FILTER is empty or a substring of the id
  [ -z "$FILTER" ] && return 0
  case "$1" in
    *"$FILTER"*) return 0 ;;
  esac
  return 1
}

# Groups in deterministic execution order (persistence is orchestrated separately).
TEST_GROUPS="invariants auth buckets objects sdk checksums listing range copy delete multipart cors profiles"

functions_in_group() {
  # functions_in_group <group> -> sorted test function names
  local group="$1"
  declare -F | awk '{print $3}' | grep "^test_${group}__" | LC_ALL=C sort
}

# Parse a test function name: sets P_GROUP, P_SCOPE (all|s3|r2), P_NAME.
parse_test_function() {
  local fn="$1"
  fn="${fn#test_}"
  P_GROUP="${fn%%__*}"
  local rest="${fn#*__}"
  P_SCOPE="all"
  case "$rest" in
    s3_*) P_SCOPE="s3"; rest="${rest#s3_}" ;;
    r2_*) P_SCOPE="r2"; rest="${rest#r2_}" ;;
  esac
  P_NAME="$rest"
}

# Validate FILTER upfront: at least one test must match for the selected profiles.
if [ -n "$FILTER" ]; then
  any_match=0
  for fn in $(declare -F | awk '{print $3}' | grep '^test_' | LC_ALL=C sort); do
    parse_test_function "$fn"
    [ "$P_GROUP" = "persistence" ] && continue
    for profile in $SELECTED_PROFILES; do
      if [ "$P_SCOPE" != "all" ] && [ "$P_SCOPE" != "$profile" ]; then continue; fi
      id="$profile/$P_GROUP.$P_NAME"
      case "$id" in
        *"$FILTER"*) any_match=1 ;;
      esac
    done
  done
  # Persistence tests are orchestrated outside the generic discovery loop.
  for profile in $SELECTED_PROFILES; do
    for pid in persistence.memory_leaves_no_data_dir persistence.format_json_v1 persistence.restart_preserves_data; do
      id="$profile/$pid"
      case "$id" in
        *"$FILTER"*) any_match=1 ;;
      esac
    done
  done
  if [ "$any_match" -ne 1 ]; then
    die "FILTER '$FILTER' matched no tests"
  fi
fi

set_profile_vars() {
  # set_profile_vars <profile> <endpoint>
  PROFILE="$1"
  ENDPOINT="$2"
  if [ "$PROFILE" = "r2" ]; then
    REGION="auto"
    OTHER_REGION="eu-west-2"
  else
    REGION="us-east-1"
    OTHER_REGION="eu-west-1"
  fi
}

run_profile_tests() {
  # run_profile_tests <profile> (uses current $ENDPOINT)
  local profile="$1" group fn id
  for group in $TEST_GROUPS; do
    for fn in $(functions_in_group "$group"); do
      parse_test_function "$fn"
      if [ "$P_SCOPE" != "all" ] && [ "$P_SCOPE" != "$profile" ]; then
        continue
      fi
      id="$profile/$P_GROUP.$P_NAME"
      filter_matches "$id" || continue
      run_test_func "$profile" "$id" "$fn"
    done
  done
}

keep_reachable() {
  local code
  code="$(curl -s --max-time 2 -o /dev/null -w '%{http_code}' "$ENDPOINT_KEEP/" 2>/dev/null || true)"
  case "$code" in
    [0-9][0-9][0-9]) [ "$code" != "000" ] && return 0 ;;
  esac
  return 1
}

# Runs the complete flow for one profile. Executed in its own subshell so that two
# profiles can run concurrently without sharing server/test counters.
run_profile_flow() {
  local profile="$1"
  RESULTS_RAW="$RUN_TMP/results-$profile.raw"
  : > "$RESULTS_RAW"
  PASS_COUNT=0
  FAIL_COUNT=0
  trap 'server_stop' EXIT
  trap 'server_stop; exit 143' TERM INT

  printf '\n== profile: %s ==\n' "$profile"
  if [ "$KEEP" = "1" ]; then
    set_profile_vars "$profile" "$ENDPOINT_KEEP"
    if ! keep_reachable; then
      die "KEEP=1 server not reachable at $ENDPOINT_KEEP"
    fi
    run_profile_tests "$profile"

    # Persistence tests cannot restart an externally managed server.
    if filter_matches "$profile/persistence.memory_leaves_no_data_dir"; then
      skip_result "$profile" "$profile/persistence.memory_leaves_no_data_dir" "KEEP=1: server not managed by the suite"
    fi
    if filter_matches "$profile/persistence.format_json_v1"; then
      skip_result "$profile" "$profile/persistence.format_json_v1" "KEEP=1: server not managed by the suite"
    fi
    if filter_matches "$profile/persistence.restart_preserves_data"; then
      skip_result "$profile" "$profile/persistence.restart_preserves_data" "KEEP=1: server not managed by the suite"
    fi
    printf '%s %s\n' "$PASS_COUNT" "$FAIL_COUNT" > "$RUN_TMP/counts-$profile"
    return 0
  fi

  # --- Memory-mode server: full functional suite -------------------------
  local_port="$(python3 -S "$LIB/tool.py" free-port)"
  set_profile_vars "$profile" "http://127.0.0.1:$local_port"
  mem_log="$RUN_TMP/server-$profile-memory.log"
  SERVER_HOME="$RUN_TMP/home-memory-$profile"
  mkdir -p "$SERVER_HOME"
  server_start "$profile" "$local_port" "memory" "$mem_log"
  wait_ready "$local_port" "$mem_log"

  run_profile_tests "$profile"

  # Memory mode must not create the default data dir under $HOME.
  MEMORY_HOME="$SERVER_HOME"
  mem_id="$profile/persistence.memory_leaves_no_data_dir"
  if filter_matches "$mem_id"; then
    if [ "$SERVER_KIND" = "bin" ]; then
      run_test_func "$profile" "$mem_id" test_persistence__memory_leaves_no_data_dir
    else
      skip_result "$profile" "$mem_id" "only verified for binary servers (docker HOME is inside the container)"
    fi
  fi
  server_stop
  SERVER_HOME="$RUN_TMP/home"

  # --- Disk-mode server: format.json + write, restart, verify -------------
  seed_id="$profile/persistence.format_json_v1"
  restart_id="$profile/persistence.restart_preserves_data"
  want_seed=0
  want_restart=0
  filter_matches "$seed_id" && want_seed=1
  filter_matches "$restart_id" && want_restart=1
  if [ "$want_seed" -eq 0 ] && [ "$want_restart" -eq 0 ]; then
    printf '%s %s\n' "$PASS_COUNT" "$FAIL_COUNT" > "$RUN_TMP/counts-$profile"
    return 0
  fi
  if [ "$PERSISTENCE" = "1" ]; then
    local_port2="$(python3 -S "$LIB/tool.py" free-port)"
    set_profile_vars "$profile" "http://127.0.0.1:$local_port2"
    data_dir="$RUN_TMP/data-$profile"
    mkdir -p "$data_dir"
    PERSIST_DATA_DIR="$data_dir"
    PERSIST_STATE="$RUN_TMP/persist-$profile.state"
    rm -f "$PERSIST_STATE"

    disk_log="$RUN_TMP/server-$profile-disk1.log"
    server_start "$profile" "$local_port2" "$data_dir" "$disk_log"
    wait_ready "$local_port2" "$disk_log"
    if [ "$want_seed" -eq 1 ]; then
      run_test_func "$profile" "$seed_id" test_persistence__format_json_and_seed
    else
      # Seed quietly so the restart test has data, without recording a filtered-out test.
      run_test_func "$profile" "$seed_id" test_persistence__format_json_and_seed 0
    fi
    server_stop

    if [ "$want_restart" -eq 1 ]; then
      disk_log2="$RUN_TMP/server-$profile-disk2.log"
      server_start "$profile" "$local_port2" "$data_dir" "$disk_log2"
      wait_ready "$local_port2" "$disk_log2"
      run_test_func "$profile" "$restart_id" test_persistence__after_restart
      server_stop
    fi
  else
    if [ "$want_seed" -eq 1 ]; then
      skip_result "$profile" "$seed_id" "persistence disabled (PERSISTENCE=0)"
    fi
    if [ "$want_restart" -eq 1 ]; then
      skip_result "$profile" "$restart_id" "persistence disabled (PERSISTENCE=0)"
    fi
  fi
  printf '%s %s\n' "$PASS_COUNT" "$FAIL_COUNT" > "$RUN_TMP/counts-$profile"
  return 0
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
START_EPOCH="$(date +%s)"
printf 'BloodFS contract suite run=%s profile=%s mode=%s\n' "$RUN_ID" "$PROFILE_REQ" "$SERVER_KIND"
generate_fixtures

FLOW_RC=0
profile_count=0
for p in $SELECTED_PROFILES; do profile_count=$((profile_count + 1)); done

if [ "$KEEP" = "1" ] || [ "$PARALLEL" != "1" ] || [ "$profile_count" -le 1 ]; then
  for profile in $SELECTED_PROFILES; do
    log="$RUN_TMP/output-$profile.log"
    if ! ( run_profile_flow "$profile" ) >"$log" 2>&1; then
      FLOW_RC=1
    fi
    cat "$log" 2>/dev/null || true
  done
else
  # Launch each profile's flow in the background, staggered slightly so free-port
  # selection never races between the two profiles.
  for profile in $SELECTED_PROFILES; do
    log="$RUN_TMP/output-$profile.log"
    ( run_profile_flow "$profile" ) >"$log" 2>&1 &
    CHILD_PIDS="$CHILD_PIDS $!"
    sleep 0.5
  done
  for pid in $CHILD_PIDS; do
    if ! wait "$pid"; then FLOW_RC=1; fi
  done
  CHILD_PIDS=""
  for profile in $SELECTED_PROFILES; do
    cat "$RUN_TMP/output-$profile.log" 2>/dev/null || true
  done
fi

# Merge per-profile raw results and counters in profile order.
: > "$RESULTS_RAW"
PASS_COUNT=0
FAIL_COUNT=0
for profile in $SELECTED_PROFILES; do
  if [ -f "$RUN_TMP/results-$profile.raw" ]; then
    cat "$RUN_TMP/results-$profile.raw" >> "$RESULTS_RAW"
  fi
  if [ -f "$RUN_TMP/counts-$profile" ]; then
    c_pass=0
    c_fail=0
    read -r c_pass c_fail < "$RUN_TMP/counts-$profile" || true
    PASS_COUNT=$((PASS_COUNT + ${c_pass:-0}))
    FAIL_COUNT=$((FAIL_COUNT + ${c_fail:-0}))
  fi
done

SKIP_COUNT="$(python3 -S - "$RESULTS_RAW" <<'PY'
import sys
n = 0
for line in open(sys.argv[1], "r", encoding="utf-8"):
    parts = line.rstrip("\n").split("\x1f")
    if len(parts) >= 3 and parts[2] == "skip":
        n += 1
print(n)
PY
)"

END_EPOCH="$(date +%s)"
DURATION="$((END_EPOCH - START_EPOCH))"
ENDPOINT_SUMMARY="managed:127.0.0.1"
if [ "$KEEP" = "1" ]; then ENDPOINT_SUMMARY="$ENDPOINT_KEEP"; fi
python3 -S "$LIB/report.py" "$RESULTS_RAW" "$OUT_DIR/results.json" "$PROFILE_REQ" "$ENDPOINT_SUMMARY" "$DURATION"

TOTAL=$((PASS_COUNT + FAIL_COUNT + SKIP_COUNT))
printf '\n---- summary ----\n'
printf 'profile=%s  passed=%d  failed=%d  skipped=%d  total=%d  duration=%ss\n' "$PROFILE_REQ" "$PASS_COUNT" "$FAIL_COUNT" "$SKIP_COUNT" "$TOTAL" "$DURATION"
printf 'results: %s\n' "$OUT_DIR/results.json"

if [ "$FLOW_RC" -ne 0 ]; then
  exit 1
fi
if [ "$FAIL_COUNT" -ne 0 ]; then
  exit 1
fi
if [ $((PASS_COUNT + FAIL_COUNT)) -eq 0 ] && [ "$SKIP_COUNT" -eq 0 ]; then
  printf 'run.sh: no tests were executed\n' >&2
  exit 2
fi
exit 0
