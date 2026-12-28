#!/usr/bin/env python3
"""Raw HTTP client with SigV4 signing for BloodFS contract tests (stdlib only).

Sends the request-target path and query byte-for-byte as supplied (no normalization),
which lets tests exercise leading slashes, `//`, `./`, trailing slashes, `%2B` vs `+`
and other keys that high-level SDKs may rewrite.

Outputs:
  stdout       HTTP status code (or "000" on connection error)
  --out-headers TSV file (`lower-name<TAB>value`, duplicates joined by ", ")
  --out-body    raw response body bytes
"""
import base64
import datetime
import hashlib
import hmac
import http.client
import sys
import urllib.parse

UNSIGNED_PAYLOAD = "UNSIGNED-PAYLOAD"
EMPTY_SHA256 = hashlib.sha256(b"").hexdigest()
ALGORITHM = "AWS4-HMAC-SHA256"

# Headers botocore never signs; we never sign these either.
UNSIGNED_HEADERS = {
    "authorization", "connection", "expect", "user-agent", "x-amzn-trace-id",
    "proxy-connection", "upgrade", "te", "trailer", "transfer-encoding", "accept-encoding",
}


def _trim(value):
    return " ".join(value.strip().split())


def _sha256_hex(data):
    return hashlib.sha256(data).hexdigest()


def _hmac(key, msg):
    return hmac.new(key, msg.encode("utf-8"), hashlib.sha256).digest()


def _signing_key(secret, date, region, service):
    k = _hmac(("AWS4" + secret).encode("utf-8"), date)
    k = _hmac(k, region)
    k = _hmac(k, service)
    return _hmac(k, "aws4_request")


def _canonical_query(raw_query, exclude_signature=False):
    if not raw_query:
        return ""
    pairs = []
    for item in raw_query.split("&"):
        if not item:
            continue
        if "=" in item:
            raw_name, raw_value = item.split("=", 1)
        else:
            raw_name, raw_value = item, ""
        name = urllib.parse.quote(urllib.parse.unquote_to_bytes(raw_name), safe="-_.~")
        if exclude_signature and name == "X-Amz-Signature":
            continue
        value = urllib.parse.quote(urllib.parse.unquote_to_bytes(raw_value), safe="-_.~")
        pairs.append((name, value))
    pairs.sort()
    return "&".join("%s=%s" % (n, v) for n, v in pairs)


def _canonical_headers(headers, signed_names):
    return "".join("%s:%s\n" % (name, _trim(headers.get(name, ""))) for name in signed_names)


def _signature(secret, amz_date, region, service, canonical_request):
    date = amz_date[:8]
    scope = "%s/%s/%s/aws4_request" % (date, region, service)
    string_to_sign = "\n".join([
        ALGORITHM,
        amz_date,
        scope,
        _sha256_hex(canonical_request.encode("utf-8")),
    ])
    key = _signing_key(secret, date, region, service)
    sig = hmac.new(key, string_to_sign.encode("utf-8"), hashlib.sha256).hexdigest()
    return scope, sig


def _parse_url(endpoint):
    u = urllib.parse.urlsplit(endpoint)
    scheme = u.scheme or "http"
    host = u.hostname or "127.0.0.1"
    port = u.port or (443 if scheme == "https" else 80)
    default_port = (scheme == "http" and port == 80) or (scheme == "https" and port == 443)
    host_header = host if default_port else "%s:%d" % (host, port)
    return scheme, host, port, host_header


def _send(endpoint, method, target, headers, body, timeout):
    scheme, host, port, _ = _parse_url(endpoint)
    conn_cls = http.client.HTTPSConnection if scheme == "https" else http.client.HTTPConnection
    conn = conn_cls(host, port, timeout=timeout)
    conn.putrequest(method, target, skip_host=True, skip_accept_encoding=True)
    for name in headers:
        conn.putheader(name, headers[name])
    conn.endheaders(body if body else None)
    resp = conn.getresponse()
    data = resp.read()
    raw_headers = resp.getheaders()
    status = resp.status
    conn.close()
    return status, raw_headers, data


def _write_headers(path, raw_headers):
    """Write headers as lower-cased `name<TAB>value` lines (fast for bash awk)."""
    out = {}
    order = []
    for name, value in raw_headers:
        key = name.lower()
        value = " ".join(value.replace("\t", " ").splitlines()).strip()
        if key in out:
            out[key] = out[key] + ", " + value
        else:
            out[key] = value
            order.append(key)
    with open(path, "w", encoding="utf-8") as f:
        for key in order:
            f.write("%s\t%s\n" % (key, out[key]))


DEFAULTS = {
    "endpoint": "http://127.0.0.1:9000",
    "method": "GET",
    "path": "/",
    "query": "",
    "header": None,
    "data": None,
    "data-file": None,
    "data-b64": None,
    "payload-hash": None,
    "amz-date": None,
    "region": "us-east-1",
    "service": "s3",
    "access-key": "test",
    "secret-key": "testsecret",
    "presign": None,
    "expires": "900",
    "out-headers": None,
    "out-body": None,
    "timeout": "60.0",
}
FLAGS = {"no-auth"}


def _parse_args(argv):
    opts = dict(DEFAULTS)
    headers = []
    no_auth = False
    i = 0
    n = len(argv)
    while i < n:
        arg = argv[i]
        if not arg.startswith("--"):
            sys.stderr.write("raw.py: unexpected argument %r\n" % arg)
            sys.exit(2)
        body = arg[2:]
        if "=" in body:
            name, value = body.split("=", 1)
            inline = True
        else:
            name, value, inline = body, None, False
        if name in FLAGS:
            if name == "no-auth":
                no_auth = True
            i += 1
            continue
        if name not in DEFAULTS:
            sys.stderr.write("raw.py: unknown option --%s\n" % name)
            sys.exit(2)
        if not inline:
            if i + 1 >= n:
                sys.stderr.write("raw.py: option --%s requires a value\n" % name)
                sys.exit(2)
            value = argv[i + 1]
            i += 2
        else:
            i += 1
        if name == "header":
            headers.append(value)
        else:
            opts[name] = value
    return opts, headers, no_auth


def main(argv=None):
    opts, raw_headers_in, no_auth = _parse_args(sys.argv[1:] if argv is None else argv)
    method = opts["method"].upper()
    path = opts["path"] if opts["path"].startswith("/") else "/" + opts["path"]
    raw_query = opts["query"] or ""
    endpoint = opts["endpoint"]
    timeout = float(opts["timeout"])
    expires = int(opts["expires"])
    out_headers_path = opts["out-headers"]
    out_body_path = opts["out-body"]

    # Body bytes.
    if opts["data-file"] is not None:
        with open(opts["data-file"], "rb") as f:
            body = f.read()
    elif opts["data-b64"] is not None:
        body = base64.b64decode(opts["data-b64"])
    elif opts["data"] is not None:
        body = opts["data"].encode("utf-8")
    else:
        body = b""

    scheme, host, port, host_header = _parse_url(endpoint)
    user_headers = []
    for h in raw_headers_in:
        if ":" not in h:
            sys.stderr.write("raw.py: ignoring malformed header %r\n" % h)
            continue
        name, value = h.split(":", 1)
        user_headers.append((name.strip().lower(), _trim(value)))

    amz_date = opts["amz-date"] or datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")

    try:
        if opts["presign"]:
            pmethod = opts["presign"].upper()
            date = amz_date[:8]
            scope = "%s/%s/%s/aws4_request" % (date, opts["region"], opts["service"])
            xamz = [
                ("X-Amz-Algorithm", ALGORITHM),
                ("X-Amz-Credential", urllib.parse.quote("%s/%s" % (opts["access-key"], scope), safe="")),
                ("X-Amz-Date", amz_date),
                ("X-Amz-Expires", str(expires)),
                ("X-Amz-SignedHeaders", "host"),
            ]
            params = []
            if raw_query:
                for item in raw_query.split("&"):
                    if not item:
                        continue
                    if "=" in item:
                        n, v = item.split("=", 1)
                    else:
                        n, v = item, ""
                    params.append((n, v))
            all_params = params + xamz
            canon_q = "&".join("%s=%s" % (n, v) for n, v in sorted(all_params))
            canonical_request = "\n".join([
                pmethod, path, canon_q, "host:%s\n" % host_header, "host", UNSIGNED_PAYLOAD,
            ])
            _scope, sig = _signature(opts["secret-key"], amz_date, opts["region"], opts["service"], canonical_request)
            final_q = "&".join("%s=%s" % (n, v) for n, v in all_params) + "&X-Amz-Signature=" + sig
            target = path + "?" + final_q
            out_headers = {"host": host_header}
            for n, v in user_headers:
                out_headers[n] = v
            if body or pmethod in ("PUT", "POST"):
                out_headers["content-length"] = str(len(body))
            status, resp_headers, data = _send(endpoint, pmethod, target, out_headers, body, timeout)
        else:
            headers = {"host": host_header}
            for n, v in user_headers:
                headers[n] = v
            if no_auth:
                if body or method in ("PUT", "POST"):
                    headers.setdefault("content-length", str(len(body)))
            else:
                headers["x-amz-date"] = amz_date
                payload_hash = opts["payload-hash"]
                if payload_hash is None:
                    payload_hash = _sha256_hex(body) if body else EMPTY_SHA256
                headers["x-amz-content-sha256"] = payload_hash
                if body or method in ("PUT", "POST"):
                    headers.setdefault("content-length", str(len(body)))
                signable = [n for n in headers if n not in UNSIGNED_HEADERS]
                signed_names = sorted(signable)
                canonical_request = "\n".join([
                    method,
                    path,
                    _canonical_query(raw_query, exclude_signature=False),
                    _canonical_headers(headers, signed_names),
                    ";".join(signed_names),
                    payload_hash,
                ])
                scope, sig = _signature(opts["secret-key"], amz_date, opts["region"], opts["service"], canonical_request)
                headers["authorization"] = "%s Credential=%s/%s, SignedHeaders=%s, Signature=%s" % (
                    ALGORITHM, opts["access-key"], scope, ";".join(signed_names), sig,
                )
            target = path + ("?" + raw_query if raw_query else "")
            status, resp_headers, data = _send(endpoint, method, target, headers, body, timeout)
    except Exception as exc:  # connection refused, timeout, protocol error...
        sys.stderr.write("raw.py: %s\n" % exc)
        if out_headers_path:
            open(out_headers_path, "w", encoding="utf-8").close()
        if out_body_path:
            open(out_body_path, "wb").close()
        print("000")
        return 0

    if out_headers_path:
        _write_headers(out_headers_path, resp_headers)
    if out_body_path:
        with open(out_body_path, "wb") as f:
            f.write(data)
    print(status)
    return 0


if __name__ == "__main__":
    sys.exit(main())
