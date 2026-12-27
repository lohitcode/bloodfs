#!/usr/bin/env bash
# Group: cors — Put/Get/DeleteBucketCors, OPTIONS preflight, Access-Control-* on real requests.

_cors_write_wildcard_json() {
  cat > "$1" <<'EOF'
{"CORSRules":[{"AllowedOrigins":["*"],"AllowedMethods":["GET","PUT","HEAD","POST","DELETE"],"AllowedHeaders":["*"],"ExposeHeaders":["ETag"],"MaxAgeSeconds":3000}]}
EOF
}

_cors_write_strict_json() {
  cat > "$1" <<'EOF'
{"CORSRules":[{"AllowedOrigins":["https://allowed.example"],"AllowedMethods":["GET","PUT"],"AllowedHeaders":["content-type"],"ExposeHeaders":["ETag"],"MaxAgeSeconds":120}]}
EOF
}

_cors_put_cli() {
  # _cors_put_cli <bucket> <json-file>
  expect_cli_ok -- aws_s3 put-bucket-cors --bucket "$1" --cors-configuration "file://$2"
}

_cors_put_raw() {
  # _cors_put_raw <bucket> <xml-file> [--no-checksum]
  local b="$1" xmlf="$2"
  if [ "${3:-}" = "--no-checksum" ]; then
    raw_bucket PUT "$b" "cors" --data-file "$xmlf" --header "Content-Type: application/xml"
  else
    local crc
    crc="$(py_get checksum CRC32 "$xmlf" file)"
    raw_bucket PUT "$b" "cors" --data-file "$xmlf" --header "Content-Type: application/xml" \
      --header "x-amz-checksum-crc32: $crc" --header "x-amz-sdk-checksum-algorithm: CRC32"
  fi
}

test_cors__put_get_config() {
  local b; b="$(new_bucket corscfg)"
  local json="$TEST_TMP/cors.json"
  _cors_write_wildcard_json "$json"
  _cors_put_cli "$b" "$json"

  expect_cli_ok -- aws_s3 get-bucket-cors --bucket "$b"
  assert_eq "*" "$(cli_json 'CORSRules[0].AllowedOrigins[0]')" "AllowedOrigins via CLI"
  assert_eq "*" "$(cli_json 'CORSRules[0].AllowedHeaders[0]')" "AllowedHeaders via CLI"
  assert_eq "ETag" "$(cli_json 'CORSRules[0].ExposeHeaders[0]')" "ExposeHeaders via CLI"
  assert_eq "3000" "$(cli_json 'CORSRules[0].MaxAgeSeconds')" "MaxAgeSeconds via CLI"
  python3 -c 'import json,sys; r=json.load(open(sys.argv[1]))["CORSRules"][0]; print(",".join(sorted(r["AllowedMethods"])))' "$CLI_OUT_FILE" > "$TEST_TMP/methods.txt"
  printf '%s\n' "DELETE,GET,HEAD,POST,PUT" > "$TEST_TMP/methods.expect"
  assert_same_file "$TEST_TMP/methods.expect" "$TEST_TMP/methods.txt" "AllowedMethods via CLI"

  raw_bucket GET "$b" "cors"
  expect_status 200 "GetBucketCors raw"
  assert_eq "CORSConfiguration" "$(py_get xml-root "$BODY")" "CORSConfiguration root"
  assert_eq "http://s3.amazonaws.com/doc/2006-03-01/" "$(py_get xml-ns "$BODY")" "CORSConfiguration xmlns"
  assert_eq "1" "$(py_get xml-count "$BODY" CORSRule)" "one CORSRule"
  assert_eq "1" "$(py_get xml-child-count "$BODY" CORSRule AllowedOrigin)" "one AllowedOrigin"
  assert_eq "5" "$(py_get xml-child-count "$BODY" CORSRule AllowedMethod)" "five AllowedMethods"
  assert_eq "3000" "$(py_get xml-child-texts "$BODY" CORSRule MaxAgeSeconds)" "MaxAgeSeconds XML"
  assert_eq "ETag" "$(py_get xml-child-texts "$BODY" CORSRule ExposeHeader)" "ExposeHeader XML"
}

test_cors__preflight_allowed() {
  local b; b="$(new_bucket corspre)"
  local json="$TEST_TMP/cors.json"
  _cors_write_wildcard_json "$json"
  _cors_put_cli "$b" "$json"

  raw_req --no-auth --method OPTIONS --path "/$b/some-key.txt" \
    --header "Origin: http://example.com" \
    --header "Access-Control-Request-Method: PUT" \
    --header "Access-Control-Request-Headers: content-type"
  expect_status 200 "CORS preflight allowed"
  local acao; acao="$(hdr access-control-allow-origin)"
  [ -n "$acao" ] || __fail "preflight missing Access-Control-Allow-Origin"
  case "$acao" in
    "*"|"http://example.com") : ;;
    *) __fail "preflight Access-Control-Allow-Origin unexpected value [$acao]" ;;
  esac
  assert_header_contains_ci "access-control-allow-methods" "PUT" "preflight methods"
  assert_header_contains_ci "access-control-allow-headers" "content-type" "preflight headers"
  assert_header "access-control-max-age" "3000" "preflight Max-Age"
  assert_header_contains_ci "access-control-expose-headers" "ETag" "preflight Expose-Headers"
  assert_header_contains_ci "vary" "Origin" "preflight Vary"
  assert_header_present "x-amz-request-id" "preflight request id"
}

test_cors__preflight_disallowed_403() {
  local b; b="$(new_bucket corsdeny)"
  local json="$TEST_TMP/cors-strict.json"
  _cors_write_strict_json "$json"
  _cors_put_cli "$b" "$json"

  # Disallowed origin.
  raw_req --no-auth --method OPTIONS --path "/$b/obj" \
    --header "Origin: https://evil.example" \
    --header "Access-Control-Request-Method: GET"
  expect_s3_error 403 AccessForbidden "preflight disallowed origin"
  assert_header_contains_ci "vary" "Origin" "preflight 403 Vary"

  # Disallowed method for an allowed origin.
  raw_req --no-auth --method OPTIONS --path "/$b/obj" \
    --header "Origin: https://allowed.example" \
    --header "Access-Control-Request-Method: DELETE"
  expect_status 403 "preflight disallowed method"
  expect_error_code "AccessForbidden" "disallowed method code"

  # Disallowed request header.
  raw_req --no-auth --method OPTIONS --path "/$b/obj" \
    --header "Origin: https://allowed.example" \
    --header "Access-Control-Request-Method: GET" \
    --header "Access-Control-Request-Headers: x-not-allowed"
  expect_status 403 "preflight disallowed header"
  expect_error_code "AccessForbidden" "disallowed header code"

  # Allowed preflight with a non-wildcard origin echoes the origin + credentials.
  raw_req --no-auth --method OPTIONS --path "/$b/obj" \
    --header "Origin: https://allowed.example" \
    --header "Access-Control-Request-Method: GET" \
    --header "Access-Control-Request-Headers: content-type"
  expect_status 200 "strict preflight allowed"
  assert_header "access-control-allow-origin" "https://allowed.example" "strict ACAO echoes origin"
  assert_header "access-control-allow-credentials" "true" "strict preflight credentials"
  assert_header_contains_ci "access-control-allow-methods" "GET" "strict preflight methods"
  assert_header_contains_ci "access-control-expose-headers" "ETag" "strict preflight expose"
  assert_header "access-control-max-age" "120" "strict preflight max age"

  # OPTIONS without Origin / Access-Control-Request-Method is a 400, not 403.
  raw_req --no-auth --method OPTIONS --path "/$b/obj"
  expect_status 400 "OPTIONS without Origin"
  assert_eq "Error" "$(py_get xml-root "$BODY")" "OPTIONS 400 XML root"
}

test_cors__actual_request_headers() {
  local b; b="$(new_bucket corsactual)"
  local json="$TEST_TMP/cors-strict.json"
  _cors_write_strict_json "$json"
  _cors_put_cli "$b" "$json"

  raw_object PUT "$b" "cors-obj.txt" "" --data "cors actual body" --header "Content-Type: text/plain"
  expect_status 200 "seed object without Origin"

  # Allowed origin on an actual GET.
  raw_object GET "$b" "cors-obj.txt" "" --header "Origin: https://allowed.example"
  expect_status 200 "GET with allowed Origin"
  assert_eq "cors actual body" "$(cat "$BODY")" "GET body intact"
  assert_header "access-control-allow-origin" "https://allowed.example" "GET ACAO"
  assert_header "access-control-allow-credentials" "true" "GET credentials"
  assert_header_contains_ci "access-control-expose-headers" "ETag" "GET expose headers"
  assert_header_contains_ci "vary" "Origin" "GET Vary"

  # Allowed origin on an actual PUT.
  raw_object PUT "$b" "cors-obj2.txt" "" --data "put with origin" \
    --header "Content-Type: text/plain" --header "Origin: https://allowed.example"
  expect_status 200 "PUT with allowed Origin"
  assert_header "access-control-allow-origin" "https://allowed.example" "PUT ACAO"

  # Disallowed origin: request succeeds normally, without CORS headers.
  raw_object GET "$b" "cors-obj.txt" "" --header "Origin: https://evil.example"
  expect_status 200 "GET with disallowed Origin"
  assert_eq "cors actual body" "$(cat "$BODY")" "GET body intact for disallowed origin"
  assert_header_absent "access-control-allow-origin" "disallowed Origin must not get ACAO"

  # No Origin header -> no CORS headers at all.
  raw_object GET "$b" "cors-obj.txt" ""
  expect_status 200 "GET without Origin"
  assert_header_absent "access-control-allow-origin" "no Origin -> no ACAO"

  # Wildcard rule bucket returns a wildcard (or echoed) ACAO for any origin.
  local bw; bw="$(new_bucket corswild)"
  _cors_write_wildcard_json "$json"
  _cors_put_cli "$bw" "$json"
  raw_object PUT "$bw" "wild.txt" "" --data "wild"
  expect_status 200 "seed wildcard bucket object"
  raw_object GET "$bw" "wild.txt" "" --header "Origin: http://any.example"
  expect_status 200 "GET with Origin under wildcard rule"
  local wacao; wacao="$(hdr access-control-allow-origin)"
  case "$wacao" in
    "*"|"http://any.example") : ;;
    *) __fail "wildcard rule ACAO unexpected [$wacao]" ;;
  esac
}

test_cors__delete_then_get_404() {
  local b; b="$(new_bucket corsdel)"
  local json="$TEST_TMP/cors.json"
  _cors_write_wildcard_json "$json"
  _cors_put_cli "$b" "$json"

  raw_bucket DELETE "$b" "cors"
  expect_status 204 "DeleteBucketCors"
  assert_eq "0" "$(py_get size-file "$BODY")" "DeleteBucketCors body empty"

  raw_bucket GET "$b" "cors"
  expect_s3_error 404 NoSuchCORSConfiguration "GetBucketCors after delete"
  expect_cli_code NoSuchCORSConfiguration -- aws_s3 get-bucket-cors --bucket "$b"

  raw_req --no-auth --method OPTIONS --path "/$b/obj" \
    --header "Origin: http://example.com" \
    --header "Access-Control-Request-Method: GET"
  expect_status 403 "preflight after CORS deletion"
  expect_error_code "AccessForbidden" "preflight after delete code"

  raw_bucket DELETE "$b" "cors"
  expect_status 204 "DeleteBucketCors idempotent"
}

test_cors__put_malformed_xml_400() {
  local b; b="$(new_bucket corsbad)"
  local xmlf="$TEST_TMP/bad-cors.xml"

  printf '%s' '<CORSConfiguration><CORSRule><AllowedOrigin>*</AllowedOrigin>' > "$xmlf"
  _cors_put_raw "$b" "$xmlf"
  expect_s3_error 400 MalformedXML "unclosed CORS XML"

  cat > "$xmlf" <<'EOF'
<CORSConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><CORSRule><AllowedOrigin>*</AllowedOrigin><AllowedMethod>PATCH</AllowedMethod></CORSRule></CORSConfiguration>
EOF
  _cors_put_raw "$b" "$xmlf"
  expect_s3_error 400 MalformedXML "invalid AllowedMethod PATCH"

  cat > "$xmlf" <<'EOF'
<CORSConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><CORSRule><AllowedMethod>GET</AllowedMethod></CORSRule></CORSConfiguration>
EOF
  _cors_put_raw "$b" "$xmlf"
  expect_s3_error 400 MalformedXML "CORS rule without AllowedOrigin"

  printf '%s' '<CORSConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/"></CORSConfiguration>' > "$xmlf"
  _cors_put_raw "$b" "$xmlf"
  expect_s3_error 400 MalformedXML "CORS config without rules"

  # Nothing was stored by the failed requests.
  raw_bucket GET "$b" "cors"
  expect_s3_error 404 NoSuchCORSConfiguration "failed PutBucketCors must not store config"
}
