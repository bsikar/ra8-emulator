#!/bin/bash -p
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Brighton Sikarskie
# Validation runner for the ra8-ci catalog task emulator-suites (RA8EMU-1383).
# Run from the repository root with Zig 0.17.0 on PATH. Phases run in order
# and any failure stops the
# run. Set RA8_ZIG_JOBS=-j1 to cap build parallelism on tight-memory hosts.
# ra8-ci runners run the Zig phases (Node/Playwright are not baked into the
# Linux VM template); set RA8_RUN_GUI_SUITES=1 to also run TypeScript SDK and
# Angular PWA suites.
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tools/validation/lib.sh
source "${script_dir}/lib.sh"

zig_jobs=()
if [ -n "${RA8_ZIG_JOBS:-}" ]; then
    zig_jobs=("$RA8_ZIG_JOBS")
fi

phase() {
    echo "=== suites: $1 ==="
}

run_batch() {
    local binary="$1"
    local log="$2"
    local timeout_seconds="$3"
    local status=0
    rm -f "$log"
    RA8_TEST_TIMEOUT_SECONDS="$timeout_seconds" bash tools/test_batch.sh "$binary" "$log" || status=$?
    if [ "$status" -ne 0 ]; then
        tail -n 40 "$log" >&2 || true
        return "$status"
    fi
    tail -n 5 "$log"
}

phase "format check"
zig fmt --check --exclude tests/consumer/zig-pkg build.zig build_tests.zig src tests tools

phase "gate (length and terminology)"
zig_retry build gate ${zig_jobs[@]+"${zig_jobs[@]}"}

phase "memory writer guard"
zig_retry run tools/memory_writer_guard.zig -- src

phase "build"
zig_retry build ${zig_jobs[@]+"${zig_jobs[@]}"}

mkdir -p artifacts

phase "inline unit suites"
zig_retry build unit-tests-exe ${zig_jobs[@]+"${zig_jobs[@]}"}
for unit_suite in \
    ra8_host_unit_tests \
    ra8_snapshot_unit_tests \
    ra8_chip_unit_tests \
    ra8_components_unit_tests \
    ra8_board_unit_tests \
    ra8_session_unit_tests \
    ra8_render_unit_tests \
    ra8_rpc_unit_tests \
    ra8_gdb_unit_tests \
    ra8_dap_unit_tests \
    ra8_usbip_unit_tests \
    ra8_cli_unit_tests; do
    run_batch "zig-out/bin/${unit_suite}" "artifacts/${unit_suite}.log" 800
done

phase "chip suite"
zig_retry build ra8_tests-exe ${zig_jobs[@]+"${zig_jobs[@]}"}
run_batch zig-out/bin/ra8_tests artifacts/ra8_tests.log 800

phase "host suite"
zig_retry build ra8_host_tests-exe ${zig_jobs[@]+"${zig_jobs[@]}"}
run_batch zig-out/bin/ra8_host_tests artifacts/ra8_host_tests.log "${RA8_HOST_TEST_TIMEOUT_SECONDS:-1800}"

phase "current firmware signed boot matrix (ReleaseFast)"
zig_retry build ra8_tests-exe ${zig_jobs[@]+"${zig_jobs[@]}"} -Doptimize=ReleaseFast -Dtest-filter=session.boot_auth_test
run_batch zig-out/bin/ra8_tests artifacts/signed-boot-releasefast.log "${RA8_BOOT_AUTH_TIMEOUT_SECONDS:-1800}"

phase "consumer smoke"
zig_retry build consumer-smoke ${zig_jobs[@]+"${zig_jobs[@]}"}

phase "batch runner self-test"
bash tests/tools/test_batch_test.sh

if [ "${RA8_SKIP_VALIDATION_SELFTEST:-0}" != "1" ]; then
    phase "validation script self-tests"
    bash tests/tools/validation_scripts_test.sh
fi

if [ "${RA8_RUN_GUI_SUITES:-0}" = "1" ]; then
    phase "TypeScript SDK"
    (
        cd src/interfaces/gui/client
        npm ci
        npm run typecheck
        npm run build
        npm test
        node test/adversarial.test.js
        node test/adversarial_stress.test.mjs
        node test/live_emulator.test.mjs
        node test/raw_tcp_auto_detect.test.mjs
    )

    phase "Angular PWA"
    (
        cd src/interfaces/gui
        npm ci
        npm run gate
        npm run build
        npm test
        npx playwright install --with-deps chromium
        npm run test:e2e
    )
else
    phase "skipping TypeScript SDK and Angular PWA (Zig-only ra8-ci scope; set RA8_RUN_GUI_SUITES=1 to enable)"
fi
