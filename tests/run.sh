#!/bin/bash
# Copyright (c) 2026 Marc Allgeier (fidpa)
# SPDX-License-Identifier: MIT
# https://github.com/fidpa/step-ca-internal-pki

# Runs the test suite in throwaway containers.
#
# Usage: tests/run.sh [--base IMAGE] [--unit | --stack]
#   --base IMAGE  Debian image for the unit tests (default: debian:13.8-slim)
#   --unit        Only the bats files (scripts, documented backup scripts, consistency)
#   --stack       Only the parts that need Docker images: compose files, nginx
#                 configurations, alert rules, step-ca stack and revocation
#
# Nothing on this machine is touched: the unit tests run in containers without network,
# with a read-only root filesystem and their own /tmp. The stack tests use container
# names and directories of their own and a free port on 127.0.0.1.
#
# Requirements: docker with compose, openssl, curl
# Exit codes: 0 all tests passed, 1 a test failed, 2 the tests could not run

set -uo pipefail

BASE="debian:13.8-slim"
RUN_UNIT=true
RUN_STACK=true
while [[ $# -gt 0 ]]; do
    case "$1" in
        --base)
            [[ $# -ge 2 ]] || { echo "--base needs an image" >&2; exit 2; }
            BASE="$2"
            shift
            ;;
        --unit) RUN_STACK=false ;;
        --stack) RUN_UNIT=false ;;
        -h|--help) awk 'NR > 5 && /^#/ { sub(/^# ?/, ""); print; next } NR > 6 { exit }' "$0"; exit 0 ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
    shift
done

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd) || exit 2
command -v docker >/dev/null || { echo "docker not found" >&2; exit 2; }

LOGS=$(mktemp -d) || exit 2
trap 'rm -rf "$LOGS"' EXIT

NAMES=()
PIDS=()
start() { # <name> <command...>: run in the background, output into a log
    local name="$1"
    shift
    "$@" > "$LOGS/$name" 2>&1 &
    NAMES+=("$name")
    PIDS+=("$!")
}

if [[ "$RUN_UNIT" == true ]]; then
    IMAGE="step-ca-internal-pki-test:${BASE//[^a-zA-Z0-9.]/-}"
    if ! docker build --quiet --build-arg "BASE=$BASE" --tag "$IMAGE" "$REPO/tests" >/dev/null; then
        echo "Cannot build the test image" >&2
        exit 2
    fi

    # A read-only root filesystem with a writable /tmp is what the renewal script sees
    # under ProtectSystem=strict. /small is a file system that a test can fill up.
    for file in "$REPO"/tests/*.bats; do
        name=$(basename "$file" .bats)
        start "$name" timeout 300 docker run --rm --network none --read-only \
            --tmpfs /tmp:exec,mode=1777 --tmpfs /home/tester:exec,uid=1000 --tmpfs /run:mode=755 \
            --tmpfs /small:size=128k \
            --volume "$REPO:/repo:ro" --env BATS_TEST_TIMEOUT=120 \
            "$IMAGE" bats "/repo/tests/$name.bats"
    done
fi

if [[ "$RUN_STACK" == true ]]; then
    start "examples" timeout 600 "$REPO/tests/check-examples.sh"
    start "stack" timeout 600 "$REPO/tests/check-stack.sh"
fi

FAILED=0
for i in "${!PIDS[@]}"; do
    if wait "${PIDS[$i]}"; then
        # bats 1.8-1.13 exits 0 without running anything if a file contains no test
        if grep -qE '^(1\.\.0$|0 tests)' "$LOGS/${NAMES[$i]}"; then
            echo "=== ${NAMES[$i]}: NO TESTS RUN"
            FAILED=1
        else
            echo "=== ${NAMES[$i]}: passed"
        fi
    else
        echo "=== ${NAMES[$i]}: FAILED"
        FAILED=1
    fi
    cat "$LOGS/${NAMES[$i]}"
done
exit "$FAILED"
