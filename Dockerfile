# syntax=docker/dockerfile:1
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 BloodFS contributors
#
# Multi-stage build: Debian Bookworm (Clang 16, glibc 2.36) builder with pinned Blood toolchain,
# distroless/cc-debian12 nonroot glibc runtime. Build with:
#   docker build -t bloodfs:dev .
# Multi-arch:
#   docker buildx build --platform linux/amd64,linux/arm64 -t ghcr.io/lohitcode/bloodfs:dev .

# ---- builder ----------------------------------------------------------------
FROM debian:bookworm-slim AS builder

# Pinned Blood toolchain (must match workspace.blood and package.lock).
ARG BLOOD_VERSION=0.0.24

# Debian Bookworm matches the gcr.io/distroless/cc-debian12:nonroot runtime's glibc 2.36.
# Install clang-16 and lld-16 (Blood requires Clang 16+ with opaque pointers) and expose
# unversioned `clang`/`lld`/`ld.lld` on PATH. binutils and libc6-dev provide the archiver
# and C runtime/headers Blood links against; git is used by `blood pkg fetch`;
# curl + ca-certificates fetch the pinned installer and release archive.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      binutils \
      ca-certificates \
      clang-16 \
      curl \
      git \
      libc6-dev \
      lld-16 \
 && ln -sf /usr/bin/clang-16 /usr/local/bin/clang \
 && ln -sf /usr/bin/lld-16 /usr/local/bin/lld \
 && ln -sf /usr/bin/ld.lld-16 /usr/local/bin/ld.lld \
 && clang --version \
 && ld.lld --version \
 && rm -rf /var/lib/apt/lists/*

# Install the pinned Blood toolchain. The official installer at the matching tag
# verifies the archive's SHA-256 against the release's SHA256SUMS.txt before
# extracting, then smoke-runs `blood --version`. For a hardened/hermetic build,
# vendor install.sh and the archive into the build context instead of fetching.
RUN curl -fsSL "https://raw.githubusercontent.com/anomalyco/blood/v${BLOOD_VERSION}/tools/install/install.sh" -o /tmp/blood-install.sh \
 && sh /tmp/blood-install.sh --version "${BLOOD_VERSION}" --root /opt/blood --no-default \
 && rm -f /tmp/blood-install.sh
ENV PATH="/opt/blood/toolchains/v${BLOOD_VERSION}:${PATH}"

WORKDIR /src
COPY . .

# `blood pkg fetch` populates the package cache from package.lock (a cold cache
# cannot use `--frozen`, which is read-only and offline). The build itself runs
# `--frozen` (locked + offline) and targets the generic CPU baseline so the binary
# does not require AVX2 or dotprod.
RUN blood --version \
 && blood pkg fetch \
 && BLOOD_CPU=generic BLOOD_OBJ_CACHE=0 \
      blood --frozen build --release bloodfs.main -o /out/bloodfs \
 && echo "=== ldd /out/bloodfs ===" \
 && ldd /out/bloodfs \
 && ! ldd /out/bloodfs | grep -q 'not found' \
 && MAX_GLIBC="$(objdump -T /out/bloodfs | grep -oE 'GLIBC_[0-9.]+' | sort -Vu | tail -n1 || true)" \
 && echo "Max required GLIBC symbol: ${MAX_GLIBC:-none}" \
 && if [ -n "${MAX_GLIBC}" ]; then \
      RUNTIME_MAX="GLIBC_2.36"; \
      HIGHER="$(printf '%s\n%s\n' "${RUNTIME_MAX}" "${MAX_GLIBC}" | sort -Vu | tail -n1)"; \
      if [ "${HIGHER}" != "${RUNTIME_MAX}" ]; then \
        echo "ERROR: /out/bloodfs requires ${MAX_GLIBC}, exceeding runtime ${RUNTIME_MAX}" >&2; \
        exit 1; \
      fi; \
    fi \
 && mkdir -p /out/data

# ---- runtime ----------------------------------------------------------------
# distroless/cc: glibc runtime, no shell, nonroot user (UID/GID 65532).
FROM gcr.io/distroless/cc-debian12:nonroot

LABEL org.opencontainers.image.title="BloodFS" \
      org.opencontainers.image.description="S3/R2-compatible object-storage emulator for local development and CI, written in Blood" \
      org.opencontainers.image.licenses="Apache-2.0" \
      org.opencontainers.image.source="https://github.com/lohitcode/bloodfs" \
      org.opencontainers.image.url="https://github.com/lohitcode/bloodfs" \
      org.opencontainers.image.documentation="https://github.com/lohitcode/bloodfs#readme" \
      org.opencontainers.image.version="0.1.0" \
      org.opencontainers.image.vendor="BloodFS contributors" \
      org.opencontainers.image.authors="BloodFS contributors"

COPY --from=builder /out/bloodfs /bloodfs
COPY LICENSE NOTICE THIRD-PARTY-NOTICES.md UNICODE-LICENSE.txt /licenses/
COPY skills/bloodfs/ /usr/share/bloodfs/skill/
# /data must exist and be writable by the nonroot user so a fresh named volume
# inherits ownership. Bind mounts need matching host ownership.
COPY --from=builder --chown=65532:65532 /out/data /data

# Inside the image BloodFS listens on all interfaces so `-p` publishing works;
# publish ports to 127.0.0.1 only (see docker-compose.yml). Local dev/CI only.
ENV BLOODFS_HOST=0.0.0.0 \
    BLOODFS_DATA_DIR=/data \
    BLOODFS_PORT=9000

VOLUME ["/data"]
# 9000 = S3/R2 API (never any proprietary endpoint). 9001 = optional web UI (on by default;
# disable with BLOODFS_UI=off or `--no-ui`). Publish both to 127.0.0.1 only.
EXPOSE 9000 9001
USER 65532:65532
STOPSIGNAL SIGTERM

# No HEALTHCHECK: distroless has no shell or curl. `bloodfs doctor` creates and removes
# a temporary probe file (`.bloodfs-doctor-<pid>.tmp`) in /data to verify writability,
# so /data must be writable (even with a read-only root filesystem). It can be used as a
# Kubernetes exec probe (exit 0 = ok, 1 = errors):
#   exec: { command: ["/bloodfs", "doctor"] }

ENTRYPOINT ["/bloodfs"]
CMD ["serve"]
