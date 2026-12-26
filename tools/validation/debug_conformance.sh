#!/bin/bash -p
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Brighton Sikarskie
# Validation runner for the ra8-ci catalog task emulator-debug-conformance (RA8EMU-1383).
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tools/validation/lib.sh
source "${script_dir}/lib.sh"

zig_jobs=()
if [ -n "${RA8_ZIG_JOBS:-}" ]; then
    zig_jobs=("$RA8_ZIG_JOBS")
fi

detect_zig_host
python_bin="$(resolve_python_bin)"

zig_bin="$(command -v "zig${exe_suffix}")"
if [ "$is_windows" -eq 1 ] && command -v cygpath >/dev/null 2>&1; then
    zig_bin="$(cygpath -w "$zig_bin")"
fi
emulator="zig-out/bin/ra8_emulator${exe_suffix}"
out_dir="${RA8_DEBUG_CONFORMANCE_OUT:-$PWD/artifacts/debug-conformance}"
rm -rf "$out_dir"
mkdir -p "$out_dir"

phase() {
    echo "=== debug-conformance: $1 ==="
}

phase "build emulator and debug fixtures"
zig_retry build ${zig_jobs[@]+"${zig_jobs[@]}"} -Doptimize="${RA8_DEBUG_CONFORMANCE_OPTIMIZE:-ReleaseFast}"
zig_retry build debug-fixtures ${zig_jobs[@]+"${zig_jobs[@]}"}

phase "derive ELF oracle"
"$python_bin" -B tools/gdb_conformance/oracle.py \
    --fixture zig-out/bin/debug_conformance.elf \
    --fault-fixture zig-out/bin/debug_fault.elf \
    --cpu1-fixture zig-out/bin/debug_cpu1.elf \
    --peripheral-fixture zig-out/bin/debug_peripheral.elf \
    --output "$out_dir/oracle.json"

phase "DAP end-to-end conformance"
"$python_bin" -B tools/dap_conformance/run.py \
    --emulator "$emulator" \
    --fixture zig-out/bin/debug_conformance.elf \
    --fault-fixture zig-out/bin/debug_fault.elf \
    --oracle "$out_dir/oracle.json" \
    --output "$out_dir/dap" \
    --overall-timeout 180 \
    --request-timeout 5 \
    --startup-timeout 15 \
    --pause-timeout 2

if [ "$is_windows" -eq 0 ] && [ "$(uname -s)" = "Linux" ]; then
    phase "real GDB conformance"
    gdb_args=(
        --conformance
        --emulator "$emulator"
        --fixture zig-out/bin/debug_conformance.elf
        --oracle "$out_dir/oracle.json"
        --output "$out_dir/gdb"
        --gdb gdb-multiarch
        --cpu1-fixture zig-out/bin/debug_cpu1.elf
        --fault-fixture zig-out/bin/debug_fault.elf
        --peripheral-fixture zig-out/bin/debug_peripheral.elf
    )
    if [ -n "${RA8_EXPECTED_GDB_VERSION:-}" ]; then
        gdb_args+=(--expected-gdb-version "$RA8_EXPECTED_GDB_VERSION")
    fi
    timeout 240 bash tools/gdb_batch.sh "${gdb_args[@]}"
fi

phase "fresh source directory via public DAP"
"$python_bin" -B tools/source_conformance/run.py \
    --emulator "$emulator" \
    --zig "$zig_bin" \
    --output "$out_dir/source-directory" \
    --timeout 360

phase "session artifacts unit and transfer conformance"
zig_retry build ra8_host_tests ${zig_jobs[@]+"${zig_jobs[@]}"} -Dtest-filter=interfaces.rpc.artifacts
"$python_bin" -B tools/artifact_smoke/run.py \
    --emulator "$emulator" \
    --fixture zig-out/bin/debug_conformance.elf \
    --output "$out_dir/artifacts" \
    --timeout 180

phase "configured target inventory unit and conformance"
zig_retry build ra8_rpc_unit_tests ${zig_jobs[@]+"${zig_jobs[@]}"} -Dtest-filter=targets
zig_retry build ra8_host_tests ${zig_jobs[@]+"${zig_jobs[@]}"} -Dtest-filter=targets
"$python_bin" -B tools/target_smoke/run.py \
    --emulator "$emulator" \
    --fixture zig-out/bin/debug_conformance.elf \
    --output "$out_dir/targets" \
    --timeout 120

