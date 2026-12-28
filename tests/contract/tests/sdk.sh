#!/usr/bin/env bash
# Group: sdk — modern AWS CLI v2.40.3 paths: CRT aws-chunked CRC64NVME, multipart 8 MiB parts,
# aws s3 cp/ls/sync/rm, pure-Python s3api put-object/get-object --checksum-mode ENABLED.

test_sdk__crt_cp_small_roundtrip() {
  local b; b="$(new_bucket sdkcrt)"
  local src="$TEST_TMP/small.bin" sha
  py_get rand-bytes 1024 "$src"
  sha="$(py_get sha256-file "$src")"

  expect_cli_ok -- aws_s3_high cp "$src" "s3://$b/cli/small.bin"
  # CRT sends aws-chunked + CRC64NVME trailer; decoded object must be exactly 1024 bytes.
  raw_object HEAD "$b" "cli/small.bin" ""
  expect_status 200 "HEAD object uploaded by aws s3 cp"
  assert_header "content-length" "1024" "decoded Content-Length (not encoded chunk length)"
  assert_header "etag" "\"$(py_get md5-hex-file "$src")\"" "ETag is MD5 of decoded bytes"

  raw_object HEAD "$b" "cli/small.bin" "" --header "x-amz-checksum-mode: ENABLED"
  expect_status 200 "HEAD checksum mode after CRT upload"
  assert_header "x-amz-checksum-crc64nvme" "$(py_get checksum CRC64NVME "$src" file)" "trailer CRC64NVME recorded"
  assert_header "x-amz-checksum-type" "FULL_OBJECT" "checksum type after CRT upload"

  expect_cli_ok -- aws_s3_high cp "s3://$b/cli/small.bin" "$TEST_TMP/small.out"
  assert_same_file "$src" "$TEST_TMP/small.out" "aws s3 cp download matches upload"
  assert_file_sha256 "$TEST_TMP/small.out" "$sha" "download sha256"
}

test_sdk__crt_cp_multipart_9mib() {
  local b; b="$(new_bucket sdkbig)"
  local src; src="$(fixture mp_big9.bin)"
  [ -f "$src" ] || __fail "missing fixture $src"
  local sha; sha="$(py_get sha256-file "$src")"

  expect_cli_ok -- aws_s3_high cp "$src" "s3://$b/cli/big9.bin"

  local exp_etag
  exp_etag="$(python3 -c 'import hashlib,sys; d=open(sys.argv[1],"rb").read(); h=hashlib.md5(hashlib.md5(d[:8388608]).digest()+hashlib.md5(d[8388608:]).digest()).hexdigest(); print("\"%s-2\"" % h)' "$src")"
  raw_object HEAD "$b" "cli/big9.bin" ""
  expect_status 200 "HEAD 9 MiB multipart object"
  assert_header "content-length" "9437184" "9 MiB object size"
  assert_header "etag" "$exp_etag" "9 MiB multipart ETag (8 MiB + 1 MiB parts)"
  assert_header "x-amz-mp-parts-count" "2" "9 MiB multipart parts count"

  local exp_cs; exp_cs="$(py_get checksum CRC64NVME "$src" file)"
  expect_cli_ok -- aws_s3 head-object --bucket "$b" --key "cli/big9.bin" --checksum-mode ENABLED
  assert_eq "$exp_cs" "$(cli_json ChecksumCRC64NVME)" "head-object full-object CRC64NVME"
  assert_eq "FULL_OBJECT" "$(cli_json ChecksumType)" "head-object ChecksumType"

  # Download through CRT: validates response checksum + multipart part checksums.
  expect_cli_ok -- aws_s3_high cp "s3://$b/cli/big9.bin" "$TEST_TMP/big9.out"
  assert_same_file "$src" "$TEST_TMP/big9.out" "aws s3 cp 9 MiB download matches upload"
  assert_file_sha256 "$TEST_TMP/big9.out" "$sha" "9 MiB download sha256"
}

test_sdk__cli_ls() {
  local b; b="$(new_bucket sdkls)"
  local k
  for k in "a.txt" "dir/x.txt" "dir/y.txt" "dir/sub/z.txt"; do
    raw_object PUT "$b" "$k" "" --data "ls:$k"
    expect_status 200 "seed $k"
  done

  expect_cli_ok -- aws_s3_high ls "s3://$b/"
  assert_contains "$CLI_OUT" "a.txt" "ls root file"
  assert_contains "$CLI_OUT" "PRE dir/" "ls root prefix"

  expect_cli_ok -- aws_s3_high ls "s3://$b/dir/"
  assert_contains "$CLI_OUT" "x.txt" "ls dir/ x.txt"
  assert_contains "$CLI_OUT" "y.txt" "ls dir/ y.txt"
  assert_contains "$CLI_OUT" "PRE sub/" "ls dir/ sub prefix"

  expect_cli_ok -- aws_s3_high ls "s3://$b/" --recursive
  assert_contains "$CLI_OUT" "dir/sub/z.txt" "ls --recursive nested key"
  assert_contains "$CLI_OUT" "dir/x.txt" "ls --recursive dir key"

  expect_cli_ok -- aws_s3_high ls "s3://$b/dir/sub/"
  assert_contains "$CLI_OUT" "z.txt" "ls dir/sub/"
}

test_sdk__cli_sync() {
  local b; b="$(new_bucket sdksync)"
  local src="$TEST_TMP/sync-src" dst="$TEST_TMP/sync-dst"
  mkdir -p "$src/nested/deep"
  printf '%s' "sync file one" > "$src/one.txt"
  py_get rand-bytes 4096 "$src/nested/two.bin"
  printf '%s' "sync file three" > "$src/nested/deep/three.txt"
  local sha1 sha2 sha3
  sha1="$(py_get sha256-file "$src/one.txt")"
  sha2="$(py_get sha256-file "$src/nested/two.bin")"
  sha3="$(py_get sha256-file "$src/nested/deep/three.txt")"

  expect_cli_ok -- aws_s3_high sync "$src" "s3://$b/sync/"
  expect_cli_ok -- aws_s3_high ls "s3://$b/sync/" --recursive
  assert_contains "$CLI_OUT" "sync/one.txt" "sync uploaded one.txt"
  assert_contains "$CLI_OUT" "sync/nested/two.bin" "sync uploaded nested/two.bin"
  assert_contains "$CLI_OUT" "sync/nested/deep/three.txt" "sync uploaded nested/deep/three.txt"

  expect_cli_ok -- aws_s3_high sync "s3://$b/sync/" "$dst"
  assert_file_sha256 "$dst/one.txt" "$sha1" "sync download one.txt"
  assert_file_sha256 "$dst/nested/two.bin" "$sha2" "sync download nested/two.bin"
  assert_file_sha256 "$dst/nested/deep/three.txt" "$sha3" "sync download nested/deep/three.txt"
  assert_eq "3" "$(find "$dst" -type f | wc -l | tr -d ' ')" "sync downloaded exactly 3 files"
}

test_sdk__cli_rm() {
  local b; b="$(new_bucket sdkrm)"
  raw_object PUT "$b" "rm1.txt" "" --data "rm1"
  raw_object PUT "$b" "keep.txt" "" --data "keep"
  expect_status 200 "seed objects"

  expect_cli_ok -- aws_s3_high rm "s3://$b/rm1.txt"
  raw_object GET "$b" "rm1.txt" ""
  expect_s3_error 404 NoSuchKey "aws s3 rm deletes single object"

  local k
  for k in "rmdir/a.txt" "rmdir/b.txt" "rmdir/sub/c.txt"; do
    raw_object PUT "$b" "$k" "" --data "rm:$k"
    expect_status 200 "seed $k"
  done
  expect_cli_ok -- aws_s3_high rm "s3://$b/rmdir/" --recursive
  for k in "rmdir/a.txt" "rmdir/b.txt" "rmdir/sub/c.txt"; do
    raw_object GET "$b" "$k" ""
    expect_s3_error 404 NoSuchKey "$k deleted by aws s3 rm --recursive"
  done
  expect_cli_ok -- aws_s3_high ls "s3://$b/" --recursive
  assert_not_contains "$CLI_OUT" "rmdir/" "rm --recursive left no keys under rmdir/"
  assert_contains "$CLI_OUT" "keep.txt" "unrelated object untouched"
}

test_sdk__s3api_put_get_checksum_enabled() {
  local b; b="$(new_bucket sdkapi)"
  local src="$TEST_TMP/doc.json"
  printf '%s' '{"bloodfs":true}' > "$src"
  local md5 cs
  md5="$(py_get md5-hex-file "$src")"
  cs="$(py_get checksum CRC64NVME "$src" file)"

  # Pure-Python botocore path: Expect: 100-continue + header checksum (CRC64NVME default).
  expect_cli_ok -- aws_s3 put-object --bucket "$b" --key "api/doc.json" --body "$src" \
    --content-type application/json --metadata env=test
  assert_eq "\"$md5\"" "$(cli_json ETag)" "put-object ETag"
  assert_eq "$cs" "$(cli_json ChecksumCRC64NVME)" "put-object returned checksum"

  expect_cli_ok -- aws_s3 get-object --bucket "$b" --key "api/doc.json" "$TEST_TMP/doc.out" --checksum-mode ENABLED
  assert_same_file "$src" "$TEST_TMP/doc.out" "get-object body matches"
  assert_eq "\"$md5\"" "$(cli_json ETag)" "get-object ETag"
  assert_eq "$cs" "$(cli_json ChecksumCRC64NVME)" "get-object validated checksum"
  assert_file_sha256 "$TEST_TMP/doc.out" "$(py_get sha256-file "$src")" "get-object sha256"

  expect_cli_ok -- aws_s3 head-object --bucket "$b" --key "api/doc.json" --checksum-mode ENABLED
  assert_eq "$cs" "$(cli_json ChecksumCRC64NVME)" "head-object checksum"
  assert_eq "application/json" "$(cli_json ContentType)" "head-object ContentType"
  assert_eq "test" "$(cli_json Metadata.env)" "head-object metadata"
  assert_eq "$(py_get size-file "$src")" "$(cli_json ContentLength)" "head-object ContentLength"
}

test_sdk__cp_stdin() {
  local b; b="$(new_bucket sdkstdin)"
  local in="$TEST_TMP/stdin.in"
  printf '%s' "stdin payload body" > "$in"
  CLI_OUT_FILE="$TEST_TMP/stdin.out"
  CLI_ERR_FILE="$TEST_TMP/stdin.err"
  CLI_RC=0
  # `aws s3 cp -` streams stdin through the CRT client (aws-chunked CRC64NVME).
  aws_s3_high cp - "s3://$b/api/stdin.txt" <"$in" >"$CLI_OUT_FILE" 2>"$CLI_ERR_FILE" || CLI_RC=$?
  if [ "$CLI_RC" -ne 0 ]; then
    __fail "aws s3 cp - failed: $(py_get head-file "$CLI_ERR_FILE" 240)"
  fi
  raw_object GET "$b" "api/stdin.txt" ""
  expect_status 200 "GET stdin-uploaded object"
  assert_eq "stdin payload body" "$(cat "$BODY")" "stdin payload roundtrip"
  assert_header "etag" "\"$(py_get md5-hex "stdin payload body")\"" "stdin upload ETag"
}
