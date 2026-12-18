#!/bin/bash -p
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Brighton Sikarskie
# Validation runner for the ra8-ci catalog task emulator-provisioning (RA8EMU-1383).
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

cleanup_out_root=0
if [ -n "${RA8_PROVISION_ROOT:-}" ]; then
    out_root="$RA8_PROVISION_ROOT"
elif [ "$host_name" = "x86_64-windows" ] && [ -n "${LOCALAPPDATA:-${USERPROFILE:-}}" ]; then
    win_local_root="${LOCALAPPDATA:-${USERPROFILE}/AppData/Local}"
    if command -v cygpath >/dev/null 2>&1; then
        win_local_root="$(cygpath -m "$win_local_root")"
    fi
    out_root="${win_local_root}/ra8-provision-$$"
    cleanup_out_root=1
else
    out_root="$PWD/artifacts/provisioning"
fi
if [ "$cleanup_out_root" -eq 1 ]; then
    trap 'rm -rf "$out_root"' EXIT
fi
rm -rf "$out_root"
mkdir -p "$out_root"

archive_path="${RA8_ZIG_ARCHIVE:-$out_root/zig-${host_name}-0.17.0.${archive_ext}}"
mirror_url="https://github.com/bsikar/ra8-emulator/releases/download/toolchain-zig-0.17.0/zig-${host_name}-0.17.0.${archive_ext}"
upstream_url="https://ziglang.org/download/0.17.0/zig-${host_name}-0.17.0.${archive_ext}"
fetch_verified_archive "$expected_sha" "$archive_path" "$mirror_url" "$upstream_url"

phase() {
    echo "=== provisioning: $1 ==="
}

emulator="zig-out/bin/ra8_emulator${exe_suffix}"

phase "toolchain provisioning and ownership unit tests"
zig_retry build ra8_host_unit_tests ${zig_jobs[@]+"${zig_jobs[@]}"} -Dtest-filter=toolchain
zig_retry build ra8_host_tests ${zig_jobs[@]+"${zig_jobs[@]}"} -Dtest-filter=host.toolchain

phase "build emulator (ReleaseFast)"
zig_retry build ${zig_jobs[@]+"${zig_jobs[@]}"} -Doptimize=ReleaseFast

phase "baseline installation and managed CLI builds"
"$python_bin" -B tools/provision_smoke/run.py \
    --emulator "$emulator" \
    --host "$host_name" \
    --phase baseline \
    --archive "$archive_path" \
    --output "$out_root/provision-evidence" \
    --timeout 780

phase "managed RPC and explicit compiler override builds"
"$python_bin" -B tools/provision_smoke/run.py \
    --emulator "$emulator" \
    --host "$host_name" \
    --phase rpc \
    --prior-evidence "$out_root/provision-evidence" \
    --output "$out_root/provision-rpc-evidence" \
    --timeout 600

phase "integrity, concurrency, and interrupted installation"
"$python_bin" -B tools/provision_smoke/run.py \
    --emulator "$emulator" \
    --host "$host_name" \
    --phase integrity \
    --prior-evidence "$out_root/provision-evidence" \
    --archive "$archive_path" \
    --output "$out_root/provision-integrity-evidence" \
    --timeout 600

phase "explicit production download and installation"
setup_json="$("$emulator" toolchain setup "$host_name" ra8d2 \
    --cache-root "$out_root/download-managed-cache" --download)"
printf '%s\n' "$setup_json" > "$out_root/provision-evidence/download-setup.json"
"$python_bin" -c '
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
assert data["compiler"]["network_used"] is True, data
' "$out_root/provision-evidence/download-setup.json"

if [ "$(uname -s)" = "Linux" ]; then
    phase "offline replay in isolated Linux network namespace"
    offline_cmd=(
        "$python_bin" -B tools/provision_smoke/run.py
        --emulator "$PWD/$emulator"
        --host x86_64-linux
        --offline-replay "$out_root/provision-evidence"
        --output "$out_root/provision-offline-evidence"
        --timeout 600
    )
    if sudo -n unshare --net -- true >/dev/null 2>&1; then
        sudo -n unshare --net -- runuser -u "$(id -un)" -- "${offline_cmd[@]}"
    else
        unshare --map-current-user --net -- "${offline_cmd[@]}"
    fi
fi
