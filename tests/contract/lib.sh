#!/usr/bin/env bash
# BloodFS S3/R2 contract test helpers. Sourced by run.sh (bash 3.2+ compatible).

# ---------------------------------------------------------------------------
# Globals expected from run.sh (overridable per test/profile):
#   PROFILE, ENDPOINT, REGION, OTHER_REGION, ACCESS_KEY, SECRET_KEY, RUN_ID,
#   RUN_TMP, TEST_TMP, AWS_BIN, LIB, RESULTS_RAW, KEEP_TMP
# ---------------------------------------------------------------------------

__trunc() {
  # Truncate a string to N chars on one line.
  local s="$1" n="${2:-300}"
  printf '%s' "$s" | tr '\r\n\t' '   ' | cut -c "1-$n"
}

__fail() {
  local msg="$1"
  if [ -n "${__FAIL_FILE:-}" ]; then
    printf '%s' "$msg" > "$__FAIL_FILE"
  else
    printf 'FAIL: %s\n' "$msg" >&2
  fi
  exit 1
}

record_result() {
  # record_result <profile> <id> <pass|fail|skip> <detail>
  local profile="$1" id="$2" status="$3" detail="$4"
  local b64
  b64="$(printf '%s' "$detail" | python3 -c 'import sys,base64;print(base64.b64encode(sys.stdin.buffer.read()).decode("ascii"))' 2>/dev/null || true)"
  printf '%s\037%s\037%s\037%s\n' "$profile" "$id" "$status" "$b64" >> "$RESULTS_RAW"
}

skip_result() {
  local profile="$1" id="$2" reason="$3"
  record_result "$profile" "$id" "skip" "$reason"
  printf 'SKIP %s: %s\n' "$id" "$reason"
}

# ---------------------------------------------------------------------------
# Python helper bridge (lib/tool.py)
# ---------------------------------------------------------------------------

py_get() {
  python3 -S "$LIB/tool.py" "$@"
}

enc_key() {
  # Fast path: keys made only of unreserved characters and '/' need no encoding.
  # Force LC_ALL=C so UTF-8 collation (e.g. macOS bash 3.2) does not match
  # multibyte letters like 'ü' against [A-Za-z].
  local k="$1" LC_ALL=C
  case "$k" in
    *[!A-Za-z0-9._/~-]*) python3 -S "$LIB/tool.py" quote-key "$k" ;;
    *) printf '%s' "$k" ;;
  esac
}

# ---------------------------------------------------------------------------
# Assertions (called inside test subshells with set -e: failure aborts the test)
# ---------------------------------------------------------------------------

assert_eq() {
  local expected="$1" actual="$2" msg="${3:-value mismatch}"
  if [ "$expected" != "$actual" ]; then
    __fail "$msg: expected [$expected], got [$(__trunc "$actual" 300)]"
  fi
}

assert_ne() {
  local a="$1" b="$2" msg="${3:-values should differ}"
  if [ "$a" = "$b" ]; then
    __fail "$msg: both are [$(__trunc "$a" 200)]"
  fi
}

assert_contains() {
  local haystack="$1" needle="$2" msg="${3:-missing substring}"
  case "$haystack" in
    *"$needle"*) : ;;
    *) __fail "$msg: expected to contain [$(__trunc "$needle" 160)], got [$(__trunc "$haystack" 300)]" ;;
  esac
}

assert_not_contains() {
  local haystack="$1" needle="$2" msg="${3:-unexpected substring}"
  case "$haystack" in
    *"$needle"*) __fail "$msg: must not contain [$(__trunc "$needle" 160)], got [$(__trunc "$haystack" 300)]" ;;
    *) : ;;
  esac
}

assert_match() {
  # assert_match <regex> <text> <msg>
  local regex="$1" text="$2" msg="${3:-regex mismatch}"
  if [[ ! "$text" =~ $regex ]]; then
    __fail "$msg: [$text] does not match /$regex/"
  fi
}

assert_true() {
  # assert_true <status-0-or-nonzero> <msg>
  if [ "$1" -ne 0 ]; then
    __fail "${2:-assertion failed}"
  fi
}

assert_file_sha256() {
  local file="$1" expected="$2" msg="${3:-sha256 mismatch}"
  local actual
  actual="$(py_get sha256-file "$file")"
  if [ "$actual" != "$expected" ]; then
    __fail "$msg: expected sha256 $expected, got $actual"
  fi
}

assert_same_file() {
  local a="$1" b="$2" msg="${3:-file contents differ}"
  if ! cmp -s "$a" "$b"; then
    __fail "$msg: $a differs from $b"
  fi
}

expect_status() {
  local want="$1" label="${2:-request}"
  if [ "${STATUS:-000}" != "$want" ]; then
    local code=""
    if [ -n "${BODY:-}" ] && [ -f "${BODY:-}" ]; then
      code="$(py_get xml-text "$BODY" Code 2>/dev/null || true)"
    fi
    __fail "$label: expected HTTP $want, got ${STATUS:-000} (code=$code, body=$(py_get head-file "${BODY:-/dev/null}" 200 2>/dev/null || true))"
  fi
}

expect_error_code() {
  # Checks Code element of the current error body ($BODY) equals $1.
  local want="$1" label="${2:-error}"
  local code
  code="$(py_get xml-text "$BODY" Code)"
  if [ "$code" != "$want" ]; then
    __fail "$label: expected error Code $want, got '$code' (status ${STATUS:-?}, body=$(py_get head-file "$BODY" 200))"
  fi
}

expect_error_code_any() {
  # expect_error_code_any "CodeA CodeB" [label]
  local allowed="$1" label="${2:-error}"
  local code c
  code="$(py_get xml-text "$BODY" Code)"
  for c in $allowed; do
    if [ "$code" = "$c" ]; then return 0; fi
  done
  __fail "$label: expected error Code in [$allowed], got '$code' (status ${STATUS:-?}, body=$(py_get head-file "$BODY" 240))"
}

expect_s3_error() {
  # expect_s3_error <status> <code> [label]  -- also asserts bare <Error> XML envelope
  local want_status="$1" want_code="$2" label="${3:-request}"
  expect_status "$want_status" "$label"
  local summary root ns code msg res rid
  summary="$(py_get error-summary "$BODY")"
  {
    IFS= read -r root || true
    IFS= read -r ns || true
    IFS= read -r code || true
    IFS= read -r msg || true
    IFS= read -r res || true
    IFS= read -r rid || true
  } <<< "$summary"
  if [ "$root" != "Error" ] || [ "$ns" != "" ]; then
    __fail "$label: error body must be bare <Error> XML, got root=[$root] ns=[$ns] (body=$(py_get head-file "$BODY" 200))"
  fi
  if [ "$code" != "$want_code" ]; then
    __fail "$label: expected error Code $want_code, got '$code' (status ${STATUS:-?}, body=$(py_get head-file "$BODY" 200))"
  fi
}

# ---------------------------------------------------------------------------
# Raw HTTP (lib/raw.py) helpers: set STATUS, HDRS (JSON file), BODY (file)
# ---------------------------------------------------------------------------

raw_req() {
  local outdir
  outdir="$TEST_TMP/raw.$RANDOM.$RANDOM"
  mkdir -p "$outdir"
  local st
  st="$(python3 -S "$LIB/raw.py" \
      --endpoint "$ENDPOINT" \
      --access-key "$ACCESS_KEY" \
      --secret-key "$SECRET_KEY" \
      --region "$REGION" \
      --out-headers "$outdir/headers.json" \
      --out-body "$outdir/body" \
      "$@" 2>"$outdir/stderr")" || st="000"
  STATUS="${st:-000}"
  HDRS="$outdir/headers.json"
  BODY="$outdir/body"
  return 0
}

# raw_bucket <METHOD> <BUCKET> <RAW_QUERY> [raw.py options...]
raw_bucket() {
  local m="$1" b="$2" q="$3"
  shift 3
  raw_req --method "$m" --path "/$b" --query "$q" "$@"
}

# raw_object <METHOD> <BUCKET> <KEY> <RAW_QUERY> [raw.py options...]
raw_object() {
  local m="$1" b="$2" k="$3" q="$4"
  shift 4
  local ek
  ek="$(enc_key "$k")"
  raw_req --method "$m" --path "/$b/$ek" --query "$q" "$@"
}

# Response header helpers for the current raw_req result.
# $HDRS is a tab-separated file (`lower-name<TAB>value`), read without spawning Python.
hdr() {
  LC_ALL=C awk -v want="$1" -F '\t' 'BEGIN { want = tolower(want) } tolower($1) == want { sub(/^[^\t]*\t/, ""); print; exit }' "$HDRS"
}

hdr_has() {
  LC_ALL=C awk -v want="$1" -F '\t' 'BEGIN { want = tolower(want) } tolower($1) == want { found = 1 } END { exit(found ? 0 : 1) }' "$HDRS"
}

assert_header() {
  # assert_header <name> <expected> [label]
  local name="$1" want="$2" label="${3:-header $1}"
  local got
  got="$(hdr "$name")"
  if [ "$got" != "$want" ]; then
    __fail "$label: expected $name [$want], got [$(__trunc "$got" 200)]"
  fi
}

assert_header_present() {
  local name="$1" label="${2:-header $1}"
  if ! hdr_has "$name"; then
    __fail "$label: header $name missing"
  fi
}

assert_header_absent() {
  local name="$1" label="${2:-header $1}"
  if hdr_has "$name"; then
    __fail "$label: header $name should be absent (got $(__trunc "$(hdr "$name")" 160))"
  fi
}

assert_header_matches() {
  # assert_header_matches <name> <regex> [label]
  local name="$1" regex="$2" label="${3:-header $1}"
  local got
  got="$(hdr "$name")"
  assert_match "$regex" "$got" "$label"
}

assert_header_contains_ci() {
  # Case-insensitive substring check on a response header value.
  local name="$1" needle="$2" label="${3:-header $1}"
  if ! LC_ALL=C awk -v want="$name" -v needle="$needle" -F '\t' '
      BEGIN { want = tolower(want); needle = tolower(needle) }
      tolower($1) == want {
        v = tolower(substr($0, index($0, "\t") + 1))
        if (index(v, needle) > 0) ok = 1
      }
      END { exit(ok ? 0 : 1) }' "$HDRS"; then
    __fail "$label: expected header $name to contain [$needle] (ci), got [$(__trunc "$(hdr "$name")" 200)]"
  fi
}

# ---------------------------------------------------------------------------
# AWS CLI wrappers
# ---------------------------------------------------------------------------

# aws_with <access_key> <secret_key> <region> <args...>
aws_with() {
  local ak="$1" sk="$2" reg="$3"
  shift 3
  AWS_ACCESS_KEY_ID="$ak" \
  AWS_SECRET_ACCESS_KEY="$sk" \
  AWS_DEFAULT_REGION="$reg" \
  AWS_EC2_METADATA_DISABLED=true \
  AWS_CONFIG_FILE=/dev/null \
  AWS_SHARED_CREDENTIALS_FILE=/dev/null \
  AWS_PAGER="" \
  AWS_MAX_ATTEMPTS=1 \
  "$AWS_BIN" --endpoint-url "$ENDPOINT" --no-cli-pager "$@"
}

aws_s3() {
  aws_with "$ACCESS_KEY" "$SECRET_KEY" "$REGION" s3api "$@"
}

aws_s3_high() {
  aws_with "$ACCESS_KEY" "$SECRET_KEY" "$REGION" s3 "$@"
}

# Run an arbitrary command capturing stdout/stderr; never triggers errexit.
run_cli() {
  CLI_OUT_FILE="$TEST_TMP/cli.out"
  CLI_ERR_FILE="$TEST_TMP/cli.err"
  CLI_RC=0
  "$@" >"$CLI_OUT_FILE" 2>"$CLI_ERR_FILE" || CLI_RC=$?
  return 0
}

cli_error_code() {
  printf '%s' "$CLI_ERR" | py_get cli-error-code
}

expect_cli_ok() {
  [ "${1:-}" = "--" ] && shift
  run_cli "$@"
  if [ "$CLI_RC" -ne 0 ]; then
    __fail "CLI command failed (rc=$CLI_RC): $(py_get head-file "$CLI_ERR_FILE" 260)"
  fi
  CLI_OUT="$(cat "$CLI_OUT_FILE")"
  CLI_ERR="$(cat "$CLI_ERR_FILE")"
}

expect_cli_code() {
  # expect_cli_code <Code> -- <cmd...>
  local want="$1"
  shift
  [ "${1:-}" = "--" ] && shift
  run_cli "$@"
  CLI_OUT="$(cat "$CLI_OUT_FILE")"
  CLI_ERR="$(cat "$CLI_ERR_FILE")"
  if [ "$CLI_RC" -eq 0 ]; then
    __fail "expected CLI error $want but command succeeded: $*"
  fi
  local got
  got="$(cli_error_code)"
  if [ "$got" != "$want" ]; then
    __fail "expected CLI error code $want, got '$got' (stderr: $(py_get head-file "$CLI_ERR_FILE" 260))"
  fi
}

cli_json() {
  # cli_json <dotted.path> [file]
  local path="$1" file="${2:-$CLI_OUT_FILE}"
  py_get json-get "$file" "$path"
}

# ---------------------------------------------------------------------------
# Buckets / fixtures
# ---------------------------------------------------------------------------

new_bucket() {
  # Create a unique bucket for this run and print its name.
  local label="${1:-t}"
  local clean
  clean="$(printf '%s' "$label" | tr 'A-Z' 'a-z' | tr -cd 'a-z0-9-' | cut -c1-14)"
  [ -n "$clean" ] || clean="t"
  local name="bfs-$RUN_ID-$clean-$RANDOM"
  if [ "$PROFILE" = "r2" ]; then
    raw_bucket PUT "$name" "" --data '<CreateBucketConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><LocationConstraint>auto</LocationConstraint></CreateBucketConfiguration>'
  else
    raw_bucket PUT "$name" ""
  fi
  if [ "$STATUS" != "200" ]; then
    __fail "new_bucket($label): create $name returned HTTP $STATUS: $(py_get head-file "$BODY" 200)"
  fi
  printf '%s' "$name"
}

fixture() {
  # Path to a shared fixture generated by run.sh
  printf '%s' "$RUN_TMP/fixtures/$1"
}

# ---------------------------------------------------------------------------
# Presigned URLs / curl
# ---------------------------------------------------------------------------

presign_get() {
  # presign_get <bucket> <key> [expires] -> prints URL
  local b="$1" k="$2" exp="${3:-60}"
  run_cli aws_s3_high presign "s3://$b/$k" --expires-in "$exp"
  if [ "$CLI_RC" -ne 0 ]; then
    __fail "presign failed: $(py_get head-file "$CLI_ERR_FILE" 240)"
  fi
  cat "$CLI_OUT_FILE" | tr -d '\r\n'
}

http_get() {
  # http_get <url> <outfile> -> sets STATUS
  local code
  code="$(curl -sS --max-time 30 -o "$2" -w '%{http_code}' "$1" 2>"$TEST_TMP/curl.err")" || true
  STATUS="${code:-000}"
  return 0
}

# ---------------------------------------------------------------------------
# check <id> <cmd...> harness: run a command, record PASS/FAIL, print clean output
# ---------------------------------------------------------------------------

check() {
  local id="$1"
  shift
  local out rc detail
  out=0
  out="$("$@" 2>&1)" && rc=0 || rc=$?
  if [ "$rc" -eq 0 ]; then
    record_result "${PROFILE:-}" "$id" "pass" ""
    printf 'PASS %s\n' "$id"
    return 0
  fi
  detail="$(printf '%s' "$out" | tail -n 6)"
  detail="$(__trunc "$detail" 400)"
  record_result "${PROFILE:-}" "$id" "fail" "$detail"
  printf 'FAIL %s: %s\n' "$id" "$detail"
  return 1
}
