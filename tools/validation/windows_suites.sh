#!/bin/bash -p
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Brighton Sikarskie
# Validation runner for the ra8-ci catalog task emulator-windows (RA8EMU-1383).
# Run from the repository root with Zig 0.17.0 on PATH. Phases run in order
# and any failure stops the
# run. Set RA8_ZIG_JOBS=-j1 to cap build parallelism on tight-memory hosts.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tools/validation/lib.sh
source "${script_dir}/lib.sh"

zig_jobs=()
if [ -n "${RA8_ZIG_JOBS:-}" ]; then
    zig_jobs=("$RA8_ZIG_JOBS")
fi

sr2_tmp_dir="$(mktemp -d)"
trap 'rm -rf "$sr2_tmp_dir"' EXIT

phase() {
    echo "=== windows-sr2: $1 ==="
}

host_tests() {
    local name="${1:-ra8_host_tests}"
    if [ -f "zig-out/bin/${name}.exe" ]; then
        "./zig-out/bin/${name}.exe"
    else
        "./zig-out/bin/${name}"
    fi
}

bin_hash() {
    local name="${1:-ra8_host_tests}"
    if [ -f "zig-out/bin/${name}.exe" ]; then
        sha256sum "zig-out/bin/${name}.exe" | awk '{print $1}'
    else
        sha256sum "zig-out/bin/${name}" | awk '{print $1}'
    fi
}

log_path() {
    printf '%s/sr2-%s.log' "$sr2_tmp_dir" "$1"
}

run_history_suite() {
    # $1: build profile label, remaining arguments: extra zig build flags
    if [ "$#" -lt 1 ]; then
        echo "usage: run_history_suite PROFILE [ZIG_FLAGS...]" >&2
        return 2
    fi
    local profile="$1"
    shift
    rm -rf zig-out
    zig_retry build ra8_host_unit_tests-exe ${zig_jobs[@]+"${zig_jobs[@]}"} -Dtest-filter=history.session ${@+"$@"}
    echo "binary_sha256=$(bin_hash ra8_host_unit_tests)"
    local log
    log="$(log_path "$profile")"
    host_tests ra8_host_unit_tests >"$log" 2>&1
    echo "output_sha256=$(sha256sum "$log" | awk '{print $1}')"
    cat "$log"
    if ! grep -Eq '^[0-9]+/[0-9]+ history\.session\.test\.host lifecycle keep refuses symlink dangling link and unexpected directory without outside writes\.\.\.OK$' "$log"; then
        echo "expected symlink test OK in $profile output" >&2
        exit 1
    fi
    if ! grep -Eq '^All [0-9]+ tests passed\.$' "$log"; then
        echo "expected 'All <N> tests passed.' in $profile output" >&2
        exit 1
    fi
}

unit_tests() {
    if [ -f zig-out/bin/ra8_tests.exe ]; then
        ./zig-out/bin/ra8_tests.exe
    else
        ./zig-out/bin/ra8_tests
    fi
}

phase "emulator executable build"
zig_retry build ${zig_jobs[@]+"${zig_jobs[@]}"}

phase "host camera regression suite"
zig_retry build ra8_tests-exe ${zig_jobs[@]+"${zig_jobs[@]}"} -Dtest-filter=host.camera
unit_tests

phase "host inline unit suites (sock.afd, stops, camera.webcam)"
for host_unit_filter in sock.afd stops camera.webcam; do
    zig_retry build ra8_host_unit_tests-exe ${zig_jobs[@]+"${zig_jobs[@]}"} "-Dtest-filter=${host_unit_filter}"
    host_tests ra8_host_unit_tests
done

phase "socket and Windows history regression suites"
for host_filter in host.sock host.history.windows_lifecycle host.history.move; do
    zig_retry build ra8_host_tests-exe ${zig_jobs[@]+"${zig_jobs[@]}"} "-Dtest-filter=${host_filter}"
    host_tests
done

phase "host history session suite (Debug)"
run_history_suite debug

phase "host history session suite (ReleaseFast)"
run_history_suite releasefast -Doptimize=ReleaseFast
