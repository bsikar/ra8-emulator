#!/bin/bash -p
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Brighton Sikarskie
# Shared retry, platform detection, and verified-download helpers for validation wrappers.
# Preserves pre-warmed ZIG_GLOBAL_CACHE_DIR / LOCALAPPDATA Zig caches.

resolve_python_bin() {
    if [ -n "${PYTHON:-}" ]; then
        printf '%s\n' "$PYTHON"
    elif command -v python3 >/dev/null 2>&1; then
        printf 'python3\n'
    else
        printf 'python\n'
    fi
}

# shellcheck disable=SC2034
detect_zig_host() {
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
}

zig_retry() {
    local attempt=1
    local max_attempts=3
    local delay=2
    local err_log rc
    while true; do
        err_log="$(mktemp)"
        rc=0
        zig "$@" 2>"$err_log" || rc=$?
        cat "$err_log" >&2
        if [ "$rc" -eq 0 ]; then
            rm -f "$err_log"
            return 0
        fi
        if [ "$attempt" -ge "$max_attempts" ] || ! grep -Eqi \
            'unable to fetch|HTTP (429|500|502|503|504)|504 Gateway|502 Bad Gateway|503 Service|ConnectionTimedOut|TemporaryNameServerFailure|ConnectionRefused|NetworkUnreachable|HttpConnectionClosing|EndOfStream|BrokenPipe|Tls|timed out' \
            "$err_log"; then
            rm -f "$err_log"
            return "$rc"
        fi
        rm -f "$err_log"
        echo "zig fetch transient error (attempt ${attempt}/${max_attempts}); retrying in ${delay}s..." >&2
        sleep "$delay"
        attempt=$((attempt + 1))
        delay=$((delay * 2))
    done
}

verify_sha256_file() {
    local expected_sha="$1"
    local target_path="$2"
    (
        cd "$(dirname "$target_path")" &&
            printf '%s  %s\n' "$expected_sha" "$(basename "$target_path")" | sha256sum -c -
    )
}

fetch_verified_archive() {
    local expected_sha="$1"
    local dest_path="$2"
    shift 2
    local part_path url
    if [ -n "${RA8_ZIG_ARCHIVE:-}" ] && [ "$dest_path" = "$RA8_ZIG_ARCHIVE" ]; then
        verify_sha256_file "$expected_sha" "$dest_path"
        return 0
    fi
    if [ -f "$dest_path" ]; then
        if verify_sha256_file "$expected_sha" "$dest_path"; then
            return 0
        fi
        echo "removing corrupted cached archive: $dest_path" >&2
        rm -f "$dest_path"
    fi
    mkdir -p "$(dirname "$dest_path")"
    part_path="${dest_path}.part.$$"
    for url in "$@"; do
        rm -f "$part_path"
        if curl -fsSL --retry 5 --retry-delay 2 -o "$part_path" "$url"; then
            if verify_sha256_file "$expected_sha" "$part_path"; then
                mv -f "$part_path" "$dest_path"
                return 0
            fi
            echo "checksum mismatch from $url; trying next source" >&2
        fi
        rm -f "$part_path"
    done
    echo "failed to download verified archive: $dest_path" >&2
    return 1
}
