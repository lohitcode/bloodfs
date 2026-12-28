// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 BloodFS contributors
//
// S3 smoke-flow demo for BloodFS using the official AWS SDK for Java 2.x.
package dev.bloodfs.sdkdemo;

import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.Arrays;
import java.util.List;
import software.amazon.awssdk.auth.credentials.AwsBasicCredentials;
import software.amazon.awssdk.auth.credentials.StaticCredentialsProvider;
import software.amazon.awssdk.core.ResponseInputStream;
import software.amazon.awssdk.core.sync.RequestBody;
import software.amazon.awssdk.http.urlconnection.UrlConnectionHttpClient;
import software.amazon.awssdk.regions.Region;
import software.amazon.awssdk.services.s3.S3Client;
import software.amazon.awssdk.services.s3.S3Configuration;
import software.amazon.awssdk.services.s3.model.CreateBucketRequest;
import software.amazon.awssdk.services.s3.model.DeleteObjectRequest;
import software.amazon.awssdk.services.s3.model.GetObjectRequest;
import software.amazon.awssdk.services.s3.model.GetObjectResponse;
import software.amazon.awssdk.services.s3.model.HeadObjectRequest;
import software.amazon.awssdk.services.s3.model.HeadObjectResponse;
import software.amazon.awssdk.services.s3.model.ListObjectsV2Request;
import software.amazon.awssdk.services.s3.model.ListObjectsV2Response;
import software.amazon.awssdk.services.s3.model.PutObjectRequest;
import software.amazon.awssdk.services.s3.model.S3Exception;
import software.amazon.awssdk.services.s3.model.S3Object;
import software.amazon.awssdk.services.s3.presigner.S3Presigner;
import software.amazon.awssdk.services.s3.presigner.model.GetObjectPresignRequest;
import software.amazon.awssdk.services.s3.presigner.model.PresignedGetObjectRequest;

public final class Main {
    private static final String LANG = "java";

    private Main() {}

    public static void main(String[] args) {
        try {
            run();
        } catch (Exception error) {
            System.err.println("SDK DEMO FAILED: " + LANG + ": " + error);
            error.printStackTrace(System.err);
            System.exit(1);
        }
    }

    private static String env(String name, String fallback) {
        String value = System.getenv(name);
        return (value == null || value.isEmpty()) ? fallback : value;
    }

    private static void log(String message) {
        System.out.println("[" + LANG + "] " + message);
        System.out.flush();
    }

    private static void run() throws Exception {
        String endpointText = env("BLOODFS_ENDPOINT", "http://127.0.0.1:9000").replaceAll("/+$", "");
        String accessKey = env("AWS_ACCESS_KEY_ID", "bloodfs");
        String secretKey = env("AWS_SECRET_ACCESS_KEY", "bloodfs-dev-secret");
        String regionText = env("AWS_REGION", "us-east-1");
        String bucket = env("BLOODFS_BUCKET", "sdk-java");

        URI endpoint = URI.create(endpointText);
        Region region = Region.of(regionText);
        StaticCredentialsProvider credentials = StaticCredentialsProvider.create(
                AwsBasicCredentials.create(accessKey, secretKey));
        S3Configuration pathStyle = S3Configuration.builder().pathStyleAccessEnabled(true).build();

        try (S3Client client = S3Client.builder()
                .endpointOverride(endpoint)
                .region(region)
                .credentialsProvider(credentials)
                .serviceConfiguration(pathStyle)
                .httpClientBuilder(UrlConnectionHttpClient.builder())
                .build()) {
            waitReady(client);
            log("BloodFS ready at " + endpointText);

            ensureBucket(client, bucket);

            String key = "hello.txt";
            String payloadText = "hello from Java (AWS SDK for Java v2)\n";
            byte[] payload = payloadText.getBytes(StandardCharsets.UTF_8);

            client.putObject(
                    PutObjectRequest.builder()
                            .bucket(bucket)
                            .key(key)
                            .contentType("text/plain; charset=utf-8")
                            .build(),
                    RequestBody.fromBytes(payload));
            log("PUT " + key + " (" + payload.length + " bytes)");

            byte[] got;
            try (ResponseInputStream<GetObjectResponse> in = client.getObject(
                    GetObjectRequest.builder().bucket(bucket).key(key).build())) {
                got = in.readAllBytes();
            }
            if (!Arrays.equals(got, payload)) {
                throw new AssertionError("GET body mismatch: got " + got.length + " bytes");
            }
            log("GET " + key + " verified (" + got.length + " bytes)");

            List<String> keys = listKeys(client, bucket);
            if (!keys.contains(key)) {
                throw new AssertionError("ListObjectsV2 missing " + key + " (saw " + keys + ")");
            }
            log("LIST sees " + key);

            HeadObjectResponse head = client.headObject(
                    HeadObjectRequest.builder().bucket(bucket).key(key).build());
            if (head.contentLength() == null || head.contentLength() != payload.length) {
                throw new AssertionError(
                        "HEAD Content-Length = " + head.contentLength() + ", want " + payload.length);
            }
            if (head.eTag() == null || head.eTag().isEmpty()) {
                throw new AssertionError("HEAD returned an empty ETag");
            }
            log("HEAD " + key + " Content-Length=" + head.contentLength() + " ETag=" + head.eTag());

            try (S3Presigner presigner = S3Presigner.builder()
                    .endpointOverride(endpoint)
                    .region(region)
                    .credentialsProvider(credentials)
                    .serviceConfiguration(pathStyle)
                    .build()) {
                PresignedGetObjectRequest presigned = presigner.presignGetObject(
                        GetObjectPresignRequest.builder()
                                .signatureDuration(Duration.ofSeconds(60))
                                .getObjectRequest(GetObjectRequest.builder()
                                        .bucket(bucket)
                                        .key(key)
                                        .build())
                                .build());
                HttpClient http = HttpClient.newBuilder()
                        .connectTimeout(Duration.ofSeconds(5))
                        .build();
                HttpResponse<String> response = http.send(
                        HttpRequest.newBuilder(URI.create(presigned.url().toString()))
                                .timeout(Duration.ofSeconds(10))
                                .GET()
                                .build(),
                        HttpResponse.BodyHandlers.ofString(StandardCharsets.UTF_8));
                if (response.statusCode() != 200) {
                    throw new AssertionError(
                            "presigned GET status = " + response.statusCode() + ", want 200");
                }
                if (!payloadText.equals(response.body())) {
                    throw new AssertionError("presigned GET body mismatch");
                }
                log("presigned GET verified");
            }

            String tempKey = "delete-me.txt";
            client.putObject(
                    PutObjectRequest.builder().bucket(bucket).key(tempKey).build(),
                    RequestBody.fromBytes("temporary\n".getBytes(StandardCharsets.UTF_8)));
            client.deleteObject(DeleteObjectRequest.builder().bucket(bucket).key(tempKey).build());
            if (listKeys(client, bucket).contains(tempKey)) {
                throw new AssertionError("ListObjectsV2 still contains " + tempKey + " after DELETE");
            }
            log("DELETE " + tempKey + " verified");
        }

        System.out.println("SDK DEMO OK: " + LANG);
        System.out.flush();
    }

    private static void waitReady(S3Client client) throws InterruptedException {
        long deadline = System.nanoTime() + Duration.ofSeconds(45).toNanos();
        RuntimeException lastError = null;
        while (System.nanoTime() < deadline) {
            try {
                client.listBuckets();
                return;
            } catch (RuntimeException error) {
                lastError = error;
                Thread.sleep(1000L);
            }
        }
        throw new IllegalStateException("BloodFS not ready after 45s", lastError);
    }

    private static void ensureBucket(S3Client client, String bucket) {
        try {
            client.createBucket(CreateBucketRequest.builder().bucket(bucket).build());
            log("created bucket " + bucket);
        } catch (S3Exception error) {
            String code = error.awsErrorDetails() == null
                    ? null
                    : error.awsErrorDetails().errorCode();
            if (!"BucketAlreadyOwnedByYou".equals(code)) {
                throw error;
            }
            log("bucket " + bucket + " already exists");
        }
    }

    private static List<String> listKeys(S3Client client, String bucket) {
        ListObjectsV2Response response = client.listObjectsV2(
                ListObjectsV2Request.builder().bucket(bucket).build());
        return response.contents().stream().map(S3Object::key).toList();
    }
}
