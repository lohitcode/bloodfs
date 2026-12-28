// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 BloodFS contributors
//
// S3 smoke-flow demo for BloodFS using the official AWS SDK for Rust.

use std::env;
use std::error::Error;
use std::time::Duration;

use aws_sdk_s3::config::{BehaviorVersion, Credentials, Region};
use aws_sdk_s3::error::SdkError;
use aws_sdk_s3::presigning::PresigningConfig;
use aws_sdk_s3::primitives::ByteStream;
use aws_sdk_s3::Client;
use tokio::time::sleep;

const LANG: &str = "rust";

fn env_or(name: &str, fallback: &str) -> String {
    env::var(name)
        .ok()
        .filter(|value| !value.is_empty())
        .unwrap_or_else(|| fallback.to_string())
}

fn log(message: &str) {
    println!("[{LANG}] {message}");
}

#[tokio::main]
async fn main() {
    if let Err(error) = run().await {
        eprintln!("SDK DEMO FAILED: {LANG}: {error}");
        let mut source = error.source();
        while let Some(cause) = source {
            eprintln!("  caused by: {cause}");
            source = cause.source();
        }
        std::process::exit(1);
    }
    println!("SDK DEMO OK: {LANG}");
}

async fn run() -> Result<(), Box<dyn Error>> {
    let endpoint = env_or("BLOODFS_ENDPOINT", "http://127.0.0.1:9000")
        .trim_end_matches('/')
        .to_string();
    let access_key = env_or("AWS_ACCESS_KEY_ID", "bloodfs");
    let secret_key = env_or("AWS_SECRET_ACCESS_KEY", "bloodfs-dev-secret");
    let region = env_or("AWS_REGION", "us-east-1");
    let bucket = env_or("BLOODFS_BUCKET", "sdk-rust");

    let credentials = Credentials::new(access_key, secret_key, None, None, "bloodfs-sdk-demo");
    let config = aws_sdk_s3::Config::builder()
        .behavior_version(BehaviorVersion::latest())
        .region(Region::new(region))
        .endpoint_url(&endpoint)
        .credentials_provider(credentials)
        .force_path_style(true)
        .build();
    let client = Client::from_conf(config);

    wait_ready(&client).await?;
    log(&format!("BloodFS ready at {endpoint}"));

    ensure_bucket(&client, &bucket).await?;

    let key = "hello.txt";
    let payload = "hello from Rust (aws-sdk-s3)\n";

    client
        .put_object()
        .bucket(&bucket)
        .key(key)
        .content_type("text/plain; charset=utf-8")
        .body(ByteStream::from(payload.as_bytes().to_vec()))
        .send()
        .await?;
    log(&format!("PUT {key} ({} bytes)", payload.len()));

    let output = client.get_object().bucket(&bucket).key(key).send().await?;
    let got = output.body.collect().await?.into_bytes();
    if got.as_ref() != payload.as_bytes() {
        return Err(format!("GET body mismatch: got {} bytes", got.len()).into());
    }
    log(&format!("GET {key} verified ({} bytes)", got.len()));

    let keys = list_keys(&client, &bucket).await?;
    if !keys.iter().any(|listed| listed == key) {
        return Err(format!("ListObjectsV2 missing {key} (saw {keys:?})").into());
    }
    log(&format!("LIST sees {key}"));

    let head = client.head_object().bucket(&bucket).key(key).send().await?;
    let content_length = head.content_length().unwrap_or(-1);
    if content_length != payload.len() as i64 {
        return Err(format!(
            "HEAD Content-Length = {content_length}, want {}",
            payload.len()
        )
        .into());
    }
    let etag = head.e_tag().unwrap_or_default();
    if etag.is_empty() {
        return Err("HEAD returned an empty ETag".into());
    }
    log(&format!(
        "HEAD {key} Content-Length={content_length} ETag={etag}"
    ));

    let presigning = PresigningConfig::expires_in(Duration::from_secs(60))?;
    let presigned = client
        .get_object()
        .bucket(&bucket)
        .key(key)
        .presigned(presigning)
        .await?;
    let response = reqwest::get(presigned.uri()).await?;
    let status = response.status();
    let body = response.bytes().await?;
    if status != reqwest::StatusCode::OK {
        return Err(format!("presigned GET status = {status}, want 200").into());
    }
    if body.as_ref() != payload.as_bytes() {
        return Err("presigned GET body mismatch".into());
    }
    log("presigned GET verified");

    let temp_key = "delete-me.txt";
    client
        .put_object()
        .bucket(&bucket)
        .key(temp_key)
        .body(ByteStream::from_static(b"temporary\n"))
        .send()
        .await?;
    client
        .delete_object()
        .bucket(&bucket)
        .key(temp_key)
        .send()
        .await?;
    let keys = list_keys(&client, &bucket).await?;
    if keys.iter().any(|listed| listed == temp_key) {
        return Err(format!("ListObjectsV2 still contains {temp_key} after DELETE").into());
    }
    log(&format!("DELETE {temp_key} verified"));

    Ok(())
}

async fn wait_ready(client: &Client) -> Result<(), Box<dyn Error>> {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(45);
    let mut last_error = String::from("no attempt completed");
    while tokio::time::Instant::now() < deadline {
        match client.list_buckets().send().await {
            Ok(_) => return Ok(()),
            Err(error) => last_error = format!("{error:?}"),
        }
        sleep(Duration::from_secs(1)).await;
    }
    Err(format!("BloodFS not ready after 45s: {last_error}").into())
}

async fn ensure_bucket(client: &Client, bucket: &str) -> Result<(), Box<dyn Error>> {
    match client.create_bucket().bucket(bucket).send().await {
        Ok(_) => {
            log(&format!("created bucket {bucket}"));
            Ok(())
        }
        Err(SdkError::ServiceError(context))
            if context.err().is_bucket_already_owned_by_you() =>
        {
            log(&format!("bucket {bucket} already exists"));
            Ok(())
        }
        Err(error) => Err(format!("CreateBucket {bucket}: {error}").into()),
    }
}

async fn list_keys(client: &Client, bucket: &str) -> Result<Vec<String>, Box<dyn Error>> {
    let listed = client.list_objects_v2().bucket(bucket).send().await?;
    Ok(listed
        .contents()
        .iter()
        .map(|object| object.key().unwrap_or_default().to_string())
        .collect())
}
