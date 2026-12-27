#!/usr/bin/env bash
# Group: auth — SigV4 header auth, presigned query auth, clock/expiry handling.

test_auth__no_auth_403() {
  raw_req --no-auth --method GET --path "/"
  expect_s3_error 403 AccessDenied "anonymous ListBuckets"
  assert_header_absent "www-authenticate" "anonymous 403 must not send WWW-Authenticate"

  local b; b="$(new_bucket authanon)"
  raw_bucket GET "$b" "" --no-auth
  expect_s3_error 403 AccessDenied "anonymous ListObjects"
  raw_object PUT "$b" "anon.txt" "" --no-auth --data "nope"
  expect_s3_error 403 AccessDenied "anonymous PutObject"
  raw_object GET "$b" "anon.txt" ""
  expect_s3_error 404 NoSuchKey "anonymous PUT must not create the object"
}

test_auth__wrong_secret_403() {
  raw_req --secret-key "definitely-the-wrong-secret" --method GET --path "/"
  expect_s3_error 403 SignatureDoesNotMatch "raw wrong secret"

  expect_cli_code SignatureDoesNotMatch -- \
    aws_with "$ACCESS_KEY" "wrong-secret" "$REGION" s3api list-buckets
}

test_auth__wrong_access_key_403() {
  raw_req --access-key "WRONGACCESSKEY" --method GET --path "/"
  expect_s3_error 403 InvalidAccessKeyId "raw wrong access key"

  expect_cli_code InvalidAccessKeyId -- \
    aws_with "WRONGACCESSKEY" "$SECRET_KEY" "$REGION" s3api list-buckets
}

test_auth__correct_creds_ok() {
  expect_cli_ok -- aws_s3 list-buckets
  [ -n "$(cli_json Owner.ID)" ] || __fail "ListBuckets CLI output missing Owner.ID"
  [ -n "$(cli_json Owner.DisplayName)" ] || __fail "ListBuckets CLI output missing Owner.DisplayName"

  raw_req --method GET --path "/"
  expect_status 200 "raw signed ListBuckets"
  assert_eq "ListAllMyBucketsResult" "$(py_get xml-root "$BODY")" "root"
}

test_auth__unsigned_payload_accepted() {
  local b; b="$(new_bucket authunsigned)"
  local body="hello unsigned payload"
  raw_object PUT "$b" "unsigned.txt" "" --payload-hash UNSIGNED-PAYLOAD --data "$body" \
    --header "Content-Type: text/plain"
  expect_status 200 "PUT with UNSIGNED-PAYLOAD"
  local want_etag; want_etag="\"$(py_get md5-hex "$body")\""
  assert_header "etag" "$want_etag" "ETag from UNSIGNED-PAYLOAD put"

  raw_object GET "$b" "unsigned.txt" ""
  expect_status 200 "GET unsigned.txt"
  assert_eq "$body" "$(cat "$BODY")" "body roundtrip"

  # Regular request with a literal SHA-256 payload hash.
  raw_object PUT "$b" "signed.txt" "" --data "signed payload body" \
    --header "Content-Type: text/plain"
  expect_status 200 "PUT with SHA-256 payload hash"
  raw_object GET "$b" "signed.txt" ""
  expect_status 200 "GET signed.txt"
  assert_eq "signed payload body" "$(cat "$BODY")" "signed payload body roundtrip"
}

test_auth__presigned_get_ok() {
  local b; b="$(new_bucket authpresign)"
  raw_object PUT "$b" "ps/hello.txt" "" --data "hello presigned world" \
    --header "Content-Type: text/plain"
  expect_status 200 "seed object"

  local url; url="$(presign_get "$b" "ps/hello.txt" 60)"
  assert_contains "$url" "X-Amz-Algorithm=AWS4-HMAC-SHA256" "presigned URL algorithm"
  assert_contains "$url" "X-Amz-Signature=" "presigned URL signature"
  assert_contains "$url" "X-Amz-Credential=" "presigned URL credential"
  http_get "$url" "$TEST_TMP/ps.out"
  expect_status 200 "presigned GET"
  assert_eq "hello presigned world" "$(cat "$TEST_TMP/ps.out")" "presigned GET body"
}

test_auth__presigned_tampered_403() {
  local b; b="$(new_bucket authtamper)"
  raw_object PUT "$b" "ps.txt" "" --data "tamper me"
  raw_object PUT "$b" "other.txt" "" --data "other object"
  expect_status 200 "seed objects"

  local url tampered
  url="$(presign_get "$b" "ps.txt" 60)"
  tampered="$(py_get presign-tamper "$url")"
  assert_ne "$url" "$tampered" "tampered URL must differ"
  http_get "$tampered" "$TEST_TMP/tampered.out"
  expect_status 403 "tampered presigned signature"
  assert_eq "Error" "$(py_get xml-root "$TEST_TMP/tampered.out")" "tampered presigned error root"
  assert_eq "SignatureDoesNotMatch" "$(py_get xml-text "$TEST_TMP/tampered.out" Code)" "tampered signature code"

  # Changing the path invalidates the signature as well.
  local path_tampered
  path_tampered="${url/ps.txt/other.txt}"
  assert_ne "$url" "$path_tampered" "path tamper URL must differ"
  http_get "$path_tampered" "$TEST_TMP/pathtampered.out"
  expect_status 403 "path-tampered presigned GET"
  assert_eq "SignatureDoesNotMatch" "$(py_get xml-text "$TEST_TMP/pathtampered.out" Code)" "path tamper code"
}

test_auth__presigned_expired_403() {
  local b; b="$(new_bucket authexpire)"
  raw_object PUT "$b" "expire.txt" "" --data "expires quickly"
  expect_status 200 "seed object"
  local url; url="$(presign_get "$b" "expire.txt" 1)"
  sleep 2
  http_get "$url" "$TEST_TMP/expired.out"
  expect_status 403 "expired presigned GET"
  local want_code
  if [ "$PROFILE" = "r2" ]; then want_code="ExpiredRequest"; else want_code="AccessDenied"; fi
  assert_eq "$want_code" "$(py_get xml-text "$TEST_TMP/expired.out" Code)" "expired presign error code ($PROFILE)"
  assert_eq "Error" "$(py_get xml-root "$TEST_TMP/expired.out")" "expired presign error root"
}

test_auth__presigned_put_ok() {
  local b; b="$(new_bucket authpsput)"
  raw_req --presign PUT --method PUT --path "/$b/put-by-url.txt" --expires 120 \
    --data "uploaded through a presigned PUT"
  expect_status 200 "presigned PUT"
  raw_object GET "$b" "put-by-url.txt" ""
  expect_status 200 "GET after presigned PUT"
  assert_eq "uploaded through a presigned PUT" "$(cat "$BODY")" "presigned PUT body"
  assert_header "etag" "\"$(py_get md5-hex "uploaded through a presigned PUT")\"" "presigned PUT ETag"
}

test_auth__presigned_expires_over_max_400() {
  local b; b="$(new_bucket authpsmax)"
  raw_req --presign GET --method GET --path "/$b/x.txt" --expires 604801
  expect_status 400 "presign expires > 604800"
  expect_error_code "AuthorizationQueryParametersError" "presign expiry too large"

  raw_req --presign GET --method GET --path "/$b/x.txt" --expires 0
  expect_status 400 "presign expires = 0"
  expect_error_code "AuthorizationQueryParametersError" "presign expiry zero"
}

test_auth__clock_skew_rejected() {
  local past future
  past="$(py_get now-amz-date -1800)"
  raw_req --method GET --path "/" --amz-date "$past"
  expect_s3_error 403 RequestTimeTooSkewed "request 30 minutes in the past"
  future="$(py_get now-amz-date 1800)"
  raw_req --method GET --path "/" --amz-date "$future"
  expect_s3_error 403 RequestTimeTooSkewed "request 30 minutes in the future"
}

test_auth__legacy_and_malformed_auth_rejected() {
  # SigV2 is rejected with InvalidRequest (never silently accepted).
  raw_req --no-auth --method GET --path "/" --header "Authorization: AWS test:abcdef"
  expect_status 400 "SigV2 Authorization"
  expect_error_code "InvalidRequest" "SigV2 rejection"

  raw_req --no-auth --method GET --path "/" --header "Authorization: Bearer some-token"
  expect_s3_error 400 AuthorizationHeaderMalformed "malformed Authorization header"
}
