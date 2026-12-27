#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 BloodFS contributors
"""BloodFS vs shyim/local-s3 Docker-vs-Docker benchmark harness.

Stdlib-only (Python 3.8+): a small SigV4 HTTP client over ``http.client`` drives
both servers through the exact same transport (keep-alive connections, raw
payloads, SHA-256 payload hashes). The ``aws`` CLI v2 is optional and used only
for the AWS CLI compatibility rows of the feature matrix.

Subcommands:
  run     run the benchmark suite and write JSON + Markdown reports
  report  regenerate RESULTS.md / COMPARISON-DRAFT.md from an existing JSON file
  doctor  print environment and prerequisite checks

Typical use is through ``./benchmarks/run.sh`` (image pull/build/fallback logic
lives there); ``bench.py run`` can also be called directly when images exist.
"""

from __future__ import annotations

import argparse
import base64
import datetime as _dt
import hashlib
import hmac
import http.client
import json
import os
import platform
import re
import shutil
import socket
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import xml.etree.ElementTree as ET
from pathlib import Path

HARNESS_VERSION = "1.0.0"

BENCH_DIR = Path(__file__).resolve().parent
REPO_ROOT = BENCH_DIR.parent
DEFAULT_RESULTS_DIR = BENCH_DIR / "results"
DEFAULT_RESULTS_MD = BENCH_DIR / "RESULTS.md"
DEFAULT_COMPARISON_MD = BENCH_DIR / "COMPARISON-DRAFT.md"

DEFAULT_BLOODFS_IMAGE = "ghcr.io/lohitcode/bloodfs:dev"
DEFAULT_LOCAL_S3_IMAGE = "ghcr.io/shyim/local-s3:latest"

DEFAULT_BLOODFS_PORT = 19000
DEFAULT_LOCAL_S3_PORT = 19001
AUX_PORT_OFFSET = 10

ACCESS_KEY = "benchkey"
SECRET_KEY = "benchsecret"
BENCH_BUCKET = "bench"
CORS_ORIGIN = "http://localhost:3000"
DEFAULT_REGION = "us-east-1"
CONTAINER_CPUS = "2"
CONTAINER_MEMORY = "1g"
STARTUP_RUNS = 5
IDLE_SECONDS = 5.0
SAMPLER_INTERVAL = 1.5  # nominal seconds per `docker stats --no-stream` sample (back-to-back calls)
SETTLE_SECONDS = 3.0

MiB = 1024 * 1024
KiB = 1024


# --------------------------------------------------------------------------- #
# Small utilities
# --------------------------------------------------------------------------- #

class BenchError(RuntimeError):
    """Fatal, user-facing benchmark error."""


def log(msg: str) -> None:
    print(f"[bench {time.strftime('%H:%M:%S')}] {msg}", flush=True)


def utc_now() -> _dt.datetime:
    return _dt.datetime.now(_dt.timezone.utc)


def iso(dt: _dt.datetime) -> str:
    return dt.replace(microsecond=0).isoformat().replace("+00:00", "Z")


def run_cmd(cmd, timeout=60, env=None, shell=False, cwd=None):
    try:
        return subprocess.run(
            cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, stdin=subprocess.DEVNULL,
            timeout=timeout, env=env, shell=shell, cwd=cwd, text=True, errors="replace",
        )
    except subprocess.TimeoutExpired as e:
        return subprocess.CompletedProcess(
            cmd, 124, e.stdout if isinstance(e.stdout, str) else "", f"timeout after {timeout}s"
        )
    except FileNotFoundError as e:
        return subprocess.CompletedProcess(cmd, 127, "", str(e))


def snippet(data, limit=160) -> str:
    if data is None:
        return ""
    if isinstance(data, bytes):
        text = data[:limit].decode("utf-8", "replace")
    else:
        text = str(data)[:limit]
    return " ".join(text.split())


def parse_size(text: str):
    """Parse Docker-style sizes: '5.613MiB', '1GiB', '0B', '25.7MB'."""
    if not text:
        return None
    m = re.match(r"^\s*([0-9]+(?:\.[0-9]+)?)\s*([a-zA-Z]*)\s*$", text)
    if not m:
        return None
    value = float(m.group(1))
    unit = m.group(2) or "B"
    factors = {
        "b": 1, "B": 1,
        "k": 1000, "kb": 1000, "kB": 1000, "KB": 1000, "K": 1000,
        "m": 1000 ** 2, "mb": 1000 ** 2, "MB": 1000 ** 2, "M": 1000 ** 2,
        "g": 1000 ** 3, "gb": 1000 ** 3, "GB": 1000 ** 3, "G": 1000 ** 3,
        "kib": KiB, "KiB": KiB, "Ki": KiB,
        "mib": MiB, "MiB": MiB, "Mi": MiB,
        "gib": 1024 ** 3, "GiB": 1024 ** 3, "Gi": 1024 ** 3,
        "tib": 1024 ** 4, "TiB": 1024 ** 4, "Ti": 1024 ** 4,
    }
    factor = factors.get(unit) or factors.get(unit.lower())
    if factor is None:
        return None
    return int(round(value * factor))


def percentile(sorted_values, pct):
    if not sorted_values:
        return None
    if len(sorted_values) == 1:
        return sorted_values[0]
    import math
    rank = max(0, math.ceil(pct / 100.0 * len(sorted_values)) - 1)
    return sorted_values[min(rank, len(sorted_values) - 1)]


# --------------------------------------------------------------------------- #
# XML helpers (namespace-agnostic)
# --------------------------------------------------------------------------- #

def xml_parse(body):
    try:
        return ET.fromstring(body)
    except ET.ParseError:
        return None


def _local(tag: str) -> str:
    return tag.rsplit("}", 1)[-1]


def xml_all(elem, name):
    if elem is None:
        return []
    return [e for e in elem.iter() if _local(e.tag) == name]


def xml_find(elem, name):
    items = xml_all(elem, name)
    return items[0] if items else None


def xml_text(elem, name):
    e = xml_find(elem, name)
    return e.text.strip() if e is not None and e.text else None


def xml_texts(elem, name):
    return [e.text.strip() for e in xml_all(elem, name) if e.text is not None]


# --------------------------------------------------------------------------- #
# SigV4 + minimal S3 HTTP client (stdlib only)
# --------------------------------------------------------------------------- #

def _hmac(key: bytes, msg: str) -> bytes:
    return hmac.new(key, msg.encode("utf-8"), hashlib.sha256).digest()


def _signing_key(secret: str, datestamp: str, region: str, service: str = "s3") -> bytes:
    k = ("AWS4" + secret).encode("utf-8")
    for part in (datestamp, region, service, "aws4_request"):
        k = _hmac(k, part)
    return k


def _uri_encode(value, safe="-_.~") -> str:
    return urllib.parse.quote(str(value), safe=safe)


def canonical_uri(path: str) -> str:
    if not path.startswith("/"):
        path = "/" + path
    return "/".join(_uri_encode(seg) for seg in path.split("/"))


class Resp:
    __slots__ = ("status", "headers", "body")

    def __init__(self, status: int, headers: dict, body: bytes):
        self.status = status
        self.headers = headers  # lower-cased keys
        self.body = body

    def header(self, name: str, default=""):
        return self.headers.get(name.lower(), default)


class S3Client:
    """Minimal S3 client: SigV4 header auth, presigned URLs, keep-alive."""

    def __init__(self, host, port, access_key=ACCESS_KEY, secret_key=SECRET_KEY,
                 region=DEFAULT_REGION, timeout=120.0):
        self.host = host
        self.port = int(port)
        self.access_key = access_key
        self.secret_key = secret_key
        self.region = region
        self.timeout = timeout
        self._conn = None

    def close(self):
        if self._conn is not None:
            try:
                self._conn.close()
            except Exception:
                pass
            self._conn = None

    def _connection(self):
        if self._conn is None:
            self._conn = http.client.HTTPConnection(self.host, self.port, timeout=self.timeout)
        return self._conn

    def _sign(self, method, path, query, headers, payload_hash, region, access_key, secret_key,
              amzdate, datestamp):
        # NOTE: amzdate/datestamp MUST be the same values placed in the x-amz-date header,
        # otherwise requests crossing a second boundary fail with SignatureDoesNotMatch.
        hdrs = {k.lower(): " ".join(str(v).strip().split()) for k, v in headers.items()}
        c_uri = canonical_uri(path)
        pairs = sorted((_uri_encode(k), _uri_encode(v)) for k, v in query)
        c_query = "&".join(f"{k}={v}" for k, v in pairs)
        signed = sorted(hdrs.keys())
        c_headers = "".join(f"{k}:{hdrs[k]}\n" for k in signed)
        signed_headers = ";".join(signed)
        creq = "\n".join([method, c_uri, c_query, c_headers, signed_headers, payload_hash])
        scope = f"{datestamp}/{region}/s3/aws4_request"
        sts = "\n".join([
            "AWS4-HMAC-SHA256", amzdate, scope,
            hashlib.sha256(creq.encode("utf-8")).hexdigest(),
        ])
        sig = hmac.new(_signing_key(secret_key, datestamp, region), sts.encode("utf-8"), hashlib.sha256).hexdigest()
        hdrs["authorization"] = (
            f"AWS4-HMAC-SHA256 Credential={access_key}/{scope}, "
            f"SignedHeaders={signed_headers}, Signature={sig}"
        )
        target = c_uri + ("?" + c_query if c_query else "")
        return hdrs, target

    def request(self, method, path, query=None, headers=None, body=b"", sign=True,
                region=None, host_header=None, access_key=None, secret_key=None, retry=True):
        query = list(query or [])
        body = body or b""
        region = region or self.region
        hdrs = {k.lower(): str(v) for k, v in (headers or {}).items()}
        hdrs["host"] = host_header or f"{self.host}:{self.port}"
        if sign:
            payload_hash = hashlib.sha256(body).hexdigest()
            now = utc_now()
            amzdate = now.strftime("%Y%m%dT%H%M%SZ")
            datestamp = now.strftime("%Y%m%d")
            hdrs["x-amz-date"] = amzdate
            hdrs["x-amz-content-sha256"] = payload_hash
            hdrs, target = self._sign(
                method, path, query, hdrs, payload_hash, region,
                access_key or self.access_key, secret_key or self.secret_key,
                amzdate, datestamp,
            )
        else:
            c_uri = canonical_uri(path)
            pairs = sorted((_uri_encode(k), _uri_encode(v)) for k, v in query)
            target = c_uri + ("?" + "&".join(f"{k}={v}" for k, v in pairs) if pairs else "")
        attempts = 2 if retry else 1
        last_exc = None
        for attempt in range(attempts):
            conn = self._connection()
            try:
                conn.putrequest(method, target, skip_host=True, skip_accept_encoding=True)
                send_headers = dict(hdrs)
                if body or method in ("PUT", "POST"):
                    send_headers["content-length"] = str(len(body))
                for k, v in send_headers.items():
                    conn.putheader(k, v)
                conn.endheaders()
                if body:
                    conn.send(body)
                resp = conn.getresponse()
                data = resp.read()
                rh = {k.lower(): v for k, v in resp.getheaders()}
                if resp.will_close:
                    self.close()
                return Resp(resp.status, rh, data)
            except (http.client.HTTPException, ConnectionError, BrokenPipeError, OSError) as e:
                last_exc = e
                self.close()
                # Do not retry read timeouts (they would double wall time).
                if isinstance(e, (TimeoutError, socket.timeout)):
                    raise
                if attempt + 1 >= attempts:
                    raise
        raise last_exc  # pragma: no cover

    def presign(self, method, path, expires=300, region=None, host_header=None):
        """Return a SigV4 query-presigned URL (UNSIGNED-PAYLOAD)."""
        region = region or self.region
        now = utc_now()
        amzdate = now.strftime("%Y%m%dT%H%M%SZ")
        datestamp = now.strftime("%Y%m%d")
        host = host_header or f"{self.host}:{self.port}"
        scope = f"{datestamp}/{region}/s3/aws4_request"
        pairs = [
            ("X-Amz-Algorithm", "AWS4-HMAC-SHA256"),
            ("X-Amz-Credential", f"{self.access_key}/{scope}"),
            ("X-Amz-Date", amzdate),
            ("X-Amz-Expires", str(int(expires))),
            ("X-Amz-SignedHeaders", "host"),
        ]
        c_query = "&".join(f"{_uri_encode(k)}={_uri_encode(v)}" for k, v in sorted(pairs))
        c_uri = canonical_uri(path)
        creq = "\n".join([method, c_uri, c_query, f"host:{host}\n", "host", "UNSIGNED-PAYLOAD"])
        sts = "\n".join([
            "AWS4-HMAC-SHA256", amzdate, scope,
            hashlib.sha256(creq.encode("utf-8")).hexdigest(),
        ])
        sig = hmac.new(_signing_key(self.secret_key, datestamp, region), sts.encode("utf-8"), hashlib.sha256).hexdigest()
        return f"http://{host}{c_uri}?{c_query}&X-Amz-Signature={sig}"


def http_request(host, port, method, target, headers=None, body=b"", timeout=15.0) -> Resp:
    """Plain (unsigned) HTTP request; used for presigned URLs, OPTIONS, UI/health."""
    conn = http.client.HTTPConnection(host, int(port), timeout=timeout)
    try:
        conn.request(method, target, body=body, headers=headers or {})
        resp = conn.getresponse()
        data = resp.read()
        rh = {k.lower(): v for k, v in resp.getheaders()}
        return Resp(resp.status, rh, data)
    finally:
        conn.close()


def anon_get(host, port, path, headers=None, timeout=10.0) -> Resp:
    try:
        return http_request(host, port, "GET", path, headers=headers, timeout=timeout)
    except Exception as e:
        return Resp(0, {}, f"{type(e).__name__}: {e}".encode())


# --------------------------------------------------------------------------- #
# Docker helpers
# --------------------------------------------------------------------------- #

def docker_ok() -> bool:
    r = run_cmd(["docker", "info", "--format", "{{.ServerVersion}}"], timeout=15)
    return r.returncode == 0


def docker_image_exists(ref: str) -> bool:
    r = run_cmd(["docker", "image", "inspect", ref], timeout=20)
    return r.returncode == 0


def docker_rm(container: str) -> None:
    if container:
        run_cmd(["docker", "rm", "-f", container], timeout=30)


def docker_logs_tail(container: str, lines: int = 15) -> str:
    r = run_cmd(["docker", "logs", "--tail", str(lines), container], timeout=15)
    return snippet((r.stdout or "") + " " + (r.stderr or ""), 600)


def docker_stats(container: str):
    """One `docker stats --no-stream` sample (takes ~1 s on Docker Desktop)."""
    if not container:
        return None
    r = run_cmd(["docker", "stats", "--no-stream", "--format", "{{json .}}", container], timeout=40)
    if r.returncode != 0 or not r.stdout.strip():
        return None
    try:
        d = json.loads(r.stdout.strip().splitlines()[-1])
    except Exception:
        return None
    mem_raw = d.get("MemUsage", "") or ""
    parts = [p.strip() for p in mem_raw.split("/")]
    try:
        cpu_pct = float(str(d.get("CPUPerc", "0%")).rstrip("%") or 0)
    except ValueError:
        cpu_pct = None
    try:
        pids = int(str(d.get("PIDs", "")).strip())
    except ValueError:
        pids = None
    return {
        "mem_usage_raw": mem_raw,
        "mem_bytes": parse_size(parts[0]) if parts else None,
        "limit_bytes": parse_size(parts[1]) if len(parts) > 1 else None,
        "mem_perc": d.get("MemPerc"),
        "cpu_pct": cpu_pct,
        "pids": pids,
        "net_io": d.get("NetIO"),
        "block_io": d.get("BlockIO"),
        "raw": d,
    }


def proc_snapshot(container: str, timeout=5.0):
    """Read PID 1 VmRSS and cgroup v2 CPU usage from inside a container."""
    if not container:
        return None
    try:
        r = run_cmd(["docker", "exec", container, "cat", "/proc/1/status", "/sys/fs/cgroup/cpu.stat"], timeout=timeout)
    except Exception:
        return None
    if r.returncode != 0:
        return None
    text = r.stdout or ""
    rss = None
    usage = None
    m = re.search(r"^VmRSS:\s+(\d+)\s+kB", text, re.M)
    if m:
        rss = int(m.group(1)) * KiB
    m2 = re.search(r"^usage_usec\s+(\d+)", text, re.M)
    if m2:
        usage = int(m2.group(1))
    if rss is None and usage is None:
        return None
    return {"rss_bytes": rss, "usage_usec": usage, "hwm_bytes": _parse_vm_hwm(text)}


def _parse_vm_hwm(text: str):
    m = re.search(r"^VmHWM:\s+(\d+)\s+kB", text, re.M)
    return int(m.group(1)) * KiB if m else None


def ps_rss_bytes(pid: int):
    if not pid:
        return None
    r = run_cmd(["ps", "-o", "rss=", "-p", str(pid)], timeout=5)
    if r.returncode != 0:
        return None
    try:
        return int(r.stdout.strip().split()[0]) * KiB
    except (ValueError, IndexError):
        return None


def idle_cpu_cgroup(container: str, seconds=2.0):
    """CPU% (100 = one fully used core) from cgroup usage_usec delta while idle."""
    a = proc_snapshot(container)
    if not a or a.get("usage_usec") is None:
        return None
    t0 = time.time()
    time.sleep(seconds)
    b = proc_snapshot(container)
    t1 = time.time()
    if not b or b.get("usage_usec") is None or t1 <= t0:
        return None
    return round(100.0 * (b["usage_usec"] - a["usage_usec"]) / ((t1 - t0) * 1e6), 3)


class ResourceSampler(threading.Thread):
    """Background RSS/CPU sampler active during the load phase.

    Primary method is `docker stats --no-stream` (MemUsage working set + CPUPerc over
    the CLI's stats window). It needs no shell in the container, so it works
    identically for glibc/distroless images and for local-s3. Back-to-back calls yield
    one sample roughly every 1.5-2 s on Docker Desktop. `/proc` is only a fallback.
    """

    SAMPLE_GAP_S = 0.1

    def __init__(self, inst: "ServerInstance"):
        super().__init__(daemon=True)
        self.inst = inst
        self.samples = []
        self._stop_evt = threading.Event()
        self.method = ""

    def _sample_once(self):
        if self.inst.mode == "docker":
            t0 = time.time()
            ds = docker_stats(self.inst.container)
            t1 = time.time()
            if ds and ds.get("mem_bytes") is not None:
                self.method = self.method or (
                    "docker stats --no-stream back-to-back (MemUsage working set + CPUPerc over the CLI's ~1 s window; "
                    "~1.5-2 s per sample, identical for both servers)"
                )
                return {"t": (t0 + t1) / 2.0, "rss_bytes": ds["mem_bytes"], "cpu_pct": ds.get("cpu_pct"),
                        "source": "docker stats"}
            # Fallback when docker stats is unavailable: /proc inside the container.
            p = proc_snapshot(self.inst.container, timeout=4.0)
            if p and p.get("rss_bytes") is not None:
                self.method = self.method or "docker exec /proc/1/status VmRSS (fallback; docker stats unavailable)"
                return {"t": time.time(), "rss_bytes": p["rss_bytes"], "cpu_pct": None, "source": "proc"}
            return None
        rss = ps_rss_bytes(self.inst.proc.pid if self.inst.proc else 0)
        self.method = self.method or "ps -o rss= on the local process (RSS only; no CPU sampling in binary mode)"
        return {"t": time.time(), "rss_bytes": rss, "cpu_pct": None, "source": "ps"}

    def run(self):
        while not self._stop_evt.is_set():
            try:
                s = self._sample_once()
                if s and (s.get("rss_bytes") is not None or s.get("cpu_pct") is not None):
                    self.samples.append(s)
            except Exception:
                pass
            self._stop_evt.wait(self.SAMPLE_GAP_S)

    def stop(self):
        self._stop_evt.set()
        self.join(timeout=15)


def window_stats(samples, t_start, t_end, fallback=None):
    """Aggregate sampler samples whose timestamps fall inside [t_start, t_end].

    Very short scenarios (< sampler interval) may contain no sample; in that case the
    single closest sample is used (and `samples` reports how many fell inside).
    """
    inside = [s for s in samples if t_start - 0.05 <= s["t"] <= t_end + 0.05]
    used = inside
    if not inside and fallback != "none":
        mid = (t_start + t_end) / 2.0
        pool = [s for s in samples if s.get("rss_bytes") is not None or s.get("cpu_pct") is not None]
        if pool:
            nearest = min(pool, key=lambda s: abs(s["t"] - mid))
            # docker stats samples are ~1.1 s apart; accept the nearest one if it is close.
            if abs(nearest["t"] - mid) <= 1.8:
                used = [nearest]
    rss = [s["rss_bytes"] for s in used if s.get("rss_bytes") is not None]
    cpu = [s["cpu_pct"] for s in used if s.get("cpu_pct") is not None]
    return {
        "samples": len(inside),
        "rss_max_bytes": max(rss) if rss else None,
        "rss_median_bytes": int(statistics.median(rss)) if rss else None,
        "cpu_max_pct": max(cpu) if cpu else None,
        "cpu_median_pct": round(statistics.median(cpu), 2) if cpu else None,
    }


# --------------------------------------------------------------------------- #
# Target specification and server instances
# --------------------------------------------------------------------------- #

class TargetSpec:
    def __init__(self, kind, label, mode, image, binary, port, cpus=CONTAINER_CPUS,
                 memory=CONTAINER_MEMORY, host="127.0.0.1", access_key=ACCESS_KEY,
                 secret_key=SECRET_KEY, region=DEFAULT_REGION):
        self.kind = kind          # "bloodfs" | "local-s3"
        self.label = label        # "BloodFS" | "local-s3"
        self.mode = mode          # "docker" | "binary"
        self.image = image
        self.binary = binary
        self.port = int(port)
        self.cpus = str(cpus)
        self.memory = str(memory)
        self.host = host
        self.access_key = access_key
        self.secret_key = secret_key
        self.region = region


def port_in_use(host: str, port: int) -> bool:
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.settimeout(0.3)
    try:
        return s.connect_ex((host, int(port))) == 0
    finally:
        s.close()


def wait_port_free(host: str, port: int, timeout=15.0):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if not port_in_use(host, port):
            return True
        time.sleep(0.1)
    return not port_in_use(host, port)


def wait_ready(host, port, access_key, secret_key, region, t0, timeout=45.0, alive_check=None):
    """Poll signed ListBuckets until HTTP 200; return milliseconds since t0."""
    deadline = t0 + timeout
    client = S3Client(host, port, access_key, secret_key, region, timeout=1.5)
    last_err = None
    attempts = 0
    try:
        while time.perf_counter() < deadline:
            attempts += 1
            if alive_check is not None and (time.perf_counter() - t0) > 1.0 and attempts % 20 == 0:
                fatal = alive_check()
                if fatal:
                    raise BenchError(fatal)
            try:
                r = client.request("GET", "/", retry=False)
                if r.status == 200:
                    return (time.perf_counter() - t0) * 1000.0
                last_err = f"HTTP {r.status}: {snippet(r.body, 100)}"
            except Exception as e:  # connection refused while the server boots
                last_err = f"{type(e).__name__}: {e}"
            time.sleep(0.01)
    finally:
        client.close()
    raise BenchError(f"server on {host}:{port} not ready after {timeout:.0f}s (last: {last_err})")


class ServerInstance:
    """One running server: a container (docker mode) or a local process (binary mode)."""

    def __init__(self, spec: TargetSpec, port: int, container_name=None, env_overrides=None,
                 keep=False):
        self.spec = spec
        self.port = int(port)
        self.mode = spec.mode
        self.environment = dict(env_overrides or {})
        self.keep = keep
        self.container = container_name if spec.mode == "docker" else None
        self.data_dir = None
        self.log_path = None
        self.proc = None
        self._logf = None
        self.ready_ms = None
        self.started = False

    # -- environment / commands -------------------------------------------------

    def base_env(self):
        if self.spec.kind == "bloodfs":
            env = {
                "BLOODFS_HOST": "0.0.0.0" if self.mode == "docker" else "127.0.0.1",
                "BLOODFS_PORT": "9000" if self.mode == "docker" else str(self.port),
                "BLOODFS_DATA_DIR": "/data" if self.mode == "docker" else self.data_dir,
                "BLOODFS_ACCESS_KEY": self.spec.access_key,
                "BLOODFS_SECRET_KEY": self.spec.secret_key,
                "BLOODFS_BUCKETS": BENCH_BUCKET,
                "BLOODFS_LOG_FORMAT": "text",
                "BLOODFS_UI": "on",
                "BLOODFS_UI_PORT": "9001" if self.mode == "docker" else str(self.port + 1),
            }
        else:
            env = {
                "S3_LISTEN_ADDR": ":9000" if self.mode == "docker" else f"127.0.0.1:{self.port}",
                "S3_DATA_DIR": "/data" if self.mode == "docker" else self.data_dir,
                "S3_ACCOUNT_ADMIN": f"{self.spec.access_key}:{self.spec.secret_key}",
                "S3_BUCKETS": BENCH_BUCKET,
            }
        env.update(self.environment)
        return env

    def docker_run_cmd(self):
        cmd = [
            "docker", "run", "-d",
            "--name", self.container,
            "--label", "bloodfs.bench=1",
            "--cpus", self.spec.cpus,
            "--memory", self.spec.memory,
            "--memory-swap", self.spec.memory,
            "--no-healthcheck",
            "-p", f"127.0.0.1:{self.port}:9000",
            "-v", f"{self.data_dir}:/data",
        ]
        if self.spec.kind == "bloodfs":
            # The web console lives on its own port (9001), never on the S3 port.
            cmd += ["-p", f"127.0.0.1:{self.port + 1}:9001"]
        for k, v in self.base_env().items():
            cmd += ["-e", f"{k}={v}"]
        cmd.append(self.spec.image)
        return cmd

    def describe(self):
        if self.mode == "docker":
            env_keys = sorted(self.base_env().keys())
            return {"mode": "docker", "image": self.spec.image, "container": self.container,
                    "env_keys": env_keys, "limits": {"cpus": self.spec.cpus, "memory": self.spec.memory}}
        return {"mode": "binary", "binary": self.spec.binary,
                "argv": [self.spec.binary] + (["serve"] if self.spec.kind == "bloodfs" else []),
                "env_keys": sorted(self.base_env().keys())}

    # -- lifecycle ---------------------------------------------------------------

    def _docker_alive_check(self):
        r = run_cmd(["docker", "inspect", "--format", "{{.State.Status}} exit={{.State.ExitCode}}", self.container], timeout=10)
        status = (r.stdout or "").strip()
        if r.returncode != 0 or not status.startswith("running"):
            return (f"container {self.container} exited before becoming ready ({status or r.stderr.strip()}); "
                    f"logs: {docker_logs_tail(self.container)}")
        return None

    def _binary_alive_check(self):
        if self.proc is None:
            return "process not started"
        rc = self.proc.poll()
        if rc is not None:
            tail = ""
            if self.log_path and os.path.exists(self.log_path):
                try:
                    tail = snippet(Path(self.log_path).read_bytes()[-600:], 600)
                except OSError:
                    pass
            return f"{self.spec.label} binary exited with code {rc} before becoming ready; log: {tail}"
        return None

    def start(self):
        if self.mode == "docker":
            docker_rm(self.container)
        if not wait_port_free(self.spec.host, self.port, timeout=15):
            raise BenchError(
                f"port {self.port} on {self.spec.host} is already in use; stop the process using it "
                f"or choose another port (bench.py --bloodfs-port/--local-s3-port)."
            )
        self.data_dir = tempfile.mkdtemp(prefix=f"bench-{self.spec.kind}-")
        try:
            os.chmod(self.data_dir, 0o777)
        except OSError:
            pass
        env = self.base_env()
        t0 = time.perf_counter()
        if self.mode == "docker":
            r = run_cmd(self.docker_run_cmd(), timeout=60)
            if r.returncode != 0:
                raise BenchError(f"docker run failed for {self.spec.label} ({self.spec.image}): {snippet(r.stderr, 400)}")
            alive = self._docker_alive_check
        else:
            self.log_path = self.data_dir + ".log"
            self._logf = open(self.log_path, "wb")
            full_env = os.environ.copy()
            full_env.update(env)
            argv = [self.spec.binary] + (["serve"] if self.spec.kind == "bloodfs" else [])
            try:
                self.proc = subprocess.Popen(
                    argv, env=full_env, stdout=self._logf, stderr=subprocess.STDOUT,
                    stdin=subprocess.DEVNULL, cwd=str(REPO_ROOT),
                )
            except OSError as e:
                raise BenchError(f"failed to start {self.spec.label} binary {self.spec.binary!r}: {e}")
            alive = self._binary_alive_check
        try:
            self.ready_ms = wait_ready(
                self.spec.host, self.port, self.spec.access_key, self.spec.secret_key,
                self.spec.region, t0, timeout=45.0, alive_check=alive,
            )
        except Exception:
            self._force_stop(remove_data=True)
            raise
        self.started = True
        return self.ready_ms

    def _force_stop(self, remove_data=True):
        if self.mode == "docker" and self.container:
            docker_rm(self.container)
        elif self.proc is not None:
            if self.proc.poll() is None:
                self.proc.terminate()
                try:
                    self.proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    self.proc.kill()
                    try:
                        self.proc.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        pass
            self.proc = None
            if self._logf is not None:
                try:
                    self._logf.close()
                except Exception:
                    pass
                self._logf = None
        if remove_data and self.data_dir:
            shutil.rmtree(self.data_dir, ignore_errors=True)
            if self.log_path:
                try:
                    os.remove(self.log_path)
                except OSError:
                    pass
            self.data_dir = None
        self.started = False

    def stop(self, remove_data=True):
        self._force_stop(remove_data=remove_data)

    def log_tail(self, limit=800):
        if self.mode == "docker":
            return docker_logs_tail(self.container, lines=25)[:limit]
        if self.log_path and os.path.exists(self.log_path):
            try:
                return snippet(Path(self.log_path).read_bytes()[-limit:], limit)
            except OSError:
                return ""
        return ""

    def is_alive(self) -> bool:
        """Best-effort liveness check (container running / process not exited)."""
        if self.mode == "docker":
            r = run_cmd(["docker", "inspect", "--format", "{{.State.Status}}", self.container], timeout=10)
            return r.returncode == 0 and (r.stdout or "").strip() == "running"
        return self.proc is not None and self.proc.poll() is None

    def death_report(self) -> str:
        if self.mode == "docker":
            r = run_cmd(["docker", "inspect", "--format", "status={{.State.Status}} exit={{.State.ExitCode}} oom={{.State.OOMKilled}}", self.container], timeout=10)
            state = (r.stdout or r.stderr or "").strip()
            return f"{self.spec.label} container stopped unexpectedly ({state}); log tail: {self.log_tail(600)}"
        rc = self.proc.poll() if self.proc is not None else None
        return f"{self.spec.label} process exited unexpectedly (exit code {rc}); log tail: {self.log_tail(600)}"


# --------------------------------------------------------------------------- #
# Host / image metadata
# --------------------------------------------------------------------------- #

def collect_host_info():
    info = {
        "hostname": socket.gethostname(),
        "platform": platform.platform(),
        "system": platform.system(),
        "release": platform.release(),
        "machine": platform.machine(),
        "python": platform.python_version(),
        "cpu_count": os.cpu_count(),
    }
    if sys.platform == "darwin":
        for key, cmd in (
            ("macos_version", "sw_vers -productVersion"),
            ("macos_build", "sw_vers -buildVersion"),
            ("cpu_brand", "sysctl -n machdep.cpu.brand_string"),
            ("hw_ncpu", "sysctl -n hw.ncpu"),
            ("hw_memsize", "sysctl -n hw.memsize"),
        ):
            r = run_cmd(cmd, shell=True, timeout=5)
            if r.returncode == 0 and r.stdout.strip():
                info[key] = r.stdout.strip()
        try:
            info["memory_bytes"] = int(info.get("hw_memsize", 0))
            info["logical_cpus"] = int(info.get("hw_ncpu", 0))
        except ValueError:
            pass
    else:
        try:
            with open("/proc/cpuinfo", "r", encoding="utf-8", errors="replace") as fh:
                m = re.search(r"^model name\s*:\s*(.+)$", fh.read(), re.M)
                if m:
                    info["cpu_brand"] = m.group(1).strip()
        except OSError:
            pass
        try:
            with open("/proc/meminfo", "r", encoding="utf-8") as fh:
                m = re.search(r"^MemTotal:\s+(\d+)\s+kB", fh.read(), re.M)
                if m:
                    info["memory_bytes"] = int(m.group(1)) * KiB
        except OSError:
            pass
        info["logical_cpus"] = os.cpu_count()
    r = run_cmd("uname -srm", shell=True, timeout=5)
    if r.returncode == 0:
        info["uname"] = r.stdout.strip()
    return info


def collect_docker_info():
    if not docker_ok():
        return None
    info = {}
    r = run_cmd(["docker", "info", "--format", "{{json .}}"], timeout=20)
    if r.returncode == 0:
        try:
            d = json.loads(r.stdout)
            for k in ("Name", "OperatingSystem", "OSType", "ServerVersion", "Architecture",
                      "NCPU", "MemTotal", "Driver", "CgroupVersion", "CgroupDriver"):
                if k in d:
                    info[k] = d[k]
        except Exception:
            pass
    r = run_cmd(["docker", "version", "--format", "{{json .}}"], timeout=20)
    if r.returncode == 0:
        try:
            d = json.loads(r.stdout)
            info["client_version"] = d.get("Client", {}).get("Version")
            srv = d.get("Server", {})
            info["server_version"] = srv.get("Version")
            info["server_os"] = srv.get("Os")
            info["server_arch"] = srv.get("Arch")
            info["desktop_version"] = (d.get("Client", {}).get("Platform", {}) or {}).get("Name")
        except Exception:
            pass
    r = run_cmd(["docker", "context", "show"], timeout=10)
    if r.returncode == 0:
        info["context"] = r.stdout.strip()
    return info


def aws_cli_path():
    found = shutil.which("aws")
    if found:
        return found
    for candidate in ("/opt/homebrew/bin/aws", "/usr/local/bin/aws", "/usr/bin/aws"):
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return None


def aws_cli_version():
    aws = aws_cli_path()
    if not aws:
        return None
    r = run_cmd([aws, "--version"], timeout=15)
    return (r.stdout or r.stderr or "").strip().splitlines()[0] if (r.stdout or r.stderr) else None


def collect_image_meta(ref: str):
    """Uncompressed size from docker image inspect; compressed from registry manifest
    (or `docker images --tree` content size as fallback)."""
    meta = {
        "ref": ref, "id": None, "digest": None, "repo_digests": [], "created": None,
        "size_bytes": None, "size_human": None, "compressed_bytes": None,
        "compressed_source": None, "architecture": None, "os": None,
        "version": None, "revision": None, "license": None, "source": None,
        "size_table": None,
    }
    r = run_cmd(["docker", "image", "inspect", ref], timeout=30)
    if r.returncode == 0:
        try:
            d = json.loads(r.stdout)[0]
            meta["id"] = d.get("Id")
            meta["repo_digests"] = d.get("RepoDigests") or []
            meta["digest"] = meta["repo_digests"][0] if meta["repo_digests"] else d.get("Id")
            meta["created"] = d.get("Created")
            meta["size_bytes"] = d.get("Size")
            meta["architecture"] = d.get("Architecture")
            meta["os"] = d.get("Os")
            labels = (d.get("Config") or {}).get("Labels") or {}
            meta["version"] = labels.get("org.opencontainers.image.version")
            meta["revision"] = labels.get("org.opencontainers.image.revision")
            meta["license"] = labels.get("org.opencontainers.image.licenses")
            meta["source"] = labels.get("org.opencontainers.image.source")
        except Exception:
            pass
    r = run_cmd(["docker", "images", "--format", "{{.Size}}", ref], timeout=30)
    if r.returncode == 0 and r.stdout.strip():
        meta["size_table"] = r.stdout.strip().splitlines()[0]
    # Compressed size: sum of layer sizes + config from the registry manifest for this platform.
    arch = {"arm64": "arm64", "aarch64": "arm64", "x86_64": "amd64", "amd64": "amd64"}.get(platform.machine())
    if arch:
        r = run_cmd(["docker", "manifest", "inspect", "--verbose", ref], timeout=25)
        if r.returncode == 0 and r.stdout.strip():
            try:
                manifests = json.loads(r.stdout)
                for m in manifests:
                    plat = (m.get("Descriptor") or {}).get("platform") or {}
                    if plat.get("os") == "linux" and plat.get("architecture") == arch:
                        om = m.get("OCIManifest") or m.get("SchemaV2Manifest")
                        if om:
                            total = sum(int(l.get("size", 0)) for l in om.get("layers", []))
                            cfg = om.get("config")
                            if isinstance(cfg, dict):
                                total += int(cfg.get("size", 0) or 0)
                            if total > 0:
                                meta["compressed_bytes"] = total
                                meta["compressed_source"] = f"registry manifest (linux/{arch}: sum of layer + config sizes)"
                        break
            except Exception:
                pass
    if meta["compressed_bytes"] is None:
        r = run_cmd(["docker", "images", "--tree", ref], timeout=30)
        if r.returncode == 0 and r.stdout:
            lines = [ln for ln in r.stdout.splitlines() if ref.split(":")[0] in ln]
            if lines:
                cols = re.split(r"\s{2,}", lines[0].strip())
                for col in cols:
                    if re.match(r"^[0-9.]+(B|kB|KB|MB|GB|KiB|MiB|GiB)$", col.strip()):
                        meta["compressed_bytes"] = parse_size(col.strip())
                if meta["compressed_bytes"] is not None:
                    meta["compressed_source"] = "docker images --tree (local content size, human-rounded)"
    return meta


def binary_version_string(binary: str):
    for argv in ([binary, "version"], [binary, "-version"], [binary, "--version"]):
        r = run_cmd(argv, timeout=10)
        out = ((r.stdout or "") + "\n" + (r.stderr or "")).strip()
        if out:
            return out.splitlines()[0][:200]
    return None


# --------------------------------------------------------------------------- #
# Load engine
# --------------------------------------------------------------------------- #

class Scenario:
    def __init__(self, key, kind, label, size_label, size_bytes, concurrency,
                 ops_per_thread, warmup_per_thread, repeats, bytes_per_op, tag=""):
        self.key = key
        self.kind = kind
        self.label = label
        self.size_label = size_label
        self.size_bytes = size_bytes
        self.concurrency = concurrency
        self.ops_per_thread = ops_per_thread
        self.warmup_per_thread = warmup_per_thread
        self.repeats = repeats
        self.bytes_per_op = bytes_per_op
        self.tag = tag


def build_plan(suite: str):
    full = suite == "full"
    mult = 2 if full else 1  # more ops per thread for cheap scenarios in full mode
    reps = 3 if full else 1
    return {
        "suite": suite,
        "repeats": reps,
        "small": {
            "size": 1024, "concurrency": [1, 8, 32],
            "ops_per_thread": {1: 300 * mult, 8: 150 * mult, 32: 80 * mult},
            "warmup_per_thread": {1: 20, 8: 10, 32: 5},
        },
        "large": {
            "size": 8 * MiB, "concurrency": [1, 8, 32],
            "ops_per_thread": {1: 12, 8: 4, 32: 2},
            "warmup_per_thread": {1: 1, 8: 1, 32: 1},
        },
        "xl": ({
            "size": 64 * MiB, "concurrency": [1, 4],
            "ops_per_thread": {1: 4, 4: 1},
            "warmup_per_thread": {1: 1, 4: 0},
        } if full else None),
        "list": {
            "keys": 1000, "concurrency": [1, 8] + ([32] if full else []),
            "ops_per_thread": {1: (50 if full else 30), 8: (8 if full else 4), 32: (2 if full else 1)},
            "warmup_per_thread": {1: 2, 8: 1, 32: 0},
        },
        "multipart": {"parts": 3, "part_size": 5 * MiB, "objects": 12 if full else 4},
        "delete": {"concurrency": [1, 8] if full else [8], "keys_per_run": 1000},
        "seed": {"threads": 16, "list_keys": 1000, "delete_keys": 1000},
        # Per-scenario wall-time caps (seconds): a slow server stops at the cap and reports
        # the ops it completed; fast servers finish the target op count sooner.
        "caps": ({"small": 12.0, "large": 15.0, "xl": 20.0, "list": 12.0, "mpu": 20.0, "delete": 15.0}
                 if full else
                 {"small": 4.0, "large": 8.0, "xl": 8.0, "list": 4.0, "mpu": 10.0, "delete": 8.0}),
    }


def build_scenarios(plan):
    out = []
    sm = plan["small"]
    for c in sm["concurrency"]:
        out.append(Scenario(f"small_put_1k_c{c}", "put", "PUT object", "1 KiB", sm["size"], c,
                            sm["ops_per_thread"][c], sm["warmup_per_thread"][c], plan["repeats"],
                            sm["size"], tag="small"))
    for c in sm["concurrency"]:
        out.append(Scenario(f"small_get_1k_c{c}", "get", "GET object", "1 KiB", sm["size"], c,
                            sm["ops_per_thread"][c], sm["warmup_per_thread"][c], plan["repeats"],
                            sm["size"], tag="small"))
    lg = plan["large"]
    for c in lg["concurrency"]:
        out.append(Scenario(f"large_put_8m_c{c}", "put", "PUT object", "8 MiB", lg["size"], c,
                            lg["ops_per_thread"][c], lg["warmup_per_thread"][c], plan["repeats"],
                            lg["size"], tag="large8m"))
    for c in lg["concurrency"]:
        out.append(Scenario(f"large_get_8m_c{c}", "get", "GET object", "8 MiB", lg["size"], c,
                            lg["ops_per_thread"][c], lg["warmup_per_thread"][c], plan["repeats"],
                            lg["size"], tag="large8m"))
    xl = plan.get("xl")
    if xl:
        for c in xl["concurrency"]:
            out.append(Scenario(f"xl_put_64m_c{c}", "put", "PUT object", "64 MiB", xl["size"], c,
                                xl["ops_per_thread"][c], xl["warmup_per_thread"][c], plan["repeats"],
                                xl["size"], tag="xl64m"))
        for c in xl["concurrency"]:
            out.append(Scenario(f"xl_get_64m_c{c}", "get", "GET object", "64 MiB", xl["size"], c,
                                xl["ops_per_thread"][c], xl["warmup_per_thread"][c], plan["repeats"],
                                xl["size"], tag="xl64m"))
    ls = plan["list"]
    for c in ls["concurrency"]:
        out.append(Scenario(f"list_1000_c{c}", "list", "ListObjectsV2 (1000 keys)", "1000 keys/page", 0, c,
                            ls["ops_per_thread"][c], ls["warmup_per_thread"][c], plan["repeats"], 0))
    mp = plan["multipart"]
    out.append(Scenario("multipart_15m", "mpu", "Multipart upload (3 x 5 MiB)", "15 MiB", 0, 1,
                        mp["objects"], 1, 1, mp["parts"] * mp["part_size"]))
    # Delete scenarios reuse the 1000 `list/` keys after the listing scenarios have finished.
    # In full mode the c=1 delete consumes `list/` and the c=8 delete gets its own `del8/` key set.
    for c in plan["delete"]["concurrency"]:
        per = plan["delete"]["keys_per_run"] // c
        tag = "list/" if (plan["suite"] != "full" or c == 1) else "del8/"
        out.append(Scenario(f"delete_c{c}", "delete", "DELETE object", "1 KiB keys", 1024, c,
                            per, 0, 1, 0, tag=tag))
    return out


def make_payloads(plan):
    def pattern(n, seed):
        block = bytes((i * 131 + seed) % 256 for i in range(256))
        return (block * (n // 256 + 1))[:n]
    mp = plan["multipart"]
    payloads = {
        "small": pattern(plan["small"]["size"], 1),
        "large": pattern(plan["large"]["size"], 2),
        "mpu_parts": [bytes([65 + k]) * mp["part_size"] for k in range(mp["parts"])],
    }
    if plan.get("xl"):
        payloads["xl"] = pattern(plan["xl"]["size"], 3)
    return payloads


def run_closed_loop(threads, ops_per_thread, setup, warmup, op, warmup_per_thread=0, max_duration_s=None):
    """Run `threads` closed-loop workers, each performing up to ops_per_thread measured ops.

    If max_duration_s is set, workers stop starting new operations once that much wall
    time has elapsed since the shared start barrier was released (keeps slow servers
    within the suite time budget; actual op counts are reported).
    """
    barrier = threading.Barrier(threads + 1)
    results = [None] * threads
    t0_shared = [None]

    def worker(tid):
        lat = []
        errs = []
        ok = 0
        ctx = None
        try:
            ctx = setup(tid)
        except Exception as e:
            results[tid] = {"lat": [], "errs": [f"setup: {type(e).__name__}: {e}"], "ok": 0}
            try:
                barrier.abort()
            except Exception:
                pass
            return
        try:
            for i in range(warmup_per_thread):
                try:
                    warmup(ctx, i)
                except Exception:
                    pass
            try:
                barrier.wait()
            except threading.BrokenBarrierError:
                return
            for i in range(ops_per_thread):
                ref = t0_shared[0]
                if max_duration_s is not None and i > 0 and ref is not None and (time.perf_counter() - ref) > max_duration_s:
                    break
                t0 = time.perf_counter()
                try:
                    good, msg = op(ctx, i)
                except Exception as e:
                    good, msg = False, f"{type(e).__name__}: {e}"
                dt = (time.perf_counter() - t0) * 1000.0
                lat.append(dt)
                if good:
                    ok += 1
                elif len(errs) < 5:
                    errs.append(msg or "operation failed")
        finally:
            try:
                client = ctx.get("client") if isinstance(ctx, dict) else None
                if client is not None:
                    client.close()
            except Exception:
                pass
            if results[tid] is None:
                results[tid] = {"lat": lat, "errs": errs, "ok": ok}

    workers = [threading.Thread(target=worker, args=(t,), daemon=True) for t in range(threads)]
    for w in workers:
        w.start()
    try:
        barrier.wait()
    except threading.BrokenBarrierError:
        pass
    t0 = time.perf_counter()
    t0_shared[0] = t0
    for w in workers:
        w.join()
    wall = time.perf_counter() - t0
    merged = []
    for r in results:
        if r is None:
            merged.append({"lat": [], "errs": ["worker did not run"], "ok": 0})
        else:
            merged.append(r)
    return {"wall_s": wall, "workers": merged}


def summarize_raw(raw, sc: Scenario):
    lat = []
    ok = 0
    errors = 0
    err_samples = []
    for w in raw["workers"]:
        lat.extend(w["lat"])
        ok += w["ok"]
        for e in w["errs"]:
            if e not in err_samples:
                err_samples.append(e)
    ops = len(lat)
    errors = ops - ok
    wall = raw["wall_s"] or 1e-9
    lat.sort()
    p50 = percentile(lat, 50)
    p95 = percentile(lat, 95)
    p99 = percentile(lat, 99)
    mib_s = (ok * sc.bytes_per_op / MiB / wall) if sc.bytes_per_op else None
    return {
        "ops": ops,
        "ok": ok,
        "errors": errors,
        "error_samples": err_samples[:5],
        "duration_s": round(wall, 4),
        "ops_per_s": round(ok / wall, 2),
        "mib_per_s": round(mib_s, 3) if mib_s is not None else None,
        "latency_ms": {
            "p50": round(p50, 3) if p50 is not None else None,
            "p95": round(p95, 3) if p95 is not None else None,
            "p99": round(p99, 3) if p99 is not None else None,
            "mean": round(sum(lat) / len(lat), 3) if lat else None,
            "max": round(lat[-1], 3) if lat else None,
        },
    }


def _mpu_once(client, bucket, key, parts):
    r = client.request("POST", f"/{bucket}/{key}", query=[("uploads", "")])
    if r.status != 200:
        return False, f"CreateMultipartUpload HTTP {r.status}: {snippet(r.body, 100)}"
    root = xml_parse(r.body)
    uid = xml_text(root, "UploadId")
    if not uid:
        return False, f"no UploadId in CreateMultipartUpload response: {snippet(r.body, 100)}"
    etags = []
    for n, part in enumerate(parts, 1):
        rr = client.request("PUT", f"/{bucket}/{key}", query=[("partNumber", str(n)), ("uploadId", uid)], body=part)
        et = rr.header("etag")
        if rr.status != 200 or not et:
            return False, f"UploadPart {n} HTTP {rr.status} etag={et!r}"
        etags.append(et.strip())
    xml = "<CompleteMultipartUpload>" + "".join(
        f"<Part><PartNumber>{n}</PartNumber><ETag>{e}</ETag></Part>" for n, e in enumerate(etags, 1)
    ) + "</CompleteMultipartUpload>"
    rc = client.request("POST", f"/{bucket}/{key}", query=[("uploadId", uid)], body=xml.encode())
    if rc.status != 200:
        return False, f"CompleteMultipartUpload HTTP {rc.status}: {snippet(rc.body, 100)}"
    return True, ""


def execute_scenario(spec, port, sc: Scenario, payloads, bucket, max_duration_s=None, get_pool=None):
    threads = sc.concurrency

    def new_client():
        return S3Client(spec.host, port, spec.access_key, spec.secret_key, spec.region, timeout=180.0)

    if sc.kind in ("put", "get"):
        payload = payloads[{"large8m": "large", "xl64m": "xl"}.get(sc.tag, sc.tag)]

        def setup(tid):
            return {"client": new_client(), "tid": tid}

        if sc.kind == "put":
            def op(ctx, i):
                key = f"load/{sc.tag}/c{threads}/t{ctx['tid']}-{i}"
                r = ctx["client"].request("PUT", f"/{bucket}/{key}", body=payload)
                if r.status in (200, 201):
                    return True, ""
                return False, f"PUT HTTP {r.status}: {snippet(r.body, 90)}"

            def warmup(ctx, i):
                key = f"load/{sc.tag}/warm/c{threads}/t{ctx['tid']}-{i}"
                r = ctx["client"].request("PUT", f"/{bucket}/{key}", body=payload)
                if r.status not in (200, 201):
                    raise RuntimeError(f"warmup PUT HTTP {r.status}")
        else:
            # Only read keys that the matching PUT scenario actually wrote in every thread
            # (a slow server may have stopped at the time cap before reaching the target).
            pool = max(1, int(get_pool if get_pool is not None else sc.ops_per_thread))

            def op(ctx, i):
                key = f"load/{sc.tag}/c{threads}/t{ctx['tid']}-{i % pool}"
                r = ctx["client"].request("GET", f"/{bucket}/{key}")
                if r.status == 200 and len(r.body) == sc.size_bytes:
                    return True, ""
                return False, f"GET HTTP {r.status}, {len(r.body)} B (expected {sc.size_bytes}): {snippet(r.body, 60)}"

            warmup = op
        return run_closed_loop(threads, sc.ops_per_thread, setup, warmup, op, sc.warmup_per_thread,
                               max_duration_s=max_duration_s)

    if sc.kind == "list":
        expected = 1000

        def setup(tid):
            return {"client": new_client(), "tid": tid}

        def op(ctx, i):
            r = ctx["client"].request("GET", f"/{bucket}", query=[
                ("list-type", "2"), ("prefix", "list/"), ("max-keys", "1000"),
            ])
            if r.status != 200:
                return False, f"ListObjectsV2 HTTP {r.status}: {snippet(r.body, 90)}"
            n = r.body.count(b"<Key>")
            if n != expected:
                return False, f"ListObjectsV2 returned {n} keys (expected {expected}), {len(r.body)} B"
            return True, ""
        return run_closed_loop(threads, sc.ops_per_thread, setup, op, op, sc.warmup_per_thread,
                               max_duration_s=max_duration_s)

    if sc.kind == "mpu":
        parts = payloads["mpu_parts"]

        def setup(tid):
            return {"client": new_client(), "tid": tid}

        def op(ctx, i):
            return _mpu_once(ctx["client"], bucket, f"load/mp/obj-{i}.bin", parts)

        def warmup(ctx, i):
            good, msg = _mpu_once(ctx["client"], bucket, "load/mp/warmup.bin", parts)
            if not good:
                raise RuntimeError(msg)
        return run_closed_loop(1, sc.ops_per_thread, setup, warmup, op, sc.warmup_per_thread,
                               max_duration_s=max_duration_s)

    if sc.kind == "delete":
        per_thread = sc.ops_per_thread

        def setup(tid):
            return {"client": new_client(), "tid": tid}

        def op(ctx, i):
            idx = ctx["tid"] * per_thread + i
            key = f"{sc.tag}{idx:04d}"
            r = ctx["client"].request("DELETE", f"/{bucket}/{key}")
            if r.status in (200, 204):
                return True, ""
            return False, f"DELETE HTTP {r.status}: {snippet(r.body, 90)}"

        def warmup(ctx, i):
            return None
        return run_closed_loop(threads, per_thread, setup, warmup, op, 0, max_duration_s=max_duration_s)

    raise BenchError(f"unknown scenario kind {sc.kind!r}")


def seed_objects(spec, port, bucket, prefixes, threads=16, body=b"seed"):
    """Seed keys `<prefix><nnnn>` using plain concurrent PUTs (untimed setup)."""
    jobs = [(prefix, idx) for prefix, count in prefixes for idx in range(count)]
    if not jobs:
        return 0, []
    buckets = [jobs[i::threads] for i in range(threads)]
    errors = []
    ok = [0]

    def worker(items):
        if not items:
            return
        client = S3Client(spec.host, port, spec.access_key, spec.secret_key, spec.region, timeout=60.0)
        try:
            for prefix, idx in items:
                key = f"{prefix}{idx:04d}"
                try:
                    r = client.request("PUT", f"/{bucket}/{key}", body=body)
                    if r.status in (200, 201):
                        ok[0] += 1
                    elif len(errors) < 5:
                        errors.append(f"PUT {key}: HTTP {r.status} {snippet(r.body, 80)}")
                except Exception as e:
                    if len(errors) < 5:
                        errors.append(f"PUT {key}: {type(e).__name__}: {e}")
        finally:
            client.close()

    ws = [threading.Thread(target=worker, args=(chunk,), daemon=True) for chunk in buckets]
    for w in ws:
        w.start()
    for w in ws:
        w.join()
    return ok[0], errors


def run_load_plan(spec, inst, plan, warnings):
    bucket = BENCH_BUCKET
    scenarios = build_scenarios(plan)
    payloads = make_payloads(plan)
    load = {}
    # --- seed keys for list / delete scenarios (untimed setup) ---
    seed_cfg = plan.get("seed", {})
    seeds = [("list/", seed_cfg.get("list_keys", 1000))]
    if plan.get("suite") == "full" and 8 in plan["delete"]["concurrency"]:
        seeds.append(("del8/", seed_cfg.get("delete_keys", 1000)))
    t_seed = time.time()
    seeded, seed_errs = seed_objects(spec, inst.port, bucket, seeds, threads=seed_cfg.get("threads", 16))
    total_seed = sum(n for _, n in seeds)
    log(f"  seeded {seeded}/{total_seed} keys in {time.time() - t_seed:.1f}s"
        + (f" ({len(seed_errs)} errors: {seed_errs[:1]})" if seed_errs else ""))
    if seed_errs:
        warnings.append(f"{spec.label}: seeding list/delete keys had errors: {seed_errs[0]}")
    # sanity: listing must return 1000 keys before we measure it
    c = S3Client(spec.host, inst.port, spec.access_key, spec.secret_key, spec.region, timeout=30.0)
    try:
        r = c.request("GET", f"/{bucket}", query=[("list-type", "2"), ("prefix", "list/"), ("max-keys", "1000")])
        count = r.body.count(b"<Key>") if r.status == 200 else -1
        if count != 1000:
            warnings.append(f"{spec.label}: pre-load ListObjectsV2(list/, max-keys=1000) returned HTTP {r.status} with {count} keys (expected 1000)")
    except Exception as e:
        warnings.append(f"{spec.label}: pre-load ListObjectsV2 failed: {e}")
    finally:
        c.close()

    caps = plan.get("caps") or {}
    put_pools = {}  # (tag, concurrency) -> keys successfully written per thread (minimum over threads)
    for sc in scenarios:
        if not inst.is_alive():
            raise BenchError(f"server stopped during load phase before {sc.key}: {inst.death_report()}")
        cap_key = {"small": "small", "large8m": "large", "xl64m": "xl"}.get(sc.tag, sc.kind) if sc.kind in ("put", "get") else sc.kind
        cap = caps.get(cap_key)
        target_ops = sc.ops_per_thread if sc.kind == "mpu" else sc.concurrency * sc.ops_per_thread
        get_pool = put_pools.get((sc.tag, sc.concurrency)) if sc.kind == "get" else None
        if sc.kind == "get" and get_pool == 0:
            warnings.append(f"{spec.label}: GET scenario {sc.key} skipped key checks because the matching PUT scenario wrote no keys")
        t_start = time.time()
        summaries = []
        for rep in range(sc.repeats):
            raw = execute_scenario(spec, inst.port, sc, payloads, bucket, max_duration_s=cap, get_pool=get_pool)
            s = summarize_raw(raw, sc)
            s["time_capped"] = bool(cap and s["ops"] < target_ops and s["duration_s"] >= cap * 0.97)
            if sc.kind == "put":
                s["min_ok_per_thread"] = min((w["ok"] for w in raw["workers"]), default=0)
            summaries.append(s)
            extra = f"MiB/s={s['mib_per_s']:.1f}" if s["mib_per_s"] is not None else "ops/s"
            rep_tag = f" [rep {rep + 1}/{sc.repeats}]" if sc.repeats > 1 else ""
            log(f"  {sc.key}{rep_tag}: {s['ops_per_s']:.1f} ops/s  {extra}  "
                f"p50={s['latency_ms']['p50']:.2f}ms p95={s['latency_ms']['p95']:.2f}ms  ok={s['ok']}/{s['ops']}"
                + ("  [time cap]" if s["time_capped"] else "")
                + (f"  ERRORS={s['errors']} ({s['error_samples'][:1]})" if s["errors"] else ""))
        t_end = time.time()
        if sc.kind == "put":
            put_pools[(sc.tag, sc.concurrency)] = min((s.get("min_ok_per_thread", 0) for s in summaries), default=0)
        order = sorted(range(len(summaries)), key=lambda i: summaries[i]["ops_per_s"])
        chosen = dict(summaries[order[len(order) // 2]])
        warmup_ops = 1 if sc.kind == "mpu" else sc.concurrency * sc.warmup_per_thread
        chosen.update({
            "key": sc.key,
            "scenario": sc.kind,
            "label": sc.label,
            "size_label": sc.size_label,
            "size_bytes": sc.size_bytes,
            "concurrency": sc.concurrency,
            "bytes_per_op": sc.bytes_per_op,
            "warmup_ops": warmup_ops,
            "target_ops": target_ops,
            "time_cap_s": cap,
            "repeat_count": sc.repeats,
            "repeats": [{k: v for k, v in r.items() if k not in ("error_samples", "min_ok_per_thread")} for r in summaries],
            "t_start": t_start,
            "t_end": t_end,
        })
        if sc.kind == "get":
            chosen["get_pool_per_thread"] = get_pool
        load[sc.key] = chosen
        if not inst.is_alive():
            raise BenchError(f"server stopped during load phase right after {sc.key}: {inst.death_report()}")
    return load


# --------------------------------------------------------------------------- #
# Feature / correctness matrix
# --------------------------------------------------------------------------- #

PRESIGN_BODY = b"bloodfs-bench-presign-payload-" + bytes(range(64))
MAXKEYS = 1000
MPU_PART_SIZE = 5 * MiB
MPU_PARTS = [bytes([65 + k]) * MPU_PART_SIZE for k in range(3)]


def _cors_preflight(host, port):
    return http_request(host, port, "OPTIONS", f"/{BENCH_BUCKET}/features/presign.bin", headers={
        "Origin": CORS_ORIGIN,
        "Access-Control-Request-Method": "GET",
        "Access-Control-Request-Headers": "authorization, x-amz-date",
    }, timeout=10.0)


class FeatureContext:
    def __init__(self, spec: TargetSpec, port: int, keep=False):
        self.spec = spec
        self.port = int(port)
        self.keep = keep
        self.client = S3Client(spec.host, self.port, spec.access_key, spec.secret_key, spec.region, timeout=90.0)
        self.aws = aws_cli_path()

    def close(self):
        self.client.close()

    def aux(self, tag, env_overrides, fn):
        """Start a throwaway second instance of the same server (alternate port/env)."""
        inst = ServerInstance(
            self.spec, port=self.port + AUX_PORT_OFFSET,
            container_name=f"{self.spec.kind}-bench-aux-{tag}",
            env_overrides=env_overrides, keep=False,
        )
        inst.start()
        try:
            return fn(self.port + AUX_PORT_OFFSET)
        finally:
            inst.stop(remove_data=True)

    def aws_cli(self, args, checksum_mode="when_required", timeout=180):
        env = os.environ.copy()
        env.update({
            "AWS_ACCESS_KEY_ID": self.spec.access_key,
            "AWS_SECRET_ACCESS_KEY": self.spec.secret_key,
            "AWS_DEFAULT_REGION": self.spec.region,
            "AWS_REGION": self.spec.region,
            "AWS_EC2_METADATA_DISABLED": "true",
            "AWS_CONFIG_FILE": "/dev/null",
            "AWS_SHARED_CREDENTIALS_FILE": "/dev/null",
            "AWS_PAGER": "",
            "AWS_CLI_AUTO_PROMPT": "off",
        })
        if checksum_mode == "when_required":
            env["AWS_REQUEST_CHECKSUM_CALCULATION"] = "when_required"
        else:
            env.pop("AWS_REQUEST_CHECKSUM_CALCULATION", None)
        return run_cmd([self.aws, "--endpoint-url", f"http://{self.spec.host}:{self.port}"] + args,
                       timeout=timeout, env=env)


def _aws_out(p):
    return snippet(((p.stdout or "") + " " + (p.stderr or "")).strip(), 180)


def check_list_buckets(ctx):
    r = ctx.client.request("GET", "/")
    if r.status != 200:
        return "fail", f"GET / -> HTTP {r.status}: {snippet(r.body, 120)}"
    root = xml_parse(r.body)
    names = []
    for b in xml_all(root, "Bucket"):
        n = xml_text(b, "Name")
        if n:
            names.append(n)
    ok = BENCH_BUCKET in names
    return "pass" if ok else "fail", f"HTTP 200; buckets={names}" + ("" if ok else f" (expected {BENCH_BUCKET!r})")


def check_create_head_delete_bucket(ctx):
    tb = "features-tmp-bucket"
    c = ctx.client
    c.request("DELETE", f"/{tb}")
    r_put = c.request("PUT", f"/{tb}")
    r_head = c.request("HEAD", f"/{tb}")
    r_del = c.request("DELETE", f"/{tb}")
    r_after = c.request("HEAD", f"/{tb}")
    ok = (r_put.status in (200, 204) and r_head.status == 200 and r_del.status in (200, 204)
          and r_after.status == 404)
    detail = (f"PUT -> {r_put.status}, HEAD -> {r_head.status}, DELETE -> {r_del.status}, "
              f"HEAD after delete -> {r_after.status}")
    return ("pass" if ok else "fail"), detail


def check_aws_cli(ctx):
    """Returns dict of aws CLI check results; empty-with-skip if aws is missing."""
    names = ["aws_cli_cp_1kib", "aws_cli_cp_9mib", "aws_cli_ls", "aws_cli_rm", "aws_cli_default_checksums"]
    if not ctx.aws:
        return {n: ("skip", "aws CLI not found on PATH (optional prerequisite)") for n in names}
    out = {}
    c = ctx.client
    tmp = tempfile.mkdtemp(prefix="bench-awscli-")
    try:
        small = bytes((i * 7 + 3) % 256 for i in range(1024))
        big = (bytes(range(256)) * (9 * MiB // 256))  # 9 MiB (9437184 bytes)
        small_path = os.path.join(tmp, "small.bin")
        big_path = os.path.join(tmp, "big9m.bin")
        dl_small = os.path.join(tmp, "small.dl")
        dl_big = os.path.join(tmp, "big9m.dl")
        dl_def = os.path.join(tmp, "default.dl")
        Path(small_path).write_bytes(small)
        Path(big_path).write_bytes(big)
        # 1 KiB cp (upload + download verify)
        p_up = ctx.aws_cli(["s3", "cp", small_path, f"s3://{BENCH_BUCKET}/features/cli-small.bin"])
        p_dn = ctx.aws_cli(["s3", "cp", f"s3://{BENCH_BUCKET}/features/cli-small.bin", dl_small])
        match = os.path.exists(dl_small) and Path(dl_small).read_bytes() == small
        ok = p_up.returncode == 0 and p_dn.returncode == 0 and match
        out["aws_cli_cp_1kib"] = ("pass" if ok else "fail",
                                  f"upload rc={p_up.returncode}, download rc={p_dn.returncode}, content match={match}"
                                  + ("" if ok else f"; {_aws_out(p_up if p_up.returncode else p_dn)}"))
        # 9 MiB cp (CLI multipart upload + download verify)
        p_up = ctx.aws_cli(["s3", "cp", big_path, f"s3://{BENCH_BUCKET}/features/cli-big9m.bin"])
        p_dn = ctx.aws_cli(["s3", "cp", f"s3://{BENCH_BUCKET}/features/cli-big9m.bin", dl_big])
        match = os.path.exists(dl_big) and Path(dl_big).read_bytes() == big
        ok = p_up.returncode == 0 and p_dn.returncode == 0 and match
        out["aws_cli_cp_9mib"] = ("pass" if ok else "fail",
                                  f"upload rc={p_up.returncode}, download rc={p_dn.returncode}, content match={match}"
                                  + ("" if ok else f"; {_aws_out(p_up if p_up.returncode else p_dn)}"))
        # ls
        p = ctx.aws_cli(["s3", "ls", f"s3://{BENCH_BUCKET}/features/"])
        ok = p.returncode == 0 and "cli-big9m.bin" in (p.stdout or "")
        out["aws_cli_ls"] = ("pass" if ok else "fail",
                             f"rc={p.returncode}, lists cli-big9m.bin={'cli-big9m.bin' in (p.stdout or '')}"
                             + ("" if ok else f"; {_aws_out(p)}"))
        # rm + verify gone via signed HEAD
        p = ctx.aws_cli(["s3", "rm", f"s3://{BENCH_BUCKET}/features/cli-small.bin"])
        head = c.request("HEAD", f"/{BENCH_BUCKET}/features/cli-small.bin")
        ok = p.returncode == 0 and head.status == 404
        out["aws_cli_rm"] = ("pass" if ok else "fail",
                             f"rc={p.returncode}, HEAD after rm -> HTTP {head.status}"
                             + ("" if ok else f"; {_aws_out(p)}"))
        # default checksum negotiation (CLI default `when_supported`, no override env)
        p_up = ctx.aws_cli(["s3", "cp", small_path, f"s3://{BENCH_BUCKET}/features/cli-default.bin"], checksum_mode="default")
        p_dn = ctx.aws_cli(["s3", "cp", f"s3://{BENCH_BUCKET}/features/cli-default.bin", dl_def], checksum_mode="default")
        match = os.path.exists(dl_def) and Path(dl_def).read_bytes() == small
        ok = p_up.returncode == 0 and p_dn.returncode == 0 and match
        out["aws_cli_default_checksums"] = ("pass" if ok else "fail",
                                            f"CLI default checksum mode (no AWS_REQUEST_CHECKSUM_CALCULATION): upload rc={p_up.returncode}, "
                                            f"download rc={p_dn.returncode}, content match={match}"
                                            + ("" if ok else f"; {_aws_out(p_up if p_up.returncode else p_dn)}"))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return out


def check_presigned_get(ctx):
    c = ctx.client
    r = c.request("PUT", f"/{BENCH_BUCKET}/features/presign.bin", body=PRESIGN_BODY)
    if r.status not in (200, 201):
        return "fail", f"seed PUT failed: HTTP {r.status}"
    url = c.presign("GET", f"/{BENCH_BUCKET}/features/presign.bin", expires=300)
    parts = urllib.parse.urlsplit(url)
    target = parts.path + ("?" + parts.query if parts.query else "")
    r2 = http_request(ctx.spec.host, ctx.port, "GET", target, timeout=15.0)
    ok = r2.status == 200 and r2.body == PRESIGN_BODY
    return ("pass" if ok else "fail"), f"anonymous GET of presigned URL (X-Amz-Expires=300) -> HTTP {r2.status}, {len(r2.body)} B, body matches={r2.body == PRESIGN_BODY}"


def check_bad_signature(ctx):
    bad = S3Client(ctx.spec.host, ctx.port, ctx.spec.access_key, "wrong-secret-for-bench", ctx.spec.region, timeout=15.0)
    try:
        r = bad.request("GET", "/")
    finally:
        bad.close()
    code = xml_text(xml_parse(r.body), "Code") if r.status != 200 else None
    ok = r.status == 403
    return ("pass" if ok else "fail"), f"GET / with wrong secret -> HTTP {r.status}" + (f" ({code})" if code else "") + " (expected 403)"


def check_cors(ctx):
    spec = ctx.spec
    if spec.kind == "bloodfs":
        cors_xml = (
            "<CORSConfiguration><CORSRule>"
            f"<AllowedOrigin>{CORS_ORIGIN}</AllowedOrigin>"
            "<AllowedMethod>GET</AllowedMethod><AllowedMethod>PUT</AllowedMethod>"
            "<AllowedHeader>*</AllowedHeader>"
            "</CORSRule></CORSConfiguration>"
        ).encode()
        md5 = base64.b64encode(hashlib.md5(cors_xml).digest()).decode()
        rp = ctx.client.request("PUT", f"/{BENCH_BUCKET}", query=[("cors", "")], body=cors_xml,
                                headers={"content-md5": md5, "content-type": "application/xml"})
        pre = _cors_preflight(spec.host, ctx.port)
        acao = pre.header("access-control-allow-origin")
        acam = pre.header("access-control-allow-methods")
        ok = (rp.status in (200, 204) and pre.status in (200, 204) and acao in (CORS_ORIGIN, "*")
              and "GET" in acam.upper())
        return ("pass" if ok else "fail"), (
            f"bucket-level CORS API: PutBucketCors -> HTTP {rp.status}; unsigned OPTIONS preflight -> HTTP {pre.status} "
            f"(ACAO={acao or '—'}, ACAM={acam or '—'})"
        )
    # local-s3: CORS is server-level env config, disabled by default.
    try:
        pre0 = _cors_preflight(spec.host, ctx.port)
        default_status = pre0.status
    except Exception as e:
        default_status = f"error: {type(e).__name__}"

    def aux_probe(port):
        pre = _cors_preflight(spec.host, port)
        return {
            "status": pre.status,
            "acao": pre.header("access-control-allow-origin"),
            "acam": pre.header("access-control-allow-methods"),
        }
    aux = ctx.aux("cors", {"S3_CORS_ALLOWED_ORIGINS": CORS_ORIGIN}, aux_probe)
    ok = (aux["status"] in (200, 204) and aux["acao"] in (CORS_ORIGIN, "*") and "GET" in aux["acam"].upper())
    return ("pass" if ok else "fail"), (
        f"server-level CORS via env only (disabled by default: unsigned OPTIONS -> HTTP {default_status}); "
        f"with S3_CORS_ALLOWED_ORIGINS={CORS_ORIGIN} (throwaway container): OPTIONS -> HTTP {aux['status']} "
        f"(ACAO={aux['acao'] or '—'}, ACAM={aux['acam'] or '—'})"
    )


def check_conditional_put(ctx):
    c = ctx.client
    key = "features/cond.bin"
    c.request("DELETE", f"/{BENCH_BUCKET}/{key}")
    r1 = c.request("PUT", f"/{BENCH_BUCKET}/{key}", body=b"first")
    r2 = c.request("PUT", f"/{BENCH_BUCKET}/{key}", headers={"If-None-Match": "*"}, body=b"second")
    r3 = c.request("GET", f"/{BENCH_BUCKET}/{key}")
    key2 = "features/cond-new.bin"
    c.request("DELETE", f"/{BENCH_BUCKET}/{key2}")
    r4 = c.request("PUT", f"/{BENCH_BUCKET}/{key2}", headers={"If-None-Match": "*"}, body=b"fresh")
    r5 = c.request("GET", f"/{BENCH_BUCKET}/{key2}")
    ok = (r1.status in (200, 201) and r2.status == 412 and r3.status == 200 and r3.body == b"first"
          and r4.status in (200, 201) and r5.status == 200 and r5.body == b"fresh")
    if r2.status == 412:
        mid = "If-None-Match:* on existing -> 412"
    else:
        mid = (f"If-None-Match:* on existing -> {r2.status} (expected 412; object now "
               f"{'still' if r3.body == b'first' else 'was'} {len(r3.body)} B {snippet(r3.body, 20)!r})")
    detail = (f"PUT new -> {r1.status}; {mid}; "
              f"PUT If-None-Match:* on fresh key -> {r4.status} (expected 200)")
    return ("pass" if ok else "fail"), detail


def check_virtual_host(ctx):
    host_hdr = f"{BENCH_BUCKET}.localhost:{ctx.port}"
    r = ctx.client.request("GET", "/features/presign.bin", host_header=host_hdr)
    ok = r.status == 200 and r.body == PRESIGN_BODY
    detail = f"GET /features/presign.bin with Host: {host_hdr} -> HTTP {r.status}"
    if not ok:
        code = xml_text(xml_parse(r.body), "Code") if r.body else None
        detail += f" ({code or snippet(r.body, 80) or 'empty body'})"
    return ("pass" if ok else "fail"), detail


def check_r2(ctx):
    spec = ctx.spec
    auto = S3Client(spec.host, ctx.port, spec.access_key, spec.secret_key, "auto", timeout=30.0)
    try:
        ra = auto.request("GET", "/")
        auto_status = ra.status
    finally:
        auto.close()
    if spec.kind == "local-s3":
        status = "partial" if auto_status == 200 else "fail"
        return status, (
            f"signed with region=auto -> HTTP {auto_status} (region is accepted/ignored); local-s3 has no R2 "
            f"compatibility profile or R2-specific semantics (plain S3 emulation)"
        )

    def aux_probe(port):
        c = S3Client(spec.host, port, spec.access_key, spec.secret_key, "auto", timeout=30.0)
        try:
            res = {"list": c.request("GET", "/")}
            res["put"] = c.request("PUT", f"/{BENCH_BUCKET}/features/r2.bin", body=b"r2-payload")
            res["get"] = c.request("GET", f"/{BENCH_BUCKET}/features/r2.bin")
            res["location"] = c.request("GET", f"/{BENCH_BUCKET}", query=[("location", "")])
            return res
        finally:
            c.close()
    res = ctx.aux("r2", {"BLOODFS_PROFILE": "r2"}, aux_probe)
    loc_root = xml_parse(res["location"].body)
    loc_text = (xml_text(loc_root, "LocationConstraint") or snippet(res["location"].body, 40)) if res["location"].body else ""
    ok = (res["list"].status == 200 and res["put"].status in (200, 201) and res["get"].status == 200
          and res["get"].body == b"r2-payload" and res["location"].status == 200
          and loc_text.strip().strip('"') == "auto")
    detail = (f"s3-profile main instance signed with region=auto -> HTTP {auto_status}; "
              f"r2 profile (throwaway container, BLOODFS_PROFILE=r2, credentials in region=auto): "
              f"ListBuckets {res['list'].status}, PutObject {res['put'].status}, GetObject {res['get'].status}"
              f"{' (body matches)' if res['get'].body == b'r2-payload' else ''}, GetBucketLocation {res['location'].status} "
              f"({loc_text!r})")
    return ("pass" if ok else "fail"), detail


def check_list_pagination(ctx):
    c = ctx.client
    keys = ["a.txt", "a/1.txt", "a/2.txt", "a/sub/3.txt", "b/1.txt", "b/2.txt", "c.txt", "d/1.txt"]
    for k in keys:
        c.request("PUT", f"/{BENCH_BUCKET}/features/pfx/{k}", body=b"p")
    expected_keys = {"features/pfx/a.txt", "features/pfx/c.txt"}
    expected_prefixes = {"features/pfx/a/", "features/pfx/b/", "features/pfx/d/"}
    found_keys, found_prefixes = [], []
    token = None
    pages = 0
    statuses = []
    truncated_flags = []
    while pages < 12:
        q = [("list-type", "2"), ("prefix", "features/pfx/"), ("delimiter", "/"), ("max-keys", "2")]
        if token:
            q.append(("continuation-token", token))
        r = c.request("GET", f"/{BENCH_BUCKET}", query=q)
        statuses.append(r.status)
        if r.status != 200:
            break
        pages += 1
        root = xml_parse(r.body)
        if root is None:
            break
        found_keys += xml_texts(root, "Key")
        for cp in xml_all(root, "CommonPrefixes"):
            p = xml_text(cp, "Prefix")
            if p:
                found_prefixes.append(p)
        trunc = (xml_text(root, "IsTruncated") or "false").lower()
        truncated_flags.append(trunc)
        token = xml_text(root, "NextContinuationToken")
        if trunc != "true" or not token:
            break
    ok = (all(s == 200 for s in statuses) and set(found_keys) == expected_keys
          and set(found_prefixes) == expected_prefixes and len(found_keys) == len(set(found_keys))
          and len(found_prefixes) == len(set(found_prefixes)) and pages < 12)
    detail = (f"{pages} page(s) at max-keys=2: keys={sorted(found_keys)}, common prefixes={sorted(found_prefixes)}"
              + ("" if ok else f" (expected keys={sorted(expected_keys)}, prefixes={sorted(expected_prefixes)}, statuses={statuses})"))
    return ("pass" if ok else "fail"), detail


def check_multipart_etag(ctx):
    c = ctx.client
    key = f"{BENCH_BUCKET}/features/mp-etag.bin"
    c.request("DELETE", f"/{key}")
    r = c.request("POST", f"/{key}", query=[("uploads", "")])
    if r.status != 200:
        return "fail", f"CreateMultipartUpload -> HTTP {r.status}: {snippet(r.body, 100)}"
    uid = xml_text(xml_parse(r.body), "UploadId")
    etags = []
    for n, part in enumerate(MPU_PARTS, 1):
        rr = c.request("PUT", f"/{key}", query=[("partNumber", str(n)), ("uploadId", uid)], body=part)
        if rr.status != 200 or not rr.header("etag"):
            return "fail", f"UploadPart {n} -> HTTP {rr.status} etag={rr.header('etag')!r}"
        etags.append(rr.header("etag").strip())
    xml = "<CompleteMultipartUpload>" + "".join(
        f"<Part><PartNumber>{n}</PartNumber><ETag>{e}</ETag></Part>" for n, e in enumerate(etags, 1)
    ) + "</CompleteMultipartUpload>"
    rc = c.request("POST", f"/{key}", query=[("uploadId", uid)], body=xml.encode())
    if rc.status != 200:
        return "fail", f"CompleteMultipartUpload -> HTTP {rc.status}: {snippet(rc.body, 120)}"
    etag = rc.header("etag") or xml_text(xml_parse(rc.body), "ETag") or ""
    etag = etag.replace("&#34;", '"').replace("&quot;", '"').strip()
    expected = hashlib.md5(b"".join(hashlib.md5(p).digest() for p in MPU_PARTS)).hexdigest() + "-3"
    fmt_ok = bool(re.match(r'^"[0-9a-f]{32}-3"$', etag))
    val_ok = etag.strip('"') == expected
    g = c.request("GET", f"/{key}")
    size_ok = g.status == 200 and len(g.body) == 3 * MPU_PART_SIZE
    ok = fmt_ok and val_ok and size_ok
    return ("pass" if ok else "fail"), (
        f"3 x 5 MiB parts; ETag {etag or '—'} (expected md5(concat(part-md5))-3 = {expected!r}); "
        f"GET size {len(g.body)} B (expected {3 * MPU_PART_SIZE})"
    )


def check_range(ctx):
    c = ctx.client
    body = bytes(range(100))
    c.request("PUT", f"/{BENCH_BUCKET}/features/range.bin", body=body)
    r = c.request("GET", f"/{BENCH_BUCKET}/features/range.bin", headers={"Range": "bytes=10-19"})
    expected = body[10:20]
    ok = r.status == 206 and r.body == expected and r.header("content-range") == "bytes 10-19/100"
    return ("pass" if ok else "fail"), (
        f"Range: bytes=10-19 -> HTTP {r.status}, {len(r.body)} B, Content-Range={r.header('content-range') or '—'}, "
        f"body matches={r.body == expected}"
    )


def check_delete_objects(ctx):
    c = ctx.client
    keys = [f"features/del/{i}.bin" for i in (1, 2, 3)]
    for k in keys:
        c.request("PUT", f"/{BENCH_BUCKET}/{k}", body=b"bye")
    xml = ("<Delete><Quiet>false</Quiet>" + "".join(f"<Object><Key>{k}</Key></Object>" for k in keys)
           + "</Delete>").encode()
    md5 = base64.b64encode(hashlib.md5(xml).digest()).decode()
    r = c.request("POST", f"/{BENCH_BUCKET}", query=[("delete", "")], body=xml,
                  headers={"content-md5": md5, "content-type": "application/xml"})
    root = xml_parse(r.body)
    # Deleted keys are nested under <Deleted><Key>; errors under <Error><Key>.
    deleted = []
    errors = []
    if root is not None:
        for d in xml_all(root, "Deleted"):
            k = xml_text(d, "Key")
            if k:
                deleted.append(k)
        errors = xml_all(root, "Error")
    heads = [c.request("HEAD", f"/{BENCH_BUCKET}/{k}").status for k in keys]
    ok = r.status == 200 and set(deleted) == set(keys) and not errors and all(s == 404 for s in heads)
    return ("pass" if ok else "fail"), (
        f"POST ?delete -> HTTP {r.status}, deleted={sorted(deleted)}, errors={len(errors)}, HEAD after -> {heads}"
    )


def check_copy(ctx):
    c = ctx.client
    r = c.request("PUT", f"/{BENCH_BUCKET}/features/copy-dst.bin",
                  headers={"x-amz-copy-source": f"/{BENCH_BUCKET}/features/presign.bin"})
    root = xml_parse(r.body)
    has_result = xml_find(root, "CopyObjectResult") is not None if root is not None else False
    g = c.request("GET", f"/{BENCH_BUCKET}/features/copy-dst.bin")
    ok = r.status == 200 and has_result and g.status == 200 and g.body == PRESIGN_BODY
    return ("pass" if ok else "fail"), (
        f"CopyObject (x-amz-copy-source=/{BENCH_BUCKET}/features/presign.bin) -> HTTP {r.status}, "
        f"CopyObjectResult={'yes' if has_result else 'no'}; destination GET -> HTTP {g.status}, body matches={g.body == PRESIGN_BODY}"
    )


def check_health(ctx):
    r = anon_get(ctx.spec.host, ctx.port, "/_healthz")
    ok = 200 <= r.status < 300
    detail = f"GET /_healthz -> HTTP {r.status} {snippet(r.body, 60)!r}"
    if not ok and ctx.spec.kind == "bloodfs":
        detail += ("; BloodFS deliberately has no health endpoint on the S3 port (no proprietary endpoints "
                   "invariant): use a signed ListBuckets/HeadBucket, the web console on 9001, or `bloodfs doctor`")
    return ("pass" if ok else "fail"), detail


def check_web_ui(ctx):
    if ctx.spec.kind == "bloodfs":
        # BloodFS serves its web console on a dedicated port (9001) so the API port stays pure S3.
        ui_port = ctx.port + 1
        r = anon_get(ctx.spec.host, ui_port, "/")
        ctype = r.header("content-type")
        looks_html = b"<html" in r.body[:2000].lower() or b"<!doctype html" in r.body[:200].lower()
        ok = r.status == 200 and looks_html
        detail = (f"GET http://{ctx.spec.host}:{ui_port}/ (BloodFS dedicated console port; API port {ctx.port} stays S3-only) "
                  f"-> HTTP {r.status}, {len(r.body)} B, content-type={ctype or '—'}")
        return ("pass" if ok else "fail"), detail
    r = anon_get(ctx.spec.host, ctx.port, "/_ui")
    ctype = r.header("content-type")
    looks_html = b"<html" in r.body[:2000].lower() or b"<!doctype html" in r.body[:200].lower()
    ok = r.status == 200 and looks_html
    detail = f"GET /_ui -> HTTP {r.status}, {len(r.body)} B, content-type={ctype or '—'}"
    return ("pass" if ok else "fail"), detail


def _wrap(fn):
    def runner(ctx):
        try:
            res = fn(ctx)
            return {fn.__name__: res}
        except Exception as e:
            return {fn.__name__: ("fail", f"exception: {type(e).__name__}: {e}")}
    return runner


# (key, human label, runner returning (status, detail) or dict of them)
FEATURE_CHECKS = [
    ("list_buckets", "ListBuckets (signed `GET /`)", _wrap(check_list_buckets)),
    ("create_head_delete_bucket", "CreateBucket / HeadBucket / DeleteBucket", _wrap(check_create_head_delete_bucket)),
    ("aws_cli_cp_1kib", "AWS CLI `s3 cp` 1 KiB (upload + download verify)", None),
    ("aws_cli_cp_9mib", "AWS CLI `s3 cp` 9 MiB (multipart via CLI)", None),
    ("aws_cli_ls", "AWS CLI `s3 ls`", None),
    ("aws_cli_rm", "AWS CLI `s3 rm`", None),
    ("aws_cli_default_checksums", "AWS CLI default checksum mode (no `when_required`)", None),
    ("presigned_get_url", "Presigned GET URL (anonymous fetch)", _wrap(check_presigned_get)),
    ("auth_rejects_bad_signature", "SigV4 rejects bad secret (403)", _wrap(check_bad_signature)),
    ("cors_preflight", "CORS preflight (`OPTIONS` + `Origin`)", _wrap(check_cors)),
    ("conditional_put_if_none_match", "Conditional PUT `If-None-Match: *`", _wrap(check_conditional_put)),
    ("virtual_host_addressing", "Virtual-host addressing (`<bucket>.localhost`)", _wrap(check_virtual_host)),
    ("r2_profile_region_auto", "R2 profile / `region=auto`", _wrap(check_r2)),
    ("list_v2_delimiter_pagination", "ListObjectsV2 delimiter + pagination", _wrap(check_list_pagination)),
    ("multipart_etag_format", "Multipart ETag format (`<md5>-N`)", _wrap(check_multipart_etag)),
    ("range_get", "Range GET (206 + Content-Range)", _wrap(check_range)),
    ("delete_objects", "DeleteObjects (`POST ?delete`)", _wrap(check_delete_objects)),
    ("copy_object", "CopyObject (`x-amz-copy-source`)", _wrap(check_copy)),
    ("health_endpoint", "Dedicated health endpoint (`/_healthz`)", _wrap(check_health)),
    ("web_ui", "Web UI reachable (local-s3 `/_ui` on API port; BloodFS console on separate port 9001)", _wrap(check_web_ui)),
]

AWS_CHECK_KEYS = {"aws_cli_cp_1kib", "aws_cli_cp_9mib", "aws_cli_ls", "aws_cli_rm", "aws_cli_default_checksums"}


def run_features(ctx: FeatureContext):
    out = {}
    aws_results = None
    for key, _label, fn in FEATURE_CHECKS:
        if key in AWS_CHECK_KEYS:
            if aws_results is None:
                try:
                    aws_results = check_aws_cli(ctx)
                except Exception as e:
                    aws_results = {k: ("fail", f"exception: {type(e).__name__}: {e}") for k in AWS_CHECK_KEYS}
            status, detail = aws_results.get(key, ("fail", "aws CLI check missing"))
            out[key] = {"status": status, "detail": detail}
            continue
        try:
            res = fn(ctx)
        except Exception as e:
            res = {key: ("fail", f"exception: {type(e).__name__}: {e}")}
        if isinstance(res, dict) and res:
            status, detail = next(iter(res.values()))
        else:
            status, detail = "fail", "no result"
        out[key] = {"status": status, "detail": detail}
    return out


# --------------------------------------------------------------------------- #
# Per-target orchestration
# --------------------------------------------------------------------------- #

def docker_fresh_startup(spec, startup_runs, keep, warnings):
    """Run `startup_runs` cold starts; return (stats, final_instance_kept_running)."""
    runs = []
    inst = ServerInstance(spec, spec.port, container_name=f"{spec.kind}-bench", keep=keep)
    for i in range(startup_runs):
        log(f"{spec.label}: cold start {i + 1}/{startup_runs} ...")
        try:
            ready_ms = inst.start()
        except Exception:
            tail = inst.log_tail()
            if tail:
                log(f"{spec.label}: server log tail: {tail}")
            raise
        runs.append(round(ready_ms, 2))
        log(f"{spec.label}: cold start {i + 1}/{startup_runs}: {ready_ms:.1f} ms")
        if i < startup_runs - 1:
            inst.stop(remove_data=True)
    method = (
        "time from `docker run -d` invocation to first HTTP 200 on signed GET / (ListBuckets), polled every 10 ms; "
        "fresh empty data dir mounted at /data for every run; process exit detected within 1 s"
        if spec.mode == "docker" else
        "time from local process spawn to first HTTP 200 on signed GET / (ListBuckets), polled every 10 ms; "
        "fresh empty data dir for every run (binary fallback mode — not container startup)"
    )
    stats = {
        "runs_ms": runs,
        "median_ms": round(statistics.median(runs), 2),
        "min_ms": min(runs),
        "max_ms": max(runs),
        "runs": startup_runs,
        "method": method,
    }
    return stats, inst


def ensure_bucket(spec, port, label, warnings):
    c = S3Client(spec.host, port, spec.access_key, spec.secret_key, spec.region, timeout=30.0)
    try:
        r = c.request("GET", "/")
        names = []
        if r.status == 200:
            root = xml_parse(r.body)
            names = [xml_text(b, "Name") for b in xml_all(root, "Bucket")]
        if BENCH_BUCKET not in names:
            rr = c.request("PUT", f"/{BENCH_BUCKET}")
            warnings.append(f"{label}: bucket {BENCH_BUCKET!r} was not pre-created via env; explicit CreateBucket -> HTTP {rr.status}")
    finally:
        c.close()


def probe_static_extras(spec, port, inst, idle_ds, idle_proc):
    health = anon_get(spec.host, port, "/_healthz")
    ui = anon_get(spec.host, port, "/_ui")
    idle_vm_rss = idle_proc.get("rss_bytes") if idle_proc else None
    idle_cpu = idle_cpu_cgroup(inst.container) if (spec.mode == "docker" and idle_proc) else None
    return {
        "idle_vm_rss_bytes": idle_vm_rss,
        "idle_vm_hwm_bytes": idle_proc.get("hwm_bytes") if idle_proc else None,
        "idle_docker_stats": idle_ds,
        "idle_cpu_pct_cgroup_2s": idle_cpu,
        "ui_probe": {
            "path": "/_ui", "http_status": ui.status, "bytes": len(ui.body),
            "content_type": ui.header("content-type"),
            "present": ui.status == 200 and (b"<html" in ui.body[:2000].lower()),
        },
        "health_probe": {
            "path": "/_healthz", "http_status": health.status, "body": snippet(health.body, 60),
            "present": 200 <= health.status < 300,
        },
    }


def run_target(spec: TargetSpec, plan, startup_runs=STARTUP_RUNS, keep=False, warnings=None):
    warnings = warnings if warnings is not None else []
    log(f"=== {spec.label}: starting benchmark ({spec.mode} mode, {spec.image or spec.binary}) ===")
    result = {
        "label": spec.label,
        "kind": spec.kind,
        "run_mode": spec.mode,
        "image_requested": spec.image,
        "binary": spec.binary,
        "endpoint": f"http://{spec.host}:{spec.port}",
        "access_key": spec.access_key,
        "region": spec.region,
        "limits": {"cpus": spec.cpus, "memory": spec.memory},
    }
    if spec.mode == "docker":
        result["image"] = collect_image_meta(spec.image)
        result["version_string"] = None
    else:
        result["image"] = None
        result["version_string"] = binary_version_string(spec.binary) if spec.binary else None
    log(f"{spec.label}: metadata collected ({'image ' + str((result['image'] or {}).get('digest'))[:28] if spec.mode == 'docker' else 'binary ' + str(result['version_string'])})")

    inst = None
    completed = False
    try:
        stats, inst = docker_fresh_startup(spec, startup_runs, keep, warnings)
        result["startup"] = stats
        result["instance"] = inst.describe()

        # --- idle footprint ---
        log(f"{spec.label}: idle sampling ({IDLE_SECONDS:.0f} s) ...")
        time.sleep(IDLE_SECONDS)
        idle_proc = proc_snapshot(inst.container) if spec.mode == "docker" else None
        idle_ds = docker_stats(inst.container) if spec.mode == "docker" else None
        if spec.mode == "binary":
            idle_proc = {"rss_bytes": ps_rss_bytes(inst.proc.pid), "hwm_bytes": None, "usage_usec": None}
        extras = probe_static_extras(spec, spec.port, inst, idle_ds, idle_proc)
        result["static"] = {
            "idle_vm_rss_bytes": extras["idle_vm_rss_bytes"],
            "idle_vm_hwm_bytes": extras["idle_vm_hwm_bytes"],
            "idle_docker_stats": idle_ds,
            "idle_cpu_pct_cgroup_2s": extras["idle_cpu_pct_cgroup_2s"],
            "ui_probe": extras["ui_probe"],
            "health_probe": extras["health_probe"],
        }
        log(f"{spec.label}: idle: VmRSS={_fmt_mib(extras['idle_vm_rss_bytes'])}, "
            f"docker stats mem={(idle_ds or {}).get('mem_usage_raw', 'n/a')}, "
            f"cpu(cgroup 2s)={extras['idle_cpu_pct_cgroup_2s']}")

        ensure_bucket(spec, spec.port, spec.label, warnings)

        # --- feature / correctness matrix ---
        log(f"{spec.label}: feature matrix ...")
        ctx = FeatureContext(spec, spec.port, keep=keep)
        try:
            features = run_features(ctx)
        finally:
            ctx.close()
        result["features"] = features
        passed = sum(1 for v in features.values() if v["status"] == "pass")
        log(f"{spec.label}: feature matrix: {passed}/{len(features)} pass")

        # --- load ---
        log(f"{spec.label}: load phase ({plan['suite']}) ...")
        sampler = ResourceSampler(inst)
        sampler.method = ("docker stats --no-stream back-to-back (MemUsage working set + CPUPerc over the CLI's ~1 s window; "
                          "~1.5-2 s per sample, identical for both servers)" if spec.mode == "docker" else
                          "ps -o rss= on the local process (RSS only; no CPU sampling in binary mode)")
        sampler.start()
        try:
            load = run_load_plan(spec, inst, plan, warnings)
        finally:
            sampler.stop()
        samples = list(sampler.samples)
        load_t0 = min((v["t_start"] for v in load.values()), default=time.time())
        load_t1 = max((v["t_end"] for v in load.values()), default=time.time())
        for key, entry in load.items():
            ws = window_stats(samples, entry["t_start"], entry["t_end"])
            entry["rss_max_bytes"] = ws["rss_max_bytes"]
            entry["rss_median_bytes"] = ws["rss_median_bytes"]
            entry["cpu_max_pct"] = ws["cpu_max_pct"]
            entry["cpu_median_pct"] = ws["cpu_median_pct"]
            entry["resource_samples"] = ws["samples"]
            entry.pop("t_start", None)
            entry.pop("t_end", None)
        result["load"] = load

        # --- after-load footprint ---
        log(f"{spec.label}: settle ({SETTLE_SECONDS:.0f} s) and after-load snapshot ...")
        time.sleep(SETTLE_SECONDS)
        after_ds = docker_stats(inst.container) if spec.mode == "docker" else None
        after_proc = proc_snapshot(inst.container) if spec.mode == "docker" else {"rss_bytes": ps_rss_bytes(inst.proc.pid), "usage_usec": None}
        during = window_stats(samples, load_t0, load_t1, fallback="none")
        result["resources"] = {
            "sampler_method": sampler.method,
            "sampler_interval_s": "~1.5-2 s per docker-stats sample (back-to-back calls with 0.1 s gap; each call ≈1.1 s + VM stats latency)",
            "before": {
                "vm_rss_bytes": extras["idle_vm_rss_bytes"],
                "docker_stats": idle_ds,
                "cpu_pct_cgroup_2s": extras["idle_cpu_pct_cgroup_2s"],
            },
            "during": {
                "samples": during["samples"],
                "rss_max_bytes": during["rss_max_bytes"],
                "rss_median_bytes": during["rss_median_bytes"],
                "cpu_max_pct": during["cpu_max_pct"],
                "cpu_median_pct": during["cpu_median_pct"],
            },
            "after": {
                "vm_rss_bytes": (after_proc or {}).get("rss_bytes"),
                "vm_hwm_bytes": (after_proc or {}).get("hwm_bytes"),
                "docker_stats": after_ds,
            },
            "samples": samples,
        }
        log(f"{spec.label}: during load: peak RSS={_fmt_mib(during['rss_max_bytes'])}, peak CPU={during['cpu_max_pct']}% "
            f"({during['samples']} samples)")
        completed = True
        result["ok"] = True
        return result
    except Exception as e:
        result["ok"] = False
        result["error"] = f"{type(e).__name__}: {e}"
        raise
    finally:
        if inst is not None:
            if keep:
                log(f"{spec.label}: --keep set; leaving {spec.mode} instance running "
                    f"({inst.container if spec.mode == 'docker' else 'pid ' + str(inst.proc.pid if inst.proc else None)})")
            else:
                inst.stop(remove_data=True)


def _fmt_mib(n):
    return f"{n / MiB:.2f} MiB" if n is not None else "n/a"


# --------------------------------------------------------------------------- #
# Formatting helpers for Markdown
# --------------------------------------------------------------------------- #

def esc(text) -> str:
    return str(text).replace("|", "\\|").replace("\n", " ")


def md_table(headers, rows, aligns=None):
    if not rows:
        return "_No rows._"
    al = aligns or ["---"] * len(headers)
    lines = ["| " + " | ".join(str(h) for h in headers) + " |",
             "| " + " | ".join(al) + " |"]
    for row in rows:
        lines.append("| " + " | ".join(esc("" if c is None else c) for c in row) + " |")
    return "\n".join(lines)


def fnum(x, nd=1):
    if x is None:
        return "—"
    return f"{x:,.{nd}f}"


def fmib(n_bytes, nd=2):
    if n_bytes is None:
        return "—"
    return f"{n_bytes / MiB:,.{nd}f} MiB"


def fmb(n_bytes, nd=2):
    if n_bytes is None:
        return "—"
    return f"{n_bytes / 1e6:,.{nd}f} MB"


def fbytes(n_bytes):
    return "—" if n_bytes is None else f"{n_bytes:,} B"


def fusd_pct(x):
    return "—" if x is None else f"{x:.2f}%"


def ratio_str(a, b):
    if a is None or b is None:
        return "—"
    if b == 0:
        return "—"
    return f"{a / b:.2f}×"


def better_of(a, b, higher_better=True):
    if a is None or b is None:
        return "—"
    if a == b:
        return "tie"
    if abs(a - b) <= 0.01 * max(abs(a), abs(b), 1e-12):
        return "tie"
    if higher_better:
        return "BloodFS" if a > b else "local-s3"
    return "BloodFS" if a < b else "local-s3"


def target_of(data, kind):
    return (data.get("targets") or {}).get(kind)


def tget(target, *keys, default=None):
    cur = target
    for k in keys:
        if not isinstance(cur, dict) or k not in cur or cur[k] is None:
            return default
        cur = cur[k]
    return cur


def _load_sorted(data):
    plan = data.get("plan") or {}
    order = []
    try:
        for c in plan["small"]["concurrency"]:
            order.append(f"small_put_1k_c{c}")
        for c in plan["small"]["concurrency"]:
            order.append(f"small_get_1k_c{c}")
        for c in plan["large"]["concurrency"]:
            order.append(f"large_put_8m_c{c}")
        for c in plan["large"]["concurrency"]:
            order.append(f"large_get_8m_c{c}")
        if plan.get("xl"):
            for c in plan["xl"]["concurrency"]:
                order.append(f"xl_put_64m_c{c}")
            for c in plan["xl"]["concurrency"]:
                order.append(f"xl_get_64m_c{c}")
        for c in plan["list"]["concurrency"]:
            order.append(f"list_1000_c{c}")
        order.append("multipart_15m")
        for c in plan["delete"]["concurrency"]:
            order.append(f"delete_c{c}")
    except Exception:
        pass
    seen = set(order)
    for kind in ("bloodfs", "local-s3"):
        t = target_of(data, kind)
        if t:
            for k in (t.get("load") or {}):
                if k not in seen:
                    order.append(k)
                    seen.add(k)
    return order


def _feature_label(key):
    for k, label, _ in FEATURE_CHECKS:
        if k == key:
            return label
    return key


def _mode_description(data):
    modes = []
    for kind in ("bloodfs", "local-s3"):
        t = target_of(data, kind)
        if t:
            modes.append(t.get("run_mode", "docker"))
    if not modes:
        return "unknown"
    if len(modes) == 1:
        return f"single-target ({modes[0]})"
    if all(m == "docker" for m in modes):
        return "docker-vs-docker"
    if all(m == "binary" for m in modes):
        return "binary-vs-binary"
    return "-vs-".join(modes)


def _env_rows(data):
    host = data.get("host") or {}
    dk = data.get("docker") or {}
    cfg = data.get("config") or {}
    mem = host.get("memory_bytes")
    os_str = ""
    if host.get("system") == "Darwin":
        os_str = f"macOS {host.get('macos_version', host.get('release', '?'))} (build {host.get('macos_build', '?')})"
    else:
        os_str = f"{host.get('system', '?')} {host.get('release', '?')}"
    docker_str = "—"
    if dk:
        docker_str = (f"client {dk.get('client_version', '?')} / server {dk.get('server_version', '?')} "
                      f"({dk.get('OperatingSystem', 'Docker')}, {dk.get('OSType', 'linux')}/{dk.get('server_arch', dk.get('Architecture', '?'))}, "
                      f"cgroup {dk.get('CgroupVersion', '?')}, context {dk.get('context', '?')})")
    aws = data.get("aws_cli") or "not found"
    rows = [
        ("Date (UTC)", data.get("started_at", "—")),
        ("Host", f"{host.get('hostname', '?')} ({os_str})"),
        ("CPU", f"{host.get('cpu_brand', '?')} · {host.get('logical_cpus', host.get('cpu_count', '?'))} logical cores visible to host"),
        ("Host memory", f"{mem / (1024 ** 3):.1f} GiB" if mem else "—"),
        ("Python", host.get("python", "?")),
        ("Docker", docker_str),
        ("AWS CLI", aws),
        ("Container limits", f"`--cpus {cfg.get('cpus', CONTAINER_CPUS)} --memory {cfg.get('memory', CONTAINER_MEMORY)}` (per container)"),
        ("Ports", f"BloodFS `127.0.0.1:{cfg.get('bloodfs_port', DEFAULT_BLOODFS_PORT)}`, local-s3 `127.0.0.1:{cfg.get('local_s3_port', DEFAULT_LOCAL_S3_PORT)}`"),
        ("Transport", "Python stdlib SigV4 client over `http.client` keep-alive, raw bodies with hex SHA-256 `x-amz-content-sha256` (identical for both servers)"),
        ("Test bucket / credentials", f"`{BENCH_BUCKET}` · access key `{ACCESS_KEY}` (bench-only credentials)"),
        ("Suite", f"**{data.get('suite', '?')}** · mode: **{_mode_description(data)}** · harness `bench.py` {data.get('harness_version', '?')}"),
        ("Run window", f"{data.get('started_at', '?')} → {data.get('finished_at', '?')} ({data.get('duration_s', '?')} s total)"),
    ]
    return rows


# --------------------------------------------------------------------------- #
# RESULTS.md renderer
# --------------------------------------------------------------------------- #

METHODOLOGY_MD = """### Fairness & methodology

- **Same host, sequential runs.** Both servers run one after another on the same machine (never at the same time); the host is left otherwise idle. Host specs and image digests are recorded above so runs can be compared or reproduced.
- **Identical container limits and mounts.** Each server gets `--cpus 2 --memory 1g --memory-swap 1g --no-healthcheck`, a fresh host directory bind-mounted at `/data` (its native data-dir env: `BLOODFS_DATA_DIR=/data`, `S3_DATA_DIR=/data`), and pre-created test bucket `bench` via its own documented env (`BLOODFS_BUCKETS=bench`, `S3_BUCKETS=bench`). `--no-healthcheck` stops local-s3's image health probe (`wget /_healthz` every 30 s) from adding background noise; health endpoints are probed explicitly instead.
- **Identical client and transport.** Load and most correctness checks use the harness's own stdlib SigV4 client over `http.client` keep-alive connections: one connection per thread, raw payloads, hex SHA-256 `x-amz-content-sha256`, no `Expect: 100-continue`, no SDK retries. The AWS CLI v2 (with `AWS_REQUEST_CHECKSUM_CALCULATION=when_required` for raw payloads) is used only for the dedicated AWS CLI rows, plus one probe of the CLI's default checksum mode (`when_supported`).
- **Cold start.** Measured from the `docker run -d` invocation to the first HTTP 200 on a signed `GET /` (ListBuckets), polled every 10 ms, with a brand-new empty data directory for each run. Includes Docker CLI/daemon scheduling overhead equally for both images. 5 runs; median reported.
- **Warm-up, repeats & time caps.** Every load scenario performs untimed warm-up operations first, then runs a fixed target op count (listed per scenario in §6.4) subject to a per-scenario wall-time cap (quick: 4 s for 1 KiB/List scenarios, 8 s for 8 MiB/DELETE, 10 s for multipart; full: 12–20 s). Fast servers finish the target count; slow servers stop at the cap and report the ops they completed (`⏱`). `--quick` runs each scenario once; `--full` repeats PUT/GET/List scenarios three times and reports the median-throughput repeat in the main table (all repeats are stored in the raw JSON).
- **Latency.** Per-operation wall time measured in the client thread (signing + send + full body read); percentiles are nearest-rank over all successful and failed operations. Throughput counts only successful operations over the wall time from a shared start barrier to the last completed operation.
- **Memory & CPU.** Primary measurements use `docker stats --no-stream`, which needs no shell inside the container and therefore works identically for distroless images (BloodFS) and Alpine/busybox images (local-s3). Idle: after 5 s idle, one `docker stats` snapshot (memory working set and CPU%). Under load: a background thread calls `docker stats --no-stream` back-to-back (one sample ≈ every 1.5–2 s; memory working set + CPU% over the CLI's stats window; 100% = one saturated core, 200% = both allowed cores) for the whole load phase; each load row reports the peak RSS/CPU of samples inside its time window (or the nearest sample within 1.8 s for short scenarios). Where the container has a shell (`local-s3`), `/proc/1/status` `VmRSS` and a 2 s cgroup v2 `usage_usec` CPU delta are recorded as supplementary values only; BloodFS 0.1 images are distroless (`gcr.io/distroless/cc-debian12:nonroot`), so those supplementary fields are `—` for BloodFS.
- **Data directory.** The data directory lives on a host bind mount (Docker Desktop's file-sharing layer on macOS), identical for both servers. Objects are written before they are read; page cache and filesystem cache cannot be dropped from a macOS host, so GET numbers reflect warm-cache loopback throughput and should be read as relative numbers.
- **Client ceiling.** CPython's per-request signing and HTTP overhead (≈0.2–0.5 ms) is identical for both servers but can become the bottleneck for 1 KiB operations at high concurrency. Treat small-object results as end-to-end client+server throughput, not server-only capacity.
- **Scope.** This is a local-development emulator comparison: loopback Docker networking, small object counts, no versioning, no TLS, single node. It does not measure durability, crash safety, or multi-client behaviour."""

NOTES_MD = """- **Image sizes.** Compressed size is the sum of the host-platform manifest's layer + config sizes (what a registry pull transfers); uncompressed size is `docker image inspect .Size`. On Docker Engine 29 `docker images --tree` shows the same content size rounded to two decimals.
- **Health & UI.** local-s3 exposes `/_healthz` and a web UI at `/_ui` on its S3 port. BloodFS keeps port 9000 100% S3/R2 (no health or admin endpoints); its web console (server-rendered HTML in Blood, on by default, disable with `BLOODFS_UI=off` or `--no-ui`) is published on a separate port 9001 and the matrix probes it there. Readiness for BloodFS is a signed `ListBuckets`/`HeadBucket`.
- **Container shells & sampling.** The BloodFS image is distroless (no `/bin/sh`, no `cat`), while local-s3 has a shell. To keep measurement identical, the primary RSS/CPU series for both servers comes from `docker stats --no-stream`; `/proc`-based numbers appear only as clearly labelled supplementary rows for containers that have a shell.
- **CORS model differs.** BloodFS configures CORS per bucket via `PutBucketCors` (S3 API). local-s3 configures CORS server-wide via `S3_CORS_ALLOWED_ORIGINS` env and disables it by default; the matrix reports both its out-of-the-box preflight status and the status with the env set (throwaway container).
- **R2 profile.** BloodFS has an explicit `r2` profile (`BLOODFS_PROFILE=r2`, region `auto`, R2-specific header policy) tested with a throwaway container. local-s3 accepts SigV4 requests signed with region `auto` but has no R2 profile; that row is marked partial.
- **AWS CLI checksums.** AWS CLI 2.40.3 normally sends CRC32 checksums (aws-chunked trailers) with `when_supported`; the harness forces `AWS_REQUEST_CHECKSUM_CALCULATION=when_required` for the main CLI checks and separately probes the default mode so the difference is visible rather than hidden.
- **Cold vs. warm reads.** GET/LIST scenarios run untimed warm-up requests first and reuse keys written during the corresponding PUT scenarios, so reads hit warm server-side state (for local-s3 this includes its in-memory ETag cache and the host page cache). First-read cold-cache latency is not separately reported.
- **Binary fallback mode.** If no BloodFS image can be pulled or built, `run.sh` can run a local binary (`BLOODFS=/path/to/bloodfs` or `--bloodfs-binary`). Those runs are labelled binary mode: startup and memory numbers are not container numbers and are not a Docker-vs-Docker comparison.
- **What is not covered.** No TLS, no SigV4 streaming chunk *signature* verification, no large-scale listing (1000 keys only), no crash/restart recovery, no concurrent multi-host clients, no client-side caching, no 64 MiB objects unless `--full` is used."""


def render_results_md(data, source_name="results/<run>.json"):
    out = []
    t_bfs = target_of(data, "bloodfs")
    t_ls = target_of(data, "local-s3")
    single = not (t_bfs and t_ls)
    out.append("# BloodFS vs local-s3 — Benchmark Results\n")
    out.append(f"> Auto-generated by `benchmarks/bench.py` from `results/{source_name}` (schema 1). "
               "Re-run `./benchmarks/run.sh` instead of editing by hand; narrative goes in `COMPARISON-DRAFT.md`.\n")
    if single:
        present = "BloodFS" if t_bfs else "local-s3"
        out.append(f"> **⚠️ Single-target run ({present} only) — NOT a head-to-head comparison.** "
                   "Missing columns are shown as `—`. Run `./benchmarks/run.sh` with both images available for the full comparison.\n")
    out.append(f"**Suite:** {data.get('suite')} · **Mode:** {_mode_description(data)} · "
               f"**Run:** {data.get('started_at')} → {data.get('finished_at')} ({data.get('duration_s')} s)\n")

    # 1. Environment
    out.append("## 1. Environment\n")
    out.append(md_table(["Item", "Value"], _env_rows(data)))
    out.append("")

    # 2. Images
    out.append("## 2. Images\n")
    def img_row(label, fn):
        vals = []
        for t in (t_bfs, t_ls):
            vals.append(fn(t) if t else "—")
        return [label] + vals
    def imv(t, key):
        if not t or t.get("run_mode") != "docker":
            return None
        return (t.get("image") or {}).get(key)

    def ims(t, key):
        v = imv(t, key)
        return "—" if v in (None, "") else str(v)

    def version_cell(t):
        if imv(t, "version"):
            return str(imv(t, "version"))
        if t and t.get("run_mode") == "binary" and t.get("version_string"):
            return t["version_string"]
        return "—"

    def size_cell(t, key):
        v = imv(t, key)
        if v is None:
            return "—"
        return f"{fmb(v)} ({fbytes(v)})"

    rows = [
        img_row("Image reference", lambda t: f"`{t.get('image_requested')}`" if t and t.get("run_mode") == "docker" else (f"binary `{t.get('binary')}`" if t else "—")),
        img_row("Run mode", lambda t: t.get("run_mode", "—") if t else "—"),
        img_row("Image ID", lambda t: f"`{ims(t, 'id')[:19]}…`" if imv(t, "id") else "—"),
        img_row("Digest / pinned ref", lambda t: f"`{ims(t, 'digest')}`" if imv(t, "digest") else "—"),
        img_row("Version label", version_cell),
        img_row("Upstream revision label", lambda t: ims(t, "revision")),
        img_row("Created", lambda t: ims(t, "created")),
        img_row("**Compressed size**", lambda t: size_cell(t, "compressed_bytes")),
        img_row("Uncompressed size", lambda t: size_cell(t, "size_bytes")),
        img_row("Compressed size source", lambda t: ims(t, "compressed_source")),
        img_row("License label", lambda t: ims(t, "license")),
    ]
    out.append(md_table(["Metric", "BloodFS", "local-s3"], rows))
    out.append("")

    # 3. Startup
    out.append("## 3. Cold start to ready\n")
    def st(t, key, nd=1):
        v = tget(t, "startup", key)
        if v is None:
            return "—"
        if isinstance(v, list):
            return ", ".join(f"{x:,.{nd}f}" for x in v)
        if isinstance(v, (int, float)):
            return f"{v:,.{nd}f}"
        return str(v)
    rows = [
        ["Runs (ms)", st(t_bfs, "runs_ms"), st(t_ls, "runs_ms")],
        ["**Median (ms)**", f"**{st(t_bfs, 'median_ms')}**", f"**{st(t_ls, 'median_ms')}**"],
        ["Min / max (ms)", f"{st(t_bfs, 'min_ms')} / {st(t_bfs, 'max_ms')}", f"{st(t_ls, 'min_ms')} / {st(t_ls, 'max_ms')}"],
        ["Runs", st(t_bfs, "runs", 0), st(t_ls, "runs", 0)],
        ["Method", st(t_bfs, "method"), st(t_ls, "method")],
    ]
    out.append(md_table(["Metric", "BloodFS", "local-s3"], rows))
    out.append("")

    # 4. Static / idle
    out.append("## 4. Idle footprint, health & UI (after 5 s idle)\n")
    def idle_row(label, fn):
        return [label, fn(t_bfs) if t_bfs else "—", fn(t_ls) if t_ls else "—"]
    rows = [
        idle_row("Idle RSS — `docker stats` working set / limit **(primary)**", lambda t: (tget(t, "static", "idle_docker_stats", "mem_usage_raw") or "—")),
        idle_row("Idle CPU% — `docker stats --no-stream` **(primary)**", lambda t: fusd_pct(tget(t, "static", "idle_docker_stats", "cpu_pct"))),
        idle_row("Idle RSS — PID 1 `VmRSS` (`/proc/1/status`, where a shell is available)", lambda t: fmib(tget(t, "static", "idle_vm_rss_bytes"))),
        idle_row("Idle RSS — PID 1 `VmHWM` (high-water mark)", lambda t: fmib(tget(t, "static", "idle_vm_hwm_bytes"))),
        idle_row("Idle CPU% — cgroup `usage_usec` delta over 2 s (where a shell is available)", lambda t: fusd_pct(tget(t, "static", "idle_cpu_pct_cgroup_2s"))),
        idle_row("PIDs — `docker stats`", lambda t: str(tget(t, "static", "idle_docker_stats", "pids")) if tget(t, "static", "idle_docker_stats", "pids") is not None else "—"),
        idle_row("Health endpoint (`/_healthz`)", lambda t: _probe_str(tget(t, "static", "health_probe"))),
        idle_row("Web UI on API port (`/_ui`)", lambda t: _probe_str(tget(t, "static", "ui_probe"))),
    ]
    out.append(md_table(["Metric", "BloodFS", "local-s3"], rows))
    out.append("")

    # 5. Resources under load
    out.append("## 5. Memory & CPU under load\n")
    rows = [
        idle_row("Sampler method", lambda t: tget(t, "resources", "sampler_method") or "—"),
        idle_row("Sampling cadence", lambda t: tget(t, "resources", "sampler_interval_s") or "—"),
        idle_row("Samples during load", lambda t: str(tget(t, "resources", "during", "samples")) if tget(t, "resources", "during", "samples") is not None else "—"),
        idle_row("**Peak RSS during load — `docker stats` working set**", lambda t: f"**{fmib(tget(t, 'resources', 'during', 'rss_max_bytes'))}**"),
        idle_row("Median RSS during load", lambda t: fmib(tget(t, "resources", "during", "rss_median_bytes"))),
        idle_row("**Peak CPU% during load — `docker stats` (100% = 1 core)**", lambda t: f"**{fusd_pct(tget(t, 'resources', 'during', 'cpu_max_pct'))}**"),
        idle_row("Median CPU% during load", lambda t: fusd_pct(tget(t, "resources", "during", "cpu_median_pct"))),
        idle_row("RSS after load — PID 1 `VmRSS` (after 3 s settle, where available)", lambda t: fmib(tget(t, "resources", "after", "vm_rss_bytes"))),
        idle_row("Memory after load — `docker stats` (after 3 s settle)", lambda t: (tget(t, "resources", "after", "docker_stats", "mem_usage_raw") or "—")),
    ]
    out.append(md_table(["Metric", "BloodFS", "local-s3"], rows))
    out.append("")

    # 6. Throughput
    out.append("## 6. Load results\n")
    order = _load_sorted(data)
    def descriptions(key):
        for kind in ("bloodfs", "local-s3"):
            e = tget(target_of(data, kind), "load", key)
            if e:
                return e.get("label", key), e.get("size_label", "—"), e.get("concurrency", "—"), e.get("scenario", "")
        return key, "—", "—", ""
    def lv(key, kind, *fields):
        return tget(target_of(data, kind), "load", key, *fields)
    def mark(val, key, kind, nd=1):
        if val is None:
            return "—"
        e = lv(key, kind, "errors")
        s = fnum(val, nd)
        return s + ("†" if e else "")
    out.append("### 6.1 Throughput — ops/s (higher is better)\n")
    rows = []
    for key in order:
        label, size, conc, scen = descriptions(key)
        a = lv(key, "bloodfs", "ops_per_s")
        b = lv(key, "local-s3", "ops_per_s")
        rows.append([key, label, size, conc, mark(a, key, "bloodfs", 1), mark(b, key, "local-s3", 1), ratio_str(a, b),
                     better_of(a, b, True)])
    out.append(md_table(["Scenario key", "Operation", "Size", "Conc.", "BloodFS ops/s", "local-s3 ops/s", "BloodFS ÷ local-s3", "Faster"], rows))
    out.append("")
    out.append("### 6.2 Bandwidth — MiB/s for byte-moving scenarios (higher is better)\n")
    rows = []
    for key in order:
        label, size, conc, scen = descriptions(key)
        a = lv(key, "bloodfs", "mib_per_s")
        b = lv(key, "local-s3", "mib_per_s")
        if a is None and b is None:
            continue
        rows.append([key, label, size, conc, mark(a, key, "bloodfs", 2), mark(b, key, "local-s3", 2), ratio_str(a, b),
                     better_of(a, b, True)])
    out.append(md_table(["Scenario key", "Operation", "Size", "Conc.", "BloodFS MiB/s", "local-s3 MiB/s", "BloodFS ÷ local-s3", "Faster"], rows))
    out.append("")
    out.append("### 6.3 Latency — milliseconds (lower is better)\n")
    rows = []
    for key in order:
        label, size, conc, scen = descriptions(key)
        cells = [key, label, size, conc]
        for kind in ("bloodfs", "local-s3"):
            for p in ("p50", "p95", "p99"):
                cells.append(mark(lv(key, kind, "latency_ms", p), key, kind, 2))
        rows.append(cells)
    out.append(md_table(["Scenario key", "Operation", "Size", "Conc.", "BloodFS p50", "BloodFS p95", "BloodFS p99",
                         "local-s3 p50", "local-s3 p95", "local-s3 p99"], rows))
    out.append("")
    out.append("### 6.4 Run details (chosen repeat per scenario)\n")
    rows = []
    for key in order:
        label, size, conc, scen = descriptions(key)
        for kind in ("bloodfs", "local-s3"):
            e = tget(target_of(data, kind), "load", key)
            if not e:
                continue
            lab = "BloodFS" if kind == "bloodfs" else "local-s3"
            rows.append([
                lab, key, f"{e.get('ops', '—')} / {e.get('target_ops', '—')} ({e.get('ok', '—')} ok / {e.get('errors', '—')} err)"
                + (" ⏱" if e.get("time_capped") else ""),
                fnum(e.get("duration_s"), 2), fnum(e.get("ops_per_s"), 1), fnum(e.get("mib_per_s"), 2),
                fnum(tget(e, "latency_ms", "p50"), 2), fnum(tget(e, "latency_ms", "p95"), 2),
                fnum(e.get("rss_max_bytes") / MiB if e.get("rss_max_bytes") is not None else None, 1),
                fnum(e.get("cpu_max_pct"), 1), e.get("repeat_count", 1),
            ])
    out.append(md_table(["Server", "Scenario", "Ops done / target (ok / err)", "Wall s", "ops/s", "MiB/s", "p50 ms", "p95 ms",
                         "Peak RSS MiB", "Peak CPU%", "Repeats"], rows))
    out.append("\n`†` = that scenario recorded one or more failed operations on at least one server (see raw JSON `error_samples` and Warnings below). "
               "`⏱` = the scenario hit its per-scenario wall-time cap before reaching the target op count (slow server); ops/s is still measured over the cap window. "
               "Peak RSS/CPU columns are the maximum of `docker stats` samples inside that scenario's time window (or the nearest sample for sub-second scenarios).\n")

    # 7. Feature matrix
    out.append("## 7. Feature & correctness matrix\n")
    keys = []
    for k, _, _ in FEATURE_CHECKS:
        keys.append(k)
    for kind in ("bloodfs", "local-s3"):
        for k in ((target_of(data, kind) or {}).get("features") or {}):
            if k not in keys:
                keys.append(k)
    rows = []
    counts = {"bloodfs": {"pass": 0, "fail": 0, "partial": 0, "skip": 0}, "local-s3": {"pass": 0, "fail": 0, "partial": 0, "skip": 0}}
    for k in keys:
        cells = [f"`{k}` — {_feature_label(k)}"]
        notes = []
        for kind in ("bloodfs", "local-s3"):
            t = target_of(data, kind)
            f = tget(t, "features", k) if t else None
            if not f:
                cells.append("—")
                continue
            st = f.get("status", "fail")
            counts[kind][st] = counts[kind].get(st, 0) + 1
            cells.append(STATUS_ICON.get(st, st))
            notes.append(f"**{t.get('label', kind)}:** {f.get('detail', '')}")
        cells.append(" ".join(notes) if notes else "—")
        rows.append(cells)
    out.append(md_table(["Check", "BloodFS", "local-s3", "Details"], rows, aligns=None))
    out.append("")
    out.append(f"**Totals:** BloodFS — {counts['bloodfs']['pass']} pass, {counts['bloodfs']['partial']} partial, "
               f"{counts['bloodfs']['fail']} fail, {counts['bloodfs']['skip']} skip · local-s3 — {counts['local-s3']['pass']} pass, "
               f"{counts['local-s3']['partial']} partial, {counts['local-s3']['fail']} fail, {counts['local-s3']['skip']} skip "
               f"(out of {len(keys)} checks).\n")

    # 8. Warnings
    warnings = data.get("warnings") or []
    out.append("## 8. Warnings recorded during this run\n")
    if warnings:
        for w in warnings:
            out.append(f"- {w}")
    else:
        out.append("_None._")
    out.append("")

    # 9. Notes
    out.append("## 9. Notes & limitations\n")
    out.append(NOTES_MD)
    out.append("")
    out.append("## 10. Methodology\n")
    out.append(METHODOLOGY_MD)
    out.append("")
    out.append("## 11. Reproduce\n")
    out.append("```bash\n./benchmarks/run.sh --quick          # this report (if suite=quick)\n./benchmarks/run.sh --full           # adds 64 MiB objects, concurrency 32 listings, 3 repeats\n"
               "python3 benchmarks/bench.py report benchmarks/results/<file>.json   # regenerate Markdown from raw JSON\n```\n")
    return "\n".join(out) + "\n"


STATUS_ICON = {"pass": "✅ pass", "fail": "❌ fail", "partial": "⚠️ partial", "skip": "➖ skip"}


def _probe_str(p):
    if not p:
        return "—"
    st = p.get("http_status")
    if p.get("present"):
        if "content_type" in p:
            return f"✅ HTTP {st} ({p.get('bytes', '?')} B, {p.get('content_type') or 'no content-type'})"
        return f"✅ HTTP {st} ({p.get('body', '')!r})"
    if "content_type" in p:
        return f"❌ HTTP {st} (not an HTML UI page)"
    return f"❌ HTTP {st} ({p.get('body', '')!r})"


# --------------------------------------------------------------------------- #
# Headline metrics + COMPARISON-DRAFT.md
# --------------------------------------------------------------------------- #

def extract_headlines(data):
    """Ordered list of headline metric dicts for side-by-side tables."""
    b = target_of(data, "bloodfs")
    l = target_of(data, "local-s3")
    rows = []

    def add(label, unit, getter, nd=1, higher_better=True, fmt=None, warn_getter=None):
        bv = getter(b) if b else None
        lv = getter(l) if l else None
        warn = False
        if warn_getter:
            warn = bool((b and warn_getter(b)) or (l and warn_getter(l)))
        rows.append({
            "label": label, "unit": unit, "bloodfs": bv, "local-s3": lv, "nd": nd,
            "higher_better": higher_better, "fmt": fmt, "warn": warn,
        })

    def img_bytes(key):
        return lambda t: (tget(t, "image", key) / 1e6) if (t.get("run_mode") == "docker" and tget(t, "image", key) is not None) else None

    def scen(key, field):
        return lambda t: tget(t, "load", key, field)

    def errs(key):
        return lambda t: (tget(t, "load", key, "errors") or 0) > 0

    def feat_pass(t):
        f = t.get("features") or {}
        return sum(1 for v in f.values() if v.get("status") == "pass") if f else None

    add("Image size — compressed", "MB", img_bytes("compressed_bytes"), 2, False)
    add("Image size — uncompressed", "MB", img_bytes("size_bytes"), 2, False)
    add("Cold start to ready — median", "ms", lambda t: tget(t, "startup", "median_ms"), 1, False)
    add("Idle memory — docker stats working set", "MiB", lambda t: (tget(t, "static", "idle_docker_stats", "mem_bytes") / MiB) if tget(t, "static", "idle_docker_stats", "mem_bytes") is not None else None, 2, False)
    add("Idle CPU — docker stats", "%", lambda t: tget(t, "static", "idle_docker_stats", "cpu_pct"), 2, False)
    add("Peak RSS under load — docker stats working set", "MiB", lambda t: (tget(t, "resources", "during", "rss_max_bytes") / MiB) if tget(t, "resources", "during", "rss_max_bytes") is not None else None, 2, False)
    add("Peak CPU under load — docker stats (≈1 s window)", "%", lambda t: tget(t, "resources", "during", "cpu_max_pct"), 1, False)

    for key, label in [
        ("small_put_1k_c1", "PUT 1 KiB, c=1"),
        ("small_put_1k_c8", "PUT 1 KiB, c=8"),
        ("small_put_1k_c32", "PUT 1 KiB, c=32"),
        ("small_get_1k_c1", "GET 1 KiB, c=1"),
        ("small_get_1k_c8", "GET 1 KiB, c=8"),
        ("small_get_1k_c32", "GET 1 KiB, c=32"),
    ]:
        add(label, "ops/s", scen(key, "ops_per_s"), 1, True, warn_getter=errs(key))
    for key, label in [
        ("large_put_8m_c1", "PUT 8 MiB, c=1"),
        ("large_put_8m_c8", "PUT 8 MiB, c=8"),
        ("large_put_8m_c32", "PUT 8 MiB, c=32"),
        ("large_get_8m_c1", "GET 8 MiB, c=1"),
        ("large_get_8m_c8", "GET 8 MiB, c=8"),
        ("large_get_8m_c32", "GET 8 MiB, c=32"),
    ]:
        add(label, "MiB/s", scen(key, "mib_per_s"), 2, True, warn_getter=errs(key))
    if (data.get("plan") or {}).get("xl"):
        for key, label in [
            ("xl_put_64m_c1", "PUT 64 MiB, c=1"),
            ("xl_put_64m_c4", "PUT 64 MiB, c=4"),
            ("xl_get_64m_c1", "GET 64 MiB, c=1"),
            ("xl_get_64m_c4", "GET 64 MiB, c=4"),
        ]:
            add(label, "MiB/s", scen(key, "mib_per_s"), 2, True, warn_getter=errs(key))
    for key, label in [
        ("list_1000_c1", "ListObjectsV2 (1000 keys/page), c=1"),
        ("list_1000_c8", "ListObjectsV2 (1000 keys/page), c=8"),
    ]:
        add(label, "ops/s", scen(key, "ops_per_s"), 1, True, warn_getter=errs(key))
    add("Multipart upload (3 × 5 MiB), sequential", "MiB/s", scen("multipart_15m", "mib_per_s"), 2, True, warn_getter=errs("multipart_15m"))
    for key, label in [
        ("delete_c1", "DELETE 1 KiB objects, c=1"),
        ("delete_c8", "DELETE 1 KiB objects, c=8"),
    ]:
        add(label, "ops/s", scen(key, "ops_per_s"), 1, True, warn_getter=errs(key))
    add("Feature checks passed", "", feat_pass, 0, True, fmt="int")
    return [r for r in rows if not (r["bloodfs"] is None and r["local-s3"] is None)]


def _fmt_headline(row, value):
    if value is None:
        return "—"
    if row.get("fmt") == "int":
        return f"{int(value)}"
    return fnum(value, row.get("nd", 1)) + (f" {row['unit']}" if row.get("unit") else "")


def render_headline_table(data, include_ratio=True):
    rows = []
    for r in extract_headlines(data):
        b, l = r["bloodfs"], r["local-s3"]
        better = better_of(b, l, r["higher_better"])
        cells = [r["label"], _fmt_headline(r, b), _fmt_headline(r, l)]
        if include_ratio:
            if r.get("fmt") == "int":
                cells.append("—")
            else:
                cells.append(ratio_str(b, l))
            cells.append(better)
        if r.get("warn"):
            cells[0] = cells[0] + " †"
        rows.append(cells)
    headers = ["Metric", "BloodFS", "local-s3"]
    if include_ratio:
        headers += ["BloodFS ÷ local-s3", "Better"]
    return md_table(headers, rows)


def feature_summary(data):
    b = target_of(data, "bloodfs")
    l = target_of(data, "local-s3")
    keys = []
    for k, _, _ in FEATURE_CHECKS:
        keys.append(k)
    for kind in ("bloodfs", "local-s3"):
        for k in ((target_of(data, kind) or {}).get("features") or {}):
            if k not in keys:
                keys.append(k)
    res = {"bloodfs": {}, "local-s3": {}, "keys": keys}
    for kind in ("bloodfs", "local-s3"):
        t = target_of(data, kind)
        for k in keys:
            f = tget(t, "features", k) if t else None
            res[kind][k] = f.get("status") if f else None
    return res


def auto_observations(data):
    """Factual, ratio-based observations derived only from recorded numbers."""
    obs = []
    b = target_of(data, "bloodfs")
    l = target_of(data, "local-s3")
    if not (b and l):
        return ["Single-target run — no head-to-head observations generated."]
    rows = {r["label"]: r for r in extract_headlines(data)}
    # footprint & startup
    def describe_metric(label, verb):
        r = rows.get(label)
        if r and r["bloodfs"] is not None and r["local-s3"] is not None:
            return (f"{verb}: BloodFS {_fmt_headline(r, r['bloodfs'])} vs local-s3 {_fmt_headline(r, r['local-s3'])} "
                    f"({ratio_str(r['bloodfs'], r['local-s3'])} BloodFS ÷ local-s3)")
        return None
    foot = [x for x in (
        describe_metric("Image size — compressed", "compressed image size"),
        describe_metric("Image size — uncompressed", "uncompressed image size"),
        describe_metric("Cold start to ready — median", "median cold start to first successful ListBuckets"),
    ) if x]
    if foot:
        obs.append("**Image & startup.** " + "; ".join(foot) + ".")
    res = [x for x in (
        describe_metric("Idle memory — docker stats working set", "idle memory (docker stats working set)"),
        describe_metric("Peak RSS under load — docker stats working set", "peak memory under load (docker stats working set)"),
        describe_metric("Peak CPU under load — docker stats (≈1 s window)", "peak CPU under load (docker stats, 100% = one core)"),
    ) if x]
    if res:
        obs.append("**Memory & CPU.** " + "; ".join(res) + ". `docker stats` working set includes reclaimable cache accounting; treat memory numbers as container-level indicators, not allocator-level process RSS.")
    # throughput
    wins_b = []
    wins_l = []
    for r in extract_headlines(data):
        if r["unit"] not in ("ops/s", "MiB/s") or r["bloodfs"] is None or r["local-s3"] is None:
            continue
        if r["bloodfs"] <= 0 or r["local-s3"] <= 0:
            continue
        better = better_of(r["bloodfs"], r["local-s3"], True)
        ratio = max(r["bloodfs"], r["local-s3"]) / min(r["bloodfs"], r["local-s3"])
        if better == "BloodFS":
            wins_b.append((ratio, f"**{r['label']}**: BloodFS {_fmt_headline(r, r['bloodfs'])} vs local-s3 {_fmt_headline(r, r['local-s3'])} ({ratio:.2f}× higher)"))
        elif better == "local-s3":
            wins_l.append((ratio, f"**{r['label']}**: local-s3 {_fmt_headline(r, r['local-s3'])} vs BloodFS {_fmt_headline(r, r['bloodfs'])} ({ratio:.2f}× higher)"))
    if wins_b or wins_l:
        total_rows = len(wins_b) + len(wins_l)
        sentences = []
        if wins_b:
            sentences.append(f"**BloodFS is faster** (beyond a 1% tie band) on {len(wins_b)} of {total_rows} throughput rows; "
                             f"largest margins: " + "; ".join(t for _, t in sorted(wins_b, reverse=True)[:4]) + ".")
        if wins_l:
            sentences.append(f"**local-s3 is faster** on {len(wins_l)} of {total_rows} throughput rows; "
                             f"largest margins: " + "; ".join(t for _, t in sorted(wins_l, reverse=True)[:4]) + ".")
        obs.append("**Load results.** " + " ".join(sentences)
                   + " Small-object rows are end-to-end client+server numbers and can be limited by the Python client; see limitations.")
    # features
    fs = feature_summary(data)
    def count(kind, st):
        return sum(1 for k in fs["keys"] if fs[kind].get(k) == st)
    total = len([k for k in fs["keys"] if fs["bloodfs"].get(k) is not None or fs["local-s3"].get(k) is not None])
    txt = (f"**Features & compatibility.** BloodFS passes {count('bloodfs', 'pass')}/{total} checks; local-s3 passes "
           f"{count('local-s3', 'pass')}/{total}")
    if count("local-s3", "partial"):
        txt += f" (+{count('local-s3', 'partial')} partial)"
    if count("bloodfs", "partial"):
        txt += f" (+{count('bloodfs', 'partial')} partial)"
    txt += "."
    b_only = [k for k in fs["keys"] if fs["bloodfs"].get(k) == "pass" and fs["local-s3"].get(k) in ("fail", "partial")]
    l_only = [k for k in fs["keys"] if fs["local-s3"].get(k) == "pass" and fs["bloodfs"].get(k) in ("fail", "partial")]
    both_fail = [k for k in fs["keys"] if fs["bloodfs"].get(k) == "fail" and fs["local-s3"].get(k) == "fail"]
    partial_b = [k for k in fs["keys"] if fs["bloodfs"].get(k) == "partial"]
    partial_l = [k for k in fs["keys"] if fs["local-s3"].get(k) == "partial"]
    if b_only:
        txt += " Passes only BloodFS: " + ", ".join(f"`{k}`" for k in b_only) + "."
    if l_only:
        txt += " Passes only local-s3: " + ", ".join(f"`{k}`" for k in l_only) + "."
    if partial_b:
        txt += " Partial — BloodFS: " + ", ".join(f"`{k}`" for k in partial_b) + "."
    if partial_l:
        txt += " Partial — local-s3: " + ", ".join(f"`{k}`" for k in partial_l) + "."
    if both_fail:
        txt += " Failing on both: " + ", ".join(f"`{k}`" for k in both_fail) + "."
    obs.append(txt)
    err_rows = [r["label"] for r in extract_headlines(data) if r["warn"]]
    if err_rows:
        obs.append("**⚠️ Rows with failed operations (†):** " + ", ".join(err_rows) + ". Treat those numbers as partial; see `RESULTS.md` warnings.")
    return obs


def render_comparison_md(data, source_name):
    b = target_of(data, "bloodfs")
    l = target_of(data, "local-s3")
    single = not (b and l)
    host = data.get("host") or {}
    cfg = data.get("config") or {}
    out = []
    out.append("# BloodFS vs local-s3: a Docker-vs-Docker local S3 emulator benchmark\n")
    out.append("<!-- GitHub-post-ready draft generated by benchmarks/bench.py. Edit the narrative and disclosures freely before posting. -->\n")
    if single:
        out.append(f"> **Draft — single-target run only ({'BloodFS' if b else 'local-s3'}).** No head-to-head numbers yet; "
                   "run `./benchmarks/run.sh` with both images for the comparison.\n")
    out.append("## TL;DR\n")
    if not single:
        rows = {r["label"]: r for r in extract_headlines(data)}
        bullets = []
        def pick(label, unit):
            r = rows.get(label)
            if not r or r["bloodfs"] is None or r["local-s3"] is None:
                return None
            return f"{_fmt_headline(r, r['bloodfs'])} vs {_fmt_headline(r, r['local-s3'])} ({ratio_str(r['bloodfs'], r['local-s3'])})"
        im = pick("Image size — compressed", "MB")
        if im:
            bullets.append(f"- **Image size (compressed):** BloodFS {im}.")
        st = pick("Cold start to ready — median", "ms")
        if st:
            bullets.append(f"- **Cold start to first successful request (median of {tget(b, 'startup', 'runs')} runs):** BloodFS {st}.")
        rss = pick("Peak RSS under load — docker stats working set", "MiB")
        idle = pick("Idle memory — docker stats working set", "MiB")
        if idle:
            bullets.append(f"- **Idle memory (docker stats working set):** BloodFS {idle}.")
        if rss:
            bullets.append(f"- **Peak memory under load (docker stats working set):** BloodFS {rss}.")
        for label in ("PUT 1 KiB, c=8", "GET 1 KiB, c=8", "PUT 8 MiB, c=1", "GET 8 MiB, c=1", "Multipart upload (3 × 5 MiB), sequential", "ListObjectsV2 (1000 keys/page), c=1"):
            p = pick(label, "")
            if p:
                bullets.append(f"- **{label}:** BloodFS {p}.")
        fs = feature_summary(data)
        total = len([k for k in fs["keys"] if fs["bloodfs"].get(k) is not None or fs["local-s3"].get(k) is not None])
        bp = sum(1 for k in fs["keys"] if fs["bloodfs"].get(k) == "pass")
        lp = sum(1 for k in fs["keys"] if fs["local-s3"].get(k) == "pass")
        bullets.append(f"- **Feature/correctness matrix:** BloodFS passes {bp}/{total} checks, local-s3 passes {lp}/{total} (see matrix below for where they differ).")
        out.append("\n".join(bullets) + "\n")
    else:
        out.append("_Single-target draft — fill in after a two-target run._\n")

    out.append("## Setup\n")
    os_str = (f"macOS {host.get('macos_version', '?')} ({host.get('macos_build', '?')})" if host.get("system") == "Darwin"
              else f"{host.get('system', '?')} {host.get('release', '?')}")
    mem = host.get("memory_bytes")
    dk = data.get("docker") or {}
    out.append("\n".join([
        f"- **Date:** {data.get('started_at', '?')} (UTC), suite `{data.get('suite')}`, mode `{_mode_description(data)}`, harness `bench.py` {data.get('harness_version', '?')}.",
        f"- **Host:** {host.get('cpu_brand', '?')}, {host.get('logical_cpus', host.get('cpu_count', '?'))} logical cores, "
        f"{f'{mem / (1024 ** 3):.1f} GiB' if mem else '?'} RAM, {os_str}.",
        f"- **Runtime:** Docker Engine {dk.get('server_version', '?')} ({dk.get('OperatingSystem', 'Docker Desktop')}, {dk.get('server_arch', '?')}, cgroup {dk.get('CgroupVersion', '?')}), Python {host.get('python', '?')}.",
        f"- **Containers:** both servers run sequentially on the same host with `--cpus {cfg.get('cpus', CONTAINER_CPUS)} --memory {cfg.get('memory', CONTAINER_MEMORY)}`, a fresh host bind mount at `/data`, and identical pre-created bucket `bench`.",
        f"- **Images:** BloodFS {_img_pin(b)}; local-s3 {_img_pin(l)}.",
        "- **Client:** identical stdlib-Python SigV4 client over `http.client` keep-alive connections (raw payloads, hex SHA-256 payload hash) for all load and most correctness checks; AWS CLI v2 only for the CLI rows.",
    ]) + "\n")

    out.append("## Headline numbers\n")
    out.append(render_headline_table(data))
    out.append("\n*Ratio = BloodFS ÷ local-s3 (throughput: higher is better for BloodFS; size/startup/RSS/CPU: lower is better for BloodFS). "
               "† = at least one server reported failed operations in that scenario; see `RESULTS.md`.*\n")

    # Throughput & latency detail
    out.append("## Throughput & latency detail\n")
    order = _load_sorted(data)
    rows = []
    for key in order:
        eb = tget(b, "load", key) if b else None
        el = tget(l, "load", key) if l else None
        ref = eb or el
        if not ref:
            continue
        def cell(e, field, nd):
            if not e:
                return "—"
            v = tget(e, field) if "." not in field else tget(e, *field.split("."))
            if v is None:
                return "—"
            return fnum(v, nd) + ("†" if e.get("errors") else "")
        rows.append([
            key, ref.get("size_label", "—"), ref.get("concurrency", "—"),
            cell(eb, "ops_per_s", 1), cell(el, "ops_per_s", 1),
            cell(eb, "mib_per_s", 2), cell(el, "mib_per_s", 2),
            cell(eb, "latency_ms.p50", 2), cell(el, "latency_ms.p50", 2),
            cell(eb, "latency_ms.p95", 2), cell(el, "latency_ms.p95", 2),
        ])
    out.append(md_table(["Scenario", "Size", "Conc.", "BloodFS ops/s", "local-s3 ops/s", "BloodFS MiB/s", "local-s3 MiB/s",
                         "BloodFS p50 ms", "local-s3 p50 ms", "BloodFS p95 ms", "local-s3 p95 ms"], rows))
    out.append("")

    # Feature matrix
    out.append("## Feature & correctness matrix\n")
    fs = feature_summary(data)
    rows = []
    for k in fs["keys"]:
        if fs["bloodfs"].get(k) is None and fs["local-s3"].get(k) is None:
            continue
        cells = [f"`{k}` — {_feature_label(k)}",
                 STATUS_ICON.get(fs["bloodfs"].get(k), "—") if b else "—",
                 STATUS_ICON.get(fs["local-s3"].get(k), "—") if l else "—"]
        notes = []
        for kind, t in (("bloodfs", b), ("local-s3", l)):
            f = tget(t, "features", k) if t else None
            if f:
                notes.append(f"**{t.get('label', kind)}:** {f.get('detail', '')}")
        cells.append(" ".join(notes) if notes else "—")
        rows.append(cells)
    out.append(md_table(["Check", "BloodFS", "local-s3", "Observed result"], rows))
    out.append("")

    # What this means
    out.append("## What this means\n")
    out.append("<!-- Auto-generated, ratio-based observations from this run only. Rewrite in your own words before posting. -->\n")
    for item in auto_observations(data):
        out.append(f"- {item}")
    out.append("\n<!-- EDIT: add 2–3 sentences of interpretation, intended audience, and whether these numbers change your choice of emulator. -->\n")

    # Disclosures
    out.append("## Disclosures\n")
    disc = [
        "- **BloodFS is the author's own project.** This benchmark was written by the BloodFS maintainer (GitHub [@lohitcode](https://github.com/lohitcode)) to compare it fairly against an existing MIT-licensed tool; treat it as a self-benchmark and check the raw JSON and scripts in the repository.",
        "- **local-s3 is an independent project** by shyim ([github.com/shyim/local-s3](https://github.com/shyim/local-s3), MIT). No affiliation; its maintainers have not reviewed this harness.",
        f"- **local-s3 version tested:** {_img_pin(l)}" + (f", upstream revision `{tget(l, 'image', 'revision')}`" if tget(l, "image", "revision") else "") + (f", image built {tget(l, 'image', 'created')}" if tget(l, "image", "created") else "") + ".",
        f"- **BloodFS version tested:** {_img_pin(b)}" + (f", version label `{tget(b, 'image', 'version')}`" if tget(b, "image", "version") else (f", `{tget(b, 'version_string')}`" if tget(b, "version_string") else "")) + ".",
        "- **No funding or payment** was exchanged with any third party for this comparison. All numbers were produced by the scripts in `benchmarks/` on the host described above.",
        "- **Edits:** `<!-- EDIT: disclose any manual edits to the auto-generated numbers or narrative, or state that numbers are unedited. -->`",
    ]
    out.append("\n".join(disc) + "\n")

    # Limitations
    out.append("## Limitations & fairness notes\n")
    lim = [
        "Loopback Docker Desktop networking on one machine; absolute latencies are influenced by the VM's file-sharing and network stack and both images are affected equally.",
        "HTTP page cache cannot be dropped from the host, so reads are warm-cache; objects are always written before they are read.",
        "Small-object figures include Python client signing/HTTP overhead and can be client-bound at higher concurrency.",
        "Only one host, one run per scenario in quick mode; run `./benchmarks/run.sh --full` for repeated runs and 64 MiB objects and compare medians.",
        "BloodFS keeps its S3 port free of health/admin endpoints (the invariant is tested), so the `/_healthz` row fails for BloodFS by design rather than by defect; its web console is probed on its dedicated port 9001.",
        "local-s3 CORS is server-level env configuration (disabled by default) while BloodFS uses the S3 `PutBucketCors` API; the matrix records both local-s3 states.",
        "Not measured: TLS, durability/crash recovery, multi-node behaviour, versioning, long-running soak behaviour, large-scale listings, or SDK-specific retry behaviour.",
        "See `benchmarks/RESULTS.md` §9–10 and `benchmarks/README.md` for the full methodology and caveats.",
    ]
    out.append("\n".join(f"- {x}" for x in lim) + "\n")

    # Reproduction
    out.append("## Reproduce\n")
    out.append("```bash\n"
               "git clone https://github.com/lohitcode/bloodfs && cd bloodfs\n"
               f"./benchmarks/run.sh --{data.get('suite', 'quick')}\n"
               "python3 benchmarks/bench.py report benchmarks/results/<timestamp>.json\n"
               "```\n")
    out.append(f"Raw data: `benchmarks/results/{source_name}` · Full report: `benchmarks/RESULTS.md` · Harness: `benchmarks/bench.py` {data.get('harness_version', '?')} · "
               f"Run window: {data.get('started_at', '?')} → {data.get('finished_at', '?')} ({data.get('duration_s', '?')} s).\n")
    return "\n".join(out) + "\n"


def _img_pin(t):
    if not t:
        return "not run"
    if t.get("run_mode") != "docker":
        return f"binary `{t.get('binary')}` (not Docker)"
    im = t.get("image") or {}
    digest = im.get("digest") or im.get("id") or "unknown digest"
    return f"`{t.get('image_requested')}` ({digest})"


def write_reports(data, source_path: Path, results_md: Path, comparison_md: Path):
    source_name = source_path.name
    results_md.parent.mkdir(parents=True, exist_ok=True)
    comparison_md.parent.mkdir(parents=True, exist_ok=True)
    results_md.write_text(render_results_md(data, source_name), encoding="utf-8")
    comparison_md.write_text(render_comparison_md(data, source_name), encoding="utf-8")


# --------------------------------------------------------------------------- #
# CLI commands
# --------------------------------------------------------------------------- #

def cmd_run(args):
    suite = args.suite
    kinds = [args.only] if args.only else ["bloodfs", "local-s3"]
    specs = {}
    if "bloodfs" in kinds:
        specs["bloodfs"] = TargetSpec(
            kind="bloodfs", label="BloodFS", mode=args.bloodfs_mode,
            image=args.bloodfs_image if args.bloodfs_mode == "docker" else None,
            binary=args.bloodfs_binary if args.bloodfs_mode == "binary" else None,
            port=args.bloodfs_port, cpus=args.cpus, memory=args.memory,
        )
    if "local-s3" in kinds:
        specs["local-s3"] = TargetSpec(
            kind="local-s3", label="local-s3", mode=args.local_s3_mode,
            image=args.local_s3_image if args.local_s3_mode == "docker" else None,
            binary=args.local_s3_binary if args.local_s3_mode == "binary" else None,
            port=args.local_s3_port, cpus=args.cpus, memory=args.memory,
        )
    # --- preflight -----------------------------------------------------------
    need_docker = any(s.mode == "docker" for s in specs.values())
    d_ok = docker_ok()
    if need_docker and not d_ok:
        raise BenchError(
            "Docker daemon is not reachable (`docker info` failed). Start Docker Desktop / the daemon, "
            "or pass --bloodfs-binary / --local-s3-binary to run binaries instead."
        )
    for s in specs.values():
        if s.mode == "docker":
            if not docker_image_exists(s.image):
                raise BenchError(
                    f"{s.label} image `{s.image}` is not available locally. Pull it first, pass --build "
                    f"(BloodFS) or let ./benchmarks/run.sh resolve/pull/build images for you."
                )
        else:
            if not s.binary or not (os.path.isfile(s.binary) and os.access(s.binary, os.X_OK)):
                raise BenchError(f"{s.label} binary {s.binary!r} does not exist or is not executable.")
        if port_in_use(s.host, s.port):
            raise BenchError(
                f"port {s.port} on {s.host} is already in use (needed for {s.label}). "
                f"Stop that process or pass --bloodfs-port/--local-s3-port."
            )

    started = utc_now()
    ts = started.strftime("%Y%m%d-%H%M%S")
    out_path = Path(args.out) if args.out else (DEFAULT_RESULTS_DIR / f"{ts}.json")
    results_md = Path(args.results_md) if args.results_md else DEFAULT_RESULTS_MD
    comparison_md = Path(args.comparison_md) if args.comparison_md else DEFAULT_COMPARISON_MD
    plan = build_plan(suite)
    data = {
        "schema": 1,
        "harness_version": HARNESS_VERSION,
        "suite": suite,
        "started_at": iso(started),
        "finished_at": None,
        "duration_s": None,
        "host": collect_host_info(),
        "docker": collect_docker_info() if d_ok else None,
        "aws_cli": aws_cli_version(),
        "config": {
            "cpus": args.cpus, "memory": args.memory,
            "bloodfs_port": args.bloodfs_port, "local_s3_port": args.local_s3_port,
            "bloodfs_mode": args.bloodfs_mode, "local_s3_mode": args.local_s3_mode,
            "bloodfs_image": args.bloodfs_image, "local_s3_image": args.local_s3_image,
            "bloodfs_binary": args.bloodfs_binary, "local_s3_binary": args.local_s3_binary,
            "bucket": BENCH_BUCKET, "access_key": ACCESS_KEY, "region": DEFAULT_REGION,
            "cors_origin": CORS_ORIGIN,
            "startup_runs": args.startup_runs, "idle_seconds": IDLE_SECONDS,
            "sampler": "docker stats --no-stream back-to-back (~1.5-2 s per sample); /proc readouts are supplementary only",
            "aws_checksum_env": "AWS_REQUEST_CHECKSUM_CALCULATION=when_required",
        },
        "plan": plan,
        "targets": {},
        "warnings": [],
    }
    log(f"BloodFS vs local-s3 benchmark — suite={suite}, harness {HARNESS_VERSION}")
    log(f"host: {data['host'].get('cpu_brand', '?')} / {data['host'].get('logical_cpus', '?')} logical cores / "
        f"{data['host'].get('macos_version', data['host'].get('release', '?'))} / docker {((data.get('docker') or {}).get('server_version', 'n/a'))}")
    log(f"output: {out_path}")
    error = None
    try:
        for kind in ("bloodfs", "local-s3"):
            if kind not in specs:
                continue
            res = run_target(specs[kind], plan, startup_runs=args.startup_runs, keep=args.keep, warnings=data["warnings"])
            data["targets"][kind] = res
    except BenchError as e:
        error = str(e)
    except Exception as e:  # unexpected: still persist partial data for debugging
        error = f"{type(e).__name__}: {e}"
    finished = utc_now()
    data["finished_at"] = iso(finished)
    data["duration_s"] = round((finished - started).total_seconds(), 2)
    if error:
        data["error"] = error
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text(json.dumps(data, indent=2, default=str), encoding="utf-8")
    if error:
        print(f"\nERROR: {error}", file=sys.stderr)
        print(f"Partial raw data: {out_path}", file=sys.stderr)
        return 2
    if not args.no_markdown:
        write_reports(data, out_path, results_md, comparison_md)
        log(f"wrote {results_md}")
        log(f"wrote {comparison_md}")
    log(f"wrote {out_path} ({data['duration_s']} s total)")
    # console summary
    f_ok = [t for t in data["targets"].values() if t.get("ok")]
    if len(f_ok) == 2 and not args.json:
        log("headline (BloodFS vs local-s3):")
        for r in extract_headlines(data):
            if r["bloodfs"] is None and r["local-s3"] is None:
                continue
            log(f"  {r['label']}: {_fmt_headline(r, r['bloodfs'])} vs {_fmt_headline(r, r['local-s3'])}  [{ratio_str(r['bloodfs'], r['local-s3'])}]")
    if args.json:
        print(json.dumps({"out": str(out_path), "results_md": str(results_md), "comparison_md": str(comparison_md),
                          "duration_s": data["duration_s"]}, indent=2))
    return 0


def cmd_report(args):
    src = Path(args.file)
    if not src.is_file():
        raise BenchError(f"results file not found: {src}")
    data = json.loads(src.read_text(encoding="utf-8"))
    results_md = Path(args.results_md) if args.results_md else DEFAULT_RESULTS_MD
    comparison_md = Path(args.comparison_md) if args.comparison_md else DEFAULT_COMPARISON_MD
    write_reports(data, src, results_md, comparison_md)
    log(f"wrote {results_md}")
    log(f"wrote {comparison_md}")
    return 0


def cmd_doctor(args):
    print(f"bench.py {HARNESS_VERSION} — environment check")
    print(f"python:        {platform.python_version()} ({sys.executable})")
    print(f"repo root:     {REPO_ROOT}")
    d_ok = docker_ok()
    print(f"docker:        {'OK' if d_ok else 'NOT AVAILABLE (docker info failed)'}")
    if d_ok:
        di = collect_docker_info() or {}
        print(f"  client/server: {di.get('client_version')} / {di.get('server_version')}  "
              f"({di.get('OperatingSystem', '?')}, {di.get('server_arch', '?')}, cgroup {di.get('CgroupVersion', '?')})")
        for label, ref in (("BloodFS image", DEFAULT_BLOODFS_IMAGE), ("local-s3 image", DEFAULT_LOCAL_S3_IMAGE)):
            if docker_image_exists(ref):
                r = run_cmd(["docker", "images", "--format", "{{.ID}} {{.Size}}", ref], timeout=15)
                print(f"  {label}: {ref} present ({r.stdout.strip()})")
            else:
                print(f"  {label}: {ref} NOT present locally")
    print(f"aws cli:       {aws_cli_version() or 'not found (optional — CLI matrix rows will be skipped)'}")
    print(f"Dockerfile:    {'present' if (REPO_ROOT / 'Dockerfile').is_file() else 'not present (run.sh --build unavailable)'}")
    for label, port in (("bloodfs", DEFAULT_BLOODFS_PORT), ("local-s3", DEFAULT_LOCAL_S3_PORT),
                        ("bloodfs aux (R2)", DEFAULT_BLOODFS_PORT + AUX_PORT_OFFSET),
                        ("local-s3 aux (CORS)", DEFAULT_LOCAL_S3_PORT + AUX_PORT_OFFSET)):
        print(f"port {port} ({label}): {'IN USE' if port_in_use('127.0.0.1', port) else 'free'}")
    return 0


def build_parser():
    p = argparse.ArgumentParser(
        prog="bench.py",
        description="BloodFS vs shyim/local-s3 Docker-vs-Docker benchmark harness (stdlib only).",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="Usually invoked through ./benchmarks/run.sh, which resolves images and calls `bench.py run`.",
    )
    sub = p.add_subparsers(dest="cmd")

    r = sub.add_parser("run", help="run the benchmark suite")
    r.add_argument("--suite", choices=["quick", "full"], default="quick")
    r.add_argument("--bloodfs-image", default=DEFAULT_BLOODFS_IMAGE)
    r.add_argument("--local-s3-image", default=DEFAULT_LOCAL_S3_IMAGE)
    r.add_argument("--bloodfs-mode", choices=["docker", "binary"], default="docker")
    r.add_argument("--local-s3-mode", choices=["docker", "binary"], default="docker")
    r.add_argument("--bloodfs-binary", default=None, help="path to a bloodfs binary (required when --bloodfs-mode binary)")
    r.add_argument("--local-s3-binary", default=None, help="path to a local-s3 binary (required when --local-s3-mode binary)")
    r.add_argument("--only", choices=["bloodfs", "local-s3"], default=None, help="benchmark only one server (single-target run)")
    r.add_argument("--bloodfs-port", type=int, default=DEFAULT_BLOODFS_PORT)
    r.add_argument("--local-s3-port", type=int, default=DEFAULT_LOCAL_S3_PORT)
    r.add_argument("--cpus", default=CONTAINER_CPUS)
    r.add_argument("--memory", default=CONTAINER_MEMORY)
    r.add_argument("--startup-runs", type=int, default=STARTUP_RUNS)
    r.add_argument("--out", default=None, help="raw JSON output path (default benchmarks/results/<timestamp>.json)")
    r.add_argument("--results-md", default=None, help="path for generated RESULTS.md (default benchmarks/RESULTS.md)")
    r.add_argument("--comparison-md", default=None, help="path for generated COMPARISON-DRAFT.md (default benchmarks/COMPARISON-DRAFT.md)")
    r.add_argument("--no-markdown", action="store_true", help="write only the raw JSON")
    r.add_argument("--keep", action="store_true", help="leave containers/processes running after the run for inspection")
    r.add_argument("--json", action="store_true", help="print a small JSON summary instead of the headline table")

    rp = sub.add_parser("report", help="regenerate RESULTS.md and COMPARISON-DRAFT.md from a raw JSON file")
    rp.add_argument("file")
    rp.add_argument("--results-md", default=None)
    rp.add_argument("--comparison-md", default=None)

    sub.add_parser("doctor", help="check Docker, images, aws CLI, and ports")
    return p


def main(argv=None):
    parser = build_parser()
    args = parser.parse_args(argv)
    if not args.cmd:
        parser.print_help()
        return 2
    try:
        if args.cmd == "run":
            return cmd_run(args)
        if args.cmd == "report":
            return cmd_report(args)
        if args.cmd == "doctor":
            return cmd_doctor(args)
    except BenchError as e:
        print(f"ERROR: {e}", file=sys.stderr)
        return 2
    except KeyboardInterrupt:
        print("\nInterrupted.", file=sys.stderr)
        return 130
    return 2


if __name__ == "__main__":
    sys.exit(main())
