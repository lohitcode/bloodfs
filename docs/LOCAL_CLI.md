# Running BloodFS via Docker CLI, from Source, and AWS CLI

The main [README](../README.md) focuses on Docker Compose. Use the commands below when you want a one-off container, a source build, or a quick AWS CLI smoke check.

## Docker (`docker run`)

```sh
docker run --rm -p 127.0.0.1:9000:9000 -p 127.0.0.1:9001:9001 \
  -e BLOODFS_PROFILE=r2 \
  -e BLOODFS_ACCESS_KEY=test \
  -e BLOODFS_SECRET_KEY=testsecret \
  -e BLOODFS_BUCKETS=app-uploads \
  -e BLOODFS_MAX_INFLIGHT_BYTES=268435456 \
  ghcr.io/lohitcode/bloodfs:latest
```

## From source

Requires Blood `0.0.24`, Clang 16+, and `lld`:

```sh
blood pkg fetch
BLOOD_CPU=generic blood build bloodfs.main -o bloodfs
./bloodfs serve --buckets app-uploads
```

## AWS CLI smoke check

Use region `auto` for `r2`, or `us-east-1` for `s3`:

```sh
export AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=testsecret AWS_DEFAULT_REGION=auto
echo "hello" > hello.txt
aws --endpoint-url http://127.0.0.1:9000 s3 cp hello.txt s3://app-uploads/
aws --endpoint-url http://127.0.0.1:9000 s3 ls s3://app-uploads/
```
