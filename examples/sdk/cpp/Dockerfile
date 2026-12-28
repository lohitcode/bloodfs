# syntax=docker/dockerfile:1
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 BloodFS contributors
#
# Build and run entirely inside Docker:
#   docker build -t bloodfs-sdk-demo:cpp examples/sdk/cpp
#
# The AWS SDK for C++ is compiled from the pinned upstream release inside the
# `sdk` stage (S3 component only, static libraries). This first build is slow
# (typically 10-20+ minutes); Docker layer caching keeps it during app changes.

FROM debian:bookworm-slim AS sdk

ARG AWS_SDK_CPP_VERSION=1.11.957

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      build-essential \
      ca-certificates \
      cmake \
      git \
      libcurl4-openssl-dev \
      libssl-dev \
      ninja-build \
      pkg-config \
      zlib1g-dev \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /sdk
# Submodules (aws-crt-cpp, CMake helper modules, ...) are required even when
# only the S3 component is enabled, so clone with --recurse-submodules.
RUN git clone --depth 1 --branch "${AWS_SDK_CPP_VERSION}" \
      --recurse-submodules --shallow-submodules \
      https://github.com/aws/aws-sdk-cpp.git aws-sdk-cpp

RUN cmake -S aws-sdk-cpp -B build -G Ninja \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_INSTALL_PREFIX=/opt/aws-sdk-cpp \
      -DBUILD_ONLY=s3 \
      -DBUILD_SHARED_LIBS=OFF \
      -DENABLE_TESTING=OFF \
      -DAUTORUN_UNIT_TESTS=OFF \
 && cmake --build build --parallel 4 \
 && cmake --install build \
 && rm -rf build aws-sdk-cpp

FROM sdk AS build

WORKDIR /src
COPY CMakeLists.txt main.cpp ./
RUN cmake -S . -B build -G Ninja \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_PREFIX_PATH=/opt/aws-sdk-cpp \
 && cmake --build build --parallel 4

FROM debian:bookworm-slim

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      ca-certificates \
      libcurl4 \
      libssl3 \
      zlib1g \
 && rm -rf /var/lib/apt/lists/* \
 && useradd --system --uid 10001 --create-home demo

COPY --from=build /src/build/sdk-cpp /usr/local/bin/sdk-cpp
USER demo

ENTRYPOINT ["/usr/local/bin/sdk-cpp"]
