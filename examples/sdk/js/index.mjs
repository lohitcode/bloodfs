#!/usr/bin/env node
// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 BloodFS contributors
//
// S3 smoke-flow demo for BloodFS using the official AWS SDK for JavaScript v3.

import {
  S3Client,
  CreateBucketCommand,
  PutObjectCommand,
  GetObjectCommand,
  ListObjectsV2Command,
  ListBucketsCommand,
  HeadObjectCommand,
  DeleteObjectCommand,
} from "@aws-sdk/client-s3";
import { getSignedUrl } from "@aws-sdk/s3-request-presigner";

const LANG = "js";

const env = (name, fallback) => process.env[name] || fallback;
const log = (message) => console.log(`[${LANG}] ${message}`);

function makeClient(endpoint, credentials, region) {
  return new S3Client({
    endpoint,
    region,
    forcePathStyle: true,
    credentials,
    maxAttempts: 1,
  });
}

async function waitReady(client) {
  const deadline = Date.now() + 45_000;
  let lastError;
  while (Date.now() < deadline) {
    try {
      await client.send(new ListBucketsCommand({}));
      return;
    } catch (error) {
      lastError = error;
      await new Promise((resolve) => setTimeout(resolve, 1000));
    }
  }
  throw new Error(`BloodFS not ready after 45s: ${lastError}`);
}

async function ensureBucket(client, bucket) {
  try {
    await client.send(new CreateBucketCommand({ Bucket: bucket }));
    log(`created bucket ${bucket}`);
  } catch (error) {
    const code = error?.Code ?? error?.code ?? error?.name;
    if (code !== "BucketAlreadyOwnedByYou") {
      throw error;
    }
    log(`bucket ${bucket} already exists`);
  }
}

async function listKeys(client, bucket) {
  const response = await client.send(new ListObjectsV2Command({ Bucket: bucket }));
  return (response.Contents ?? []).map((object) => object.Key);
}

async function run() {
  const endpoint = env("BLOODFS_ENDPOINT", "http://127.0.0.1:9000").replace(/\/+$/, "");
  const accessKeyId = env("AWS_ACCESS_KEY_ID", "bloodfs");
  const secretAccessKey = env("AWS_SECRET_ACCESS_KEY", "bloodfs-dev-secret");
  const region = env("AWS_REGION", "us-east-1");
  const bucket = env("BLOODFS_BUCKET", "sdk-js");

  const client = makeClient(endpoint, { accessKeyId, secretAccessKey }, region);
  await waitReady(client);
  log(`BloodFS ready at ${endpoint}`);

  await ensureBucket(client, bucket);

  const key = "hello.txt";
  const payload = "hello from JavaScript (@aws-sdk/client-s3)\n";

  await client.send(
    new PutObjectCommand({
      Bucket: bucket,
      Key: key,
      Body: payload,
      ContentType: "text/plain; charset=utf-8",
    }),
  );
  log(`PUT ${key} (${Buffer.byteLength(payload)} bytes)`);

  const getResponse = await client.send(new GetObjectCommand({ Bucket: bucket, Key: key }));
  const got = await getResponse.Body.transformToString();
  if (got !== payload) {
    throw new Error(`GET body mismatch: got ${JSON.stringify(got)} want ${JSON.stringify(payload)}`);
  }
  log(`GET ${key} verified (${Buffer.byteLength(got)} bytes)`);

  const keys = await listKeys(client, bucket);
  if (!keys.includes(key)) {
    throw new Error(`ListObjectsV2 missing ${key} (saw ${JSON.stringify(keys)})`);
  }
  log(`LIST sees ${key}`);

  const head = await client.send(new HeadObjectCommand({ Bucket: bucket, Key: key }));
  if (head.ContentLength !== Buffer.byteLength(payload)) {
    throw new Error(
      `HEAD Content-Length = ${head.ContentLength}, want ${Buffer.byteLength(payload)}`,
    );
  }
  if (!head.ETag) {
    throw new Error("HEAD returned an empty ETag");
  }
  log(`HEAD ${key} Content-Length=${head.ContentLength} ETag=${head.ETag}`);

  const url = await getSignedUrl(client, new GetObjectCommand({ Bucket: bucket, Key: key }), {
    expiresIn: 60,
  });
  const response = await fetch(url);
  if (!response.ok) {
    throw new Error(`presigned GET status = ${response.status}, want 200`);
  }
  const presignedBody = await response.text();
  if (presignedBody !== payload) {
    throw new Error(`presigned GET body mismatch: got ${JSON.stringify(presignedBody)}`);
  }
  log("presigned GET verified");

  const tempKey = "delete-me.txt";
  await client.send(
    new PutObjectCommand({ Bucket: bucket, Key: tempKey, Body: "temporary\n" }),
  );
  await client.send(new DeleteObjectCommand({ Bucket: bucket, Key: tempKey }));
  if ((await listKeys(client, bucket)).includes(tempKey)) {
    throw new Error(`ListObjectsV2 still contains ${tempKey} after DELETE`);
  }
  log(`DELETE ${tempKey} verified`);

  console.log(`SDK DEMO OK: ${LANG}`);
}

run().catch((error) => {
  console.error(`SDK DEMO FAILED: ${LANG}: ${error?.stack ?? error}`);
  process.exit(1);
});
