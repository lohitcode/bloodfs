#!/usr/bin/env bash
# Group: invariants — port 9000 speaks ONLY S3: no proprietary endpoints, XML errors,
# request-id/Date headers on every response, empty HEAD error bodies.

test_invariants__health_paths_are_s3() {
  local p
  for p in /_health /healthz /minio/health/live /metrics /_ui; do
    # Anonymous probe: must never be a 200 health/metrics/UI endpoint.
    raw_req --no-auth --method GET --path "$p"
    case "$STATUS" in
      400|403|404) : ;;
      *) __fail "anonymous GET $p: expected S3 error status (400/403/404), got $STATUS" ;;
    esac
    assert_header_absent "x-amz-health" "anonymous GET $p"
    local ct; ct="$(hdr content-type)"
    assert_not_contains "$(py_get lower "$ct")" "html" "anonymous GET $p: must not return HTML"
    assert_not_contains "$(py_get lower "$ct")" "json" "anonymous GET $p: must not return JSON"
    local body; body="$(py_get head-file "$BODY" 400)"
    assert_not_contains "$(py_get lower "$body")" "<html" "anonymous GET $p: HTML body"
    assert_not_contains "$body" "<Health" "anonymous GET $p: health JSON/XML body"
    if ! grep -q '"status"' "$BODY" 2>/dev/null; then :; else __fail "anonymous GET $p: JSON status body"; fi
    if [ -s "$BODY" ]; then
      assert_eq "Error" "$(py_get xml-root "$BODY")" "anonymous GET $p: body must be S3 <Error> XML"
    fi

    # Signed probe: treated as a bucket/key path, still an S3 error.
    raw_req --method GET --path "$p"
    case "$STATUS" in
      400|403|404) : ;;
      *) __fail "signed GET $p: expected S3 error status (400/403/404), got $STATUS (body: $(py_get head-file "$BODY" 160))" ;;
    esac
    assert_eq "Error" "$(py_get xml-root "$BODY")" "signed GET $p: body root must be Error"
    local sct; sct="$(hdr content-type)"
    assert_not_contains "$(py_get lower "$sct")" "html" "signed GET $p: must not return HTML"
    assert_contains "$(py_get lower "$sct")" "xml" "signed GET $p: error content-type"
  done
}

test_invariants__response_headers_on_errors() {
  # Anonymous error response
  raw_req --no-auth --method GET --path "/no-such-bucket-$RUN_ID/some-key"
  expect_status 403 "anonymous missing-bucket GET"
  assert_header_matches "x-amz-request-id" '^[0-9a-fA-F]{16}$' "x-amz-request-id format"
  assert_header_matches "x-amz-id-2" '^[0-9a-fA-F]{16}$' "x-amz-id-2 format"
  assert_header_matches "date" '^[A-Z][a-z]{2}, [0-9]{2} [A-Z][a-z]{2} [0-9]{4} [0-9]{2}:[0-9]{2}:[0-9]{2} GMT$' "Date IMF-fixdate"
  local rid1; rid1="$(hdr x-amz-request-id)"

  # Signed 404 error response
  local b; b="$(new_bucket invhdr)"
  raw_object GET "$b" "missing-key.txt" ""
  expect_status 404 "signed missing-key GET"
  assert_header_matches "x-amz-request-id" '^[0-9a-fA-F]{16}$' "x-amz-request-id format on 404"
  assert_header_matches "x-amz-id-2" '^[0-9a-fA-F]{16}$' "x-amz-id-2 format on 404"
  assert_header_matches "date" '^[A-Z][a-z]{2}, [0-9]{2} [A-Z][a-z]{2} [0-9]{4} [0-9]{2}:[0-9]{2}:[0-9]{2} GMT$' "Date on 404"
  local rid2; rid2="$(hdr x-amz-request-id)"
  assert_ne "$rid1" "$rid2" "request ids should be unique per request"
}

test_invariants__error_xml_shape() {
  local b; b="$(new_bucket inverr)"
  raw_object GET "$b" "does-not-exist.txt" ""
  expect_status 404 "missing key GET"
  # Bare <Error> root, no namespace.
  assert_eq "Error" "$(py_get xml-root "$BODY")" "error root element"
  assert_eq "" "$(py_get xml-ns "$BODY")" "error root must have no xmlns"
  local raw; raw="$(cat "$BODY")"
  assert_not_contains "$raw" "xmlns" "error XML must not declare a namespace"
  assert_contains "$raw" "<Error>" "error XML root tag"
  assert_eq "NoSuchKey" "$(py_get xml-text "$BODY" Code)" "Code"
  local msg res rid hdr_rid
  msg="$(py_get xml-text "$BODY" Message)"
  res="$(py_get xml-text "$BODY" Resource)"
  rid="$(py_get xml-text "$BODY" RequestId)"
  hdr_rid="$(hdr x-amz-request-id)"
  [ -n "$msg" ] || __fail "error XML Message is empty"
  assert_contains "$res" "$b/does-not-exist.txt" "Resource should identify the request path"
  assert_eq "$hdr_rid" "$rid" "XML RequestId must equal x-amz-request-id header"
  assert_match '^[0-9a-fA-F]{16}$' "$rid" "XML RequestId format"
  assert_contains "$(py_get lower "$(hdr content-type)")" "xml" "error Content-Type"

  # 403 anonymous error has the same envelope.
  raw_req --no-auth --method GET --path "/"
  expect_s3_error 403 AccessDenied "anonymous ListBuckets"
  assert_eq "$(hdr x-amz-request-id)" "$(py_get xml-text "$BODY" RequestId)" "403 XML RequestId matches header"
  [ -n "$(py_get xml-text "$BODY" Resource)" ] || __fail "403 error XML Resource is empty"
}

test_invariants__head_error_empty_body() {
  local b; b="$(new_bucket invhead)"
  raw_object HEAD "$b" "missing-key" ""
  expect_status 404 "HEAD missing key"
  assert_eq "0" "$(py_get size-file "$BODY")" "HEAD 404 must have empty body"
  assert_header_matches "x-amz-request-id" '^[0-9a-fA-F]{16}$' "HEAD 404 request-id"
  assert_header_matches "date" '^[A-Z][a-z]{2}, [0-9]{2} [A-Z][a-z]{2} [0-9]{4} [0-9]{2}:[0-9]{2}:[0-9]{2} GMT$' "HEAD 404 Date"

  raw_bucket HEAD "no-such-bucket-$RUN_ID" ""
  expect_status 404 "HEAD missing bucket"
  assert_eq "0" "$(py_get size-file "$BODY")" "HEAD bucket 404 must have empty body"
  assert_header_matches "x-amz-request-id" '^[0-9a-fA-F]{16}$' "HEAD bucket 404 request-id"
}

test_invariants__success_xml_namespace() {
  local b; b="$(new_bucket invxml)"
  raw_req --method GET --path "/"
  expect_status 200 "ListBuckets"
  assert_eq "ListAllMyBucketsResult" "$(py_get xml-root "$BODY")" "ListBuckets root"
  assert_eq "http://s3.amazonaws.com/doc/2006-03-01/" "$(py_get xml-ns "$BODY")" "ListBuckets xmlns"
  assert_contains "$(cat "$BODY")" "<?xml" "XML declaration present"

  raw_bucket GET "$b" "location"
  expect_status 200 "GetBucketLocation"
  assert_eq "LocationConstraint" "$(py_get xml-root "$BODY")" "location root"
  assert_eq "http://s3.amazonaws.com/doc/2006-03-01/" "$(py_get xml-ns "$BODY")" "location xmlns"
}

test_invariants__unsupported_method_405_xml() {
  local b; b="$(new_bucket inv405)"
  raw_bucket PATCH "$b" ""
  expect_s3_error 405 MethodNotAllowed "PATCH bucket"
  raw_req --no-auth --method POST --path "/$b/fake-form-upload"
  # Unauthenticated POST is still an XML error (403/400/405/501), never HTML or a hang.
  case "$STATUS" in
    400|403|405|501) : ;;
    *) __fail "POST object unexpected status $STATUS" ;;
  esac
  assert_eq "Error" "$(py_get xml-root "$BODY")" "POST error XML root"
}
