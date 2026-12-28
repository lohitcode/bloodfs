#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 BloodFS contributors
"""S3 smoke-flow demo for BloodFS using the official AWS SDK for Python (boto3)."""

from __future__ import annotations

import os
import sys
import time
import urllib.request

import boto3
from botocore.config import Config
from botocore.exceptions import ClientError

LANG = "python"


def env(name: str, default: str) -> str:
    return os.environ.get(name) or default


def log(message: str) -> None:
    print(f"[{LANG}] {message}", flush=True)


def make_client(endpoint: str, access_key: str, secret_key: str, region: str):
    return boto3.client(
        "s3",
        endpoint_url=endpoint,
        region_name=region,
        aws_access_key_id=access_key,
        aws_secret_access_key=secret_key,
        config=Config(
            signature_version="s3v4",
            s3={"addressing_style": "path"},
            retries={"max_attempts": 1, "mode": "standard"},
            connect_timeout=3,
            read_timeout=15,
        ),
    )


def wait_ready(s3) -> None:
    deadline = time.monotonic() + 45
    last_error: Exception | None = None
    while time.monotonic() < deadline:
        try:
            s3.list_buckets()
            return
        except Exception as exc:  # connection refused, reset, 5xx while starting
            last_error = exc
            time.sleep(1)
    raise RuntimeError(f"BloodFS not ready after 45s: {last_error}")


def ensure_bucket(s3, bucket: str) -> None:
    try:
        s3.create_bucket(Bucket=bucket)
        log(f"created bucket {bucket}")
    except ClientError as exc:
        code = exc.response.get("Error", {}).get("Code", "")
        if code != "BucketAlreadyOwnedByYou":
            raise
        log(f"bucket {bucket} already exists")


def list_keys(s3, bucket: str) -> list[str]:
    response = s3.list_objects_v2(Bucket=bucket)
    return [obj["Key"] for obj in response.get("Contents", [])]


def run() -> None:
    endpoint = env("BLOODFS_ENDPOINT", "http://127.0.0.1:9000").rstrip("/")
    access_key = env("AWS_ACCESS_KEY_ID", "bloodfs")
    secret_key = env("AWS_SECRET_ACCESS_KEY", "bloodfs-dev-secret")
    region = env("AWS_REGION", "us-east-1")
    bucket = env("BLOODFS_BUCKET", "sdk-python")

    s3 = make_client(endpoint, access_key, secret_key, region)
    wait_ready(s3)
    log(f"BloodFS ready at {endpoint}")

    ensure_bucket(s3, bucket)

    key = "hello.txt"
    payload = b"hello from Python (boto3)\n"

    s3.put_object(Bucket=bucket, Key=key, Body=payload, ContentType="text/plain; charset=utf-8")
    log(f"PUT {key} ({len(payload)} bytes)")

    got = s3.get_object(Bucket=bucket, Key=key)["Body"].read()
    if got != payload:
        raise AssertionError(f"GET body mismatch: got {got!r} want {payload!r}")
    log(f"GET {key} verified ({len(got)} bytes)")

    keys = list_keys(s3, bucket)
    if key not in keys:
        raise AssertionError(f"ListObjectsV2 missing {key} (saw {keys})")
    log(f"LIST sees {key}")

    head = s3.head_object(Bucket=bucket, Key=key)
    if head["ContentLength"] != len(payload):
        raise AssertionError(f"HEAD Content-Length = {head['ContentLength']}, want {len(payload)}")
    if not head.get("ETag"):
        raise AssertionError("HEAD returned an empty ETag")
    log(f"HEAD {key} Content-Length={head['ContentLength']} ETag={head['ETag']}")

    url = s3.generate_presigned_url(
        "get_object", Params={"Bucket": bucket, "Key": key}, ExpiresIn=60
    )
    with urllib.request.urlopen(url, timeout=10) as response:
        status = response.status
        presigned_body = response.read()
    if status != 200:
        raise AssertionError(f"presigned GET status = {status}, want 200")
    if presigned_body != payload:
        raise AssertionError(f"presigned GET body mismatch: got {presigned_body!r}")
    log("presigned GET verified")

    temp_key = "delete-me.txt"
    s3.put_object(Bucket=bucket, Key=temp_key, Body=b"temporary\n")
    s3.delete_object(Bucket=bucket, Key=temp_key)
    if temp_key in list_keys(s3, bucket):
        raise AssertionError(f"ListObjectsV2 still contains {temp_key} after DELETE")
    log(f"DELETE {temp_key} verified")

    print(f"SDK DEMO OK: {LANG}", flush=True)


if __name__ == "__main__":
    try:
        run()
    except Exception as exc:
        print(f"SDK DEMO FAILED: {LANG}: {exc}", file=sys.stderr)
        sys.exit(1)
