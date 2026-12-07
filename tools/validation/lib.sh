#!/bin/bash -p
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Brighton Sikarskie
# Shared retry and verified-download helpers for validation wrappers.
# Preserves pre-warmed ZIG_GLOBAL_CACHE_DIR / LOCALAPPDATA Zig caches.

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
