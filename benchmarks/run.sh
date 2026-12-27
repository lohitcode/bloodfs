#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# SPDX-FileCopyrightText: 2026 BloodFS contributors
#
# One-command BloodFS vs shyim/local-s3 benchmark runner.
#
#   ./benchmarks/run.sh [--quick|--full] [--bloodfs-image IMG] [--local-s3-image IMG]
#
# Resolves/pulls/builds both images, then calls bench.py, which starts and stops
# containers sequentially, measures, and writes:
#   benchmarks/results/<timestamp>.json   raw data (all numbers, all samples)
#   benchmarks/results/<timestamp>.log    console log of the run
#   benchmarks/RESULTS.md                 full tables + methodology
#   benchmarks/COMPARISON-DRAFT.md        GitHub-post-ready summary draft
#
# Images are pulled only when missing locally (skip gracefully when offline) and
# BloodFS is built from the repo Dockerfile when --build is passed or when the
# image is missing and a local Dockerfile exists. If no BloodFS image can be
# obtained, a local binary from $BLOODFS is used as a clearly labelled fallback.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

SUITE="quick"
BLOODFS_IMAGE="${BLOODFS_IMAGE:-ghcr.io/lohitcode/bloodfs:dev}"
LOCAL_S3_IMAGE="${LOCAL_S3_IMAGE:-ghcr.io/shyim/local-s3:latest}"
BUILD=0
ALLOW_PULL=1
ONLY=""
FORCE_KEEP=0
BLOODFS_BIN_ARG=""
LOCAL_S3_BIN_ARG=""
EXTRA_ARGS=()

BLOODFS_BIN_FALLBACK="${BLOODFS:-}"
LOCAL_S3_BIN_FALLBACK="${LOCAL_S3:-}"

BLOODFS_MODE=""
LOCAL_S3_MODE=""
BLOODFS_BIN=""
LOCAL_S3_BIN=""

say()  { printf '[run.sh] %s\n' "$*"; }
warn() { printf '[run.sh] WARNING: %s\n' "$*" >&2; }
die()  { printf '[run.sh] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage: ./benchmarks/run.sh [options] [-- extra bench.py args]

Suite:
  --quick                 Default. One pass per scenario, < 3 min per server.
  --full                  64 MiB objects, concurrency-32 listings, 3 repeats.

Images:
  --bloodfs-image IMG     BloodFS image (default: ghcr.io/lohitcode/bloodfs:dev)
  --local-s3-image IMG    local-s3 image (default: ghcr.io/shyim/local-s3:latest)
  --build                 Build BloodFS from the repo Dockerfile as bloodfs:bench
                          (also tried automatically when the BloodFS image is missing)
  --no-pull, --offline    Never contact registries; use local images / build / binaries
  --bloodfs-binary PATH   Force binary fallback mode for BloodFS (no container)
  --local-s3-binary PATH  Force binary fallback mode for local-s3 (no container)

Run control:
  --only TARGET           Benchmark only one server: "bloodfs" or "local-s3"
                          (single-target run; produces a dry-run report, not a comparison)
  --keep                  Leave containers/processes running after the run
  -h, --help              This help

Environment:
  BLOODFS                 Path to a local bloodfs binary used ONLY as a fallback when no
                          BloodFS image is available (equivalent to --bloodfs-binary when
                          image resolution fails). Explicit --bloodfs-binary forces it.
  LOCAL_S3                Same fallback for a local-s3 binary.
  BLOODFS_IMAGE, LOCAL_S3_IMAGE   Override default image references.
  Extra args after "--" are passed to `bench.py run` (e.g. --cpus 4 --memory 2g,
  --bloodfs-port 19100, --local-s3-port 19101, --startup-runs 7).

Examples:
  ./benchmarks/run.sh                       # quick Docker-vs-Docker comparison
  ./benchmarks/run.sh --full                # extended run (~5-10 min)
  ./benchmarks/run.sh --build               # build bloodfs:bench from ./Dockerfile first
  BLOODFS=$PWD/bloodfs ./benchmarks/run.sh  # falls back to the local binary if image is missing
  ./benchmarks/run.sh --only local-s3       # dry run against local-s3 only
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --quick) SUITE="quick" ;;
        --full) SUITE="full" ;;
        --bloodfs-image)
            [ $# -ge 2 ] || die "--bloodfs-image requires a value"
            BLOODFS_IMAGE="$2"; shift ;;
        --bloodfs-image=*) BLOODFS_IMAGE="${1#*=}" ;;
        --local-s3-image)
            [ $# -ge 2 ] || die "--local-s3-image requires a value"
            LOCAL_S3_IMAGE="$2"; shift ;;
        --local-s3-image=*) LOCAL_S3_IMAGE="${1#*=}" ;;
        --build) BUILD=1 ;;
        --no-pull|--offline) ALLOW_PULL=0 ;;
        --only)
            [ $# -ge 2 ] || die "--only requires a value (bloodfs or local-s3)"
            ONLY="$2"; shift ;;
        --only=*) ONLY="${1#*=}" ;;
        --bloodfs-binary)
            [ $# -ge 2 ] || die "--bloodfs-binary requires a path"
            BLOODFS_BIN_ARG="$2"; shift ;;
        --bloodfs-binary=*) BLOODFS_BIN_ARG="${1#*=}" ;;
        --local-s3-binary)
            [ $# -ge 2 ] || die "--local-s3-binary requires a path"
            LOCAL_S3_BIN_ARG="$2"; shift ;;
        --local-s3-binary=*) LOCAL_S3_BIN_ARG="${1#*=}" ;;
        --keep) FORCE_KEEP=1 ;;
        -h|--help) usage; exit 0 ;;
        --) shift; while [ $# -gt 0 ]; do EXTRA_ARGS+=("$1"); shift; done; break ;;
        *) die "unknown option '$1' (try --help)" ;;
    esac
    shift
done

case "$ONLY" in
    ""|bloodfs|local-s3) ;;
    *) die "--only must be 'bloodfs' or 'local-s3' (got '$ONLY')" ;;
esac

# --- prerequisites -----------------------------------------------------------
command -v python3 >/dev/null 2>&1 || die "python3 not found (Python 3.8+ is required)."
python3 - "$SCRIPT_DIR/bench.py" <<'PY' || die "python3 >= 3.8 and a valid benchmarks/bench.py are required."
import sys
assert sys.version_info >= (3, 8), "Python 3.8+ required"
path = sys.argv[1]
with open(path, encoding="utf-8") as fh:
    compile(fh.read(), path, "exec")
PY

docker_ok() { command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; }
image_exists() { docker image inspect "$1" >/dev/null 2>&1; }

DOCKER_OK=0
if docker_ok; then DOCKER_OK=1; fi

try_pull() {
    local img="$1"
    [ "$ALLOW_PULL" -eq 1 ] || { say "pull skipped for $img (--no-pull/--offline)"; return 1; }
    [ "$DOCKER_OK" -eq 1 ] || return 1
    say "pulling $img ..."
    if docker pull "$img" >/dev/null 2>&1; then
        say "pulled $img"
        return 0
    fi
    warn "could not pull $img (offline, registry unavailable, or image does not exist yet)"
    return 1
}

build_bloodfs() {
    local dockerfile="$REPO_ROOT/Dockerfile"
    [ "$DOCKER_OK" -eq 1 ] || { warn "cannot build BloodFS image: Docker daemon is not reachable"; return 1; }
    [ -f "$dockerfile" ] || { warn "cannot build BloodFS image: $dockerfile not found"; return 1; }
    say "building bloodfs:bench from $dockerfile (this can take a few minutes) ..."
    if docker build -t bloodfs:bench -f "$dockerfile" "$REPO_ROOT" >/dev/null 2>&1; then
        say "built bloodfs:bench"
        return 0
    fi
    warn "docker build failed (see 'docker build -t bloodfs:bench .' output for details)"
    return 1
}

check_executable() {
    local path="$1" what="$2"
    [ -n "$path" ] || return 1
    [ -f "$path" ] && [ -x "$path" ] || die "$what binary '$path' does not exist or is not executable"
    return 0
}

# --- resolve BloodFS ---------------------------------------------------------
if [ "$ONLY" != "local-s3" ]; then
    if [ -n "$BLOODFS_BIN_ARG" ]; then
        check_executable "$BLOODFS_BIN_ARG" "BloodFS"
        BLOODFS_MODE="binary"; BLOODFS_BIN="$BLOODFS_BIN_ARG"
        say "BloodFS: using binary $BLOODFS_BIN (forced via --bloodfs-binary; not Docker-vs-Docker)"
    elif [ "$BUILD" -eq 1 ]; then
        if build_bloodfs; then
            BLOODFS_MODE="docker"; BLOODFS_IMAGE="bloodfs:bench"
        elif [ -n "$BLOODFS_BIN_FALLBACK" ] && [ -x "$BLOODFS_BIN_FALLBACK" ]; then
            warn "BloodFS build failed; falling back to local binary $BLOODFS_BIN_FALLBACK (not Docker-vs-Docker)"
            BLOODFS_MODE="binary"; BLOODFS_BIN="$BLOODFS_BIN_FALLBACK"
        else
            die "BloodFS image build failed and no BLOODFS binary fallback is available. Fix the build or set BLOODFS=/path/to/bloodfs."
        fi
    elif [ "$DOCKER_OK" -eq 1 ] && image_exists "$BLOODFS_IMAGE"; then
        BLOODFS_MODE="docker"
        say "BloodFS: using local image $BLOODFS_IMAGE"
    else
        if try_pull "$BLOODFS_IMAGE" && image_exists "$BLOODFS_IMAGE"; then
            BLOODFS_MODE="docker"
        elif build_bloodfs; then
            BLOODFS_MODE="docker"; BLOODFS_IMAGE="bloodfs:bench"
        elif [ -n "$BLOODFS_BIN_FALLBACK" ] && [ -x "$BLOODFS_BIN_FALLBACK" ]; then
            warn "no BloodFS image available; falling back to local binary $BLOODFS_BIN_FALLBACK (results are NOT Docker-vs-Docker for BloodFS)"
            BLOODFS_MODE="binary"; BLOODFS_BIN="$BLOODFS_BIN_FALLBACK"
        else
            die "no BloodFS image available: '$BLOODFS_IMAGE' is not present locally, pulling failed, and no Dockerfile build succeeded.
  Options: (1) build the image yourself: docker build -t $BLOODFS_IMAGE . && ./benchmarks/run.sh --bloodfs-image $BLOODFS_IMAGE
           (2) let this script build: ./benchmarks/run.sh --build
           (3) run a local binary as a labelled fallback: BLOODFS=/path/to/bloodfs ./benchmarks/run.sh"
        fi
    fi
fi

# --- resolve local-s3 --------------------------------------------------------
if [ "$ONLY" != "bloodfs" ]; then
    if [ -n "$LOCAL_S3_BIN_ARG" ]; then
        check_executable "$LOCAL_S3_BIN_ARG" "local-s3"
        LOCAL_S3_MODE="binary"; LOCAL_S3_BIN="$LOCAL_S3_BIN_ARG"
        say "local-s3: using binary $LOCAL_S3_BIN (forced via --local-s3-binary; not Docker-vs-Docker)"
    elif [ "$DOCKER_OK" -eq 1 ] && image_exists "$LOCAL_S3_IMAGE"; then
        LOCAL_S3_MODE="docker"
        say "local-s3: using local image $LOCAL_S3_IMAGE"
    else
        if try_pull "$LOCAL_S3_IMAGE" && image_exists "$LOCAL_S3_IMAGE"; then
            LOCAL_S3_MODE="docker"
        elif [ -n "$LOCAL_S3_BIN_FALLBACK" ] && [ -x "$LOCAL_S3_BIN_FALLBACK" ]; then
            warn "no local-s3 image available; falling back to local binary $LOCAL_S3_BIN_FALLBACK"
            LOCAL_S3_MODE="binary"; LOCAL_S3_BIN="$LOCAL_S3_BIN_FALLBACK"
        else
            die "no local-s3 image available: '$LOCAL_S3_IMAGE' is not present locally and pulling failed.
  Options: pull it while online (docker pull $LOCAL_S3_IMAGE), pass --local-s3-image with a local tag,
           or set LOCAL_S3=/path/to/local-s3 to use a local binary."
        fi
    fi
fi

if [ "$DOCKER_OK" -eq 0 ] && { [ "$BLOODFS_MODE" = "docker" ] || [ "$LOCAL_S3_MODE" = "docker" ]; }; then
    die "Docker daemon is not reachable (docker info failed). Start Docker Desktop / dockerd, or use --bloodfs-binary / --local-s3-binary."
fi

# --- build bench.py arguments -------------------------------------------------
ARGS=(run --suite "$SUITE")
if [ -n "$ONLY" ]; then ARGS+=(--only "$ONLY"); fi
if [ -n "$BLOODFS_MODE" ]; then
    if [ "$BLOODFS_MODE" = "docker" ]; then
        ARGS+=(--bloodfs-mode docker --bloodfs-image "$BLOODFS_IMAGE")
    else
        ARGS+=(--bloodfs-mode binary --bloodfs-binary "$BLOODFS_BIN")
    fi
fi
if [ -n "$LOCAL_S3_MODE" ]; then
    if [ "$LOCAL_S3_MODE" = "docker" ]; then
        ARGS+=(--local-s3-mode docker --local-s3-image "$LOCAL_S3_IMAGE")
    else
        ARGS+=(--local-s3-mode binary --local-s3-binary "$LOCAL_S3_BIN")
    fi
fi
if [ "$FORCE_KEEP" -eq 1 ]; then ARGS+=(--keep); fi
if [ ${#EXTRA_ARGS[@]} -gt 0 ]; then ARGS+=("${EXTRA_ARGS[@]}"); fi

RESULTS_DIR="$SCRIPT_DIR/results"
mkdir -p "$RESULTS_DIR"
TS="$(date -u +%Y%m%d-%H%M%S)"
JSON_OUT="$RESULTS_DIR/$TS.json"
LOG_OUT="$RESULTS_DIR/$TS.log"
ARGS+=(--out "$JSON_OUT")

if [ "$BLOODFS_MODE" = "docker" ] && [ "$LOCAL_S3_MODE" = "docker" ]; then MODE_STR="docker-vs-docker"
elif [ -n "$BLOODFS_MODE" ] && [ -z "$LOCAL_S3_MODE" ]; then MODE_STR="single-target (bloodfs, $BLOODFS_MODE)"
elif [ -z "$BLOODFS_MODE" ] && [ -n "$LOCAL_S3_MODE" ]; then MODE_STR="single-target (local-s3, $LOCAL_S3_MODE)"
else MODE_STR="$BLOODFS_MODE-vs-$LOCAL_S3_MODE"; fi

say "suite=$SUITE mode=$MODE_STR"
say "log: $LOG_OUT"
echo

set -o pipefail
python3 "$SCRIPT_DIR/bench.py" "${ARGS[@]}" 2>&1 | tee "$LOG_OUT"
STATUS=${PIPESTATUS[0]}

if [ "$STATUS" -ne 0 ]; then
    printf '\n[run.sh] benchmark failed (exit %s). Log: %s\n' "$STATUS" "$LOG_OUT" >&2
    exit "$STATUS"
fi

printf '\n[run.sh] done. Artifacts:\n'
printf '  raw JSON:         %s\n' "$JSON_OUT"
printf '  run log:          %s\n' "$LOG_OUT"
printf '  full report:      %s\n' "$SCRIPT_DIR/RESULTS.md"
printf '  GitHub-post draft:%s\n' "$SCRIPT_DIR/COMPARISON-DRAFT.md"
if [ "$MODE_STR" != "docker-vs-docker" ]; then
    printf '  note: run mode was "%s" — RESULTS.md/COMPARISON-DRAFT.md are marked accordingly.\n' "$MODE_STR"
fi
exit 0
