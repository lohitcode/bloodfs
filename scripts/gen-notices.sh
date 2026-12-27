#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 BloodFS contributors
#
# Deterministic license/notice presence check for BloodFS.
#
# There is no Blood-native dependency-license scanner. This script does NOT
# generate THIRD-PARTY-NOTICES.md; it verifies, offline and deterministically:
#   1. LICENSE, NOTICE, THIRD-PARTY-NOTICES.md, and UNICODE-LICENSE.txt exist and
#      contain their required markers (Apache-2.0, Blood MIT, Unicode V3, ...).
#   2. THIRD-PARTY-NOTICES.md, Dockerfile, and package.lock agree with the Blood
#      toolchain pin in workspace.blood.
#   3. Every project-owned .blood file carries the project SPDX header.
#   4. Optional code contributions under vendor/ carry an SPDX identifier.
#
# Usage:
#   scripts/gen-notices.sh           verify and print a summary
#   scripts/gen-notices.sh --check   verify quietly; exit non-zero on any failure
#   scripts/gen-notices.sh --help
#
# Exit status: 0 if all checks pass, 1 otherwise, 2 on usage error.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

QUIET=0
for arg in "$@"; do
  case "$arg" in
    --check) QUIET=1 ;;
    --help|-h)
      sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "gen-notices: unknown argument: $arg" >&2
      exit 2
      ;;
  esac
done

failures=0
fail() {
  echo "gen-notices: FAIL: $*" >&2
  failures=$((failures + 1))
}
note() {
  if [ "$QUIET" -eq 0 ]; then
    printf 'gen-notices: ok: %s\n' "$*"
  fi
}

# 1. Required files present and non-empty.
for f in LICENSE NOTICE THIRD-PARTY-NOTICES.md UNICODE-LICENSE.txt; do
  if [ ! -s "$f" ]; then
    fail "required file missing or empty: $f"
  fi
done

# 2. Content markers (fixed strings; tolerant of line wrapping only where noted).
if [ -s LICENSE ]; then
  for marker in "Apache License" "Version 2.0, January 2004" "END OF TERMS AND CONDITIONS"; do
    grep -Fq -- "$marker" LICENSE || fail "LICENSE is missing marker: $marker"
  done
  note "LICENSE (Apache License 2.0)"
fi

if [ -s NOTICE ]; then
  for marker in "Copyright 2026 BloodFS contributors" "Apache License, Version 2.0" \
                "Anomaly" "MIT License" "Unicode License V3" "not affiliated"; do
    grep -Fq -- "$marker" NOTICE || fail "NOTICE is missing marker: $marker"
  done
  note "NOTICE"
fi

if [ -s UNICODE-LICENSE.txt ]; then
  for marker in "UNICODE LICENSE V3" "Unicode, Inc."; do
    grep -Fq -- "$marker" UNICODE-LICENSE.txt || fail "UNICODE-LICENSE.txt is missing marker: $marker"
  done
  note "UNICODE-LICENSE.txt"
fi

if [ -s THIRD-PARTY-NOTICES.md ]; then
  for marker in "Blood — MIT License" "Copyright (c) 2026 Anomaly" "Unicode License V3" \
                "FDLIBM" "Dragonbox" "Zstandard" "libdeflate" \
                "LLVM Exceptions to the Apache 2.0 License" "BSD License (Zstandard)"; do
    grep -Fq -- "$marker" THIRD-PARTY-NOTICES.md || fail "THIRD-PARTY-NOTICES.md is missing marker: $marker"
  done
  note "THIRD-PARTY-NOTICES.md"
fi

# 3. Blood toolchain pin agreement.
BLOOD_VERSION="$(sed -n 's/^[[:space:]]*toolchain:[[:space:]]*"\([0-9][0-9.]*\)".*/\1/p' workspace.blood 2>/dev/null | head -n1 || true)"
if [ -z "$BLOOD_VERSION" ]; then
  fail "could not read toolchain pin from workspace.blood"
else
  if [ -s THIRD-PARTY-NOTICES.md ] && ! grep -Fq -- "Pinned release: \`v${BLOOD_VERSION}\`" THIRD-PARTY-NOTICES.md; then
    fail "THIRD-PARTY-NOTICES.md does not record the pinned Blood release v${BLOOD_VERSION}"
  fi
  if [ -f Dockerfile ] && ! grep -Eq "^ARG BLOOD_VERSION=${BLOOD_VERSION}([[:space:]]|$)" Dockerfile; then
    fail "Dockerfile ARG BLOOD_VERSION does not match workspace.blood (${BLOOD_VERSION})"
  fi
  if [ -f package.lock ] && ! grep -Fq -- "refs/tags/v${BLOOD_VERSION}" package.lock; then
    fail "package.lock does not reference refs/tags/v${BLOOD_VERSION}; run 'blood pkg update'"
  fi
  note "Blood toolchain pin ${BLOOD_VERSION} consistent across workspace.blood, package.lock, Dockerfile, THIRD-PARTY-NOTICES.md"
fi

# 4. SPDX headers on project-owned .blood files.
blood_total=0
blood_missing=0
while IFS= read -r f; do
  blood_total=$((blood_total + 1))
  head="$(sed -n '1,6p' "$f")"
  if ! printf '%s\n' "$head" | grep -Fq "// SPDX-License-Identifier: Apache-2.0" \
     || ! printf '%s\n' "$head" | grep -Fq "// SPDX-FileCopyrightText: 2026 BloodFS contributors"; then
    echo "gen-notices: FAIL: missing SPDX header: $f" >&2
    blood_missing=$((blood_missing + 1))
  fi
done < <(find app core platform store -type f -name '*.blood' \
           -not -path '*/vendor/*' -not -path '*/third_party/*' 2>/dev/null | LC_ALL=C sort)
if [ "$blood_total" -eq 0 ]; then
  fail "no .blood sources found under app/ core/ platform/ store/"
fi
if [ "$blood_missing" -ne 0 ]; then
  failures=$((failures + blood_missing))
  fail "$blood_missing of $blood_total project .blood files lack the Apache-2.0 SPDX header"
else
  note "SPDX headers present on $blood_total project .blood files"
fi

# 5. Optional vendored tree, if present: each file needs an SPDX identifier
#    (vendored Blood files keep MIT headers; they are not relicensed).
if [ -d vendor ]; then
  vendored=0
  no_spdx=0
  while IFS= read -r f; do
    vendored=$((vendored + 1))
    if ! sed -n '1,12p' "$f" | grep -Fq "SPDX-License-Identifier:"; then
      echo "gen-notices: FAIL: vendored file without SPDX identifier: $f" >&2
      no_spdx=$((no_spdx + 1))
    fi
  done < <(find vendor -type f 2>/dev/null | LC_ALL=C sort)
  if [ "$no_spdx" -ne 0 ]; then
    failures=$((failures + no_spdx))
    fail "$no_spdx vendored file(s) lack an SPDX identifier (and must be recorded in THIRD-PARTY-NOTICES.md)"
  else
    note "vendor/ ($vendored files carry SPDX identifiers; update THIRD-PARTY-NOTICES.md when adding files)"
  fi
fi

if [ "$failures" -ne 0 ]; then
  echo "gen-notices: $failures check(s) failed." >&2
  exit 1
fi
if [ "$QUIET" -eq 0 ]; then
  echo "gen-notices: all checks passed."
fi
exit 0
