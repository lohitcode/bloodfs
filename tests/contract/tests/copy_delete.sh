#!/usr/bin/env bash
# Group: copy — CopyObject (metadata COPY/REPLACE, conditions, self-copy) and DeleteObjects.

test_copy__same_bucket_copy_default() {
  local b; b="$(new_bucket copysame)"
  raw_object PUT "$b" "orig.txt" "" --data "copy source body" \
    --header "Content-Type: text/plain" \
    --header "Cache-Control: max-age=42" \
    --header "x-amz-meta-author: Alice"
  expect_status 200 "seed source object"
  local src_etag; src_etag="$(hdr etag)"

  raw_object PUT "$b" "copied.txt" "" --header "x-amz-copy-source: $b/orig.txt"
  expect_status 200 "CopyObject same bucket"
  assert_eq "CopyObjectResult" "$(py_get xml-root "$BODY")" "CopyObjectResult root"
  assert_eq "http://s3.amazonaws.com/doc/2006-03-01/" "$(py_get xml-ns "$BODY")" "CopyObjectResult xmlns"
  assert_eq "$src_etag" "$(py_get xml-text "$BODY" ETag)" "CopyObjectResult ETag equals source ETag"
  [ -n "$(py_get xml-text "$BODY" LastModified)" ] || __fail "CopyObjectResult LastModified is empty"

  raw_object GET "$b" "copied.txt" ""
  expect_status 200 "GET copied object"
  assert_eq "copy source body" "$(cat "$BODY")" "copied body"
  assert_header "etag" "$src_etag" "copied ETag"
  assert_header "content-type" "text/plain" "copied Content-Type"
  assert_header "cache-control" "max-age=42" "copied Cache-Control"
  assert_header "x-amz-meta-author" "Alice" "copied user metadata (COPY default)"

  raw_object GET "$b" "orig.txt" ""
  expect_status 200 "source still intact"
  assert_eq "copy source body" "$(cat "$BODY")" "source body unchanged"
}

test_copy__cross_bucket_replace_metadata() {
  local b1 b2
  b1="$(new_bucket copyb1)"
  b2="$(new_bucket copyb2)"
  raw_object PUT "$b1" "src.txt" "" --data "cross bucket data" \
    --header "Content-Type: text/plain" \
    --header "Cache-Control: max-age=1" \
    --header "x-amz-meta-old: keep-or-drop"
  expect_status 200 "seed source in b1"

  # Raw CopyObject with REPLACE metadata into another bucket.
  raw_object PUT "$b2" "dst.txt" "" \
    --header "x-amz-copy-source: $b1/src.txt" \
    --header "x-amz-metadata-directive: REPLACE" \
    --header "Content-Type: text/csv" \
    --header "Cache-Control: no-cache" \
    --header "x-amz-meta-new: fresh"
  expect_status 200 "CopyObject across buckets with REPLACE"
  assert_eq "CopyObjectResult" "$(py_get xml-root "$BODY")" "copy root"

  raw_object GET "$b2" "dst.txt" ""
  expect_status 200 "GET replaced copy"
  assert_eq "cross bucket data" "$(cat "$BODY")" "copied data"
  assert_header "content-type" "text/csv" "REPLACE Content-Type"
  assert_header "cache-control" "no-cache" "REPLACE Cache-Control"
  assert_header "x-amz-meta-new" "fresh" "REPLACE new metadata"
  assert_header_absent "x-amz-meta-old" "REPLACE must drop old metadata"
  assert_header_absent "content-disposition" "REPLACE must not copy Content-Disposition"

  # CLI CopyObject default COPY across buckets preserves the source metadata.
  expect_cli_ok -- aws_s3 copy-object --bucket "$b2" --key "cli-copy.txt" --copy-source "$b1/src.txt"
  raw_object HEAD "$b2" "cli-copy.txt" ""
  expect_status 200 "HEAD CLI copy"
  assert_header "x-amz-meta-old" "keep-or-drop" "CLI COPY preserves metadata"
  assert_header "content-type" "text/plain" "CLI COPY preserves Content-Type"
  assert_header "cache-control" "max-age=1" "CLI COPY preserves Cache-Control"
}

test_copy__copy_source_if_match_412() {
  local b; b="$(new_bucket copycond)"
  raw_object PUT "$b" "src.txt" "" --data "conditional copy source"
  expect_status 200 "seed source"
  local etag; etag="$(hdr etag)"

  raw_object PUT "$b" "dst-fail.txt" "" \
    --header "x-amz-copy-source: $b/src.txt" \
    --header "x-amz-copy-source-if-match: \"00000000000000000000000000000000\""
  expect_s3_error 412 PreconditionFailed "CopyObject copy-source-if-match mismatch"
  raw_object GET "$b" "dst-fail.txt" ""
  expect_s3_error 404 NoSuchKey "failed conditional copy must not create destination"

  raw_object PUT "$b" "dst-ok.txt" "" \
    --header "x-amz-copy-source: $b/src.txt" \
    --header "x-amz-copy-source-if-match: $etag"
  expect_status 200 "CopyObject copy-source-if-match matching"
  raw_object GET "$b" "dst-ok.txt" ""
  expect_status 200 "GET dst-ok"
  assert_eq "conditional copy source" "$(cat "$BODY")" "dst-ok body"
}

test_copy__missing_dest_bucket_404() {
  local b; b="$(new_bucket copynodst)"
  raw_object PUT "$b" "src.txt" "" --data "source for missing dest bucket"
  expect_status 200 "seed source"
  local missing="no-such-bucket-$RUN_ID"
  raw_object PUT "$missing" "dst.txt" "" --header "x-amz-copy-source: $b/src.txt"
  expect_s3_error 404 NoSuchBucket "CopyObject to missing destination bucket"
}

test_copy__missing_source_404() {
  local b; b="$(new_bucket copynosrc)"
  raw_object PUT "$b" "dst.txt" "" --header "x-amz-copy-source: $b/no-such-source.txt"
  expect_s3_error 404 NoSuchKey "CopyObject from missing source key"
}

test_copy__self_copy_without_replace_400() {
  local b; b="$(new_bucket copyself)"
  raw_object PUT "$b" "self.txt" "" --data "self copy body" \
    --header "Content-Type: text/plain" --header "x-amz-meta-old: yes"
  expect_status 200 "seed self"
  local etag; etag="$(hdr etag)"

  raw_object PUT "$b" "self.txt" "" --header "x-amz-copy-source: $b/self.txt"
  expect_s3_error 400 InvalidRequest "self-copy without REPLACE"

  raw_object PUT "$b" "self.txt" "" \
    --header "x-amz-copy-source: $b/self.txt" \
    --header "x-amz-metadata-directive: REPLACE" \
    --header "Content-Type: application/json" \
    --header "x-amz-meta-new: yes"
  expect_status 200 "self-copy with REPLACE"

  raw_object GET "$b" "self.txt" ""
  expect_status 200 "GET after self-copy REPLACE"
  assert_eq "self copy body" "$(cat "$BODY")" "self-copy data unchanged"
  assert_header "etag" "$etag" "self-copy ETag unchanged"
  assert_header "content-type" "application/json" "self-copy REPLACE updates Content-Type"
  assert_header "x-amz-meta-new" "yes" "self-copy REPLACE adds metadata"
  assert_header_absent "x-amz-meta-old" "self-copy REPLACE replaces metadata"
}

test_copy__encoded_copy_source() {
  local b; b="$(new_bucket copyenc)"
  local src_key="dir/hello world-ü.txt"
  raw_object PUT "$b" "$src_key" "" --data "encoded source body" --header "Content-Type: text/plain"
  expect_status 200 "seed unicode/space source key"

  # CLI percent-encodes CopySource for us.
  expect_cli_ok -- aws_s3 copy-object --bucket "$b" --key "dir/copied copy.txt" --copy-source "$b/$src_key"
  raw_object GET "$b" "dir/copied copy.txt" ""
  expect_status 200 "GET CLI copy of encoded key"
  assert_eq "encoded source body" "$(cat "$BODY")" "CLI copy encoded source body"

  # Raw copy with a percent-encoded x-amz-copy-source header.
  local enc_src; enc_src="$(py_get quote-key "$src_key")"
  raw_object PUT "$b" "raw-copy.txt" "" --header "x-amz-copy-source: $b/$enc_src"
  expect_status 200 "raw CopyObject with percent-encoded source"
  raw_object GET "$b" "raw-copy.txt" ""
  expect_status 200 "GET raw encoded copy"
  assert_eq "encoded source body" "$(cat "$BODY")" "raw copy encoded source body"
}

_delete_objects_raw() {
  # _delete_objects_raw <bucket> <xmlfile> [raw.py options...]
  local b="$1" xmlf="$2"
  shift 2
  local crc
  crc="$(py_get checksum CRC32 "$xmlf" file)"
  raw_bucket POST "$b" "delete" --data-file "$xmlf" --header "Content-Type: application/xml" \
    --header "x-amz-checksum-crc32: $crc" --header "x-amz-sdk-checksum-algorithm: CRC32" "$@"
}

test_delete__objects_batch_xml() {
  local b; b="$(new_bucket delbatch)"
  local k
  for k in "k1.txt" "k2.txt" "k3.txt"; do
    raw_object PUT "$b" "$k" "" --data "delete:$k"
    expect_status 200 "seed $k"
  done
  local xmlf="$TEST_TMP/delete.xml"
  cat > "$xmlf" <<EOF
<Delete xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Object><Key>k1.txt</Key></Object><Object><Key>k2.txt</Key></Object><Object><Key>k3.txt</Key></Object><Object><Key>missing.txt</Key></Object><Quiet>false</Quiet></Delete>
EOF
  _delete_objects_raw "$b" "$xmlf"
  expect_status 200 "DeleteObjects batch"
  assert_eq "DeleteResult" "$(py_get xml-root "$BODY")" "DeleteResult root"
  assert_eq "http://s3.amazonaws.com/doc/2006-03-01/" "$(py_get xml-ns "$BODY")" "DeleteResult xmlns"
  assert_eq "4" "$(py_get xml-child-count "$BODY" Deleted Key)" "Deleted entries include missing key"
  assert_eq "0" "$(py_get xml-count "$BODY" Error)" "no per-key errors"
  py_get xml-child-texts "$BODY" Deleted Key > "$TEST_TMP/deleted.txt"
  printf '%s\n' "k1.txt" "k2.txt" "k3.txt" "missing.txt" > "$TEST_TMP/expected.txt"
  assert_same_file "$TEST_TMP/expected.txt" "$TEST_TMP/deleted.txt" "Deleted entries preserve request order"
  for k in "k1.txt" "k2.txt" "k3.txt"; do
    raw_object GET "$b" "$k" ""
    expect_s3_error 404 NoSuchKey "$k removed by DeleteObjects"
  done
}

test_delete__objects_quiet_true() {
  local b; b="$(new_bucket delquiet)"
  raw_object PUT "$b" "q1.txt" "" --data "q1"
  raw_object PUT "$b" "q2.txt" "" --data "q2"
  raw_object PUT "$b" "q3.txt" "" --data "q3"
  expect_status 200 "seed objects"

  local xmlf="$TEST_TMP/delete-quiet.xml"
  cat > "$xmlf" <<EOF
<Delete xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Object><Key>q1.txt</Key></Object><Object><Key>q2.txt</Key></Object><Object><Key>ghost.txt</Key></Object><Quiet>true</Quiet></Delete>
EOF
  _delete_objects_raw "$b" "$xmlf"
  expect_status 200 "DeleteObjects Quiet=true"
  assert_eq "DeleteResult" "$(py_get xml-root "$BODY")" "quiet DeleteResult root"
  assert_eq "0" "$(py_get xml-child-count "$BODY" Deleted Key)" "Quiet=true omits Deleted entries"
  assert_eq "0" "$(py_get xml-count "$BODY" Error)" "Quiet=true no errors"
  raw_object GET "$b" "q1.txt" ""
  expect_s3_error 404 NoSuchKey "q1 deleted"
  raw_object GET "$b" "q2.txt" ""
  expect_s3_error 404 NoSuchKey "q2 deleted"

  # AWS CLI delete-objects (sends its own CRC64NVME checksum) with Quiet=true.
  expect_cli_ok -- aws_s3 delete-objects --bucket "$b" --delete '{"Objects":[{"Key":"q3.txt"}],"Quiet":true}'
  # Quiet responses have no Deleted members; the CLI prints nothing or a document without Deleted.
  if [ -s "$CLI_OUT_FILE" ]; then
    assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("Deleted", [])))' "$CLI_OUT_FILE")" "CLI quiet DeleteObjects returned no Deleted entries"
  fi
  raw_object GET "$b" "q3.txt" ""
  expect_s3_error 404 NoSuchKey "q3 deleted via CLI delete-objects"
}

test_delete__objects_missing_key_reported_deleted() {
  local b; b="$(new_bucket delmissing)"
  expect_cli_ok -- aws_s3 delete-objects --bucket "$b" --delete '{"Objects":[{"Key":"never-existed.txt"}],"Quiet":false}'
  assert_eq "never-existed.txt" "$(cli_json 'Deleted[0].Key')" "missing key reported as Deleted"
  assert_eq "0" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("Errors", [])))' "$CLI_OUT_FILE")" "no Errors for missing key"
}

test_delete__objects_malformed_xml_400() {
  local b; b="$(new_bucket delbadxml)"
  local xmlf="$TEST_TMP/bad.xml"
  printf '%s' '<Delete><Object><Key>unclosed</Key>' > "$xmlf"
  _delete_objects_raw "$b" "$xmlf"
  expect_s3_error 400 MalformedXML "unclosed XML body"

  printf '%s' '<NotDelete><Object><Key>k</Key></Object></NotDelete>' > "$xmlf"
  _delete_objects_raw "$b" "$xmlf"
  expect_s3_error 400 MalformedXML "wrong root element"

  printf '%s' '<Delete xmlns="http://s3.amazonaws.com/doc/2006-03-01/"></Delete>' > "$xmlf"
  _delete_objects_raw "$b" "$xmlf"
  expect_s3_error 400 MalformedXML "empty Delete request"
}
