#!/bin/bash -p
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Brighton Sikarskie
# Ported from .github/workflows/debug-conformance.yml for the BenchCI catalog
# task emulator-debug-conformance (RA8CI-190, RA8EMU-1383).
set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tools/validation/lib.sh
source "${script_dir}/lib.sh"

zig_jobs=()
if [ -n "${RA8_ZIG_JOBS:-}" ]; then
    zig_jobs=("$RA8_ZIG_JOBS")
fi

is_windows=0
exe_suffix=""
archive_ext="tar.xz"
case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*)
        is_windows=1
        exe_suffix=".exe"
        host_name="x86_64-windows"
        archive_ext="zip"
        expected_sha="b5663f69581dcf391293fbf16c06cb80d81d806545ce618b4d0bab7f0eb8c428"
        ;;
    Darwin)
        if [ "$(uname -m)" = "arm64" ]; then
            host_name="aarch64-macos"
            expected_sha="b607e9b9234790a008116ae5bdb71c6243b84b9fb42a53a9e70fde41c06c536a"
        else
            host_name="x86_64-macos"
            expected_sha="4f9a1c5269aa17ebda5e6d3c2b89d6cbf36f7d2b22a0306e9ab98f25f95529c6"
        fi
        ;;
    *)
        host_name="x86_64-linux"
        expected_sha="1cbe9df9f27e6b78d14ccbca43b6703a404ef79ef1c463de901d7f088d4e2026"
        ;;
esac

python_bin="${PYTHON:-}"
if [ -z "$python_bin" ]; then
    if command -v python3 >/dev/null 2>&1; then
        python_bin="python3"
    else
        python_bin="python"
    fi
fi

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

phase "workspace filesystem conformance"
ws_args=(
    -B tools/workspace_smoke/run.py
    --emulator "$emulator"
    --fixture zig-out/bin/debug_conformance.elf
    --output "$out_dir/workspace"
    --timeout 120
)
if [ "$is_windows" -eq 0 ]; then
    ws_args+=(--require-native-links)
fi
"$python_bin" "${ws_args[@]}"

phase "backend builds via public RPC"
"$python_bin" -B tools/build_smoke/run.py \
    --emulator "$emulator" \
    --fixture zig-out/bin/debug_conformance.elf \
    --zig "$zig_bin" \
    --output "$out_dir/builds" \
    --timeout "${RA8_IDE_TIMEOUT:-600}"

phase "fresh source directory via public DAP"
"$python_bin" -B tools/source_conformance/run.py \
    --emulator "$emulator" \
    --zig "$zig_bin" \
    --output "$out_dir/source-directory" \
    --timeout 360

phase "toolchain policy and clean build/debug flow"
archive_path="${RA8_ZIG_ARCHIVE:-$out_dir/zig-${host_name}-0.17.0.${archive_ext}}"
mirror_url="https://github.com/bsikar/ra8-emulator/releases/download/toolchain-zig-0.17.0/zig-${host_name}-0.17.0.${archive_ext}"
upstream_url="https://ziglang.org/download/0.17.0/zig-${host_name}-0.17.0.${archive_ext}"
fetch_verified_archive "$expected_sha" "$archive_path" "$mirror_url" "$upstream_url"
"$python_bin" -B tools/toolchain_smoke/run.py \
    --emulator "$emulator" \
    --output "$out_dir/toolchain" \
    --timeout 600 \
    --archive "$archive_path"

phase "project lifecycle unit and RPC/DAP conformance"
zig_retry build ra8_host_tests ${zig_jobs[@]+"${zig_jobs[@]}"} -Dtest-filter=project
"$python_bin" -B tools/project_smoke/run.py \
    --emulator "$emulator" \
    --zig "$zig_bin" \
    --fixture zig-out/bin/debug_conformance.elf \
    --output "$out_dir/projects" \
    --timeout 600

phase "session artifacts unit and transfer conformance"
zig_retry build ra8_host_tests ${zig_jobs[@]+"${zig_jobs[@]}"} -Dtest-filter=interfaces.rpc.artifacts
"$python_bin" -B tools/artifact_smoke/run.py \
    --emulator "$emulator" \
    --fixture zig-out/bin/debug_conformance.elf \
    --output "$out_dir/artifacts" \
    --timeout 180

phase "configured target inventory unit and conformance"
zig_retry build ra8_host_tests ${zig_jobs[@]+"${zig_jobs[@]}"} -Dtest-filter=targets
"$python_bin" -B tools/target_smoke/run.py \
    --emulator "$emulator" \
    --fixture zig-out/bin/debug_conformance.elf \
    --output "$out_dir/targets" \
    --timeout 120

phase "IDE project, debug, and target conformance"
ide_args=(
    -B tools/ide_conformance/run.py
    --emulator "$emulator"
    --zig "$zig_bin"
    --fixture zig-out/bin/debug_conformance.elf
    --output "$out_dir/ide"
    --timeout 480
)
if [ "$(uname -s)" = "Linux" ]; then
    ide_args+=(--gdb gdb-multiarch)
fi
"$python_bin" "${ide_args[@]}"
