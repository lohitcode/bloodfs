#!/usr/bin/env bash
# Group: checksums — flexible checksums on PUT/GET/HEAD, Content-MD5, DeleteObjects checksum policy.

_checksum_put_case() {
  local alg="$1" b="$2"
  local body="bloodfs checksum test payload for $alg"
  local key="cs/$alg.txt"
  local src="$TEST_TMP/$alg.in"
  printf '%s' "$body" > "$src"
  local expected_etag expected_cs lower_alg
  expected_etag="\"$(py_get md5-hex "$body")\""
  expected_cs="$(py_get checksum "$alg" "$body")"
  lower_alg="$(py_get lower "$alg")"

  expect_cli_ok -- aws_s3 put-object --bucket "$b" --key "$key" --body "$src" --checksum-algorithm "$alg"
  assert_eq "$expected_etag" "$(cli_json ETag)" "$alg put-object ETag"
  assert_eq "$expected_cs" "$(cli_json "Checksum$alg")" "$alg put-object returned checksum"

  raw_object HEAD "$b" "$key" "" --header "x-amz-checksum-mode: ENABLED"
  expect_status 200 "$alg HEAD with checksum mode"
  assert_header "x-amz-checksum-$lower_alg" "$expected_cs" "$alg HEAD checksum header"
  assert_header "x-amz-checksum-type" "FULL_OBJECT" "$alg HEAD checksum type"
  assert_header "etag" "$expected_etag" "$alg HEAD ETag"

  expect_cli_ok -- aws_s3 get-object --bucket "$b" --key "$key" "$TEST_TMP/$alg.out" --checksum-mode ENABLED
  assert_eq "$body" "$(cat "$TEST_TMP/$alg.out")" "$alg get-object body"
  assert_eq "$expected_cs" "$(cli_json "Checksum$alg")" "$alg get-object checksum"
}

test_checksums__put_sha256() {
  local b; b="$(new_bucket cssha)"
  _checksum_put_case "SHA256" "$b"
}

test_checksums__put_crc32() {
  local b; b="$(new_bucket cscrc32)"
  _checksum_put_case "CRC32" "$b"
}

test_checksums__put_crc32c() {
  local b; b="$(new_bucket cscrc32c)"
  _checksum_put_case "CRC32C" "$b"
}

test_checksums__put_crc64nvme() {
  local b; b="$(new_bucket cscrc64)"
  _checksum_put_case "CRC64NVME" "$b"
}

test_checksums__wrong_content_md5_bad_digest() {
  local b; b="$(new_bucket csmd5)"
  local body="content-md5 body"
  local wrong_md5; wrong_md5="$(py_get md5-b64 "different data")"
  raw_object PUT "$b" "md5-bad.txt" "" --data "$body" --header "Content-MD5: $wrong_md5"
  expect_s3_error 400 BadDigest "PUT with wrong Content-MD5"
  raw_object GET "$b" "md5-bad.txt" ""
  expect_s3_error 404 NoSuchKey "failed Content-MD5 PUT must not store object"

  local good_md5; good_md5="$(py_get md5-b64 "$body")"
  raw_object PUT "$b" "md5-good.txt" "" --data "$body" --header "Content-MD5: $good_md5"
  expect_status 200 "PUT with correct Content-MD5"
  assert_header "etag" "\"$(py_get md5-hex "$body")\"" "ETag with Content-MD5"
}

test_checksums__malformed_content_md5_invalid_digest() {
  local b; b="$(new_bucket csmd5bad)"
  raw_object PUT "$b" "bad1.txt" "" --data "x" --header "Content-MD5: not-valid-base64!!"
  expect_s3_error 400 InvalidDigest "malformed Content-MD5"
  local short_b64; short_b64="$(py_get b64 "short")"
  raw_object PUT "$b" "bad2.txt" "" --data "x" --header "Content-MD5: $short_b64"
  expect_s3_error 400 InvalidDigest "Content-MD5 with wrong decoded length"
}

test_checksums__wrong_checksum_header_bad_digest() {
  local b; b="$(new_bucket cshdr)"
  local body="checksum header body"
  # CRC32 of empty payload is AAAAAA==, which cannot match a non-empty body.
  raw_object PUT "$b" "bad-crc.txt" "" --data "$body" --header "x-amz-checksum-crc32: AAAAAA=="
  expect_s3_error 400 BadDigest "wrong x-amz-checksum-crc32"

  raw_object PUT "$b" "bad-crc2.txt" "" --data "$body" \
    --header "x-amz-checksum-crc32: AAAAAA==" --header "x-amz-sdk-checksum-algorithm: CRC32"
  expect_s3_error 400 BadDigest "wrong CRC32 with sdk algorithm header"

  raw_object PUT "$b" "bad-sha.txt" "" --data "$body" --header "x-amz-checksum-sha256: AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
  expect_s3_error 400 BadDigest "wrong x-amz-checksum-sha256"

  # Declared algorithm does not match the checksum header that was sent.
  raw_object PUT "$b" "bad-pair.txt" "" --data "$body" \
    --header "x-amz-sdk-checksum-algorithm: SHA256" --header "x-amz-checksum-crc32: AAAAAA=="
  expect_s3_error 400 InvalidRequest "mismatched sdk checksum algorithm pair"

  raw_object GET "$b" "bad-crc.txt" ""
  expect_s3_error 404 NoSuchKey "failed checksum PUT must not store object"
}

test_checksums__delete_objects_requires_checksum() {
  local b; b="$(new_bucket csdelreq)"
  raw_object PUT "$b" "del1.txt" "" --data "delete me"
  expect_status 200 "seed object"
  local xmlf="$TEST_TMP/delete.xml"
  cat > "$xmlf" <<EOF
<Delete xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Object><Key>del1.txt</Key></Object><Quiet>false</Quiet></Delete>
EOF
  # No Content-MD5 and no x-amz-checksum-* header: S3 requires a checksum on DeleteObjects.
  raw_bucket POST "$b" "delete" --data-file "$xmlf" --header "Content-Type: application/xml"
  expect_status 400 "DeleteObjects without checksum"
  expect_error_code_any "InvalidRequest MissingContentMD5 InvalidDigest" "DeleteObjects missing checksum code"

  # With a valid checksum header the same request succeeds and deletes the key.
  local crc; crc="$(py_get checksum CRC32 "$xmlf" file)"
  raw_bucket POST "$b" "delete" --data-file "$xmlf" --header "Content-Type: application/xml" \
    --header "x-amz-checksum-crc32: $crc" --header "x-amz-sdk-checksum-algorithm: CRC32"
  expect_status 200 "DeleteObjects with CRC32 checksum"
  raw_object GET "$b" "del1.txt" ""
  expect_s3_error 404 NoSuchKey "object deleted with checksummed DeleteObjects"
}

test_checksums__checksum_mode_gating() {
  local b; b="$(new_bucket csgate)"
  local body="checksum mode gating payload"
  local src="$TEST_TMP/in.txt"
  printf '%s' "$body" > "$src"
  local expected_cs; expected_cs="$(py_get checksum CRC32 "$body")"
  expect_cli_ok -- aws_s3 put-object --bucket "$b" --key "gated.txt" --body "$src" --checksum-algorithm CRC32

  # Without x-amz-checksum-mode, checksum headers must not be returned.
  raw_object GET "$b" "gated.txt" ""
  expect_status 200 "GET without checksum mode"
  assert_header_absent "x-amz-checksum-crc32" "GET without ChecksumMode"
  assert_header_absent "x-amz-checksum-type" "GET without ChecksumMode (type)"
  raw_object HEAD "$b" "gated.txt" ""
  expect_status 200 "HEAD without checksum mode"
  assert_header_absent "x-amz-checksum-crc32" "HEAD without ChecksumMode"

  # With x-amz-checksum-mode: ENABLED the recorded checksum is returned.
  raw_object GET "$b" "gated.txt" "" --header "x-amz-checksum-mode: ENABLED"
  expect_status 200 "GET with checksum mode"
  assert_header "x-amz-checksum-crc32" "$expected_cs" "GET checksum value"
  assert_header "x-amz-checksum-type" "FULL_OBJECT" "GET checksum type"

  # 206 responses must not carry whole-object checksum headers.
  raw_object GET "$b" "gated.txt" "" --header "x-amz-checksum-mode: ENABLED" --header "Range: bytes=0-3"
  expect_status 206 "ranged GET with checksum mode"
  assert_header_absent "x-amz-checksum-crc32" "206 must not include whole-object checksum"
  assert_header_absent "x-amz-checksum-type" "206 must not include checksum type"
}
