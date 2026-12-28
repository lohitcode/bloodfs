#!/usr/bin/env python3
"""Build results.json from the raw result log written by lib.sh.

Raw log format (one record per line, fields separated by ASCII unit separator 0x1f):
  profile <US> id <US> status <US> base64(detail)
"""
import base64
import datetime
import json
import sys


def main():
    if len(sys.argv) < 4:
        sys.stderr.write("usage: report.py RAW_LOG OUT_JSON TOP_PROFILE [ENDPOINT] [DURATION]\n")
        return 2
    raw_log, out_json, top_profile = sys.argv[1], sys.argv[2], sys.argv[3]
    endpoint = sys.argv[4] if len(sys.argv) > 4 else ""
    duration = sys.argv[5] if len(sys.argv) > 5 else ""

    tests = []
    summary = {"total": 0, "passed": 0, "failed": 0, "skipped": 0}
    try:
        with open(raw_log, "r", encoding="utf-8") as f:
            lines = f.read().splitlines()
    except FileNotFoundError:
        lines = []

    for line in lines:
        if not line.strip():
            continue
        parts = line.split("\x1f")
        while len(parts) < 4:
            parts.append("")
        profile, tid, status, detail_b64 = parts[0], parts[1], parts[2], parts[3]
        try:
            detail = base64.b64decode(detail_b64).decode("utf-8", "replace") if detail_b64 else ""
        except Exception:
            detail = ""
        group, name = "", ""
        short = tid.split("/", 1)[-1]
        if "." in short:
            group, name = short.split(".", 1)
        else:
            group = short
        tests.append({
            "id": tid,
            "profile": profile,
            "group": group,
            "name": name,
            "status": status,
            "detail": detail,
        })
        summary["total"] += 1
        if status == "pass":
            summary["passed"] += 1
        elif status == "fail":
            summary["failed"] += 1
        elif status == "skip":
            summary["skipped"] += 1

    doc = {
        "profile": top_profile,
        "schema": "bloodfs.contract-tests/v1",
        "endpoint": endpoint,
        "generated_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "tests": tests,
        "summary": summary,
    }
    if duration:
        try:
            doc["duration_seconds"] = round(float(duration), 2)
        except ValueError:
            pass
    with open(out_json, "w", encoding="utf-8") as f:
        json.dump(doc, f, indent=2)
        f.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
