#!/usr/bin/env bash
# Group: profiles — s3 vs r2 policy differences (ACLs, region, SSE, unsupported subresources).
# Functions named test_profiles__s3_* run only on the s3 profile; test_profiles__r2_* only on r2.
# Unprefixed functions run on both profiles and branch on $PROFILE where expectations differ.

test_profiles__s3_acl_private_accepted() {
  local b; b="$(new_bucket s3acl)"
  raw_object PUT "$b" "acl-object.txt" "" --data "private acl body" --header "x-amz-acl: private"
  expect_status 200 "s3 PutObject with x-amz-acl: private"
  raw_object GET "$b" "acl-object.txt" ""
  expect_status 200 "GET object stored with x-amz-acl: private"
  assert_eq "private acl body" "$(cat "$BODY")" "object body"

  local b2="bfs-$RUN_ID-s3acl-$RANDOM"
  raw_bucket PUT "$b2" "" --header "x-amz-acl: private"
  expect_status 200 "s3 CreateBucket with x-amz-acl: private"
  assert_header "location" "/$b2" "s3 bucket Location"
}

test_profiles__s3_acl_public_read_501() {
  local b; b="$(new_bucket s3aclpub)"
  raw_object PUT "$b" "public.txt" "" --data "nope" --header "x-amz-acl: public-read"
  expect_s3_error 501 NotImplemented "s3 PutObject with x-amz-acl: public-read"
  raw_object GET "$b" "public.txt" ""
  expect_s3_error 404 NoSuchKey "rejected ACL request must not store object"

  raw_object PUT "$b" "grant.txt" "" --data "nope" --header "x-amz-grant-read: id=someone"
  expect_s3_error 501 NotImplemented "x-amz-grant-* header on s3"
}

test_profiles__s3_region_wrong_400() {
  # Control: us-east-1 is accepted.
  raw_req --method GET --path "/" --region us-east-1
  expect_status 200 "s3 ListBuckets signed with us-east-1"

  # Signing with another region must be rejected with AuthorizationHeaderMalformed.
  raw_req --method GET --path "/" --region eu-west-1
  expect_s3_error 400 AuthorizationHeaderMalformed "s3 request signed with eu-west-1"
  raw_req --method GET --path "/" --access-key "$ACCESS_KEY" --secret-key "$SECRET_KEY" --region ap-southeast-2
  expect_s3_error 400 AuthorizationHeaderMalformed "s3 request signed with ap-southeast-2"
}

test_profiles__r2_acl_rejected_501() {
  local b; b="$(new_bucket r2acl)"
  raw_object PUT "$b" "acl-public.txt" "" --data "nope" --header "x-amz-acl: public-read"
  expect_s3_error 501 NotImplemented "r2 rejects x-amz-acl: public-read"
  raw_object PUT "$b" "acl-private.txt" "" --data "nope" --header "x-amz-acl: private"
  expect_s3_error 501 NotImplemented "r2 rejects x-amz-acl: private"
  raw_object PUT "$b" "acl-grant.txt" "" --data "nope" --header "x-amz-grant-read: id=someone"
  expect_s3_error 501 NotImplemented "r2 rejects x-amz-grant-*"

  raw_object GET "$b" "acl-public.txt" ""
  expect_s3_error 404 NoSuchKey "rejected ACL request must not store object"

  local b2="bfs-$RUN_ID-r2acl-$RANDOM"
  raw_bucket PUT "$b2" "" --header "x-amz-acl: private"
  expect_s3_error 501 NotImplemented "r2 CreateBucket with x-amz-acl"
}

test_profiles__r2_region_aliases() {
  raw_req --method GET --path "/" --region auto
  expect_status 200 "r2 accepts region auto"
  raw_req --method GET --path "/" --region us-east-1
  expect_status 200 "r2 accepts us-east-1 as alias"
  raw_req --method GET --path "/" --region eu-west-1
  expect_s3_error 400 AuthorizationHeaderMalformed "r2 rejects eu-west-1"

  # Presigned GET signed with region auto works (CLI presign uses AWS_DEFAULT_REGION=auto for r2).
  local b; b="$(new_bucket r2region)"
  raw_object PUT "$b" "region.txt" "" --data "r2 region presign"
  expect_status 200 "seed object"
  local url; url="$(presign_get "$b" "region.txt" 60)"
  http_get "$url" "$TEST_TMP/region.out"
  expect_status 200 "presigned GET with r2 region auto"
  assert_eq "r2 region presign" "$(cat "$TEST_TMP/region.out")" "presigned GET body"
}

test_profiles__sse_headers_rejected_501() {
  local b; b="$(new_bucket profilessse)"
  raw_object PUT "$b" "sse-s3.txt" "" --data "x" --header "x-amz-server-side-encryption: AES256"
  expect_s3_error 501 NotImplemented "SSE-S3 header rejected"
  raw_object PUT "$b" "sse-kms.txt" "" --data "x" \
    --header "x-amz-server-side-encryption: aws:kms" \
    --header "x-amz-server-side-encryption-aws-kms-key-id: some-key"
  expect_s3_error 501 NotImplemented "SSE-KMS header rejected"
  raw_object PUT "$b" "sse-c.txt" "" --data "x" \
    --header "x-amz-server-side-encryption-customer-algorithm: AES256" \
    --header "x-amz-server-side-encryption-customer-key: AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=" \
    --header "x-amz-server-side-encryption-customer-key-MD5: AAAAAAAAAAAAAAAAAAAAAA=="
  expect_s3_error 501 NotImplemented "SSE-C headers rejected"

  raw_object GET "$b" "sse-s3.txt" ""
  expect_s3_error 404 NoSuchKey "rejected SSE PUT must not store object"
}

test_profiles__object_lock_headers_rejected_501() {
  local b; b="$(new_bucket profileslock)"
  raw_object PUT "$b" "locked.txt" "" --data "x" \
    --header "x-amz-object-lock-mode: GOVERNANCE" \
    --header "x-amz-object-lock-retain-until-date: 2030-01-01T00:00:00Z"
  expect_s3_error 501 NotImplemented "object-lock headers rejected"

  local b2="bfs-$RUN_ID-lockbucket-$RANDOM"
  raw_bucket PUT "$b2" "" --header "x-amz-bucket-object-lock-enabled: true"
  expect_s3_error 501 NotImplemented "x-amz-bucket-object-lock-enabled rejected"
}

test_profiles__unsupported_subresources_501() {
  local b; b="$(new_bucket profsub)"
  raw_object PUT "$b" "obj.txt" "" --data "subresource target"
  expect_status 200 "seed object"

  raw_bucket GET "$b" "versioning"
  expect_s3_error 501 NotImplemented "GetBucketVersioning"
  raw_bucket GET "$b" "tagging"
  expect_s3_error 501 NotImplemented "GetBucketTagging"
  raw_bucket GET "$b" "policy"
  expect_s3_error 501 NotImplemented "GetBucketPolicy"
  raw_object GET "$b" "obj.txt" "acl"
  expect_s3_error 501 NotImplemented "GetObjectAcl"
  raw_bucket GET "$b" "acl"
  expect_s3_error 501 NotImplemented "GetBucketAcl"
  raw_bucket GET "$b" "lifecycle"
  expect_s3_error 501 NotImplemented "GetBucketLifecycle"
  raw_bucket GET "$b" "encryption"
  expect_s3_error 501 NotImplemented "GetBucketEncryption"
  raw_object GET "$b" "obj.txt" "tagging"
  expect_s3_error 501 NotImplemented "GetObjectTagging"

  # Botocore must be able to decode the 501 as NotImplemented (bare <Error> root).
  expect_cli_code NotImplemented -- aws_s3 get-bucket-versioning --bucket "$b"
  expect_cli_code NotImplemented -- aws_s3 get-bucket-tagging --bucket "$b"
  expect_cli_code NotImplemented -- aws_s3 get-bucket-policy --bucket "$b"
  expect_cli_code NotImplemented -- aws_s3 get-object-acl --bucket "$b" --key "obj.txt"
}

test_profiles__expected_bucket_owner() {
  local b; b="$(new_bucket profowner)"
  raw_bucket HEAD "$b" "" --header "x-amz-expected-bucket-owner: 123456789012"
  if [ "$PROFILE" = "s3" ]; then
    expect_status 200 "s3 tolerates x-amz-expected-bucket-owner"
  else
    # HEAD errors carry no body; only the status is observable.
    expect_status 501 "r2 rejects x-amz-expected-bucket-owner"
    assert_eq "0" "$(py_get size-file "$BODY")" "HEAD 501 empty body"
  fi
}
