#!/usr/bin/env bash
# Group: range — Range GET/HEAD (206/416/full) and conditional GET/HEAD/PUT/DELETE (304/412).

_range_seed_object() {
  # _range_seed_object <bucket> <key> -> puts a 26-byte lowercase alphabet object
  raw_object PUT "$1" "$2" "" --data "abcdefghijklmnopqrstuvwxyz" --header "Content-Type: text/plain"
  expect_status 200 "seed $2"
}

test_range__get_basic_forms() {
  local b; b="$(new_bucket rangebasic)"
  _range_seed_object "$b" "alpha.txt"
  local etag; etag="\"$(py_get md5-hex "abcdefghijklmnopqrstuvwxyz")\""

  raw_object GET "$b" "alpha.txt" "" --header "Range: bytes=0-4"
  expect_status 206 "Range bytes=0-4"
  assert_eq "abcde" "$(cat "$BODY")" "bytes=0-4 body"
  assert_header "content-range" "bytes 0-4/26" "bytes=0-4 Content-Range"
  assert_header "content-length" "5" "bytes=0-4 Content-Length"
  assert_header "accept-ranges" "bytes" "Accept-Ranges"
  assert_header "etag" "$etag" "206 ETag"

  raw_object GET "$b" "alpha.txt" "" --header "Range: bytes=5-"
  expect_status 206 "Range bytes=5-"
  assert_eq "fghijklmnopqrstuvwxyz" "$(cat "$BODY")" "bytes=5- body"
  assert_header "content-range" "bytes 5-25/26" "bytes=5- Content-Range"
  assert_header "content-length" "21" "bytes=5- Content-Length"

  raw_object GET "$b" "alpha.txt" "" --header "Range: bytes=-3"
  expect_status 206 "Range bytes=-3"
  assert_eq "xyz" "$(cat "$BODY")" "bytes=-3 body"
  assert_header "content-range" "bytes 23-25/26" "bytes=-3 Content-Range"
  assert_header "content-length" "3" "bytes=-3 Content-Length"

  raw_object GET "$b" "alpha.txt" "" --header "Range: bytes=20-100"
  expect_status 206 "Range bytes=20-100 (clamped)"
  assert_eq "uvwxyz" "$(cat "$BODY")" "clamped range body"
  assert_header "content-range" "bytes 20-25/26" "clamped Content-Range"

  raw_object GET "$b" "alpha.txt" "" --header "Range: bytes=-1000"
  expect_status 206 "suffix range larger than object"
  assert_eq "abcdefghijklmnopqrstuvwxyz" "$(cat "$BODY")" "clamped suffix range body"
  assert_header "content-range" "bytes 0-25/26" "clamped suffix Content-Range"

  raw_object HEAD "$b" "alpha.txt" "" --header "Range: bytes=0-4"
  expect_status 206 "HEAD Range"
  assert_eq "0" "$(py_get size-file "$BODY")" "HEAD 206 empty body"
  assert_header "content-length" "5" "HEAD 206 Content-Length"
  assert_header "content-range" "bytes 0-4/26" "HEAD 206 Content-Range"
}

test_range__invalid_range_416() {
  local b; b="$(new_bucket range416)"
  _range_seed_object "$b" "alpha.txt"

  raw_object GET "$b" "alpha.txt" "" --header "Range: bytes=100-"
  expect_s3_error 416 InvalidRange "Range start past end"
  assert_header "content-range" "bytes */26" "416 Content-Range"

  raw_object GET "$b" "alpha.txt" "" --header "Range: bytes=-0"
  expect_s3_error 416 InvalidRange "suffix range -0"
  assert_header "content-range" "bytes */26" "416 suffix Content-Range"

  raw_object GET "$b" "alpha.txt" "" --header "Range: bytes=10-5"
  expect_s3_error 416 InvalidRange "inverted range"
  assert_header "content-range" "bytes */26" "416 inverted Content-Range"

  raw_object PUT "$b" "empty.bin" "" --data ""
  expect_status 200 "seed zero-byte object"
  raw_object GET "$b" "empty.bin" "" --header "Range: bytes=0-0"
  expect_s3_error 416 InvalidRange "range on zero-byte object"
  assert_header "content-range" "bytes */0" "zero-byte 416 Content-Range"

  raw_object HEAD "$b" "alpha.txt" "" --header "Range: bytes=100-"
  expect_status 416 "HEAD unsatisfiable range"
  assert_eq "0" "$(py_get size-file "$BODY")" "HEAD 416 empty body"
  assert_header "content-range" "bytes */26" "HEAD 416 Content-Range"
}

test_range__multi_range_returns_full() {
  local b; b="$(new_bucket rangemulti)"
  _range_seed_object "$b" "alpha.txt"

  raw_object GET "$b" "alpha.txt" "" --header "Range: bytes=0-1,4-5"
  expect_status 200 "multi-range falls back to full object"
  assert_eq "abcdefghijklmnopqrstuvwxyz" "$(cat "$BODY")" "multi-range full body"
  assert_header "content-length" "26" "multi-range Content-Length"
  assert_header_absent "content-range" "multi-range must not send Content-Range"

  raw_object GET "$b" "alpha.txt" "" --header "Range: items=0-3"
  expect_status 200 "unknown range unit ignored"
  assert_eq "abcdefghijklmnopqrstuvwxyz" "$(cat "$BODY")" "unknown unit full body"
}

test_range__get_if_match() {
  local b; b="$(new_bucket condifmatch)"
  _range_seed_object "$b" "alpha.txt"
  local etag; etag="$(hdr etag)"

  raw_object GET "$b" "alpha.txt" "" --header "If-Match: $etag"
  expect_status 200 "GET If-Match matching"
  assert_eq "abcdefghijklmnopqrstuvwxyz" "$(cat "$BODY")" "If-Match body"

  raw_object GET "$b" "alpha.txt" "" --header "If-Match: \"00000000000000000000000000000000\""
  expect_s3_error 412 PreconditionFailed "GET If-Match mismatch"

  raw_object GET "$b" "alpha.txt" "" --header "If-Match: *"
  expect_status 200 "GET If-Match *"

  raw_object HEAD "$b" "alpha.txt" "" --header "If-Match: \"00000000000000000000000000000000\""
  expect_status 412 "HEAD If-Match mismatch"
  assert_eq "0" "$(py_get size-file "$BODY")" "HEAD 412 empty body"

  # If-Match takes precedence over If-Unmodified-Since.
  raw_object GET "$b" "alpha.txt" ""
  local lm old
  lm="$(hdr last-modified)"
  old="$(py_get http-date-shift "$lm" -60)"
  raw_object GET "$b" "alpha.txt" "" --header "If-Match: $etag" --header "If-Unmodified-Since: $old"
  expect_status 200 "If-Match wins over stale If-Unmodified-Since"
}

test_range__get_if_none_match_304() {
  local b; b="$(new_bucket condinm)"
  _range_seed_object "$b" "alpha.txt"
  raw_object HEAD "$b" "alpha.txt" ""
  expect_status 200 "HEAD seeded object"
  local etag lm future
  etag="$(hdr etag)"
  lm="$(hdr last-modified)"
  future="$(py_get http-date-shift "$lm" 3600)"

  raw_object GET "$b" "alpha.txt" "" --header "If-None-Match: $etag"
  expect_status 304 "GET If-None-Match matching"
  assert_eq "0" "$(py_get size-file "$BODY")" "304 must have empty body"
  assert_header "etag" "$etag" "304 includes ETag"
  assert_header_present "x-amz-request-id" "304 includes request id"

  raw_object GET "$b" "alpha.txt" "" --header "If-None-Match: *"
  expect_status 304 "GET If-None-Match *"

  raw_object GET "$b" "alpha.txt" "" --header "If-None-Match: \"00000000000000000000000000000000\""
  expect_status 200 "GET If-None-Match non-matching"
  assert_eq "abcdefghijklmnopqrstuvwxyz" "$(cat "$BODY")" "non-matching If-None-Match returns body"

  raw_object HEAD "$b" "alpha.txt" "" --header "If-None-Match: $etag"
  expect_status 304 "HEAD If-None-Match matching"
  assert_eq "0" "$(py_get size-file "$BODY")" "HEAD 304 empty body"

  # If-None-Match wins over If-Modified-Since.
  raw_object GET "$b" "alpha.txt" "" \
    --header "If-None-Match: \"00000000000000000000000000000000\"" \
    --header "If-Modified-Since: $future"
  expect_status 200 "If-None-Match wins over If-Modified-Since"
}

test_range__get_date_conditionals() {
  local b; b="$(new_bucket conddate)"
  _range_seed_object "$b" "alpha.txt"
  raw_object HEAD "$b" "alpha.txt" ""
  expect_status 200 "HEAD seeded object"
  local lm past future
  lm="$(hdr last-modified)"
  [ -n "$lm" ] || __fail "HEAD response missing Last-Modified"
  past="$(py_get http-date-shift "$lm" -60)"
  future="$(py_get http-date-shift "$lm" 60)"

  raw_object GET "$b" "alpha.txt" "" --header "If-Modified-Since: $lm"
  expect_status 304 "If-Modified-Since equal to Last-Modified"
  assert_eq "0" "$(py_get size-file "$BODY")" "IMS 304 empty body"

  raw_object GET "$b" "alpha.txt" "" --header "If-Modified-Since: $past"
  expect_status 200 "If-Modified-Since in the past"
  assert_eq "abcdefghijklmnopqrstuvwxyz" "$(cat "$BODY")" "IMS past returns body"

  raw_object GET "$b" "alpha.txt" "" --header "If-Unmodified-Since: $lm"
  expect_status 200 "If-Unmodified-Since equal to Last-Modified"

  raw_object GET "$b" "alpha.txt" "" --header "If-Unmodified-Since: $future"
  expect_status 200 "If-Unmodified-Since in the future"

  raw_object GET "$b" "alpha.txt" "" --header "If-Unmodified-Since: $past"
  expect_s3_error 412 PreconditionFailed "If-Unmodified-Since in the past"

  raw_object HEAD "$b" "alpha.txt" "" --header "If-Modified-Since: $lm"
  expect_status 304 "HEAD If-Modified-Since not modified"
  assert_eq "0" "$(py_get size-file "$BODY")" "HEAD 304 empty body"

  raw_object HEAD "$b" "alpha.txt" "" --header "If-Unmodified-Since: $past"
  expect_status 412 "HEAD If-Unmodified-Since failed"
  assert_eq "0" "$(py_get size-file "$BODY")" "HEAD 412 empty body"
}

test_range__put_if_none_match_star() {
  local b; b="$(new_bucket condputinm)"
  local src="$TEST_TMP/v1.txt"
  printf '%s' "created once" > "$src"
  expect_cli_ok -- aws_s3 put-object --bucket "$b" --key "only-once.txt" --body "$src" --if-none-match "*"
  assert_eq "\"$(py_get md5-hex "created once")\"" "$(cli_json ETag)" "create-only PUT ETag"

  # Second conditional create fails with 412 and leaves the object untouched.
  expect_cli_code PreconditionFailed -- aws_s3 put-object --bucket "$b" --key "only-once.txt" --body "$src" --if-none-match "*"

  raw_object GET "$b" "only-once.txt" ""
  expect_status 200 "object after failed conditional PUT"
  assert_eq "created once" "$(cat "$BODY")" "object unchanged"

  printf '%s' "second value" > "$TEST_TMP/v2.txt"
  raw_object PUT "$b" "only-once.txt" "" --data-file "$TEST_TMP/v2.txt" --header "If-None-Match: *"
  expect_s3_error 412 PreconditionFailed "raw PUT If-None-Match * on existing key"

  raw_object PUT "$b" "brand-new.txt" "" --data "new key body" --header "If-None-Match: *"
  expect_status 200 "raw PUT If-None-Match * on missing key"
}

test_range__put_if_match() {
  local b; b="$(new_bucket condputmatch)"
  raw_object PUT "$b" "doc.txt" "" --data "v1"
  expect_status 200 "PUT v1"
  local etag1; etag1="$(hdr etag)"

  raw_object PUT "$b" "doc.txt" "" --data "v2" --header "If-Match: $etag1"
  expect_status 200 "PUT If-Match current ETag"
  local etag2; etag2="$(hdr etag)"
  assert_ne "$etag1" "$etag2" "ETag changes after conditional overwrite"

  raw_object PUT "$b" "doc.txt" "" --data "v3" --header "If-Match: $etag1"
  expect_s3_error 412 PreconditionFailed "PUT If-Match stale ETag"

  raw_object GET "$b" "doc.txt" ""
  expect_status 200 "GET after failed If-Match PUT"
  assert_eq "v2" "$(cat "$BODY")" "stale If-Match PUT must not modify object"
  assert_header "etag" "$etag2" "ETag unchanged by failed PUT"

  raw_object PUT "$b" "doc.txt" "" --data "v4" --header "If-Match: *"
  expect_status 200 "PUT If-Match * on existing key"

  raw_object PUT "$b" "missing.txt" "" --data "x" --header "If-Match: \"00000000000000000000000000000000\""
  expect_s3_error 412 PreconditionFailed "PUT If-Match on missing key"
  raw_object GET "$b" "missing.txt" ""
  expect_s3_error 404 NoSuchKey "failed If-Match PUT on missing key creates nothing"
}

test_range__delete_if_match() {
  local b; b="$(new_bucket conddelete)"
  raw_object PUT "$b" "doc.txt" "" --data "delete conditional"
  expect_status 200 "PUT doc"
  local etag; etag="$(hdr etag)"

  raw_object DELETE "$b" "doc.txt" "" --header "If-Match: \"00000000000000000000000000000000\""
  expect_s3_error 412 PreconditionFailed "DELETE If-Match mismatch"
  raw_object GET "$b" "doc.txt" ""
  expect_status 200 "object survives failed conditional delete"

  raw_object DELETE "$b" "doc.txt" "" --header "If-Match: $etag"
  expect_status 204 "DELETE If-Match matching"
  raw_object GET "$b" "doc.txt" ""
  expect_s3_error 404 NoSuchKey "object deleted after matching If-Match"
}
