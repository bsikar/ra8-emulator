#!/bin/bash -p
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Brighton Sikarskie
# Ported from .github/workflows/provisioning.yml for the BenchCI catalog task
# emulator-provisioning (RA8CI-190, RA8EMU-1383).
set -euo pipefail

zig_jobs=()
if [ -n "${RA8_ZIG_JOBS:-}" ]; then
    zig_jobs=("$RA8_ZIG_JOBS")
fi

exe_suffix=""
archive_ext="tar.xz"
case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*)
        host_name="x86_64-windows"
        exe_suffix=".exe"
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
if [ ! -f "$archive_path" ]; then
    mirror_url="https://github.com/bsikar/ra8-emulator/releases/download/toolchain-zig-0.17.0/zig-${host_name}-0.17.0.${archive_ext}"
    upstream_url="https://ziglang.org/download/0.17.0/zig-${host_name}-0.17.0.${archive_ext}"
    curl -fsSL --retry 3 -o "$archive_path" "$mirror_url" || curl -fsSL --retry 3 -o "$archive_path" "$upstream_url"
fi
(cd "$(dirname "$archive_path")" && printf '%s  %s\n' "$expected_sha" "$(basename "$archive_path")" | sha256sum -c -)

phase() {
    echo "=== provisioning: $1 ==="
}

emulator="zig-out/bin/ra8_emulator${exe_suffix}"

phase "toolchain provisioning and ownership unit tests"
zig build ra8_host_tests "${zig_jobs[@]}" -Dtest-filter=host.toolchain

phase "build emulator (ReleaseFast)"
zig build "${zig_jobs[@]}" -Doptimize=ReleaseFast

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
