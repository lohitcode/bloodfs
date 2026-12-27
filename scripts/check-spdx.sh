#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 BloodFS contributors
#
# Verify SPDX license headers on project-owned source and configuration files.
#
# Checked:
#   - *.blood under app/, core/, platform/, store/   (// comments)
#   - scripts/*.sh and root-level *.sh               (# comments)
#   - Dockerfile, docker-compose.yml                 (# comments)
#   - .github/workflows/*.yml                        (# comments)
#   - scripts/*.toml                                 (# comments)
# Markdown, JSON, and third-party/vendored trees are intentionally excluded.
#
# Usage: scripts/check-spdx.sh [--quiet]
# Exit status: 0 if every checked file has both SPDX lines, 1 otherwise.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

QUIET=0
for arg in "$@"; do
  case "$arg" in
    --quiet|-q) QUIET=1 ;;
    --help|-h)
      sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "check-spdx: unknown argument: $arg" >&2
      exit 2
      ;;
  esac
done

LICENSE_ID="Apache-2.0"
COPYRIGHT="2026 BloodFS contributors"
checked=0
missing=0

check_file() {
  local file="$1" prefix="$2"
  checked=$((checked + 1))
  local head
  head="$(sed -n '1,6p' "$file" 2>/dev/null || true)"
  if ! printf '%s\n' "$head" | grep -Fq "${prefix} SPDX-License-Identifier: ${LICENSE_ID}" \
     || ! printf '%s\n' "$head" | grep -Fq "${prefix} SPDX-FileCopyrightText: ${COPYRIGHT}"; then
    echo "check-spdx: missing or mismatched SPDX header: $file" >&2
    missing=$((missing + 1))
  fi
}

# Project .blood sources.
while IFS= read -r f; do
  [ -n "$f" ] && check_file "$f" "//"
done < <(find app core platform store -type f -name '*.blood' \
           -not -path '*/vendor/*' -not -path '*/third_party/*' 2>/dev/null | LC_ALL=C sort)

# Shell scripts and TOML under scripts/, plus root-level shell scripts.
while IFS= read -r f; do
  [ -n "$f" ] && check_file "$f" "#"
done < <(find scripts -maxdepth 1 -type f \( -name '*.sh' -o -name '*.toml' \) 2>/dev/null | LC_ALL=C sort)
while IFS= read -r f; do
  [ -n "$f" ] && check_file "$f" "#"
done < <(find . -maxdepth 1 -type f -name '*.sh' 2>/dev/null | LC_ALL=C sort)

# Container and CI configuration.
for f in Dockerfile docker-compose.yml; do
  [ -f "$f" ] && check_file "$f" "#"
done
while IFS= read -r f; do
  [ -n "$f" ] && check_file "$f" "#"
done < <(find .github/workflows -maxdepth 1 -type f \( -name '*.yml' -o -name '*.yaml' \) 2>/dev/null | LC_ALL=C sort)

if [ "$missing" -ne 0 ]; then
  echo "check-spdx: $missing of $checked checked files lack the required SPDX header." >&2
  exit 1
fi

if [ "$QUIET" -eq 0 ]; then
  echo "check-spdx: ok ($checked files carry SPDX headers)."
fi
exit 0
