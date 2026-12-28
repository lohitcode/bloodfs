#!/usr/bin/env bash
# Group: persistence — disk data-dir format.json, restart survival, memory mode leaves no data dir.
# These tests are orchestrated by run.sh (they need a server start/stop/restart with a real data dir).
# Environment provided by run.sh: PERSIST_DATA_DIR, PERSIST_STATE, MEMORY_HOME.

test_persistence__format_json_and_seed() {
  local ff="$PERSIST_DATA_DIR/format.json"
  [ -f "$ff" ] || __fail "format.json missing in data dir $PERSIST_DATA_DIR"
  python3 - "$ff" <<'PY' || __fail "format.json invalid: $(py_get head-file "$ff" 300)"
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("format_version") == 1, "format_version != 1: %r" % (d,)
assert d.get("product") == "bloodfs", "product != bloodfs: %r" % (d,)
assert d.get("created_with"), "created_with empty: %r" % (d,)
PY

  local b; b="$(new_bucket persist)"
  local text="persisted across restart"
  raw_object PUT "$b" "docs/readme.txt" "" --data "$text" \
    --header "Content-Type: text/plain; charset=utf-8" \
    --header "Cache-Control: max-age=99" \
    --header "x-amz-meta-persist: yes"
  expect_status 200 "seed text object"
  local text_etag
  text_etag="$(hdr etag | tr -d '"')"

  local bin="$TEST_TMP/blob.bin"
  py_get rand-bytes 65536 "$bin"
  local bin_sha; bin_sha="$(py_get sha256-file "$bin")"
  expect_cli_ok -- aws_s3 put-object --bucket "$b" --key "bin/blob.bin" --body "$bin" --checksum-algorithm SHA256
  local bin_etag bin_cs
  bin_etag="$(cli_json ETag | tr -d '"')"
  bin_cs="$(cli_json ChecksumSHA256)"

  local json="$TEST_TMP/cors.json"
  cat > "$json" <<'EOF'
{"CORSRules":[{"AllowedOrigins":["*"],"AllowedMethods":["GET","PUT","HEAD"],"AllowedHeaders":["*"],"ExposeHeaders":["ETag"],"MaxAgeSeconds":3000}]}
EOF
  expect_cli_ok -- aws_s3 put-bucket-cors --bucket "$b" --cors-configuration "file://$json"

  # Save expectations outside the data dir for the post-restart test.
  {
    printf 'P_BUCKET=%s\n' "$b"
    printf 'P_TEXT_ETAG=%s\n' "$text_etag"
    printf 'P_BIN_ETAG=%s\n' "$bin_etag"
    printf 'P_BIN_CS=%s\n' "$bin_cs"
    printf 'P_BIN_SHA=%s\n' "$bin_sha"
  } > "$PERSIST_STATE"

  # Payload blobs must exist on disk under the data dir.
  [ -d "$PERSIST_DATA_DIR/objects" ] || __fail "payload objects directory missing under data dir"
}

test_persistence__after_restart() {
  [ -f "$PERSIST_STATE" ] || __fail "persistence state file missing (seed phase failed?)"
  # shellcheck disable=SC1090
  . "$PERSIST_STATE"

  # Bucket survived.
  raw_bucket HEAD "$P_BUCKET" ""
  expect_status 200 "bucket survives restart"
  raw_req --method GET --path "/"
  expect_status 200 "ListBuckets after restart"
  assert_contains "$(cat "$BODY")" "<Name>$P_BUCKET</Name>" "restarted server lists persisted bucket"

  # Text object + system/user metadata survived.
  raw_object GET "$P_BUCKET" "docs/readme.txt" ""
  expect_status 200 "GET persisted text object"
  assert_eq "persisted across restart" "$(cat "$BODY")" "persisted text body"
  assert_header "etag" "\"$P_TEXT_ETAG\"" "persisted text ETag"
  assert_header "content-type" "text/plain; charset=utf-8" "persisted Content-Type"
  assert_header "cache-control" "max-age=99" "persisted Cache-Control"
  assert_header "x-amz-meta-persist" "yes" "persisted user metadata"

  # Binary object + checksum survived.
  raw_object HEAD "$P_BUCKET" "bin/blob.bin" "" --header "x-amz-checksum-mode: ENABLED"
  expect_status 200 "HEAD persisted binary object"
  assert_header "content-length" "65536" "persisted binary size"
  assert_header "etag" "\"$P_BIN_ETAG\"" "persisted binary ETag"
  assert_header "x-amz-checksum-sha256" "$P_BIN_CS" "persisted SHA256 checksum"
  raw_object GET "$P_BUCKET" "bin/blob.bin" ""
  expect_status 200 "GET persisted binary object"
  assert_file_sha256 "$BODY" "$P_BIN_SHA" "persisted binary content sha256"

  # Listing survived.
  raw_bucket GET "$P_BUCKET" "list-type=2"
  expect_status 200 "ListObjectsV2 after restart"
  assert_eq "2" "$(py_get xml-text "$BODY" KeyCount)" "persisted KeyCount"
  py_get xml-child-texts "$BODY" Contents Key > "$TEST_TMP/keys.txt"
  printf '%s\n' "bin/blob.bin" "docs/readme.txt" > "$TEST_TMP/keys.expect"
  assert_same_file "$TEST_TMP/keys.expect" "$TEST_TMP/keys.txt" "persisted listing keys"

  # Bucket CORS configuration survived.
  raw_bucket GET "$P_BUCKET" "cors"
  expect_status 200 "GetBucketCors after restart"
  assert_eq "CORSConfiguration" "$(py_get xml-root "$BODY")" "persisted CORS root"
  assert_eq "*" "$(py_get xml-child-texts "$BODY" CORSRule AllowedOrigin)" "persisted CORS origin"
  assert_eq "3000" "$(py_get xml-child-texts "$BODY" CORSRule MaxAgeSeconds)" "persisted CORS MaxAgeSeconds"
}

test_persistence__memory_leaves_no_data_dir() {
  # The memory-mode server is spawned with HOME=$MEMORY_HOME; default data dir must never appear.
  if [ -e "$MEMORY_HOME/.local/share/bloodfs" ]; then
    __fail "memory-mode server created default data dir $MEMORY_HOME/.local/share/bloodfs"
  fi
}
