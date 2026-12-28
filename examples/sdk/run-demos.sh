#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 BloodFS contributors
#
# Build/start the local BloodFS image and run every SDK smoke-flow demo in Docker.
# Only Docker commands are used; no language toolchain or dependency is installed
# on the host.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
COMPOSE=(docker compose -f "$HERE/docker-compose.yml")
LANGS=(go python js java rust cpp)

"${COMPOSE[@]}" up -d --build bloodfs

failed=()
for lang in "${LANGS[@]}"; do
  echo
  echo "==> sdk-$lang"
  if ! "${COMPOSE[@]}" run --rm --build "sdk-$lang"; then
    failed+=("$lang")
  fi
done

echo
if [ "${#failed[@]}" -gt 0 ]; then
  echo "FAILED: ${failed[*]}" >&2
  exit 1
fi
echo "All SDK demos passed: ${LANGS[*]}"
echo "Web UI: http://127.0.0.1:9001"
