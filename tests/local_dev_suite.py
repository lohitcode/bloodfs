#!/usr/bin/env python3
"""Comprehensive black-box test suite for BloodFS local-dev workflows,
concurrency resilience, and aggregate in-flight upload memory limits.

Pure Python 3 stdlib (zero external dependencies). Runs against a compiled
`bloodfs` binary on loopback ephemeral ports.

Usage:
    python3 tests/local_dev_suite.py [--bin ./bloodfs] [--filter SUBSTR]
"""
from __future__ import annotations

import argparse
import base64
import concurrent.futures
import datetime as dt
import hashlib
import hmac
import http.client
import json
import os
import resource
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import xml.etree.ElementTree as ET
import zlib
from pathlib import Path
from typing import Any


# ---------------------------------------------------------------------------
# Helpers: ports, SigV4, HTTP, checksums, process lifecycle
# ---------------------------------------------------------------------------

def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def hmac_sha256(key: bytes, msg: str) -> bytes:
    return hmac.new(key, msg.encode("utf-8"), hashlib.sha256).digest()


def uri_encode(value: str, encode_slash: bool = True) -> str:
    safe = "-_.~" if encode_slash else "-_.~/"
    return urllib.parse.quote(value, safe=safe)


def amz_timestamp(delta_s: int = 0) -> tuple[str, str]:
    now = dt.datetime.now(dt.timezone.utc) + dt.timedelta(seconds=delta_s)
    return now.strftime("%Y%m%dT%H%M%SZ"), now.strftime("%Y%m%d")


def sigv4_sign_headers(
    method: str,
    path: str,
    query: str,
    headers: dict[str, str],
    payload: bytes | str,
    access_key: str,
    secret_key: str,
    region: str,
    host: str,
    amz_date: str | None = None,
    date_stamp: str | None = None,
) -> dict[str, str]:
    if amz_date is None or date_stamp is None:
        amz_date, date_stamp = amz_timestamp()
    if isinstance(payload, str):
        payload_hash = payload
    else:
        payload_hash = sha256_hex(payload)

    hdrs = {k.lower(): v.strip() for k, v in headers.items()}
    hdrs["host"] = host
    hdrs["x-amz-date"] = amz_date
    hdrs["x-amz-content-sha256"] = payload_hash

    canon_uri = uri_encode(path, encode_slash=False) or "/"
    q_pairs = urllib.parse.parse_qsl(query, keep_blank_values=True)
    q_pairs.sort(key=lambda kv: (uri_encode(kv[0]), uri_encode(kv[1])))
    canon_query = "&".join(f"{uri_encode(k)}={uri_encode(v)}" for k, v in q_pairs)

    signed_keys = sorted(hdrs.keys())
    canon_headers = "".join(f"{k}:{hdrs[k]}\n" for k in signed_keys)
    signed_headers = ";".join(signed_keys)

    canon_req = "\n".join([
        method,
        canon_uri,
        canon_query,
        canon_headers,
        signed_headers,
        payload_hash,
    ])
    scope = f"{date_stamp}/{region}/s3/aws4_request"
    string_to_sign = "\n".join([
        "AWS4-HMAC-SHA256",
        amz_date,
        scope,
        sha256_hex(canon_req.encode("utf-8")),
    ])
    k_date = hmac_sha256(("AWS4" + secret_key).encode("utf-8"), date_stamp)
    k_region = hmac_sha256(k_date, region)
    k_service = hmac_sha256(k_region, "s3")
    k_signing = hmac_sha256(k_service, "aws4_request")
    sig = hmac.new(k_signing, string_to_sign.encode("utf-8"), hashlib.sha256).hexdigest()

    hdrs["authorization"] = (
        f"AWS4-HMAC-SHA256 Credential={access_key}/{scope}, "
        f"SignedHeaders={signed_headers}, Signature={sig}"
    )
    return hdrs


def presign_url(
    port: int,
    method: str,
    path: str,
    access_key: str,
    secret_key: str,
    region: str,
    expires: int = 60,
    delta_s: int = 0,
    extra_query: dict[str, str] | None = None,
) -> str:
    host = f"127.0.0.1:{port}"
    amz_date, date_stamp = amz_timestamp(delta_s)
    scope = f"{date_stamp}/{region}/s3/aws4_request"
    params = {
        "X-Amz-Algorithm": "AWS4-HMAC-SHA256",
        "X-Amz-Credential": f"{access_key}/{scope}",
        "X-Amz-Date": amz_date,
        "X-Amz-Expires": str(expires),
        "X-Amz-SignedHeaders": "host",
    }
    if extra_query:
        params.update(extra_query)
    q_pairs = sorted((uri_encode(k), uri_encode(v)) for k, v in params.items())
    canon_query = "&".join(f"{k}={v}" for k, v in q_pairs)
    canon_uri = uri_encode(path, encode_slash=False) or "/"
    canon_req = "\n".join([
        method,
        canon_uri,
        canon_query,
        f"host:{host}\n",
        "host",
        "UNSIGNED-PAYLOAD",
    ])
    string_to_sign = "\n".join([
        "AWS4-HMAC-SHA256",
        amz_date,
        scope,
        sha256_hex(canon_req.encode("utf-8")),
    ])
    k_date = hmac_sha256(("AWS4" + secret_key).encode("utf-8"), date_stamp)
    k_region = hmac_sha256(k_date, region)
    k_service = hmac_sha256(k_region, "s3")
    k_signing = hmac_sha256(k_service, "aws4_request")
    sig = hmac.new(k_signing, string_to_sign.encode("utf-8"), hashlib.sha256).hexdigest()
    return f"{canon_uri}?{canon_query}&X-Amz-Signature={sig}"


def aws_chunked_encode(data: bytes, chunk_size: int = 16384, trailers: dict[str, str] | None = None) -> bytes:
    out = bytearray()
    for off in range(0, len(data), chunk_size):
        chunk = data[off : off + chunk_size]
        out.extend(f"{len(chunk):x}\r\n".encode("ascii"))
        out.extend(chunk)
        out.extend(b"\r\n")
    out.extend(b"0\r\n")
    if trailers:
        for k, v in trailers.items():
            out.extend(f"{k}:{v}\r\n".encode("ascii"))
    out.extend(b"\r\n")
    return bytes(out)


def xml_tag_text(body: bytes, tag: str) -> str | None:
    try:
        root = ET.fromstring(body)
    except ET.ParseError:
        return None
    for el in root.iter():
        local = el.tag.split("}", 1)[-1]
        if local == tag:
            return el.text or ""
    return None


def xml_all_tag_text(body: bytes, tag: str) -> list[str]:
    root = ET.fromstring(body)
    out = []
    for el in root.iter():
        local = el.tag.split("}", 1)[-1]
        if local == tag:
            out.append(el.text or "")
    return out


def process_rss_bytes(pid: int) -> int:
    # Works on Linux (/proc) and macOS (ps).
    proc_status = Path(f"/proc/{pid}/status")
    if proc_status.exists():
        for line in proc_status.read_text().splitlines():
            if line.startswith("VmRSS:"):
                return int(line.split()[1]) * 1024
    try:
        out = subprocess.check_output(["ps", "-o", "rss=", "-p", str(pid)], stderr=subprocess.DEVNULL).decode().strip()
        return int(out) * 1024 if out else 0
    except Exception:
        return 0


class BloodFSServer:
    def __init__(
        self,
        bin_path: str,
        profile: str = "s3",
        data_dir: str = "memory",
        access_key: str = "testkey",
        secret_key: str = "testsecret",
        region: str | None = None,
        ui: bool = False,
        extra_args: list[str] | None = None,
        env_extra: dict[str, str] | None = None,
    ):
        self.bin_path = bin_path
        self.profile = profile
        self.data_dir = data_dir
        self.access_key = access_key
        self.secret_key = secret_key
        self.region = region or ("auto" if profile == "r2" else "us-east-1")
        self.port = free_port()
        self.ui = ui
        self.ui_port = free_port() if ui else 0
        self.extra_args = extra_args or []
        self.env_extra = env_extra or {}
        self.proc: subprocess.Popen[bytes] | None = None
        self._log_file: Any = None

    def start(self, timeout_s: float = 10.0) -> None:
        cmd = [
            self.bin_path, "serve",
            "--profile", self.profile,
            "--host", "127.0.0.1",
            "--port", str(self.port),
            "--data-dir", self.data_dir,
            "--access-key", self.access_key,
            "--secret-key", self.secret_key,
            "--region", self.region,
        ]
        if self.ui:
            cmd.extend(["--ui-port", str(self.ui_port)])
        else:
            cmd.append("--no-ui")
        cmd.extend(self.extra_args)

        env = {k: v for k, v in os.environ.items() if not k.startswith("BLOODFS_")}
        env.update(self.env_extra)
        self._log_file = tempfile.TemporaryFile()
        self.proc = subprocess.Popen(cmd, stdout=self._log_file, stderr=subprocess.STDOUT, env=env)
        deadline = time.monotonic() + timeout_s
        while time.monotonic() < deadline:
            if self.proc.poll() is not None:
                self._log_file.seek(0)
                out = self._log_file.read()
                self._log_file.close()
                self._log_file = None
                raise RuntimeError(f"bloodfs exited early ({self.proc.returncode}): {out.decode(errors='replace')}")
            try:
                with socket.create_connection(("127.0.0.1", self.port), timeout=0.1):
                    if not self.ui:
                        return
                if self.ui:
                    with socket.create_connection(("127.0.0.1", self.ui_port), timeout=0.1):
                        return
            except OSError:
                time.sleep(0.01)
        self.stop()
        raise RuntimeError(f"bloodfs did not become ready on port {self.port} within {timeout_s}s")

    def stop(self) -> None:
        if self.proc is not None and self.proc.poll() is None:
            self.proc.send_signal(signal.SIGTERM)
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=3)
        self.proc = None
        if self._log_file is not None:
            self._log_file.close()
            self._log_file = None

    def __enter__(self) -> "BloodFSServer":
        self.start()
        return self

    def __exit__(self, *_: Any) -> None:
        self.stop()

    def request(
        self,
        method: str,
        path: str,
        query: str = "",
        body: bytes = b"",
        headers: dict[str, str] | None = None,
        sign: bool = True,
        payload_hash_override: str | None = None,
        access_key: str | None = None,
        secret_key: str | None = None,
        region: str | None = None,
        host_header: str | None = None,
        amz_date: str | None = None,
        date_stamp: str | None = None,
        timeout: float = 15.0,
    ) -> tuple[int, dict[str, str], bytes]:
        host = host_header or f"127.0.0.1:{self.port}"
        hdrs = dict(headers or {})
        if sign:
            hdrs = sigv4_sign_headers(
                method=method,
                path=path,
                query=query,
                headers=hdrs,
                payload=payload_hash_override if payload_hash_override is not None else body,
                access_key=access_key or self.access_key,
                secret_key=secret_key or self.secret_key,
                region=region or self.region,
                host=host,
                amz_date=amz_date,
                date_stamp=date_stamp,
            )
        target = f"{path}?{query}" if query else path
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=timeout)
        try:
            conn.request(method, target, body=body if body else None, headers=hdrs)
            resp = conn.getresponse()
            data = resp.read()
            resp_hdrs = {k.lower(): v for k, v in resp.getheaders()}
            return resp.status, resp_hdrs, data
        finally:
            conn.close()

    def raw_send_and_read(self, raw_bytes: bytes, timeout: float = 5.0) -> tuple[int, str, bytes]:
        with socket.create_connection(("127.0.0.1", self.port), timeout=timeout) as s:
            s.settimeout(timeout)
            s.sendall(raw_bytes)
            chunks = []
            while True:
                try:
                    buf = s.recv(65536)
                except socket.timeout:
                    break
                if not buf:
                    break
                chunks.append(buf)
        raw = b"".join(chunks)
        head, _, body = raw.partition(b"\r\n\r\n")
        head_text = head.decode("latin-1", errors="replace")
        first_line = head_text.splitlines()[0] if head_text else ""
        parts = first_line.split()
        status = int(parts[1]) if len(parts) >= 2 and parts[1].isdigit() else 0
        return status, head_text, body


def read_http_response(sock: socket.socket, timeout: float = 10.0) -> tuple[int, str, bytes]:
    sock.settimeout(timeout)
    chunks = []
    while True:
        try:
            buf = sock.recv(65536)
        except socket.timeout:
            break
        if not buf:
            break
        chunks.append(buf)
    raw = b"".join(chunks)
    head, _, body = raw.partition(b"\r\n\r\n")
    head_text = head.decode("latin-1", errors="replace")
    first_line = head_text.splitlines()[0] if head_text else ""
    parts = first_line.split()
    status = int(parts[1]) if len(parts) >= 2 and parts[1].isdigit() else 0
    return status, head_text, body


# ---------------------------------------------------------------------------
# Test runner
# ---------------------------------------------------------------------------

class Suite:
    def __init__(self, bin_path: str, filt: str = ""):
        self.bin_path = bin_path
        self.filt = filt
        self.passed = 0
        self.failed = 0
        self.failures: list[str] = []

    def run(self, name: str, fn: Any) -> None:
        if self.filt and self.filt not in name:
            return
        t0 = time.monotonic()
        try:
            fn()
            dt_ms = (time.monotonic() - t0) * 1000
            self.passed += 1
            print(f"PASS {name} ({dt_ms:.0f}ms)")
        except Exception as exc:
            dt_ms = (time.monotonic() - t0) * 1000
            self.failed += 1
            msg = f"{name}: {exc}"
            self.failures.append(msg)
            print(f"FAIL {name} ({dt_ms:.0f}ms): {exc}")


# ---------------------------------------------------------------------------
# Test groups
# ---------------------------------------------------------------------------

def make_tests(suite: Suite) -> None:
    # 1. Core S3 local-dev workflow
    def test_s3_core_workflow() -> None:
        with BloodFSServer(suite.bin_path, profile="s3") as srv:
            st, _, _ = srv.request("PUT", "/app-uploads")
            assert st == 200, f"CreateBucket got {st}"
            st, _, body = srv.request("GET", "/")
            assert st == 200 and "app-uploads" in xml_all_tag_text(body, "Name")
            st, _, _ = srv.request("HEAD", "/app-uploads")
            assert st == 200
            st, _, body = srv.request("GET", "/app-uploads", query="location=")
            assert st == 200 and (xml_tag_text(body, "LocationConstraint") in ("", None))

            # Put / Head / Get / Range / Copy / Conditional / Delete
            payload = b"hello local dev world! " * 100
            st, hdrs, _ = srv.request("PUT", "/app-uploads/docs/hello.txt", body=payload, headers={
                "Content-Type": "text/plain",
                "x-amz-meta-owner": "ci",
                "Content-MD5": base64.b64encode(hashlib.md5(payload).digest()).decode(),
            })
            assert st == 200 and "etag" in hdrs
            etag = hdrs["etag"]

            st, hdrs, body = srv.request("GET", "/app-uploads/docs/hello.txt")
            assert st == 200 and body == payload and hdrs.get("x-amz-meta-owner") == "ci"

            st, _, _ = srv.request("GET", "/app-uploads/docs/hello.txt", headers={"If-None-Match": etag})
            assert st == 304

            st, _, _ = srv.request("PUT", "/app-uploads/docs/hello.txt", body=b"x", headers={"If-None-Match": "*"})
            assert st == 412

            st, hdrs, body = srv.request("GET", "/app-uploads/docs/hello.txt", headers={"Range": "bytes=6-14"})
            assert st == 206 and body == payload[6:15]

            st, _, _ = srv.request("GET", "/app-uploads/docs/hello.txt", headers={"Range": "bytes=99999-100000"})
            assert st == 416

            # Bad Content-MD5 rejected
            st, _, body = srv.request("PUT", "/app-uploads/bad.txt", body=b"abc", headers={
                "Content-MD5": base64.b64encode(b"\x00" * 16).decode(),
            })
            assert st == 400 and xml_tag_text(body, "Code") == "BadDigest"

            # CopyObject with REPLACE metadata
            st, _, _ = srv.request("PUT", "/app-uploads/docs/copy.txt", headers={
                "x-amz-copy-source": "/app-uploads/docs/hello.txt",
                "x-amz-metadata-directive": "REPLACE",
                "x-amz-meta-copied": "yes",
            })
            assert st == 200
            st, hdrs, body = srv.request("GET", "/app-uploads/docs/copy.txt")
            assert st == 200 and body == payload and hdrs.get("x-amz-meta-copied") == "yes" and "x-amz-meta-owner" not in hdrs

            # ListObjectsV2 prefix + delimiter + pagination + v1
            for i in range(5):
                st, _, _ = srv.request("PUT", f"/app-uploads/items/f{i}.bin", body=f"v{i}".encode())
                assert st == 200
            st, _, body = srv.request("GET", "/app-uploads", query="list-type=2&delimiter=/")
            cp_prefixes = [p for p in xml_all_tag_text(body, "Prefix") if p]
            assert st == 200 and sorted(cp_prefixes) == ["docs/", "items/"], f"got {st} {cp_prefixes}"
            st, _, body = srv.request("GET", "/app-uploads", query="list-type=2&prefix=items/&max-keys=2")
            assert st == 200 and xml_tag_text(body, "IsTruncated") == "true"
            tok = xml_tag_text(body, "NextContinuationToken")
            assert tok
            st, _, body2 = srv.request("GET", "/app-uploads", query=f"list-type=2&prefix=items/&max-keys=10&continuation-token={uri_encode(tok)}")
            assert st == 200 and len(xml_all_tag_text(body2, "Key")) == 3

            # Virtual-host addressing (<bucket>.localhost)
            st, _, body = srv.request("GET", "/docs/hello.txt", host_header=f"app-uploads.localhost:{srv.port}")
            assert st == 200 and body == payload

            # DeleteBucket non-empty -> 409; DeleteObjects batch; DeleteBucket -> 204
            st, _, body = srv.request("DELETE", "/app-uploads")
            assert st == 409 and xml_tag_text(body, "Code") == "BucketNotEmpty"

            keys = ["docs/hello.txt", "docs/copy.txt"] + [f"items/f{i}.bin" for i in range(5)]
            del_xml = "<Delete>" + "".join(f"<Object><Key>{k}</Key></Object>" for k in keys) + "</Delete>"
            del_bytes = del_xml.encode()
            st, _, body = srv.request("POST", "/app-uploads", query="delete=", body=del_bytes, headers={
                "Content-MD5": base64.b64encode(hashlib.md5(del_bytes).digest()).decode(),
            })
            assert st == 200 and len(xml_all_tag_text(body, "Deleted")) == len(keys)
            st, _, _ = srv.request("DELETE", "/app-uploads")
            assert st == 204
            # Idempotent DeleteObject
            st, _, _ = srv.request("PUT", "/app-uploads")
            st, _, _ = srv.request("DELETE", "/app-uploads/does-not-exist")
            assert st == 204

    suite.run("s3.core_workflow", test_s3_core_workflow)

    # 2. Multipart + aws-chunked + checksums
    def test_multipart_and_chunked() -> None:
        with BloodFSServer(suite.bin_path, profile="s3") as srv:
            srv.request("PUT", "/mp-bucket")
            # aws-chunked PUT with trailing CRC32
            data = b"streamed-payload-" * 2000
            crc_val = base64.b64encode((zlib.crc32(data) & 0xFFFFFFFF).to_bytes(4, "big")).decode()
            wire = aws_chunked_encode(data, chunk_size=4096, trailers={"x-amz-checksum-crc32": crc_val})
            st, _, _ = srv.request("PUT", "/mp-bucket/chunked.bin", body=wire, payload_hash_override="STREAMING-UNSIGNED-PAYLOAD-TRAILER", headers={
                "Content-Encoding": "aws-chunked",
                "x-amz-decoded-content-length": str(len(data)),
                "x-amz-trailer": "x-amz-checksum-crc32",
            })
            assert st == 200, f"aws-chunked PUT got {st}"
            st, hdrs, got = srv.request("GET", "/mp-bucket/chunked.bin", headers={"x-amz-checksum-mode": "ENABLED"})
            assert st == 200 and got == data and hdrs.get("x-amz-checksum-crc32") == crc_val

            # Corrupt aws-chunked trailer rejected
            bad_crc = base64.b64encode(b"\xde\xad\xbe\xef").decode()
            wire_bad = aws_chunked_encode(data, chunk_size=4096, trailers={"x-amz-checksum-crc32": bad_crc})
            st, _, _ = srv.request("PUT", "/mp-bucket/bad-chunked.bin", body=wire_bad, payload_hash_override="STREAMING-UNSIGNED-PAYLOAD-TRAILER", headers={
                "Content-Encoding": "aws-chunked",
                "x-amz-decoded-content-length": str(len(data)),
                "x-amz-trailer": "x-amz-checksum-crc32",
            })
            assert st == 400

            # Multipart upload (2 parts, first part 5 MiB per S3 minimum, uploaded out of order, partNumber GET)
            st, _, body = srv.request("POST", "/mp-bucket/big.bin", query="uploads=")
            assert st == 200
            uid = xml_tag_text(body, "UploadId")
            assert uid
            p2 = b"B" * 1024
            p1 = b"A" * (5 * 1024 * 1024)
            st, h2, _ = srv.request("PUT", "/mp-bucket/big.bin", query=f"partNumber=2&uploadId={uid}", body=p2)
            assert st == 200
            st, h1, _ = srv.request("PUT", "/mp-bucket/big.bin", query=f"partNumber=1&uploadId={uid}", body=p1)
            assert st == 200
            st, _, body = srv.request("GET", "/mp-bucket/big.bin", query=f"uploadId={uid}")
            assert st == 200 and len(xml_all_tag_text(body, "PartNumber")) == 2
            complete_xml = (
                f"<CompleteMultipartUpload>"
                f"<Part><PartNumber>1</PartNumber><ETag>{h1['etag']}</ETag></Part>"
                f"<Part><PartNumber>2</PartNumber><ETag>{h2['etag']}</ETag></Part>"
                f"</CompleteMultipartUpload>"
            ).encode()
            st, _, resp_b = srv.request("POST", "/mp-bucket/big.bin", query=f"uploadId={uid}", body=complete_xml)
            assert st == 200, f"CompleteMultipartUpload got {st}: {resp_b!r}"
            st, _, got = srv.request("GET", "/mp-bucket/big.bin")
            assert st == 200 and got == p1 + p2
            st, _, got_p2 = srv.request("GET", "/mp-bucket/big.bin", query="partNumber=2")
            assert st == 206 and got_p2 == p2, f"partNumber=2 got {st} len={len(got_p2)}"

            # Abort multipart upload
            st, _, body = srv.request("POST", "/mp-bucket/aborted.bin", query="uploads=")
            uid2 = xml_tag_text(body, "UploadId")
            st, _, _ = srv.request("DELETE", "/mp-bucket/aborted.bin", query=f"uploadId={uid2}")
            assert st == 204

    suite.run("s3.multipart_and_aws_chunked", test_multipart_and_chunked)

    # 3. CORS + Auth + Presign + R2 vs S3 profile parity + port 9000 purity
    def test_cors_auth_profiles() -> None:
        with BloodFSServer(suite.bin_path, profile="s3") as srv:
            srv.request("PUT", "/corsb")
            cors_xml = (
                "<CORSConfiguration><CORSRule>"
                "<AllowedOrigin>https://app.example.test</AllowedOrigin>"
                "<AllowedMethod>GET</AllowedMethod><AllowedMethod>PUT</AllowedMethod>"
                "<AllowedHeader>*</AllowedHeader><MaxAgeSeconds>600</MaxAgeSeconds>"
                "</CORSRule></CORSConfiguration>"
            ).encode()
            st, _, _ = srv.request("PUT", "/corsb", query="cors=", body=cors_xml, headers={
                "Content-MD5": base64.b64encode(hashlib.md5(cors_xml).digest()).decode(),
            })
            assert st == 200
            st, hdrs, _ = srv.request("OPTIONS", "/corsb/obj", sign=False, headers={
                "Host": f"127.0.0.1:{srv.port}",
                "Origin": "https://app.example.test",
                "Access-Control-Request-Method": "PUT",
                "Access-Control-Request-Headers": "content-type",
            })
            assert st == 200 and hdrs.get("access-control-allow-origin") == "https://app.example.test"

            # Auth failures
            st, _, body = srv.request("GET", "/", access_key="wrong")
            assert st == 403 and xml_tag_text(body, "Code") == "InvalidAccessKeyId"
            st, _, body = srv.request("GET", "/", secret_key="wrong")
            assert st == 403 and xml_tag_text(body, "Code") == "SignatureDoesNotMatch"
            old_dt, old_ds = amz_timestamp(delta_s=-3600)
            st, _, body = srv.request("GET", "/", amz_date=old_dt, date_stamp=old_ds)
            assert st == 403 and xml_tag_text(body, "Code") == "RequestTimeTooSkewed"

            # Presigned PUT + GET + expired (s3 -> AccessDenied)
            srv.request("PUT", "/corsb/p.txt", body=b"presign-ok")
            q_url = presign_url(srv.port, "GET", "/corsb/p.txt", srv.access_key, srv.secret_key, srv.region, expires=60)
            p_path, p_query = q_url.split("?", 1)
            st, _, body = srv.request("GET", p_path, query=p_query, sign=False, headers={"Host": f"127.0.0.1:{srv.port}"})
            assert st == 200 and body == b"presign-ok"
            exp_url = presign_url(srv.port, "GET", "/corsb/p.txt", srv.access_key, srv.secret_key, srv.region, expires=1, delta_s=-120)
            ep_path, ep_query = exp_url.split("?", 1)
            st, _, body = srv.request("GET", ep_path, query=ep_query, sign=False, headers={"Host": f"127.0.0.1:{srv.port}"})
            assert st == 403 and xml_tag_text(body, "Code") == "AccessDenied"

            # Port 9000 purity + unsupported 501 subresources
            for p in ("/_healthz", "/health", "/metrics", "/minio/health/live"):
                st, hdrs, body = srv.request("GET", p)
                assert st in (403, 404) and xml_tag_text(body, "Code") is not None, f"{p} returned {st} non-XML"
            for sub in ("acl", "policy", "versioning", "tagging", "lifecycle", "encryption"):
                st, _, body = srv.request("GET", "/corsb", query=f"{sub}=")
                assert st == 501 and xml_tag_text(body, "Code") == "NotImplemented", f"?{sub} got {st}"

            # CRLF injection guard on response-* overrides
            st, _, _ = srv.request("GET", "/corsb/p.txt", query="response-content-type=text/plain%0d%0aX-Injected:1")
            assert st == 400

            # S3 metadata cap (2048 bytes)
            st, _, _ = srv.request("PUT", "/corsb/m.txt", body=b"ok", headers={"x-amz-meta-k": "x" * 2050})
            assert st == 400

        with BloodFSServer(suite.bin_path, profile="r2") as srv:
            srv.request("PUT", "/r2b")
            st, _, body = srv.request("GET", "/r2b", query="location=")
            assert st == 200 and xml_tag_text(body, "LocationConstraint") == "auto"
            # R2 rejects ACL / expected-bucket-owner with 501
            st, _, body = srv.request("PUT", "/r2b/a.txt", body=b"hi", headers={"x-amz-acl": "private"})
            assert st == 501 and xml_tag_text(body, "Code") == "NotImplemented"
            st, _, body = srv.request("HEAD", "/r2b", headers={"x-amz-expected-bucket-owner": "123456789012"})
            assert st == 501, f"expected 501 for expected-bucket-owner on r2, got {st}"
            # R2 allows 8 KiB metadata (and rejects > 8 KiB)
            st, _, _ = srv.request("PUT", "/r2b/m.txt", body=b"ok", headers={"x-amz-meta-k": "x" * 4000})
            assert st == 200
            st, _, _ = srv.request("PUT", "/r2b/m2.txt", body=b"ok", headers={"x-amz-meta-k": "x" * 8200})
            assert st == 400
            # R2 expired presign -> ExpiredRequest
            srv.request("PUT", "/r2b/p.txt", body=b"hi")
            exp_url = presign_url(srv.port, "GET", "/r2b/p.txt", srv.access_key, srv.secret_key, "auto", expires=1, delta_s=-120)
            ep_path, ep_query = exp_url.split("?", 1)
            st, _, body = srv.request("GET", ep_path, query=ep_query, sign=False, headers={"Host": f"127.0.0.1:{srv.port}"})
            assert st == 403 and xml_tag_text(body, "Code") == "ExpiredRequest"

    suite.run("s3_r2.cors_auth_profiles_purity", test_cors_auth_profiles)

    # 4. Aggregate in-flight upload cap (Issue #14) + slow/paused uploads + read liveness + recovery
    def test_inflight_cap_and_read_liveness() -> None:
        max_body = 4 * 1024 * 1024
        max_inflight = 8 * 1024 * 1024
        with BloodFSServer(
            suite.bin_path,
            extra_args=["--max-body-bytes", str(max_body), "--max-inflight-bytes", str(max_inflight)],
        ) as srv:
            srv.request("PUT", "/cap")
            srv.request("PUT", "/cap/probe.txt", body=b"alive")

            # Open 2 paused 4 MiB PUTs (fills exact 8 MiB budget)
            held: list[socket.socket] = []
            try:
                for i in range(2):
                    s = socket.create_connection(("127.0.0.1", srv.port), timeout=5)
                    hdr = (
                        f"PUT /cap/slow-{i}.bin HTTP/1.1\r\n"
                        f"Host: 127.0.0.1:{srv.port}\r\n"
                        f"Connection: close\r\n"
                        f"Content-Length: {max_body}\r\n\r\n"
                    ).encode("ascii")
                    s.sendall(hdr)
                    held.append(s)
                time.sleep(0.15)

                # 3rd..6th concurrent 4 MiB PUTs MUST be rejected immediately with 503 SlowDown
                for i in range(2, 6):
                    s = socket.create_connection(("127.0.0.1", srv.port), timeout=5)
                    hdr = (
                        f"PUT /cap/slow-{i}.bin HTTP/1.1\r\n"
                        f"Host: 127.0.0.1:{srv.port}\r\n"
                        f"Connection: close\r\n"
                        f"Content-Length: {max_body}\r\n\r\n"
                    ).encode("ascii")
                    s.sendall(hdr)
                    status, head_text, body = read_http_response(s, timeout=3)
                    s.close()
                    assert status == 503, f"expected 503 SlowDown for upload {i}, got {status}: {head_text}"
                    assert xml_tag_text(body, "Code") == "SlowDown", f"unexpected body: {body!r}"
                    assert "retry-after: 1" in head_text.lower()

                # Read path must remain completely responsive while upload budget is full!
                st, _, body = srv.request("GET", "/cap/probe.txt")
                assert st == 200 and body == b"alive"

                # Oversized Content-Length (> max_body) gets immediate 413 EntityTooLarge
                st, head_text, body = srv.raw_send_and_read(
                    (
                        f"PUT /cap/huge.bin HTTP/1.1\r\n"
                        f"Host: 127.0.0.1:{srv.port}\r\n"
                        f"Content-Length: {max_body + 1}\r\n\r\n"
                    ).encode("ascii")
                )
                assert st == 413 and xml_tag_text(body, "Code") == "EntityTooLarge"

                # Conflicting duplicate Content-Length gets immediate 400
                st, _, _ = srv.raw_send_and_read(
                    (
                        f"PUT /cap/dup.bin HTTP/1.1\r\n"
                        f"Host: 127.0.0.1:{srv.port}\r\n"
                        f"Content-Length: 10\r\n"
                        f"Content-Length: 20\r\n\r\n"
                    ).encode("ascii")
                )
                assert st == 400

                # Transfer-Encoding: chunked together with Content-Length is rejected (RFC 9112 §6.1)
                st, _, body = srv.raw_send_and_read(
                    (
                        f"PUT /cap/te-cl.bin HTTP/1.1\r\n"
                        f"Host: 127.0.0.1:{srv.port}\r\n"
                        f"Connection: close\r\n"
                        f"Transfer-Encoding: chunked\r\n"
                        f"Content-Length: 5\r\n\r\n"
                        f"0\r\n\r\n"
                    ).encode("ascii")
                )
                assert st == 400, f"expected 400 for TE+CL, got {st}: {body!r}"

                # Finish the 2 held uploads (unsigned dummy body -> 403 after handle runs, releasing budget!)
                payload_4m = b"Z" * max_body
                for s in held:
                    s.sendall(payload_4m)
                    st, _, _ = read_http_response(s, timeout=10)
                    s.close()
                    assert st in (200, 403), f"expected completed handler response, got {st}"
                held.clear()

                # Budget MUST be completely released now: a fresh signed 4 MiB upload succeeds!
                st, _, _ = srv.request("PUT", "/cap/after.bin", body=payload_4m)
                assert st == 200, f"post-release upload failed: {st}"
            finally:
                for s in held:
                    s.close()

    suite.run("resilience.inflight_cap_and_read_liveness", test_inflight_cap_and_read_liveness)

    # 5. aws-chunked 2x reservation + chunked TE + UI listener shares the same aggregate cap
    def test_aws_chunked_and_ui_share_cap() -> None:
        max_body = 4 * 1024 * 1024
        max_inflight = 8 * 1024 * 1024
        with BloodFSServer(
            suite.bin_path,
            ui=True,
            extra_args=["--max-body-bytes", str(max_body), "--max-inflight-bytes", str(max_inflight)],
        ) as srv:
            st, _, _ = srv.request("PUT", "/cap-two")
            assert st == 200
            # One 4 MiB aws-chunked upload reserves 2x = 8 MiB (full budget)
            s1 = socket.create_connection(("127.0.0.1", srv.port), timeout=5)
            try:
                s1.sendall((
                    f"PUT /cap-two/stream1 HTTP/1.1\r\n"
                    f"Host: 127.0.0.1:{srv.port}\r\n"
                    f"Connection: close\r\n"
                    f"Content-Encoding: aws-chunked\r\n"
                    f"Content-Length: {max_body}\r\n\r\n"
                ).encode("ascii"))
                time.sleep(0.15)

                # A 2nd Transfer-Encoding: chunked PUT on S3 port must get 503 SlowDown
                st, _, body = srv.raw_send_and_read((
                    f"PUT /cap-two/stream2 HTTP/1.1\r\n"
                    f"Host: 127.0.0.1:{srv.port}\r\n"
                    f"Connection: close\r\n"
                    f"Transfer-Encoding: chunked\r\n\r\n"
                ).encode("ascii"))
                assert st == 503 and xml_tag_text(body, "Code") == "SlowDown", f"chunked got {st}: {body!r}"

                # A PUT/POST on the UI port (9001) shares the same budget and must ALSO get 503 JSON
                with socket.create_connection(("127.0.0.1", srv.ui_port), timeout=5) as su:
                    su.sendall((
                        f"POST /api/object HTTP/1.1\r\n"
                        f"Host: 127.0.0.1:{srv.ui_port}\r\n"
                        f"Connection: close\r\n"
                        f"Content-Length: 1024\r\n\r\n"
                    ).encode("ascii"))
                    st_ui, _, body_ui = read_http_response(su, timeout=3)
                assert st_ui == 503 and b"SlowDown" in body_ui, f"UI bypass got {st_ui}: {body_ui!r}"

                # Finish s1 to release budget
                s1.sendall(b"X" * max_body)
                read_http_response(s1, timeout=10)
            finally:
                s1.close()

            st, _, _ = srv.request("PUT", "/cap-two/small.txt", body=b"ok")
            assert st == 200

    suite.run("resilience.aws_chunked_2x_and_ui_shared_cap", test_aws_chunked_and_ui_share_cap)

    # 6. 16x 16 MiB concurrent upload burst under a 32 MiB cap (mirrors reported 16x64 MiB CI case)
    def test_concurrent_16_large_uploads_bounded_memory() -> None:
        max_body = 16 * 1024 * 1024
        max_inflight = 32 * 1024 * 1024
        payload = os.urandom(65536) * (max_body // 65536)  # 16 MiB
        with BloodFSServer(
            suite.bin_path,
            extra_args=["--max-body-bytes", str(max_body), "--max-inflight-bytes", str(max_inflight)],
        ) as srv:
            srv.request("PUT", "/burst")
            pid = srv.proc.pid if srv.proc else 0
            peak_rss = 0
            stop_mon = threading.Event()

            def monitor() -> None:
                nonlocal peak_rss
                while not stop_mon.is_set():
                    rss = process_rss_bytes(pid)
                    if rss > peak_rss:
                        peak_rss = rss
                    time.sleep(0.02)

            t = threading.Thread(target=monitor, daemon=True)
            t.start()

            def upload(i: int) -> int:
                try:
                    st, _, _ = srv.request("PUT", f"/burst/f{i}.bin", body=payload, payload_hash_override="UNSIGNED-PAYLOAD", timeout=30)
                    return st
                except OSError:
                    return 503

            with concurrent.futures.ThreadPoolExecutor(max_workers=16) as pool:
                statuses = list(pool.map(upload, range(16)))
            stop_mon.set()
            t.join(timeout=2)

            ok_count = statuses.count(200)
            slow_count = statuses.count(503)
            assert ok_count >= 1, f"no uploads succeeded: {statuses}"
            assert ok_count + slow_count == 16, f"unexpected statuses: {statuses}"
            assert slow_count >= 1, f"expected cap to reject some concurrent uploads, got {statuses}"
            # 16 x 16 MiB = 256 MiB raw; with 32 MiB cap + memory-mode stored objects, peak must stay reasonable
            # Use disk mode for strict RSS proof:
            del statuses

        # Same 16x16 MiB burst on disk mode to verify RSS stays far below 16 x 16 MiB = 256 MiB
        tmp = tempfile.mkdtemp(prefix="bloodfs-burst-")
        try:
            with BloodFSServer(
                suite.bin_path,
                data_dir=tmp,
                extra_args=["--max-body-bytes", str(max_body), "--max-inflight-bytes", str(max_inflight), "--durability", "relaxed"],
            ) as srv:
                srv.request("PUT", "/burst")
                pid = srv.proc.pid if srv.proc else 0
                peak_rss = 0
                stop_mon = threading.Event()

                def monitor2() -> None:
                    nonlocal peak_rss
                    while not stop_mon.is_set():
                        rss = process_rss_bytes(pid)
                        if rss > peak_rss:
                            peak_rss = rss
                        time.sleep(0.02)

                t = threading.Thread(target=monitor2, daemon=True)
                t.start()

                def upload2(i: int) -> int:
                    try:
                        st, _, _ = srv.request("PUT", f"/burst/f{i}.bin", body=payload, payload_hash_override="UNSIGNED-PAYLOAD", timeout=30)
                        return st
                    except OSError:
                        return 503

                with concurrent.futures.ThreadPoolExecutor(max_workers=16) as pool:
                    statuses = list(pool.map(upload2, range(16)))
                stop_mon.set()
                t.join(timeout=2)

                assert statuses.count(200) >= 1 and statuses.count(200) + statuses.count(503) == 16, statuses
                # Raw burst is 256 MiB; capped at 32 MiB in-flight, disk mode must stay well below 200 MiB
                assert peak_rss < 200 * 1024 * 1024, f"disk-mode peak RSS too high: {peak_rss / (1024*1024):.1f} MiB"
                st, _, _ = srv.request("PUT", "/burst/final.bin", body=b"ok")
                assert st == 200
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    suite.run("resilience.burst_16x16m_bounded_memory", test_concurrent_16_large_uploads_bounded_memory)

    # 7. High-concurrency small-object stress (no regression / zero contention from upload cap)
    def test_high_concurrency_small_objects() -> None:
        with BloodFSServer(suite.bin_path) as srv:
            st, _, _ = srv.request("PUT", "/fast")
            assert st == 200
            body_1k = b"a" * 1024
            host = f"127.0.0.1:{srv.port}"

            def worker(i: int) -> None:
                conn = http.client.HTTPConnection("127.0.0.1", srv.port, timeout=15)
                try:
                    for j in range(10):
                        key = f"/fast/w{i}-{j}.txt"
                        for method, payload in (("PUT", body_1k), ("GET", b""), ("HEAD", b""), ("DELETE", b"")):
                            hdrs = sigv4_sign_headers(
                                method=method, path=key, query="", headers={}, payload=payload,
                                access_key=srv.access_key, secret_key=srv.secret_key,
                                region=srv.region, host=host,
                            )
                            conn.request(method, key, body=payload if payload else None, headers=hdrs)
                            resp = conn.getresponse()
                            data = resp.read()
                            if method == "PUT":
                                assert resp.status == 200, f"PUT {key} got {resp.status}"
                            elif method == "GET":
                                assert resp.status == 200 and data == body_1k
                            elif method == "HEAD":
                                assert resp.status == 200
                            else:
                                assert resp.status == 204
                finally:
                    conn.close()

            with concurrent.futures.ThreadPoolExecutor(max_workers=24) as pool:
                list(pool.map(worker, range(24)))

    suite.run("stress.small_objects_c24", test_high_concurrency_small_objects)

    # 8. Web UI security, masking, CSRF, live log ring
    def test_web_ui_security_and_api() -> None:
        with BloodFSServer(suite.bin_path, ui=True, secret_key="super-secret-value") as srv:
            srv.request("PUT", "/uib")
            srv.request("PUT", "/uib/note.txt", body=b"ui-hello")
            conn = http.client.HTTPConnection("127.0.0.1", srv.ui_port, timeout=5)
            try:
                conn.request("GET", "/")
                r = conn.getresponse()
                html = r.read().decode("utf-8", errors="replace")
                hdrs = {k.lower(): v for k, v in r.getheaders()}
                assert r.status == 200 and "bloodfs-csrf" in html
                assert "super-secret-value" not in html
                assert "x-content-type-options" in hdrs

                conn.request("GET", "/api/state")
                r = conn.getresponse()
                state = json.loads(r.read())
                assert r.status == 200 and "super-secret-value" not in json.dumps(state)
                assert state["secretKeyMasked"] != "super-secret-value"
                assert state["bucketCount"] == 1 and state["objectCount"] == 1

                conn.request("GET", "/api/logs")
                r = conn.getresponse()
                logs = json.loads(r.read())
                assert r.status == 200 and len(logs.get("entries", [])) >= 2

                # Mutation without CSRF MUST fail (403)
                conn.request("POST", "/api/buckets", body=b'{"name":"nope"}', headers={"Content-Type": "application/json"})
                r = conn.getresponse()
                r.read()
                assert r.status == 403, f"expected CSRF 403, got {r.status}"
            finally:
                conn.close()

    suite.run("ui.security_masking_csrf_logs", test_web_ui_security_and_api)

    # 9. Disk durability + clean restart + WAL compaction + lock exit 4
    def test_persistence_and_lock() -> None:
        tmp = tempfile.mkdtemp(prefix="bloodfs-persist-")
        try:
            data = b"persistent-data-" * 500
            with BloodFSServer(suite.bin_path, data_dir=tmp, extra_args=["--durability", "ordered"]) as srv:
                st, _, _ = srv.request("PUT", "/persist-b")
                assert st == 200
                st, _, _ = srv.request("PUT", "/persist-b/item.bin", body=data, headers={"x-amz-meta-tag": "keep"})
                assert st == 200
                # Second server on same data dir MUST fail with exit 4
                env = {k: v for k, v in os.environ.items() if not k.startswith("BLOODFS_")}
                p2 = subprocess.run([
                    suite.bin_path, "serve", "--data-dir", tmp, "--port", str(free_port()), "--no-ui",
                ], env=env, capture_output=True, timeout=5)
                assert p2.returncode == 4, f"expected exit 4 for locked dir, got {p2.returncode}"

            # Clean shutdown should leave index.json intact
            assert (Path(tmp) / "index.json").exists()
            with BloodFSServer(suite.bin_path, data_dir=tmp, extra_args=["--durability", "ordered"]) as srv:
                st, hdrs, got = srv.request("GET", "/persist-b/item.bin")
                assert st == 200 and got == data and hdrs.get("x-amz-meta-tag") == "keep"
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    suite.run("store.persistence_wal_and_lock", test_persistence_and_lock)

    # 10. CLI JSON contracts and config validation
    def test_cli_contracts_and_validation() -> None:
        env = {k: v for k, v in os.environ.items() if not k.startswith("BLOODFS_")}
        tmp = tempfile.mkdtemp(prefix="bloodfs-cli-")
        try:
            env["HOME"] = tmp
            for cmd in (["version", "--json"], ["doctor", "--json", "--data-dir", tmp], ["contract", "--json"]):
                res = subprocess.run([suite.bin_path, *cmd], env=env, capture_output=True, text=True, timeout=10)
                assert res.returncode == 0, f"{cmd} failed ({res.returncode}): {res.stderr}"
                doc = json.loads(res.stdout)
                if cmd[0] == "contract":
                    assert doc["limits"]["maxInflightBytesDefault"] == 268435456
                    assert doc["limits"]["maxConnsDefault"] == 1024
                    assert "BLOODFS_MAX_INFLIGHT_BYTES" in doc["envVars"]
                    assert "BLOODFS_MAX_CONNS" in doc["envVars"]

            for bad in (
                ["serve", "--max-inflight-bytes=0"],
                ["serve", "--max-body-bytes=4096", "--max-inflight-bytes=1024"],
                ["serve", "--max-conns=0"],
                ["serve", "--durability=bogus"],
                ["unknown-cmd"],
            ):
                res = subprocess.run([suite.bin_path, *bad], env=env, capture_output=True, text=True, timeout=5)
                assert res.returncode == 2, f"{bad} expected exit 2, got {res.returncode}"
        finally:
            shutil.rmtree(tmp, ignore_errors=True)

    suite.run("cli.contracts_and_validation", test_cli_contracts_and_validation)


def main() -> int:
    parser = argparse.ArgumentParser(description="BloodFS local-dev & resilience test suite")
    parser.add_argument("--bin", default="./bloodfs", help="Path to compiled bloodfs binary")
    parser.add_argument("--filter", default="", help="Substring filter for test names")
    args = parser.parse_args()

    if not Path(args.bin).is_file():
        print(f"error: binary not found: {args.bin}", file=sys.stderr)
        return 2

    suite = Suite(args.bin, args.filter)
    make_tests(suite)
    print(f"\n---- summary: {suite.passed} passed, {suite.failed} failed ----")
    if suite.failures:
        for f in suite.failures:
            print(f"  - {f}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
