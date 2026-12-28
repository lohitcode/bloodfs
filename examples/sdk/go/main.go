// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: 2026 BloodFS contributors
//
// S3 smoke-flow demo for BloodFS using the official AWS SDK for Go v2.
package main

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"slices"
	"strings"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/credentials"
	"github.com/aws/aws-sdk-go-v2/service/s3"
	"github.com/aws/smithy-go"
)

func env(key, fallback string) string {
	if v := os.Getenv(key); v != "" {
		return v
	}
	return fallback
}

func main() {
	if err := run(context.Background()); err != nil {
		fmt.Fprintf(os.Stderr, "SDK DEMO FAILED: go: %v\n", err)
		os.Exit(1)
	}
	fmt.Println("SDK DEMO OK: go")
}

func run(ctx context.Context) error {
	endpoint := strings.TrimRight(env("BLOODFS_ENDPOINT", "http://127.0.0.1:9000"), "/")
	accessKey := env("AWS_ACCESS_KEY_ID", "bloodfs")
	secretKey := env("AWS_SECRET_ACCESS_KEY", "bloodfs-dev-secret")
	region := env("AWS_REGION", "us-east-1")
	bucket := env("BLOODFS_BUCKET", "sdk-go")

	cfg, err := config.LoadDefaultConfig(ctx,
		config.WithRegion(region),
		config.WithCredentialsProvider(credentials.NewStaticCredentialsProvider(accessKey, secretKey, "")),
		config.WithRetryMaxAttempts(1),
	)
	if err != nil {
		return fmt.Errorf("load aws config: %w", err)
	}

	client := s3.NewFromConfig(cfg, func(o *s3.Options) {
		o.BaseEndpoint = aws.String(endpoint)
		o.UsePathStyle = true
	})

	if err := waitReady(ctx, client); err != nil {
		return err
	}
	fmt.Printf("[go] BloodFS ready at %s\n", endpoint)

	if err := ensureBucket(ctx, client, bucket); err != nil {
		return err
	}
	fmt.Printf("[go] bucket %s ready\n", bucket)

	const key = "hello.txt"
	payload := []byte("hello from Go (aws-sdk-go-v2)\n")

	if _, err := client.PutObject(ctx, &s3.PutObjectInput{
		Bucket:      aws.String(bucket),
		Key:         aws.String(key),
		Body:        bytes.NewReader(payload),
		ContentType: aws.String("text/plain; charset=utf-8"),
	}); err != nil {
		return fmt.Errorf("PutObject %s: %w", key, err)
	}
	fmt.Printf("[go] PUT %s (%d bytes)\n", key, len(payload))

	getOut, err := client.GetObject(ctx, &s3.GetObjectInput{
		Bucket: aws.String(bucket),
		Key:    aws.String(key),
	})
	if err != nil {
		return fmt.Errorf("GetObject %s: %w", key, err)
	}
	got, readErr := io.ReadAll(getOut.Body)
	getOut.Body.Close()
	if readErr != nil {
		return fmt.Errorf("read GetObject body: %w", readErr)
	}
	if !bytes.Equal(got, payload) {
		return fmt.Errorf("GET body mismatch: got %q want %q", string(got), string(payload))
	}
	fmt.Printf("[go] GET %s verified (%d bytes)\n", key, len(got))

	keys, err := listKeys(ctx, client, bucket)
	if err != nil {
		return err
	}
	if !slices.Contains(keys, key) {
		return fmt.Errorf("ListObjectsV2 missing %s (saw %v)", key, keys)
	}
	fmt.Printf("[go] LIST sees %s\n", key)

	headOut, err := client.HeadObject(ctx, &s3.HeadObjectInput{
		Bucket: aws.String(bucket),
		Key:    aws.String(key),
	})
	if err != nil {
		return fmt.Errorf("HeadObject %s: %w", key, err)
	}
	if aws.ToInt64(headOut.ContentLength) != int64(len(payload)) {
		return fmt.Errorf("HEAD Content-Length = %d, want %d", aws.ToInt64(headOut.ContentLength), len(payload))
	}
	if aws.ToString(headOut.ETag) == "" {
		return errors.New("HEAD returned an empty ETag")
	}
	fmt.Printf("[go] HEAD %s Content-Length=%d ETag=%s\n", key, aws.ToInt64(headOut.ContentLength), aws.ToString(headOut.ETag))

	signed, err := s3.NewPresignClient(client).PresignGetObject(ctx, &s3.GetObjectInput{
		Bucket: aws.String(bucket),
		Key:    aws.String(key),
	}, s3.WithPresignExpires(60*time.Second))
	if err != nil {
		return fmt.Errorf("PresignGetObject %s: %w", key, err)
	}
	httpResp, err := (&http.Client{Timeout: 10 * time.Second}).Get(signed.URL)
	if err != nil {
		return fmt.Errorf("fetch presigned GET: %w", err)
	}
	presignedBody, readErr := io.ReadAll(httpResp.Body)
	httpResp.Body.Close()
	if readErr != nil {
		return fmt.Errorf("read presigned GET body: %w", readErr)
	}
	if httpResp.StatusCode != http.StatusOK {
		return fmt.Errorf("presigned GET status = %d, want 200", httpResp.StatusCode)
	}
	if !bytes.Equal(presignedBody, payload) {
		return fmt.Errorf("presigned GET body mismatch: got %q", string(presignedBody))
	}
	fmt.Println("[go] presigned GET verified")

	const tempKey = "delete-me.txt"
	if _, err := client.PutObject(ctx, &s3.PutObjectInput{
		Bucket: aws.String(bucket),
		Key:    aws.String(tempKey),
		Body:   bytes.NewReader([]byte("temporary\n")),
	}); err != nil {
		return fmt.Errorf("PutObject %s: %w", tempKey, err)
	}
	if _, err := client.DeleteObject(ctx, &s3.DeleteObjectInput{
		Bucket: aws.String(bucket),
		Key:    aws.String(tempKey),
	}); err != nil {
		return fmt.Errorf("DeleteObject %s: %w", tempKey, err)
	}
	keys, err = listKeys(ctx, client, bucket)
	if err != nil {
		return err
	}
	if slices.Contains(keys, tempKey) {
		return fmt.Errorf("ListObjectsV2 still contains %s after DELETE", tempKey)
	}
	fmt.Printf("[go] DELETE %s verified\n", tempKey)
	return nil
}

func waitReady(ctx context.Context, client *s3.Client) error {
	deadline := time.Now().Add(45 * time.Second)
	var lastErr error
	for time.Now().Before(deadline) {
		_, err := client.ListBuckets(ctx, &s3.ListBucketsInput{})
		if err == nil {
			return nil
		}
		lastErr = err
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(time.Second):
		}
	}
	return fmt.Errorf("BloodFS not ready after 45s: %w", lastErr)
}

func ensureBucket(ctx context.Context, client *s3.Client, bucket string) error {
	_, err := client.CreateBucket(ctx, &s3.CreateBucketInput{Bucket: aws.String(bucket)})
	if err == nil {
		return nil
	}
	var apiErr smithy.APIError
	if errors.As(err, &apiErr) && apiErr.ErrorCode() == "BucketAlreadyOwnedByYou" {
		return nil
	}
	return fmt.Errorf("CreateBucket %s: %w", bucket, err)
}

func listKeys(ctx context.Context, client *s3.Client, bucket string) ([]string, error) {
	out, err := client.ListObjectsV2(ctx, &s3.ListObjectsV2Input{Bucket: aws.String(bucket)})
	if err != nil {
		return nil, fmt.Errorf("ListObjectsV2 %s: %w", bucket, err)
	}
	keys := make([]string, 0, len(out.Contents))
	for _, obj := range out.Contents {
		keys = append(keys, aws.ToString(obj.Key))
	}
	return keys, nil
}
