#!/bin/bash -p
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Brighton Sikarskie
# Ported from the validation workflow's suites job
# (.github/workflows/validation.yml) for the BenchCI catalog task
# emulator-suites (RA8CI-169, RA8EMU-1383). Run from the repository root with Zig
# 0.17.0 on PATH. Phases run in the workflow's order and any failure stops the
# run. Set RA8_ZIG_JOBS=-j1 to cap build parallelism on tight-memory hosts.
set -euo pipefail

zig_jobs=()
if [ -n "${RA8_ZIG_JOBS:-}" ]; then
    zig_jobs=("$RA8_ZIG_JOBS")
fi

phase() {
    echo "=== suites: $1 ==="
}

phase "format check"
zig fmt --check --exclude tests/consumer/zig-pkg build.zig build_tests.zig src tests tools

phase "gate (length and terminology)"
zig build gate "${zig_jobs[@]}"

phase "memory writer guard"
zig run tools/memory_writer_guard.zig -- src

phase "build"
zig build "${zig_jobs[@]}"

phase "chip suite"
zig build ra8_tests-exe "${zig_jobs[@]}"
./zig-out/bin/ra8_tests

phase "host suite"
zig build ra8_host_tests-exe "${zig_jobs[@]}"
./zig-out/bin/ra8_host_tests

phase "current firmware signed boot matrix (ReleaseFast)"
mkdir -p artifacts
set -o pipefail
zig build ra8_tests "${zig_jobs[@]}" -Doptimize=ReleaseFast -Dtest-filter=session.boot_auth_test 2>&1 | tee artifacts/signed-boot-releasefast.log

phase "consumer smoke"
zig build consumer-smoke "${zig_jobs[@]}"

phase "batch runner self-test"
bash tests/tools/test_batch_test.sh
