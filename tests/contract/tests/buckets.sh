#!/usr/bin/env bash
# Group: buckets — ListBuckets, CreateBucket, HeadBucket, GetBucketLocation, DeleteBucket.

test_buckets__list_shape_owner() {
  raw_req --method GET --path "/"
  expect_status 200 "ListBuckets"
  assert_eq "ListAllMyBucketsResult" "$(py_get xml-root "$BODY")" "root"
  assert_eq "http://s3.amazonaws.com/doc/2006-03-01/" "$(py_get xml-ns "$BODY")" "xmlns"
  local owner_id owner_dn
  owner_id="$(py_get xml-text "$BODY" ID)"
  owner_dn="$(py_get xml-text "$BODY" DisplayName)"
  [ -n "$owner_id" ] || __fail "ListBuckets Owner/ID is empty"
  [ -n "$owner_dn" ] || __fail "ListBuckets Owner/DisplayName is empty"

  local b; b="$(new_bucket list)"
  raw_req --method GET --path "/"
  expect_status 200 "ListBuckets after create"
  local raw; raw="$(cat "$BODY")"
  assert_contains "$raw" "<Name>$b</Name>" "created bucket listed"
  local created; created="$(py_get xml-text "$BODY" CreationDate)"
  assert_match '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z$' "$created" "CreationDate ISO-8601 with millis"

  expect_cli_ok -- aws_s3 list-buckets
  assert_contains "$CLI_OUT" "$b" "CLI list-buckets lists created bucket"
}

test_buckets__create_200_location() {
  local b="bfs-$RUN_ID-create-$RANDOM"
  if [ "$PROFILE" = "r2" ]; then
    raw_bucket PUT "$b" "" --data '<CreateBucketConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><LocationConstraint>auto</LocationConstraint></CreateBucketConfiguration>'
  else
    raw_bucket PUT "$b" ""
  fi
  expect_status 200 "CreateBucket ($PROFILE)"
  assert_header "location" "/$b" "CreateBucket Location header"
  assert_eq "0" "$(py_get size-file "$BODY")" "CreateBucket response body is empty"

  # Verify it exists.
  raw_bucket HEAD "$b" ""
  expect_status 200 "HeadBucket after create"
}

test_buckets__create_cli() {
  local b="bfs-$RUN_ID-clicreate-$RANDOM"
  if [ "$PROFILE" = "r2" ]; then
    expect_cli_ok -- aws_s3 create-bucket --bucket "$b" --create-bucket-configuration LocationConstraint=auto
  else
    expect_cli_ok -- aws_s3 create-bucket --bucket "$b"
  fi
  assert_contains "$CLI_OUT" "/$b" "create-bucket CLI output Location"
  expect_cli_ok -- aws_s3 head-bucket --bucket "$b"
  expect_cli_ok -- aws_s3 get-bucket-location --bucket "$b"
  if [ "$PROFILE" = "r2" ]; then
    assert_eq "auto" "$(cli_json LocationConstraint)" "r2 LocationConstraint via CLI"
  else
    assert_eq "" "$(cli_json LocationConstraint)" "s3 default LocationConstraint via CLI (None)"
  fi
}

test_buckets__create_duplicate_409() {
  local b; b="$(new_bucket dup)"
  if [ "$PROFILE" = "r2" ]; then
    raw_bucket PUT "$b" "" --data '<CreateBucketConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><LocationConstraint>auto</LocationConstraint></CreateBucketConfiguration>'
  else
    raw_bucket PUT "$b" ""
  fi
  expect_s3_error 409 BucketAlreadyOwnedByYou "duplicate CreateBucket"
  if [ "$PROFILE" = "r2" ]; then
    expect_cli_code BucketAlreadyOwnedByYou -- aws_s3 create-bucket --bucket "$b" --create-bucket-configuration LocationConstraint=auto
  else
    expect_cli_code BucketAlreadyOwnedByYou -- aws_s3 create-bucket --bucket "$b"
  fi
}

test_buckets__create_invalid_name_400() {
  local bad
  for bad in "ab" "BadName" "-leading" "trailing-" "dou..ble" "192.168.1.1" "under_score" "$(printf 'a%.0s' 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40 41 42 43 44 45 46 47 48 49 50 51 52 53 54 55 56 57 58 59 60 61 62 63 64)"; do
    raw_req --method PUT --path "/$bad"
    expect_s3_error 400 InvalidBucketName "CreateBucket invalid name '$bad'"
  done
}

test_buckets__head_200() {
  local b; b="$(new_bucket head200)"
  raw_bucket HEAD "$b" ""
  expect_status 200 "HeadBucket existing"
  assert_eq "0" "$(py_get size-file "$BODY")" "HeadBucket body is empty"
  assert_header "x-amz-bucket-region" "$REGION" "HeadBucket x-amz-bucket-region"
  expect_cli_ok -- aws_s3 head-bucket --bucket "$b"
}

test_buckets__head_missing_404() {
  local b="no-such-bucket-$RUN_ID"
  raw_bucket HEAD "$b" ""
  expect_status 404 "HeadBucket missing"
  assert_eq "0" "$(py_get size-file "$BODY")" "HeadBucket 404 body is empty"
  assert_header_matches "x-amz-request-id" '^[0-9a-fA-F]{16}$' "HeadBucket 404 request-id"

  run_cli aws_s3 head-bucket --bucket "$b"
  [ "$CLI_RC" -ne 0 ] || __fail "head-bucket on missing bucket unexpectedly succeeded"
}

test_buckets__get_location() {
  local b; b="$(new_bucket loc)"
  raw_bucket GET "$b" "location"
  expect_status 200 "GetBucketLocation"
  assert_eq "LocationConstraint" "$(py_get xml-root "$BODY")" "LocationConstraint root"
  assert_eq "http://s3.amazonaws.com/doc/2006-03-01/" "$(py_get xml-ns "$BODY")" "LocationConstraint xmlns"
  # Text of an empty element comes out as an empty string.
  local lc; lc="$(py_get xml-text "$BODY" LocationConstraint)"
  if [ "$PROFILE" = "r2" ]; then
    assert_eq "auto" "$lc" "r2 GetBucketLocation"
  else
    assert_eq "" "$lc" "s3 us-east-1 GetBucketLocation must be empty"
  fi

  # Missing bucket -> 404 NoSuchBucket.
  raw_bucket GET "no-such-bucket-$RUN_ID" "location"
  expect_s3_error 404 NoSuchBucket "GetBucketLocation missing bucket"
}

test_buckets__delete_non_empty_409() {
  local b; b="$(new_bucket notempty)"
  raw_object PUT "$b" "keep.txt" "" --data "keep"
  expect_status 200 "seed object"
  raw_bucket DELETE "$b" ""
  expect_s3_error 409 BucketNotEmpty "DeleteBucket with object"
  raw_object GET "$b" "keep.txt" ""
  expect_status 200 "object survives failed DeleteBucket"

  # In-progress multipart uploads also make the bucket non-empty.
  raw_object POST "$b" "pending.bin" "uploads"
  expect_status 200 "CreateMultipartUpload"
  local uid; uid="$(py_get xml-text "$BODY" UploadId)"
  [ -n "$uid" ] || __fail "CreateMultipartUpload returned no UploadId"
  raw_bucket DELETE "$b" ""
  expect_s3_error 409 BucketNotEmpty "DeleteBucket with in-progress multipart upload"
  raw_object DELETE "$b" "pending.bin" "uploadId=$uid"
  expect_status 204 "AbortMultipartUpload cleanup"
  raw_object DELETE "$b" "keep.txt" ""
  expect_status 204 "DeleteObject cleanup"
  raw_bucket DELETE "$b" ""
  expect_status 204 "DeleteBucket after cleanup"
}

test_buckets__delete_empty_204() {
  local b; b="$(new_bucket del204)"
  raw_object PUT "$b" "only.txt" "" --data "x"
  expect_status 200 "seed object"
  raw_object DELETE "$b" "only.txt" ""
  expect_status 204 "DeleteObject"
  assert_eq "0" "$(py_get size-file "$BODY")" "DeleteObject body empty"

  raw_bucket DELETE "$b" ""
  expect_status 204 "DeleteBucket empty"
  assert_eq "0" "$(py_get size-file "$BODY")" "DeleteBucket 204 body empty"
  assert_header_absent "content-length" "204 must not carry Content-Length (server strips it)"

  raw_bucket HEAD "$b" ""
  expect_status 404 "bucket gone after DeleteBucket"
  raw_req --method GET --path "/"
  assert_not_contains "$(cat "$BODY")" "<Name>$b</Name>" "deleted bucket must not be listed"

  # Deleting it again via CLI reports NoSuchBucket.
  expect_cli_code NoSuchBucket -- aws_s3 delete-bucket --bucket "$b"
}

test_buckets__delete_missing_404() {
  local b="no-such-bucket-$RUN_ID"
  raw_bucket DELETE "$b" ""
  expect_s3_error 404 NoSuchBucket "DeleteBucket missing"
}
