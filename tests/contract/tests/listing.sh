#!/usr/bin/env bash
# Group: listing — ListObjectsV2 and ListObjects (v1): prefix, delimiter, pagination,
# start-after, max-keys=0, fetch-owner, encoding-type=url.

_listing_seed() {
  local b="$1" k
  for k in "alpha.txt" "beta.txt" "gamma.txt" \
           "dir1/a.txt" "dir1/b.txt" "dir1/c.txt" "dir1/sub/deep.txt" \
           "dir2/x.txt" "dir2/y.txt" "dir3/z.txt"; do
    raw_object PUT "$b" "$k" "" --data "body:$k" --header "Content-Type: text/plain"
    expect_status 200 "seed $k"
  done
}

_listing_expected_sorted() {
  # Print the 10 seeded keys, byte-sorted.
  printf '%s\n' "alpha.txt" "beta.txt" "gamma.txt" \
    "dir1/a.txt" "dir1/b.txt" "dir1/c.txt" "dir1/sub/deep.txt" \
    "dir2/x.txt" "dir2/y.txt" "dir3/z.txt" | LC_ALL=C sort
}

test_listing__v2_basic_shape() {
  local b; b="$(new_bucket listbasic)"
  _listing_seed "$b"

  raw_bucket GET "$b" "list-type=2"
  expect_status 200 "ListObjectsV2"
  assert_eq "ListBucketResult" "$(py_get xml-root "$BODY")" "root"
  assert_eq "http://s3.amazonaws.com/doc/2006-03-01/" "$(py_get xml-ns "$BODY")" "xmlns"
  assert_eq "$b" "$(py_get xml-text "$BODY" Name)" "Name"
  assert_eq "" "$(py_get xml-text "$BODY" Prefix)" "Prefix default empty"
  assert_eq "10" "$(py_get xml-text "$BODY" KeyCount)" "KeyCount"
  assert_eq "1000" "$(py_get xml-text "$BODY" MaxKeys)" "MaxKeys default"
  assert_eq "false" "$(py_get xml-text "$BODY" IsTruncated)" "IsTruncated"
  assert_eq "0" "$(py_get xml-count "$BODY" NextContinuationToken)" "no NextContinuationToken when not truncated"
  assert_eq "10" "$(py_get xml-child-count "$BODY" Contents Key)" "Contents count"
  assert_eq "0" "$(py_get xml-child-count "$BODY" Contents Owner)" "Owner omitted by default in V2"

  py_get xml-child-texts "$BODY" Contents Key > "$TEST_TMP/keys.txt"
  _listing_expected_sorted > "$TEST_TMP/expected.txt"
  assert_same_file "$TEST_TMP/expected.txt" "$TEST_TMP/keys.txt" "V2 keys sorted lexicographically"

  # Per-object fields present.
  assert_eq "10" "$(py_get xml-child-count "$BODY" Contents ETag)" "Contents ETag"
  assert_eq "10" "$(py_get xml-child-count "$BODY" Contents Size)" "Contents Size"
  assert_eq "10" "$(py_get xml-child-count "$BODY" Contents LastModified)" "Contents LastModified"
  assert_eq "10" "$(py_get xml-child-count "$BODY" Contents StorageClass)" "Contents StorageClass"
  local etag1
  etag1="$(py_get xml-child-texts "$BODY" Contents ETag | head -n 1)"
  assert_eq "\"$(py_get md5-hex "body:alpha.txt")\"" "$etag1" "Contents ETag is quoted md5"
  local size1
  size1="$(py_get xml-child-texts "$BODY" Contents Size | head -n 1)"
  assert_eq "14" "$size1" "Contents Size for body:alpha.txt"

  expect_cli_ok -- aws_s3 list-objects-v2 --bucket "$b" --no-paginate
  assert_eq "10" "$(cli_json KeyCount)" "CLI KeyCount"
  assert_eq "10" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["Contents"]))' "$CLI_OUT_FILE")" "CLI Contents length"
}

test_listing__v2_prefix() {
  local b; b="$(new_bucket listprefix)"
  _listing_seed "$b"

  raw_bucket GET "$b" "list-type=2&prefix=dir1/"
  expect_status 200 "ListObjectsV2 prefix"
  assert_eq "dir1/" "$(py_get xml-text "$BODY" Prefix)" "Prefix echoed"
  assert_eq "4" "$(py_get xml-text "$BODY" KeyCount)" "KeyCount for dir1/"
  assert_eq "4" "$(py_get xml-child-count "$BODY" Contents Key)" "Contents for dir1/"
  py_get xml-child-texts "$BODY" Contents Key > "$TEST_TMP/keys.txt"
  printf '%s\n' "dir1/a.txt" "dir1/b.txt" "dir1/c.txt" "dir1/sub/deep.txt" > "$TEST_TMP/expected.txt"
  assert_same_file "$TEST_TMP/expected.txt" "$TEST_TMP/keys.txt" "prefix keys"

  expect_cli_ok -- aws_s3 list-objects-v2 --bucket "$b" --prefix "dir2/" --no-paginate
  assert_eq "2" "$(cli_json KeyCount)" "CLI prefix KeyCount"
  assert_eq "dir2/x.txt" "$(cli_json 'Contents[0].Key')" "CLI prefix first key"
}

test_listing__v2_delimiter() {
  local b; b="$(new_bucket listdelim)"
  _listing_seed "$b"

  raw_bucket GET "$b" "list-type=2&delimiter=/"
  expect_status 200 "ListObjectsV2 delimiter"
  assert_eq "/" "$(py_get xml-text "$BODY" Delimiter)" "Delimiter echoed"
  assert_eq "6" "$(py_get xml-text "$BODY" KeyCount)" "KeyCount = Contents + CommonPrefixes"
  assert_eq "3" "$(py_get xml-child-count "$BODY" Contents Key)" "root keys under delimiter"
  assert_eq "3" "$(py_get xml-child-count "$BODY" CommonPrefixes Prefix)" "CommonPrefixes count"
  py_get xml-child-texts "$BODY" Contents Key > "$TEST_TMP/keys.txt"
  printf '%s\n' "alpha.txt" "beta.txt" "gamma.txt" > "$TEST_TMP/keys.expect"
  assert_same_file "$TEST_TMP/keys.expect" "$TEST_TMP/keys.txt" "Contents under delimiter"
  py_get xml-child-texts "$BODY" CommonPrefixes Prefix > "$TEST_TMP/cps.txt"
  printf '%s\n' "dir1/" "dir2/" "dir3/" > "$TEST_TMP/cps.expect"
  assert_same_file "$TEST_TMP/cps.expect" "$TEST_TMP/cps.txt" "CommonPrefixes deduped and ordered"
  # A rolled-up prefix never also appears in Contents.
  assert_not_contains "$(cat "$TEST_TMP/keys.txt")" "dir1/" "prefix rolled up, not in Contents"

  raw_bucket GET "$b" "list-type=2&prefix=dir1/&delimiter=/"
  expect_status 200 "ListObjectsV2 prefix+delimiter"
  assert_eq "4" "$(py_get xml-text "$BODY" KeyCount)" "KeyCount dir1/ delimiter"
  py_get xml-child-texts "$BODY" Contents Key > "$TEST_TMP/keys2.txt"
  printf '%s\n' "dir1/a.txt" "dir1/b.txt" "dir1/c.txt" > "$TEST_TMP/keys2.expect"
  assert_same_file "$TEST_TMP/keys2.expect" "$TEST_TMP/keys2.txt" "Contents dir1/ delimiter"
  py_get xml-child-texts "$BODY" CommonPrefixes Prefix > "$TEST_TMP/cps2.txt"
  printf '%s\n' "dir1/sub/" > "$TEST_TMP/cps2.expect"
  assert_same_file "$TEST_TMP/cps2.expect" "$TEST_TMP/cps2.txt" "CommonPrefix dir1/sub/"
}

test_listing__v2_pagination() {
  local b; b="$(new_bucket listpage)"
  _listing_seed "$b"
  local token="" page=0 collected="$TEST_TMP/collected.txt"
  : > "$collected"
  while :; do
    page=$((page + 1))
    [ "$page" -le 10 ] || __fail "pagination did not terminate"
    if [ -z "$token" ]; then
      raw_bucket GET "$b" "list-type=2&max-keys=3"
    else
      local token_q; token_q="$(py_get quote "$token" "")"
      raw_bucket GET "$b" "list-type=2&max-keys=3&continuation-token=$token_q"
    fi
    expect_status 200 "pagination page $page"
    assert_eq "3" "$(py_get xml-text "$BODY" MaxKeys)" "page $page MaxKeys"
    local kc nc
    kc="$(py_get xml-text "$BODY" KeyCount)"
    nc="$(py_get xml-child-count "$BODY" Contents Key)"
    assert_eq "$nc" "$kc" "page $page KeyCount equals Contents count"
    py_get xml-child-texts "$BODY" Contents Key >> "$collected"
    local trunc; trunc="$(py_get xml-text "$BODY" IsTruncated)"
    if [ "$trunc" = "true" ]; then
      assert_eq "1" "$(py_get xml-count "$BODY" NextContinuationToken)" "page $page NextContinuationToken count"
      token="$(py_get xml-text "$BODY" NextContinuationToken)"
      [ -n "$token" ] || __fail "page $page: truncated page has empty NextContinuationToken"
      if [ "$page" -gt 1 ]; then
        assert_eq "1" "$(py_get xml-count "$BODY" ContinuationToken)" "page $page echoes ContinuationToken"
      fi
    else
      assert_eq "false" "$trunc" "last page IsTruncated"
      assert_eq "0" "$(py_get xml-count "$BODY" NextContinuationToken)" "last page must not have NextContinuationToken"
      break
    fi
  done
  assert_eq "4" "$page" "10 keys with max-keys 3 must take 4 pages"
  assert_eq "10" "$(wc -l < "$collected" | tr -d ' ')" "total keys across pages"
  assert_eq "10" "$(LC_ALL=C sort -u "$collected" | wc -l | tr -d ' ')" "no duplicate keys across pages"
  LC_ALL=C sort "$collected" > "$TEST_TMP/collected.sorted"
  _listing_expected_sorted > "$TEST_TMP/expected.txt"
  assert_same_file "$TEST_TMP/expected.txt" "$TEST_TMP/collected.sorted" "no missed keys across pages"
}

test_listing__v2_start_after() {
  local b; b="$(new_bucket liststart)"
  _listing_seed "$b"
  local sa_q; sa_q="$(py_get quote "dir1/b.txt" "")"
  raw_bucket GET "$b" "list-type=2&start-after=$sa_q"
  expect_status 200 "ListObjectsV2 start-after"
  assert_eq "dir1/b.txt" "$(py_get xml-text "$BODY" StartAfter)" "StartAfter echoed"
  assert_eq "6" "$(py_get xml-child-count "$BODY" Contents Key)" "keys strictly after start-after"
  py_get xml-child-texts "$BODY" Contents Key > "$TEST_TMP/keys.txt"
  printf '%s\n' "dir1/c.txt" "dir1/sub/deep.txt" "dir2/x.txt" "dir2/y.txt" "dir3/z.txt" "gamma.txt" > "$TEST_TMP/expected.txt"
  assert_same_file "$TEST_TMP/expected.txt" "$TEST_TMP/keys.txt" "start-after results"
  local first; first="$(py_get xml-child-texts "$BODY" Contents Key | head -n 1)"
  assert_eq "dir1/c.txt" "$first" "start-after is exclusive"
}

test_listing__v2_max_keys_zero() {
  local b; b="$(new_bucket listzero)"
  _listing_seed "$b"
  raw_bucket GET "$b" "list-type=2&max-keys=0"
  expect_status 200 "ListObjectsV2 max-keys=0"
  assert_eq "0" "$(py_get xml-text "$BODY" KeyCount)" "KeyCount 0"
  assert_eq "0" "$(py_get xml-text "$BODY" MaxKeys)" "MaxKeys 0"
  assert_eq "0" "$(py_get xml-child-count "$BODY" Contents Key)" "no Contents"
  assert_eq "0" "$(py_get xml-child-count "$BODY" CommonPrefixes Prefix)" "no CommonPrefixes"
  assert_eq "false" "$(py_get xml-text "$BODY" IsTruncated)" "IsTruncated false"
  assert_eq "0" "$(py_get xml-count "$BODY" NextContinuationToken)" "no NextContinuationToken"
}

test_listing__v2_fetch_owner() {
  local b; b="$(new_bucket listowner)"
  _listing_seed "$b"
  raw_bucket GET "$b" "list-type=2&fetch-owner=true&prefix=dir2/"
  expect_status 200 "ListObjectsV2 fetch-owner"
  assert_eq "2" "$(py_get xml-child-count "$BODY" Contents Owner)" "Owner present per Contents"
  assert_eq "2" "$(py_get xml-count "$BODY" ID)" "Owner ID present"
  assert_eq "2" "$(py_get xml-count "$BODY" DisplayName)" "Owner DisplayName present"
  local owner_id
  owner_id="$(py_get xml-text "$BODY" ID)"
  [ -n "$owner_id" ] || __fail "Owner/ID is empty"

  raw_bucket GET "$b" "list-type=2&prefix=dir2/"
  expect_status 200 "ListObjectsV2 without fetch-owner"
  assert_eq "0" "$(py_get xml-child-count "$BODY" Contents Owner)" "Owner omitted when fetch-owner absent"
}

test_listing__v2_encoding_url() {
  local b; b="$(new_bucket listenc)"
  local k
  for k in "sp ace.txt" "uni-ü.txt" "plus+key.txt" "dir with space/inner.txt"; do
    raw_object PUT "$b" "$k" "" --data "enc:$k"
    expect_status 200 "seed $k"
  done

  raw_bucket GET "$b" "list-type=2&encoding-type=url"
  expect_status 200 "ListObjectsV2 encoding-type=url"
  assert_eq "url" "$(py_get xml-text "$BODY" EncodingType)" "EncodingType echoed"
  local raw; raw="$(cat "$BODY")"
  assert_contains "$raw" "sp%20ace.txt" "space encoded as %20"
  assert_contains "$raw" "plus%2Bkey.txt" "plus encoded as %2B"
  assert_not_contains "$raw" "sp ace.txt" "raw XML must not contain literal space key"
  py_get xml-child-texts "$BODY" Contents Key > "$TEST_TMP/encoded_keys.txt"
  : > "$TEST_TMP/decoded_keys.txt"
  while IFS= read -r ek; do
    py_get unquote "$ek" >> "$TEST_TMP/decoded_keys.txt"
  done < "$TEST_TMP/encoded_keys.txt"
  LC_ALL=C sort "$TEST_TMP/decoded_keys.txt" > "$TEST_TMP/decoded.sorted"
  printf '%s\n' "dir with space/inner.txt" "plus+key.txt" "sp ace.txt" "uni-ü.txt" | LC_ALL=C sort > "$TEST_TMP/expected.txt"
  assert_same_file "$TEST_TMP/expected.txt" "$TEST_TMP/decoded.sorted" "decoded keys match originals"

  # Prefix and CommonPrefixes are URL-encoded too. prefix="dir with space" + delimiter "/"
  # rolls both keys under "dir with space/" into one CommonPrefix.
  raw_bucket GET "$b" "list-type=2&encoding-type=url&prefix=dir%20with%20space&delimiter=/"
  expect_status 200 "ListObjectsV2 encoded prefix+delimiter"
  assert_eq "dir with space" "$(py_get unquote "$(py_get xml-text "$BODY" Prefix)")" "Prefix decodes to original"
  local cp_enc cp_dec
  cp_enc="$(py_get xml-child-texts "$BODY" CommonPrefixes Prefix | head -n 1)"
  assert_contains "$cp_enc" "%20" "CommonPrefix is URL-encoded"
  cp_dec="$(py_get unquote "$cp_enc")"
  assert_eq "dir with space/" "$cp_dec" "CommonPrefix decodes to original"

  # The AWS CLI adds encoding-type=url and decodes client-side; keys must round-trip exactly.
  expect_cli_ok -- aws_s3 list-objects-v2 --bucket "$b" --no-paginate
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("\n".join(sorted(o["Key"] for o in d.get("Contents",[]))))' "$CLI_OUT_FILE" > "$TEST_TMP/cli_keys.txt"
  printf '%s\n' "dir with space/inner.txt" "plus+key.txt" "sp ace.txt" "uni-ü.txt" | LC_ALL=C sort > "$TEST_TMP/expected.txt"
  assert_same_file "$TEST_TMP/expected.txt" "$TEST_TMP/cli_keys.txt" "CLI list decodes url-encoded keys"
}

test_listing__v1_marker_delimiter() {
  local b; b="$(new_bucket listv1)"
  _listing_seed "$b"

  raw_bucket GET "$b" ""
  expect_status 200 "ListObjects v1"
  assert_eq "ListBucketResult" "$(py_get xml-root "$BODY")" "v1 root"
  assert_eq "http://s3.amazonaws.com/doc/2006-03-01/" "$(py_get xml-ns "$BODY")" "v1 xmlns"
  assert_eq "$b" "$(py_get xml-text "$BODY" Name)" "v1 Name"
  assert_eq "" "$(py_get xml-text "$BODY" Marker)" "v1 Marker empty"
  assert_eq "1000" "$(py_get xml-text "$BODY" MaxKeys)" "v1 MaxKeys"
  assert_eq "false" "$(py_get xml-text "$BODY" IsTruncated)" "v1 IsTruncated"
  assert_eq "10" "$(py_get xml-child-count "$BODY" Contents Key)" "v1 Contents count"
  assert_eq "10" "$(py_get xml-child-count "$BODY" Contents Owner)" "v1 always includes Owner"

  # CLI: marker + delimiter
  expect_cli_ok -- aws_s3 list-objects --bucket "$b" --prefix "dir1/" --delimiter "/" --no-paginate
  assert_eq "3" "$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1])).get("Contents", [])))' "$CLI_OUT_FILE")" "CLI v1 Contents count prefix+delimiter"
  assert_eq "dir1/sub/" "$(cli_json 'CommonPrefixes[0].Prefix')" "CLI v1 CommonPrefixes"
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("\n".join(o["Key"] for o in d.get("Contents",[])))' "$CLI_OUT_FILE" > "$TEST_TMP/cli_keys.txt"
  printf '%s\n' "dir1/a.txt" "dir1/b.txt" "dir1/c.txt" > "$TEST_TMP/expected.txt"
  assert_same_file "$TEST_TMP/expected.txt" "$TEST_TMP/cli_keys.txt" "CLI v1 prefix+delimiter Contents"

  expect_cli_ok -- aws_s3 list-objects --bucket "$b" --marker "dir2/y.txt" --no-paginate
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print("\n".join(o["Key"] for o in d.get("Contents",[])))' "$CLI_OUT_FILE" > "$TEST_TMP/cli_keys.txt"
  printf '%s\n' "dir3/z.txt" "gamma.txt" > "$TEST_TMP/expected.txt"
  assert_same_file "$TEST_TMP/expected.txt" "$TEST_TMP/cli_keys.txt" "CLI v1 marker is exclusive"

  # Raw v1 pagination without delimiter: marker = last key of the page.
  local marker="" page=0 collected="$TEST_TMP/collected.txt"
  : > "$collected"
  while :; do
    page=$((page + 1))
    [ "$page" -le 10 ] || __fail "v1 pagination did not terminate"
    if [ -z "$marker" ]; then
      raw_bucket GET "$b" "max-keys=4"
    else
      local mq; mq="$(py_get quote "$marker" "")"
      raw_bucket GET "$b" "max-keys=4&marker=$mq"
    fi
    expect_status 200 "v1 pagination page $page"
    assert_eq "4" "$(py_get xml-text "$BODY" MaxKeys)" "v1 page MaxKeys"
    py_get xml-child-texts "$BODY" Contents Key >> "$collected"
    local trunc; trunc="$(py_get xml-text "$BODY" IsTruncated)"
    if [ "$trunc" = "true" ]; then
      marker="$(py_get xml-child-texts "$BODY" Contents Key | tail -n 1)"
      [ -n "$marker" ] || __fail "v1 page $page: no last key to use as marker"
    else
      break
    fi
  done
  assert_eq "10" "$(wc -l < "$collected" | tr -d ' ')" "v1 total keys"
  assert_eq "10" "$(LC_ALL=C sort -u "$collected" | wc -l | tr -d ' ')" "v1 no duplicates"
  LC_ALL=C sort "$collected" > "$TEST_TMP/collected.sorted"
  _listing_expected_sorted > "$TEST_TMP/expected.txt"
  assert_same_file "$TEST_TMP/expected.txt" "$TEST_TMP/collected.sorted" "v1 pagination no misses"

  # Raw v1 pagination with delimiter: NextMarker drives the next page.
  page=0
  marker=""
  : > "$TEST_TMP/v1_delim_items.txt"
  while :; do
    page=$((page + 1))
    [ "$page" -le 10 ] || __fail "v1 delimiter pagination did not terminate"
    if [ -z "$marker" ]; then
      raw_bucket GET "$b" "delimiter=/&max-keys=2"
    else
      local mq2; mq2="$(py_get quote "$marker" "")"
      raw_bucket GET "$b" "delimiter=/&max-keys=2&marker=$mq2"
    fi
    expect_status 200 "v1 delimiter page $page"
    assert_eq "/" "$(py_get xml-text "$BODY" Delimiter)" "v1 Delimiter echoed"
    py_get xml-child-texts "$BODY" Contents Key >> "$TEST_TMP/v1_delim_items.txt"
    py_get xml-child-texts "$BODY" CommonPrefixes Prefix >> "$TEST_TMP/v1_delim_items.txt"
    local trunc2; trunc2="$(py_get xml-text "$BODY" IsTruncated)"
    if [ "$trunc2" = "true" ]; then
      marker="$(py_get xml-text "$BODY" NextMarker)"
      [ -n "$marker" ] || __fail "v1 delimiter page $page: NextMarker missing when truncated"
    else
      break
    fi
  done
  LC_ALL=C sort "$TEST_TMP/v1_delim_items.txt" > "$TEST_TMP/v1_delim.sorted"
  printf '%s\n' "alpha.txt" "beta.txt" "dir1/" "dir2/" "dir3/" "gamma.txt" | LC_ALL=C sort > "$TEST_TMP/expected.txt"
  assert_same_file "$TEST_TMP/expected.txt" "$TEST_TMP/v1_delim.sorted" "v1 delimiter pagination covers objects + prefixes once"
}
