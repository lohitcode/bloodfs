# syntax=docker/dockerfile:1
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 BloodFS contributors
#
# Build and run entirely inside Docker:
#   docker build -t bloodfs-sdk-demo:go examples/sdk/go

FROM golang:1.25-bookworm AS build
WORKDIR /src

COPY go.mod go.sum ./
RUN --mount=type=cache,target=/go/pkg/mod \
    go mod download

COPY main.go ./
RUN --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build \
    CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o /out/sdk-go .

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=build /out/sdk-go /sdk-go
USER 65532:65532
ENTRYPOINT ["/sdk-go"]
