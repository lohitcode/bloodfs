#!/usr/bin/env python3
"""Helper utilities for the BloodFS contract test suite (Python stdlib only).

Invoked from bash via `python3 lib/tool.py <subcommand> ...` (see py_get in lib.sh).
"""
import base64
import hashlib
import os
import re
import struct
import sys
import zlib


# ---------------------------------------------------------------------------
# XML helpers (namespace-agnostic, match by local name)
# ---------------------------------------------------------------------------

def _local(tag):
    return tag.rsplit("}", 1)[-1] if isinstance(tag, str) else ""


def _ns(tag):
    if isinstance(tag, str) and tag.startswith("{"):
        return tag[1:].split("}", 1)[0]
    return ""


def _load_xml(path):
    import xml.etree.ElementTree as ET
    with open(path, "rb") as f:
        data = f.read()
    return ET.fromstring(data)


def _find_first(root, name):
    for el in root.iter():
        if _local(el.tag) == name:
            return el
    return None


def cmd_error_summary(args):
    """Print root, ns, Code, Message, Resource, RequestId (one per line) for an error body."""
    root = ns = code = msg = res = rid = ""
    try:
        r = _load_xml(args[0])
        root, ns = _local(r.tag), _ns(r.tag)
        for name, val in (("Code", "code"), ("Message", "msg"), ("Resource", "res"), ("RequestId", "rid")):
            el = _find_first(r, name)
            if el is not None and el.text:
                if val == "code":
                    code = el.text
                elif val == "msg":
                    msg = el.text
                elif val == "res":
                    res = el.text
                elif val == "rid":
                    rid = el.text
    except Exception as exc:
        sys.stderr.write("error-summary: %s\n" % exc)
    for v in (root, ns, code, msg, res, rid):
        print(" ".join((v or "").split()))
        # message is the only field that can contain spaces; printed on its own line


def cmd_xml_root(args):
    print(_local(_load_xml(args[0]).tag))


def cmd_xml_ns(args):
    print(_ns(_load_xml(args[0]).tag))


def cmd_xml_text(args):
    try:
        root = _load_xml(args[0])
    except Exception as exc:  # malformed / empty body
        sys.stderr.write("xml-text: %s\n" % exc)
        return 0
    el = _find_first(root, args[1])
    if el is not None:
        print(el.text or "")


def cmd_xml_texts(args):
    try:
        root = _load_xml(args[0])
    except Exception as exc:
        sys.stderr.write("xml-texts: %s\n" % exc)
        return 0
    for el in root.iter():
        if _local(el.tag) == args[1]:
            print(el.text or "")


def cmd_xml_child_texts(args):
    """xml-child-texts FILE PARENT CHILD: texts of direct CHILD elements of every PARENT."""
    try:
        root = _load_xml(args[0])
    except Exception as exc:
        sys.stderr.write("xml-child-texts: %s\n" % exc)
        return 0
    for el in root.iter():
        if _local(el.tag) == args[1]:
            for ch in el:
                if _local(ch.tag) == args[2]:
                    print(ch.text or "")


def cmd_xml_child_count(args):
    try:
        root = _load_xml(args[0])
    except Exception:
        print("0")
        return 0
    n = 0
    for el in root.iter():
        if _local(el.tag) == args[1]:
            for ch in el:
                if _local(ch.tag) == args[2]:
                    n += 1
    print(n)


def cmd_xml_count(args):
    try:
        root = _load_xml(args[0])
    except Exception:
        print("0")
        return 0
    n = 0
    for el in root.iter():
        if _local(el.tag) == args[1]:
            n += 1
    print(n)


def cmd_xml_attr(args):
    try:
        root = _load_xml(args[0])
    except Exception:
        return 0
    el = _find_first(root, args[1])
    if el is not None:
        print(el.attrib.get(args[2], ""))


def cmd_xml_valid(args):
    try:
        _load_xml(args[0])
    except Exception:
        return 1
    return 0


def cmd_xml_text_attr(args):
    """Print `text|attr`? Not used; kept for extension."""
    return 0


# ---------------------------------------------------------------------------
# JSON / header helpers
# ---------------------------------------------------------------------------

def _jget(obj, path):
    cur = obj
    for part in re.findall(r"[^.\[\]]+|\[\d+\]", path):
        if part.startswith("["):
            cur = cur[int(part[1:-1])]
        else:
            if not isinstance(cur, dict) or part not in cur:
                raise KeyError(part)
            cur = cur[part]
    return cur


def cmd_json_get(args):
    import json
    try:
        with open(args[0], "r", encoding="utf-8") as f:
            obj = json.load(f)
        val = _jget(obj, args[1]) if len(args) > 1 and args[1] else obj
    except Exception as exc:
        sys.stderr.write("json-get: %s\n" % exc)
        return 0
    if isinstance(val, bool):
        print("true" if val else "false")
    elif val is None:
        print("")
    elif isinstance(val, (dict, list)):
        print(json.dumps(val, separators=(",", ":"), sort_keys=True))
    else:
        print(val)


def cmd_json_valid(args):
    import json
    try:
        with open(args[0], "r", encoding="utf-8") as f:
            json.load(f)
    except Exception as exc:
        sys.stderr.write("json-valid: %s\n" % exc)
        return 1
    return 0


def _load_headers(path):
    with open(path, "r", encoding="utf-8") as f:
        raw = json.load(f)
    return {k.lower(): v for k, v in raw.items()}


def cmd_hdr(args):
    try:
        hdrs = _load_headers(args[0])
    except Exception as exc:
        sys.stderr.write("hdr: %s\n" % exc)
        return 0
    print(hdrs.get(args[1].lower(), ""))


def cmd_hdr_has(args):
    try:
        hdrs = _load_headers(args[0])
    except Exception:
        print("no")
        return 0
    print("yes" if args[1].lower() in hdrs else "no")


def cmd_hdr_list(args):
    try:
        hdrs = _load_headers(args[0])
    except Exception:
        return 0
    for k in sorted(hdrs):
        print(k)


# ---------------------------------------------------------------------------
# AWS CLI / strings / hashing
# ---------------------------------------------------------------------------

def cmd_cli_error_code(args):
    text = sys.stdin.read()
    m = re.search(r"An error occurred \(([^)]+)\)", text)
    if m:
        print(m.group(1))
    else:
        m = re.search(r"\(([A-Za-z0-9]+)\) when calling", text)
        print(m.group(1) if m else "")


def cmd_quote_key(args):
    import urllib.parse
    # Same safe set as botocore for S3 keys: unreserved + '/'
    print(urllib.parse.quote(args[0], safe="/~"))


def cmd_quote(args):
    import urllib.parse
    safe = args[1] if len(args) > 1 else ""
    print(urllib.parse.quote(args[0], safe=safe))


def cmd_unquote(args):
    import urllib.parse
    print(urllib.parse.unquote(args[0]))


def cmd_lower(args):
    print(args[0].lower())


def cmd_repeat(args):
    # repeat <char> <count>  (for oversized metadata / keys)
    ch = args[0]
    n = int(args[1])
    sys.stdout.write(ch * n + "\n")


def cmd_b64(args):
    print(base64.b64encode(args[0].encode("utf-8")).decode("ascii"))


def cmd_b64_file(args):
    with open(args[0], "rb") as f:
        print(base64.b64encode(f.read()).decode("ascii"))


def cmd_md5_hex(args):
    print(hashlib.md5(args[0].encode("utf-8")).hexdigest())


def cmd_md5_hex_file(args):
    with open(args[0], "rb") as f:
        print(hashlib.md5(f.read()).hexdigest())


def cmd_md5_b64(args):
    if len(args) > 1 and args[1] == "file":
        with open(args[0], "rb") as f:
            data = f.read()
    else:
        data = args[0].encode("utf-8")
    print(base64.b64encode(hashlib.md5(data).digest()).decode("ascii"))


def cmd_sha256_file(args):
    with open(args[0], "rb") as f:
        print(hashlib.sha256(f.read()).hexdigest())


def cmd_sha256_concat(args):
    h = hashlib.sha256()
    for p in args:
        with open(p, "rb") as f:
            while True:
                chunk = f.read(1024 * 1024)
                if not chunk:
                    break
                h.update(chunk)
    print(h.hexdigest())


def cmd_multipart_etag(args):
    """multipart-etag ETAG1 [ETAG2 ...] -> md5(concat(binary md5s))-N (unquoted)."""
    h = hashlib.md5()
    for tok in args:
        t = tok.strip()
        if t.startswith("W/") or t.startswith("w/"):
            t = t[2:]
        if len(t) >= 2 and t[0] == '"' and t[-1] == '"':
            t = t[1:-1]
        h.update(bytes.fromhex(t))
    print("%s-%d" % (h.hexdigest(), len(args)))


def cmd_size_file(args):
    print(os.path.getsize(args[0]))


def cmd_concat_files(args):
    out, inputs = args[0], args[1:]
    with open(out, "wb") as w:
        for p in inputs:
            with open(p, "rb") as f:
                while True:
                    chunk = f.read(1024 * 1024)
                    if not chunk:
                        break
                    w.write(chunk)


# ---------------------------------------------------------------------------
# Checksums: CRC32, CRC32C (Castagnoli), CRC64NVME, MD5, SHA1, SHA256
# ---------------------------------------------------------------------------

def _make_table(poly):
    table = []
    for i in range(256):
        crc = i
        for _ in range(8):
            if crc & 1:
                crc = (crc >> 1) ^ poly
            else:
                crc >>= 1
        table.append(crc & 0xFFFFFFFF)
    return table


_CRC32C_TABLE = _make_table(0x82F63B78)


def crc32(data):
    return zlib.crc32(data) & 0xFFFFFFFF


def crc32c(data):
    crc = 0xFFFFFFFF
    for b in data:
        crc = _CRC32C_TABLE[(crc ^ b) & 0xFF] ^ (crc >> 8)
    return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF


def crc64nvme(data):
    # Reflected CRC-64/NVME polynomial 0x9A6C9329AC4BC9B5, init/xorout all ones.
    poly = 0x9A6C9329AC4BC9B5
    table = []
    for i in range(256):
        crc = i
        for _ in range(8):
            if crc & 1:
                crc = (crc >> 1) ^ poly
            else:
                crc >>= 1
        table.append(crc & 0xFFFFFFFFFFFFFFFF)
    crc = 0xFFFFFFFFFFFFFFFF
    for b in data:
        crc = table[(crc ^ b) & 0xFF] ^ (crc >> 8)
    return (crc ^ 0xFFFFFFFFFFFFFFFF) & 0xFFFFFFFFFFFFFFFF


def cmd_checksum(args):
    alg = args[0].upper()
    if len(args) > 2 and args[2] == "file":
        with open(args[1], "rb") as f:
            data = f.read()
    else:
        data = args[1].encode("utf-8")
    if alg in ("CRC32", "CRC32C", "CRC64NVME"):
        # Optional self-check hook: "check" as third arg verifies the NVME check value.
        if alg == "CRC64NVME" and len(args) > 2 and args[2] == "check":
            print("0x%016X" % crc64nvme(b"123456789"))
            return 0
    if alg == "CRC32":
        raw = struct.pack(">I", crc32(data))
    elif alg == "CRC32C":
        raw = struct.pack(">I", crc32c(data))
    elif alg == "CRC64NVME":
        raw = struct.pack(">Q", crc64nvme(data))
    elif alg == "SHA1":
        raw = hashlib.sha1(data).digest()
    elif alg == "SHA256":
        raw = hashlib.sha256(data).digest()
    elif alg == "MD5":
        raw = hashlib.md5(data).digest()
    else:
        sys.stderr.write("checksum: unknown algorithm %s\n" % alg)
        return 1
    print(base64.b64encode(raw).decode("ascii"))
    return 0


# ---------------------------------------------------------------------------
# Misc: random bytes, free port, HTTP dates, URL tampering
# ---------------------------------------------------------------------------

def cmd_rand_bytes(args):
    n = int(args[0])
    path = args[1]
    with open(path, "wb") as f:
        remaining = n
        while remaining > 0:
            chunk = os.urandom(min(remaining, 1024 * 1024))
            f.write(chunk)
            remaining -= len(chunk)


def cmd_free_port(args):
    import socket
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", 0))
    print(s.getsockname()[1])
    s.close()


def cmd_http_date_shift(args):
    import datetime
    import email.utils
    dt = email.utils.parsedate_to_datetime(args[0])
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=datetime.timezone.utc)
    dt = dt.astimezone(datetime.timezone.utc) + datetime.timedelta(seconds=int(args[1]))
    print(email.utils.format_datetime(dt, usegmt=True))


def cmd_now_amz_date(args):
    import datetime
    dt = datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(seconds=int(args[0]) if args else 0)
    print(dt.strftime("%Y%m%dT%H%M%SZ"))


def cmd_presign_tamper(args):
    """Flip the final hex digit of X-Amz-Signature in a presigned URL."""
    url = args[0]
    m = re.search(r"X-Amz-Signature=([0-9a-fA-F]+)", url)
    if not m:
        print(url)
        return 0
    sig = m.group(1)
    last = sig[-1]
    repl = "0" if last != "0" else "1"
    new_sig = sig[:-1] + repl
    print(url[: m.start(1)] + new_sig + url[m.end(1):])
    return 0


def cmd_head_file(args):
    n = int(args[1]) if len(args) > 1 else 200
    try:
        with open(args[0], "rb") as f:
            data = f.read(n + 1)
    except Exception:
        return 0
    txt = data[:n].decode("utf-8", "replace")
    # single line for compact failure details
    print(" ".join(txt.split()))


def cmd_rand_hex(args):
    n = int(args[0]) if args else 6
    print(os.urandom(max(1, n)).hex()[:n])


COMMANDS = {
    "error-summary": cmd_error_summary,
    "xml-root": cmd_xml_root,
    "xml-ns": cmd_xml_ns,
    "xml-text": cmd_xml_text,
    "xml-texts": cmd_xml_texts,
    "xml-child-texts": cmd_xml_child_texts,
    "xml-child-count": cmd_xml_child_count,
    "xml-count": cmd_xml_count,
    "xml-attr": cmd_xml_attr,
    "xml-valid": cmd_xml_valid,
    "json-get": cmd_json_get,
    "json-valid": cmd_json_valid,
    "hdr": cmd_hdr,
    "hdr-has": cmd_hdr_has,
    "hdr-list": cmd_hdr_list,
    "cli-error-code": cmd_cli_error_code,
    "quote-key": cmd_quote_key,
    "quote": cmd_quote,
    "unquote": cmd_unquote,
    "lower": cmd_lower,
    "repeat": cmd_repeat,
    "b64": cmd_b64,
    "b64-file": cmd_b64_file,
    "md5-hex": cmd_md5_hex,
    "md5-hex-file": cmd_md5_hex_file,
    "md5-b64": cmd_md5_b64,
    "sha256-file": cmd_sha256_file,
    "sha256-concat": cmd_sha256_concat,
    "multipart-etag": cmd_multipart_etag,
    "size-file": cmd_size_file,
    "concat-files": cmd_concat_files,
    "checksum": cmd_checksum,
    "rand-bytes": cmd_rand_bytes,
    "rand-hex": cmd_rand_hex,
    "free-port": cmd_free_port,
    "http-date-shift": cmd_http_date_shift,
    "now-amz-date": cmd_now_amz_date,
    "presign-tamper": cmd_presign_tamper,
    "head-file": cmd_head_file,
}


def main():
    if len(sys.argv) < 2 or sys.argv[1] not in COMMANDS:
        sys.stderr.write("usage: tool.py <command> [args...]\ncommands: %s\n" % ", ".join(sorted(COMMANDS)))
        return 2
    return COMMANDS[sys.argv[1]](sys.argv[2:]) or 0


if __name__ == "__main__":
    sys.exit(main())
