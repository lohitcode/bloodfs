#!/usr/bin/env bash
# Group: objects — PutObject/GetObject/HeadObject/DeleteObject, metadata, key edge cases.

test_objects__put_get_small_text() {
  local b; b="$(new_bucket objtext)"
  local body="Hello, BloodFS!"
  raw_object PUT "$b" "hello.txt" "" \
    --data "$body" \
    --header "Content-Type: text/plain; charset=utf-8" \
    --header "x-amz-meta-color: Blue" \
    --header "x-amz-meta-owner: Alice Smith"
  expect_status 200 "PutObject text"
  assert_eq "0" "$(py_get size-file "$BODY")" "PutObject response has no body"
  local etag; etag="$(hdr etag)"
  assert_eq "\"$(py_get md5-hex "$body")\"" "$etag" "PutObject ETag"

  raw_object GET "$b" "hello.txt" ""
  expect_status 200 "GetObject text"
  assert_eq "$body" "$(cat "$BODY")" "GET body"
  assert_header "etag" "$etag" "GET ETag"
  assert_header "content-type" "text/plain; charset=utf-8" "GET Content-Type"
  assert_header "content-length" "${#body}" "GET Content-Length"
  assert_header_matches "last-modified" '^[A-Z][a-z]{2}, [0-9]{2} [A-Z][a-z]{2} [0-9]{4} [0-9]{2}:[0-9]{2}:[0-9]{2} GMT$' "GET Last-Modified"
  assert_header "accept-ranges" "bytes" "GET Accept-Ranges"
  assert_header "x-amz-meta-color" "Blue" "user metadata color"
  assert_header "x-amz-meta-owner" "Alice Smith" "user metadata owner"
  assert_header_absent "x-amz-version-id" "unversioned objects must not return x-amz-version-id"
}

test_objects__put_get_binary_1mib() {
  local b; b="$(new_bucket objbin)"
  local src="$TEST_TMP/one.bin" sha
  py_get rand-bytes 1048576 "$src"
  sha="$(py_get sha256-file "$src")"
  local md5; md5="$(py_get md5-hex-file "$src")"

  expect_cli_ok -- aws_s3 put-object --bucket "$b" --key "bin/one.bin" --body "$src" --content-type application/octet-stream
  assert_eq "\"$md5\"" "$(cli_json ETag)" "CLI put-object ETag"

  raw_object HEAD "$b" "bin/one.bin" ""
  expect_status 200 "raw HEAD 1 MiB object"
  assert_header "content-length" "1048576" "HEAD Content-Length"
  assert_header "etag" "\"$md5\"" "HEAD ETag"
  assert_eq "0" "$(py_get size-file "$BODY")" "HEAD body empty"

  expect_cli_ok -- aws_s3 get-object --bucket "$b" --key "bin/one.bin" "$TEST_TMP/out.bin"
  assert_same_file "$src" "$TEST_TMP/out.bin" "CLI get-object 1 MiB roundtrip"
  assert_file_sha256 "$TEST_TMP/out.bin" "$sha" "GET 1 MiB sha256"
}

test_objects__zero_byte() {
  local b; b="$(new_bucket objzero)"
  raw_object PUT "$b" "empty.bin" "" --data ""
  expect_status 200 "PUT zero-byte object"
  assert_header "etag" "\"d41d8cd98f00b204e9800998ecf8427e\"" "zero-byte ETag is MD5 of empty"

  raw_object GET "$b" "empty.bin" ""
  expect_status 200 "GET zero-byte object"
  assert_eq "0" "$(py_get size-file "$BODY")" "zero-byte GET body length"
  assert_header "content-length" "0" "zero-byte Content-Length"
  assert_header "etag" "\"d41d8cd98f00b204e9800998ecf8427e\"" "zero-byte GET ETag"
}

test_objects__system_metadata_roundtrip() {
  local b; b="$(new_bucket objsys)"
  raw_object PUT "$b" "sys.txt" "" \
    --data "system metadata body" \
    --header "Content-Type: text/markdown" \
    --header "Cache-Control: max-age=123, public" \
    --header "Content-Disposition: attachment; filename=\"report.txt\"" \
    --header "Content-Encoding: gzip" \
    --header "Content-Language: en-US" \
    --header "Expires: Wed, 21 Oct 2026 07:28:00 GMT"
  expect_status 200 "PUT with system metadata"

  raw_object GET "$b" "sys.txt" ""
  expect_status 200 "GET with system metadata"
  assert_header "content-type" "text/markdown" "Content-Type"
  assert_header "cache-control" "max-age=123, public" "Cache-Control"
  assert_header "content-disposition" "attachment; filename=\"report.txt\"" "Content-Disposition"
  assert_header "content-encoding" "gzip" "Content-Encoding"
  assert_header "content-language" "en-US" "Content-Language"
  assert_header "expires" "Wed, 21 Oct 2026 07:28:00 GMT" "Expires"

  raw_object HEAD "$b" "sys.txt" ""
  expect_status 200 "HEAD with system metadata"
  assert_header "content-type" "text/markdown" "HEAD Content-Type"
  assert_header "cache-control" "max-age=123, public" "HEAD Cache-Control"
  assert_header "content-disposition" "attachment; filename=\"report.txt\"" "HEAD Content-Disposition"
  assert_header "content-encoding" "gzip" "HEAD Content-Encoding"
  assert_header "content-language" "en-US" "HEAD Content-Language"
  assert_header "expires" "Wed, 21 Oct 2026 07:28:00 GMT" "HEAD Expires"
}

test_objects__head_matches_empty_body() {
  local b; b="$(new_bucket objhead)"
  local body="head object body"
  raw_object PUT "$b" "head.txt" "" --data "$body" \
    --header "Content-Type: text/plain" --header "x-amz-meta-purpose: head-check"
  expect_status 200 "seed object"
  local etag; etag="\"$(py_get md5-hex "$body")\""

  raw_object HEAD "$b" "head.txt" ""
  expect_status 200 "HeadObject"
  assert_eq "0" "$(py_get size-file "$BODY")" "HEAD response body must be empty"
  assert_header "content-length" "${#body}" "HEAD Content-Length"
  assert_header "etag" "$etag" "HEAD ETag"
  assert_header "content-type" "text/plain" "HEAD Content-Type"
  assert_header "x-amz-meta-purpose" "head-check" "HEAD user metadata"
  assert_header_matches "last-modified" 'GMT$' "HEAD Last-Modified"
  assert_header "accept-ranges" "bytes" "HEAD Accept-Ranges"
}

test_objects__overwrite_replaces_data_and_metadata() {
  local b; b="$(new_bucket objover)"
  raw_object PUT "$b" "doc.txt" "" --data "version one" \
    --header "Content-Type: text/plain" --header "x-amz-meta-old: yes"
  expect_status 200 "PUT v1"
  local etag1; etag1="$(hdr etag)"

  raw_object PUT "$b" "doc.txt" "" --data "version two is longer" \
    --header "Content-Type: application/json" --header "x-amz-meta-new: yes"
  expect_status 200 "PUT v2 overwrite"
  local etag2; etag2="$(hdr etag)"
  assert_ne "$etag1" "$etag2" "overwrite must change ETag"

  raw_object GET "$b" "doc.txt" ""
  expect_status 200 "GET overwritten"
  assert_eq "version two is longer" "$(cat "$BODY")" "overwritten body"
  assert_header "etag" "$etag2" "overwritten ETag"
  assert_header "content-type" "application/json" "overwritten Content-Type"
  assert_header "x-amz-meta-new" "yes" "new metadata present"
  assert_header_absent "x-amz-meta-old" "old metadata must be cleared on overwrite"
  assert_header "content-length" "21" "overwritten Content-Length"
}

test_objects__delete_204_idempotent() {
  local b; b="$(new_bucket objdel)"
  raw_object PUT "$b" "gone.txt" "" --data "delete me"
  expect_status 200 "seed object"
  raw_object DELETE "$b" "gone.txt" ""
  expect_status 204 "DeleteObject"
  assert_eq "0" "$(py_get size-file "$BODY")" "DeleteObject 204 body empty"
  raw_object GET "$b" "gone.txt" ""
  expect_s3_error 404 NoSuchKey "GET after delete"
  raw_object DELETE "$b" "gone.txt" ""
  expect_status 204 "DeleteObject idempotent on missing key"
  raw_object DELETE "$b" "never-existed.txt" ""
  expect_status 204 "DeleteObject missing key"
  raw_object HEAD "$b" "gone.txt" ""
  expect_status 404 "HEAD deleted key"
  assert_eq "0" "$(py_get size-file "$BODY")" "HEAD 404 body empty"
}

test_objects__get_missing_key_404() {
  local b; b="$(new_bucket obj404)"
  raw_object GET "$b" "nope.txt" ""
  expect_s3_error 404 NoSuchKey "GetObject missing key"
  assert_contains "$(py_get xml-text "$BODY" Resource)" "nope.txt" "Resource names the key"
  expect_cli_code NoSuchKey -- aws_s3 get-object --bucket "$b" --key "nope.txt" "$TEST_TMP/out.bin"
  raw_object HEAD "$b" "nope.txt" ""
  expect_status 404 "HeadObject missing key"
  assert_eq "0" "$(py_get size-file "$BODY")" "HEAD 404 empty body"
}

test_objects__missing_bucket_404() {
  local b="no-such-bucket-$RUN_ID"
  raw_object GET "$b" "k" ""
  expect_s3_error 404 NoSuchBucket "GetObject missing bucket"
  raw_object PUT "$b" "k" "" --data "x"
  expect_s3_error 404 NoSuchBucket "PutObject missing bucket"
  raw_object DELETE "$b" "k" ""
  expect_s3_error 404 NoSuchBucket "DeleteObject missing bucket"
  raw_bucket GET "$b" "list-type=2"
  expect_s3_error 404 NoSuchBucket "ListObjectsV2 missing bucket"
}

test_objects__special_keys() {
  local b; b="$(new_bucket objspecial)"
  local key content etag
  for key in "hello world.txt" "café/日本語-ü.txt" "a/b/c" "a+b" "a//b" "a/b" "dir/" "dots.and-dash_under~tilde"; do
    content="value for $key"
    raw_object PUT "$b" "$key" "" --data "$content" --header "Content-Type: text/plain"
    expect_status 200 "PUT key [$key]"
    etag="\"$(py_get md5-hex "$content")\""
    assert_header "etag" "$etag" "PUT ETag key [$key]"

    raw_object GET "$b" "$key" ""
    expect_status 200 "GET key [$key]"
    assert_eq "$content" "$(cat "$BODY")" "GET body key [$key]"
    assert_header "etag" "$etag" "GET ETag key [$key]"
  done

  # Literal '+' in the request path is a plus, never a space.
  raw_req --method GET --path "/$b/a+b"
  expect_status 200 "GET literal + path"
  assert_eq "value for a+b" "$(cat "$BODY")" "literal + maps to key a+b"

  # a//b and a/b must be distinct keys.
  raw_object GET "$b" "a//b" ""
  expect_status 200 "GET a//b"
  assert_eq "value for a//b" "$(cat "$BODY")" "a//b distinct from a/b"
  raw_object GET "$b" "a/b" ""
  expect_status 200 "GET a/b"
  assert_eq "value for a/b" "$(cat "$BODY")" "a/b intact"

  # Trailing-slash key is not collapsed.
  raw_object GET "$b" "dir/" ""
  expect_status 200 "GET dir/"
  assert_eq "value for dir/" "$(cat "$BODY")" "dir/ key intact"
}

test_objects__leading_slash_key_distinct() {
  local b; b="$(new_bucket objslash)"
  raw_object PUT "$b" "/leading" "" --data "slash-prefixed"
  expect_status 200 "PUT /leading"
  raw_object PUT "$b" "leading" "" --data "no-slash"
  expect_status 200 "PUT leading"
  raw_object GET "$b" "/leading" ""
  expect_status 200 "GET /leading"
  assert_eq "slash-prefixed" "$(cat "$BODY")" "/leading value"
  raw_object GET "$b" "leading" ""
  expect_status 200 "GET leading"
  assert_eq "no-slash" "$(cat "$BODY")" "leading value"
}

test_objects__dot_segments_preserved() {
  local b; b="$(new_bucket objdots)"
  raw_object PUT "$b" "a/./b" "" --data "dot"
  expect_status 200 "PUT a/./b"
  raw_object PUT "$b" "a/../b" "" --data "dotdot"
  expect_status 200 "PUT a/../b"
  raw_object PUT "$b" "a/b" "" --data "plain"
  expect_status 200 "PUT a/b"
  raw_object GET "$b" "a/./b" ""
  expect_status 200 "GET a/./b"
  assert_eq "dot" "$(cat "$BODY")" "./ segment preserved"
  raw_object GET "$b" "a/../b" ""
  expect_status 200 "GET a/../b"
  assert_eq "dotdot" "$(cat "$BODY")" "../ segment preserved"
  raw_object GET "$b" "a/b" ""
  expect_status 200 "GET a/b"
  assert_eq "plain" "$(cat "$BODY")" "plain key untouched"
}

test_objects__key_length_limits() {
  local b; b="$(new_bucket objkeylen)"
  local k1024 k1025
  k1024="$(py_get repeat k 1024)"
  k1025="$(py_get repeat k 1025)"

  raw_object PUT "$b" "$k1024" "" --data "max length key"
  expect_status 200 "PUT 1024-byte key"
  raw_object GET "$b" "$k1024" ""
  expect_status 200 "GET 1024-byte key"
  assert_eq "max length key" "$(cat "$BODY")" "1024-byte key body"

  raw_object PUT "$b" "$k1025" "" --data "too long"
  expect_s3_error 400 KeyTooLongError "PUT 1025-byte key"
}

test_objects__metadata_limit() {
  local b; b="$(new_bucket objmeta)"
  local big huge
  big="$(py_get repeat x 2100)"
  huge="$(py_get repeat y 8200)"
  if [ "$PROFILE" = "s3" ]; then
    # S3 profile limit: 2048 bytes total user metadata.
    raw_object PUT "$b" "meta-big.txt" "" --data "x" --header "x-amz-meta-big: $big"
    expect_s3_error 400 MetadataTooLarge "s3 metadata > 2048"
    raw_object PUT "$b" "meta-ok.txt" "" --data "x" --header "x-amz-meta-small: ok"
    expect_status 200 "small metadata accepted"
  else
    # R2 profile limit: 8192 bytes total user metadata.
    raw_object PUT "$b" "meta-r2-ok.txt" "" --data "x" --header "x-amz-meta-big: $big"
    expect_status 200 "r2 2100-byte metadata accepted (limit 8192)"
    raw_object GET "$b" "meta-r2-ok.txt" ""
    expect_status 200 "GET r2 large-metadata object"
    local got_big
    got_big="$(hdr x-amz-meta-big)"
    assert_eq "${#big}" "${#got_big}" "r2 large metadata value roundtrip length"
    assert_eq "x" "$(cat "$BODY")" "r2 large-metadata object body"
    raw_object PUT "$b" "meta-r2-huge.txt" "" --data "x" --header "x-amz-meta-huge: $huge"
    expect_s3_error 400 MetadataTooLarge "r2 metadata > 8192"
  fi
}

test_objects__content_type_default() {
  local b; b="$(new_bucket objct)"
  raw_object PUT "$b" "no-ct.bin" "" --data "no content type"
  expect_status 200 "PUT without Content-Type"
  raw_object GET "$b" "no-ct.bin" ""
  expect_status 200 "GET without Content-Type"
  local ct; ct="$(hdr content-type)"
  case "$ct" in
    "binary/octet-stream"|"application/octet-stream") : ;;
    *) __fail "default Content-Type should be binary/octet-stream or application/octet-stream, got [$ct]" ;;
  esac
}
