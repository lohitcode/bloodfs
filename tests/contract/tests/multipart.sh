#!/usr/bin/env bash
# Group: multipart — Create/UploadPart/ListParts/Complete/Abort/ListMultipartUploads + error cases.

_mp_create_raw() {
  # _mp_create_raw <bucket> <key> [raw.py options...] -> prints UploadId
  local b="$1" k="$2"
  shift 2
  raw_object POST "$b" "$k" "uploads" "$@"
  if [ "$STATUS" != "200" ]; then
    __fail "CreateMultipartUpload($k) failed: HTTP $STATUS $(py_get head-file "$BODY" 200)"
  fi
  local uid
  uid="$(py_get xml-text "$BODY" UploadId)"
  [ -n "$uid" ] || __fail "CreateMultipartUpload($k) returned empty UploadId"
  printf '%s' "$uid"
}

_mp_upload_part_raw() {
  # _mp_upload_part_raw <bucket> <key> <upload_id> <part_no> <data> [opts...] -> prints ETag
  local b="$1" k="$2" uid="$3" pn="$4" data="$5"
  shift 5
  raw_object PUT "$b" "$k" "partNumber=$pn&uploadId=$uid" --data "$data" "$@"
  if [ "$STATUS" != "200" ]; then
    __fail "UploadPart($pn) failed: HTTP $STATUS $(py_get head-file "$BODY" 200)"
  fi
  local et
  et="$(hdr etag)"
  [ -n "$et" ] || __fail "UploadPart($pn) returned no ETag"
  printf '%s' "$et"
}

_mp_complete_raw() {
  # _mp_complete_raw <bucket> <key> <upload_id> <xmlfile> [opts...]
  local b="$1" k="$2" uid="$3" xmlf="$4"
  shift 4
  raw_object POST "$b" "$k" "uploadId=$uid" --data-file "$xmlf" --header "Content-Type: application/xml" "$@"
}

_mp_write_complete_xml() {
  # _mp_write_complete_xml <outfile> "partno:etag" ...
  local out="$1"
  shift
  {
    printf '<CompleteMultipartUpload xmlns="http://s3.amazonaws.com/doc/2006-03-01/">'
    local spec pn et
    for spec in "$@"; do
      pn="${spec%%:*}"
      et="${spec#*:}"
      printf '<Part><ETag>%s</ETag><PartNumber>%s</PartNumber></Part>' "$et" "$pn"
    done
    printf '</CompleteMultipartUpload>'
  } > "$out"
}

test_multipart__upload_complete_get() {
  local b; b="$(new_bucket mpflow)"
  local part1 part2 all
  part1="$(fixture mp_part1.bin)"
  part2="$(fixture mp_part2.bin)"
  all="$TEST_TMP/all.bin"
  py_get concat-files "$all" "$part1" "$part2"
  local all_sha p1_sha p2_sha
  all_sha="$(py_get sha256-file "$all")"
  p1_sha="$(py_get sha256-file "$part1")"
  p2_sha="$(py_get sha256-file "$part2")"

  local key="mp/big.bin"
  expect_cli_ok -- aws_s3 create-multipart-upload --bucket "$b" --key "$key" \
    --checksum-algorithm CRC64NVME --content-type application/octet-stream --metadata flow=two-part
  local uid; uid="$(cli_json UploadId)"
  [ -n "$uid" ] || __fail "create-multipart-upload returned no UploadId"
  assert_eq "$b" "$(cli_json Bucket)" "create-multipart-upload Bucket"
  assert_eq "$key" "$(cli_json Key)" "create-multipart-upload Key"

  # Part 1: 5 MiB (minimum non-last part size).
  expect_cli_ok -- aws_s3 upload-part --bucket "$b" --key "$key" --upload-id "$uid" --part-number 1 --body "$part1"
  local etag1 cs1 exp_cs1 exp_cs2
  etag1="$(cli_json ETag)"
  cs1="$(cli_json ChecksumCRC64NVME)"
  exp_cs1="$(py_get checksum CRC64NVME "$part1" file)"
  assert_eq "\"$(py_get md5-hex-file "$part1")\"" "$etag1" "part 1 ETag"
  assert_eq "$exp_cs1" "$cs1" "part 1 CRC64NVME checksum"

  # Part 2: 1 MiB (final part may be < 5 MiB).
  expect_cli_ok -- aws_s3 upload-part --bucket "$b" --key "$key" --upload-id "$uid" --part-number 2 --body "$part2"
  local etag2 cs2
  etag2="$(cli_json ETag)"
  cs2="$(cli_json ChecksumCRC64NVME)"
  exp_cs2="$(py_get checksum CRC64NVME "$part2" file)"
  assert_eq "\"$(py_get md5-hex-file "$part2")\"" "$etag2" "part 2 ETag"
  assert_eq "$exp_cs2" "$cs2" "part 2 CRC64NVME checksum"

  # ListParts via AWS CLI.
  expect_cli_ok -- aws_s3 list-parts --bucket "$b" --key "$key" --upload-id "$uid"
  assert_eq "2" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["Parts"]))' "$CLI_OUT_FILE")" "list-parts count"
  assert_eq "1" "$(cli_json 'Parts[0].PartNumber')" "list-parts part 1 number"
  assert_eq "2" "$(cli_json 'Parts[1].PartNumber')" "list-parts part 2 number"
  assert_eq "5242880" "$(cli_json 'Parts[0].Size')" "list-parts part 1 size"
  assert_eq "1048576" "$(cli_json 'Parts[1].Size')" "list-parts part 2 size"
  assert_eq "$etag1" "$(cli_json 'Parts[0].ETag')" "list-parts part 1 ETag"
  assert_eq "$exp_cs1" "$(cli_json 'Parts[0].ChecksumCRC64NVME')" "list-parts part 1 checksum"
  assert_eq "STANDARD" "$(cli_json StorageClass)" "list-parts StorageClass"

  # Raw ListParts XML shape.
  raw_object GET "$b" "$key" "uploadId=$uid"
  expect_status 200 "raw ListParts"
  assert_eq "ListPartsResult" "$(py_get xml-root "$BODY")" "ListPartsResult root"
  assert_eq "http://s3.amazonaws.com/doc/2006-03-01/" "$(py_get xml-ns "$BODY")" "ListPartsResult xmlns"
  assert_eq "$uid" "$(py_get xml-text "$BODY" UploadId)" "ListParts UploadId"
  assert_eq "$key" "$(py_get xml-text "$BODY" Key)" "ListParts Key"
  assert_eq "2" "$(py_get xml-count "$BODY" Part)" "raw ListParts Part count"
  assert_eq "1" "$(py_get xml-count "$BODY" Initiator)" "ListParts Initiator"
  assert_eq "1" "$(py_get xml-count "$BODY" Owner)" "ListParts Owner"

  # CompleteMultipartUpload via CLI with a JSON parts file.
  local parts_json="$TEST_TMP/parts.json"
  python3 - "$parts_json" "$etag1" "$cs1" "$etag2" "$cs2" <<'PY'
import json, sys
out, e1, c1, e2, c2 = sys.argv[1:6]
doc = {"Parts": [
    {"ETag": e1, "ChecksumCRC64NVME": c1, "PartNumber": 1},
    {"ETag": e2, "ChecksumCRC64NVME": c2, "PartNumber": 2},
]}
with open(out, "w") as f:
    json.dump(doc, f)
PY
  expect_cli_ok -- aws_s3 complete-multipart-upload --bucket "$b" --key "$key" --upload-id "$uid" \
    --multipart-upload "file://$parts_json"
  local exp_mp_etag exp_full_cs
  exp_mp_etag="$(py_get multipart-etag "$etag1" "$etag2")"
  exp_full_cs="$(py_get checksum CRC64NVME "$all" file)"
  assert_eq "\"$exp_mp_etag\"" "$(cli_json ETag)" "complete multipart ETag"
  assert_eq "$b" "$(cli_json Bucket)" "complete Bucket"
  assert_eq "$key" "$(cli_json Key)" "complete Key"
  assert_eq "$exp_full_cs" "$(cli_json ChecksumCRC64NVME)" "complete full-object CRC64NVME"
  [ -n "$(cli_json Location)" ] || __fail "complete Location is empty"

  # Upload is gone after completion.
  raw_object GET "$b" "$key" "uploadId=$uid"
  expect_s3_error 404 NoSuchUpload "ListParts after complete"

  # Full GET with checksum validation data.
  raw_object GET "$b" "$key" "" --header "x-amz-checksum-mode: ENABLED"
  expect_status 200 "GET completed multipart object"
  assert_header "etag" "\"$exp_mp_etag\"" "GET multipart ETag"
  assert_header "content-length" "6291456" "GET multipart Content-Length"
  assert_header "content-type" "application/octet-stream" "GET multipart Content-Type"
  assert_header "x-amz-meta-flow" "two-part" "GET multipart user metadata"
  assert_header "x-amz-mp-parts-count" "2" "GET x-amz-mp-parts-count"
  assert_header "x-amz-checksum-crc64nvme" "$exp_full_cs" "GET full-object CRC64NVME"
  assert_header "x-amz-checksum-type" "FULL_OBJECT" "GET x-amz-checksum-type"
  assert_file_sha256 "$BODY" "$all_sha" "GET multipart body sha256"

  # HEAD reports size, ETag, parts count and checksum with an empty body.
  raw_object HEAD "$b" "$key" "" --header "x-amz-checksum-mode: ENABLED"
  expect_status 200 "HEAD completed multipart object"
  assert_eq "0" "$(py_get size-file "$BODY")" "HEAD body empty"
  assert_header "content-length" "6291456" "HEAD Content-Length"
  assert_header "etag" "\"$exp_mp_etag\"" "HEAD ETag"
  assert_header "x-amz-mp-parts-count" "2" "HEAD x-amz-mp-parts-count"
  assert_header "x-amz-checksum-crc64nvme" "$exp_full_cs" "HEAD CRC64NVME"
  assert_header "x-amz-checksum-type" "FULL_OBJECT" "HEAD checksum type"

  # GET ?partNumber=1 / 2 returns the individual part ranges.
  raw_object GET "$b" "$key" "partNumber=1" --header "x-amz-checksum-mode: ENABLED"
  expect_status 206 "GET partNumber=1"
  assert_header "content-range" "bytes 0-5242879/6291456" "part 1 Content-Range"
  assert_header "content-length" "5242880" "part 1 Content-Length"
  assert_header "x-amz-mp-parts-count" "2" "part 1 x-amz-mp-parts-count"
  assert_header "x-amz-checksum-crc64nvme" "$exp_cs1" "part 1 checksum header"
  assert_file_sha256 "$BODY" "$p1_sha" "part 1 body sha256"

  raw_object GET "$b" "$key" "partNumber=2" --header "x-amz-checksum-mode: ENABLED"
  expect_status 206 "GET partNumber=2"
  assert_header "content-range" "bytes 5242880-6291455/6291456" "part 2 Content-Range"
  assert_header "content-length" "1048576" "part 2 Content-Length"
  assert_header "x-amz-mp-parts-count" "2" "part 2 x-amz-mp-parts-count"
  assert_header "x-amz-checksum-crc64nvme" "$exp_cs2" "part 2 checksum header"
  assert_file_sha256 "$BODY" "$p2_sha" "part 2 body sha256"
}

test_multipart__single_small_part_ok() {
  local b; b="$(new_bucket mpsingle)"
  local uid
  uid="$(_mp_create_raw "$b" "single/small.txt" --header "Content-Type: text/plain" --header "x-amz-meta-note: single")"
  local data="small single-part multipart body"
  local etag; etag="$(_mp_upload_part_raw "$b" "single/small.txt" "$uid" 1 "$data" --header "Content-Type: text/plain")"
  assert_eq "\"$(py_get md5-hex "$data")\"" "$etag" "single part ETag"

  local xmlf="$TEST_TMP/complete.xml"
  _mp_write_complete_xml "$xmlf" "1:$etag"
  _mp_complete_raw "$b" "single/small.txt" "$uid" "$xmlf"
  expect_status 200 "CompleteMultipartUpload single small part"
  assert_eq "CompleteMultipartUploadResult" "$(py_get xml-root "$BODY")" "complete root"
  assert_eq "http://s3.amazonaws.com/doc/2006-03-01/" "$(py_get xml-ns "$BODY")" "complete xmlns"
  local exp_etag; exp_etag="$(py_get multipart-etag "$etag")"
  assert_eq "\"$exp_etag\"" "$(py_get xml-text "$BODY" ETag)" "complete XML ETag"
  assert_eq "$b" "$(py_get xml-text "$BODY" Bucket)" "complete XML Bucket"
  assert_eq "single/small.txt" "$(py_get xml-text "$BODY" Key)" "complete XML Key"
  assert_contains "$(py_get xml-text "$BODY" Location)" "$b" "complete Location mentions bucket"

  raw_object GET "$b" "single/small.txt" ""
  expect_status 200 "GET single-part multipart object"
  assert_eq "$data" "$(cat "$BODY")" "object body"
  assert_header "etag" "\"$exp_etag\"" "object ETag"
  assert_header "content-type" "text/plain" "content-type carried from CreateMultipartUpload"
  assert_header "x-amz-meta-note" "single" "metadata carried from CreateMultipartUpload"
  assert_header "x-amz-mp-parts-count" "1" "x-amz-mp-parts-count for single-part MPU"
}

test_multipart__abort_flow() {
  local b; b="$(new_bucket mpabort)"
  local uid; uid="$(_mp_create_raw "$b" "aborted.bin")"
  local etag; etag="$(_mp_upload_part_raw "$b" "aborted.bin" "$uid" 1 "part-to-abort")"
  assert_eq "\"$(py_get md5-hex "part-to-abort")\"" "$etag" "uploaded part ETag"

  raw_object DELETE "$b" "aborted.bin" "uploadId=$uid"
  expect_status 204 "AbortMultipartUpload"
  assert_eq "0" "$(py_get size-file "$BODY")" "Abort 204 body empty"

  raw_object PUT "$b" "aborted.bin" "partNumber=1&uploadId=$uid" --data "late part"
  expect_s3_error 404 NoSuchUpload "UploadPart to aborted upload"
  raw_object GET "$b" "aborted.bin" "uploadId=$uid"
  expect_s3_error 404 NoSuchUpload "ListParts on aborted upload"
  local xmlf="$TEST_TMP/abort-complete.xml"
  _mp_write_complete_xml "$xmlf" "1:$etag"
  _mp_complete_raw "$b" "aborted.bin" "$uid" "$xmlf"
  expect_s3_error 404 NoSuchUpload "Complete on aborted upload"
  raw_object DELETE "$b" "aborted.bin" "uploadId=$uid"
  expect_s3_error 404 NoSuchUpload "Abort on already aborted upload"

  raw_bucket GET "$b" "uploads"
  expect_status 200 "ListMultipartUploads after abort"
  assert_eq "0" "$(py_get xml-count "$BODY" Upload)" "aborted upload not listed"
  raw_object GET "$b" "aborted.bin" ""
  expect_s3_error 404 NoSuchKey "aborted upload created no object"

  raw_bucket DELETE "$b" ""
  expect_status 204 "bucket deletable after aborting in-progress upload"
}

test_multipart__list_uploads() {
  local b; b="$(new_bucket mplist)"
  local uid1 uid2
  uid1="$(_mp_create_raw "$b" "mp/u1.bin")"
  uid2="$(_mp_create_raw "$b" "mp/u2.bin")"
  assert_ne "$uid1" "$uid2" "upload ids unique"

  raw_bucket GET "$b" "uploads"
  expect_status 200 "ListMultipartUploads"
  assert_eq "ListMultipartUploadsResult" "$(py_get xml-root "$BODY")" "ListMultipartUploadsResult root"
  assert_eq "http://s3.amazonaws.com/doc/2006-03-01/" "$(py_get xml-ns "$BODY")" "ListMultipartUploads xmlns"
  assert_eq "$b" "$(py_get xml-text "$BODY" Bucket)" "ListMultipartUploads Bucket"
  assert_eq "false" "$(py_get xml-text "$BODY" IsTruncated)" "ListMultipartUploads IsTruncated"
  assert_eq "2" "$(py_get xml-count "$BODY" Upload)" "Upload count"
  py_get xml-child-texts "$BODY" Upload Key > "$TEST_TMP/upload_keys.txt"
  printf '%s\n' "mp/u1.bin" "mp/u2.bin" > "$TEST_TMP/upload_keys.expect"
  assert_same_file "$TEST_TMP/upload_keys.expect" "$TEST_TMP/upload_keys.txt" "ListMultipartUploads keys sorted"
  assert_eq "2" "$(py_get xml-child-count "$BODY" Upload UploadId)" "Upload UploadId present"
  assert_eq "2" "$(py_get xml-child-count "$BODY" Upload Initiated)" "Upload Initiated present"
  local initiated; initiated="$(py_get xml-child-texts "$BODY" Upload Initiated | head -n 1)"
  assert_match '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z$' "$initiated" "Upload Initiated format"
  assert_eq "2" "$(py_get xml-child-count "$BODY" Upload StorageClass)" "Upload StorageClass present"
  assert_eq "STANDARD" "$(py_get xml-child-texts "$BODY" Upload StorageClass | head -n 1)" "Upload StorageClass STANDARD"
  assert_eq "4" "$(py_get xml-count "$BODY" ID)" "Upload Owner/Initiator ID present"
  assert_eq "4" "$(py_get xml-count "$BODY" DisplayName)" "Upload Owner/Initiator DisplayName present"

  # Prefix filter.
  raw_bucket GET "$b" "uploads&prefix=mp/u1"
  expect_status 200 "ListMultipartUploads prefix"
  assert_eq "1" "$(py_get xml-count "$BODY" Upload)" "prefix filter count"
  assert_eq "mp/u1.bin" "$(py_get xml-child-texts "$BODY" Upload Key)" "prefix filter key"
  assert_eq "$uid1" "$(py_get xml-child-texts "$BODY" Upload UploadId)" "prefix filter upload id"

  # Pagination with max-uploads=1 using NextKeyMarker / NextUploadIdMarker.
  raw_bucket GET "$b" "uploads&max-uploads=1"
  expect_status 200 "ListMultipartUploads page 1"
  assert_eq "1" "$(py_get xml-text "$BODY" MaxUploads)" "MaxUploads 1"
  assert_eq "true" "$(py_get xml-text "$BODY" IsTruncated)" "page 1 truncated"
  assert_eq "1" "$(py_get xml-count "$BODY" Upload)" "page 1 upload count"
  local page1_id page1_key next_key next_uid
  page1_id="$(py_get xml-child-texts "$BODY" Upload UploadId)"
  page1_key="$(py_get xml-text "$BODY" NextKeyMarker)"
  next_uid="$(py_get xml-text "$BODY" NextUploadIdMarker)"
  [ -n "$page1_key" ] || __fail "NextKeyMarker missing on truncated ListMultipartUploads"
  [ -n "$next_uid" ] || __fail "NextUploadIdMarker missing on truncated ListMultipartUploads"
  local qk qu
  qk="$(py_get quote "$page1_key" "")"
  qu="$(py_get quote "$next_uid" "")"
  raw_bucket GET "$b" "uploads&max-uploads=1&key-marker=$qk&upload-id-marker=$qu"
  expect_status 200 "ListMultipartUploads page 2"
  assert_eq "false" "$(py_get xml-text "$BODY" IsTruncated)" "page 2 not truncated"
  assert_eq "1" "$(py_get xml-count "$BODY" Upload)" "page 2 upload count"
  local page2_id
  page2_id="$(py_get xml-child-texts "$BODY" Upload UploadId)"
  assert_ne "$page1_id" "$page2_id" "pages return different uploads"
  printf '%s\n%s\n' "$page1_id" "$page2_id" | LC_ALL=C sort > "$TEST_TMP/ids.sorted"
  printf '%s\n%s\n' "$uid1" "$uid2" | LC_ALL=C sort > "$TEST_TMP/ids.expect"
  assert_same_file "$TEST_TMP/ids.expect" "$TEST_TMP/ids.sorted" "pagination covers both uploads"

  # AWS CLI view.
  expect_cli_ok -- aws_s3 list-multipart-uploads --bucket "$b" --no-paginate
  assert_eq "2" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("Uploads", [])))' "$CLI_OUT_FILE")" "CLI Uploads count"
  expect_cli_ok -- aws_s3 list-multipart-uploads --bucket "$b" --prefix "mp/u2" --no-paginate
  assert_eq "$uid2" "$(cli_json 'Uploads[0].UploadId')" "CLI prefix filter"

  raw_object DELETE "$b" "mp/u1.bin" "uploadId=$uid1"
  expect_status 204 "abort u1"
  raw_object DELETE "$b" "mp/u2.bin" "uploadId=$uid2"
  expect_status 204 "abort u2"
}

test_multipart__error_invalid_part_order() {
  local b; b="$(new_bucket mpsorder)"
  local uid; uid="$(_mp_create_raw "$b" "order.bin")"
  local d1 d2 et1 et2
  d1="$(py_get repeat a 1024)"
  d2="$(py_get repeat b 1024)"
  et1="$(_mp_upload_part_raw "$b" "order.bin" "$uid" 1 "$d1")"
  et2="$(_mp_upload_part_raw "$b" "order.bin" "$uid" 2 "$d2")"
  local xmlf="$TEST_TMP/order.xml"
  _mp_write_complete_xml "$xmlf" "2:$et2" "1:$et1"
  _mp_complete_raw "$b" "order.bin" "$uid" "$xmlf"
  expect_s3_error 400 InvalidPartOrder "Complete with descending part numbers"
  raw_object DELETE "$b" "order.bin" "uploadId=$uid"
  expect_status 204 "abort after InvalidPartOrder"
}

test_multipart__error_invalid_part_etag() {
  local b; b="$(new_bucket mpsetag)"
  local uid; uid="$(_mp_create_raw "$b" "etag.bin")"
  local d1 et1
  d1="$(py_get repeat z 1024)"
  et1="$(_mp_upload_part_raw "$b" "etag.bin" "$uid" 1 "$d1")"
  local xmlf="$TEST_TMP/badetag.xml"
  _mp_write_complete_xml "$xmlf" '1:"00000000000000000000000000000000"'
  _mp_complete_raw "$b" "etag.bin" "$uid" "$xmlf"
  expect_s3_error 400 InvalidPart "Complete with wrong ETag"

  _mp_write_complete_xml "$xmlf" "7:$et1"
  _mp_complete_raw "$b" "etag.bin" "$uid" "$xmlf"
  expect_s3_error 400 InvalidPart "Complete with unuploaded part number"

  raw_object GET "$b" "etag.bin" ""
  expect_s3_error 404 NoSuchKey "failed complete created no object"
  raw_object DELETE "$b" "etag.bin" "uploadId=$uid"
  expect_status 204 "abort after InvalidPart"
}

test_multipart__error_entity_too_small() {
  local b; b="$(new_bucket mpssmall)"
  local uid; uid="$(_mp_create_raw "$b" "small.bin")"
  local d1 d2 et1 et2
  d1="$(py_get repeat c 1024)"
  d2="$(py_get repeat d 1024)"
  et1="$(_mp_upload_part_raw "$b" "small.bin" "$uid" 1 "$d1")"
  et2="$(_mp_upload_part_raw "$b" "small.bin" "$uid" 2 "$d2")"
  local xmlf="$TEST_TMP/small.xml"
  _mp_write_complete_xml "$xmlf" "1:$et1" "2:$et2"
  _mp_complete_raw "$b" "small.bin" "$uid" "$xmlf"
  expect_s3_error 400 EntityTooSmall "non-final part smaller than 5 MiB"
  raw_object GET "$b" "small.bin" ""
  expect_s3_error 404 NoSuchKey "EntityTooSmall complete created no object"
  raw_object DELETE "$b" "small.bin" "uploadId=$uid"
  expect_status 204 "abort after EntityTooSmall"
}

test_multipart__error_no_such_upload() {
  local b; b="$(new_bucket mpsnosuch)"
  local bogus="deadbeefdeadbeefdeadbeefdeadbeef"
  raw_object PUT "$b" "orphan.bin" "partNumber=1&uploadId=$bogus" --data "x"
  expect_s3_error 404 NoSuchUpload "UploadPart with unknown uploadId"
  raw_object GET "$b" "orphan.bin" "uploadId=$bogus"
  expect_s3_error 404 NoSuchUpload "ListParts with unknown uploadId"
  local xmlf="$TEST_TMP/nosuch.xml"
  _mp_write_complete_xml "$xmlf" '1:"00000000000000000000000000000000"'
  _mp_complete_raw "$b" "orphan.bin" "$bogus" "$xmlf"
  expect_s3_error 404 NoSuchUpload "Complete with unknown uploadId"
  raw_object DELETE "$b" "orphan.bin" "uploadId=$bogus"
  expect_s3_error 404 NoSuchUpload "Abort with unknown uploadId"
}

test_multipart__complete_empty_400() {
  local b; b="$(new_bucket mpsempty)"
  local uid; uid="$(_mp_create_raw "$b" "empty-complete.bin")"
  local xmlf="$TEST_TMP/empty.xml"
  printf '%s' '<CompleteMultipartUpload xmlns="http://s3.amazonaws.com/doc/2006-03-01/"></CompleteMultipartUpload>' > "$xmlf"
  _mp_complete_raw "$b" "empty-complete.bin" "$uid" "$xmlf"
  expect_s3_error 400 MalformedXML "Complete without parts"
  raw_object DELETE "$b" "empty-complete.bin" "uploadId=$uid"
  expect_status 204 "abort after empty complete"
}
