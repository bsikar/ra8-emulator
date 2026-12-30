#!/bin/bash -p
# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Brighton Sikarskie
# Regression tests for tools/validation wrappers using a stubbed zig binary.
set -euo pipefail

here=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/repo/tools/validation" "$work/repo/tests/tools" "$work/bin" "$work/gcache/p" "$work/tmp"
cp "$here"/tools/validation/*.sh "$work/repo/tools/validation/"
cp "$here/tools/test_batch.sh" "$work/repo/tools/"
cp "$here/tests/tools/test_batch_test.sh" "$work/repo/tests/tools/"
printf 'prewarmed\n' > "$work/gcache/p/marker.txt"

cat > "$work/bin/zig" <<'ZIGSTUB'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$*" >> "$STUB_ZIG_LOG"
if [ "${STUB_TRANSIENT_ONCE:-0}" = "1" ] && [ ! -f "$STUB_ONCE_FLAG" ]; then
    touch "$STUB_ONCE_FLAG"
    echo "error: unable to fetch 'https://example.invalid/pkg.tar.gz': HTTP 504 Gateway Timeout" >&2
    exit 1
fi
if [ "${STUB_HARD_FAIL:-0}" = "1" ]; then
    echo "error: expected ';' after statement" >&2
    exit 2
fi
if [ "${1:-}" = "build" ] && [[ " $* " == *" ra8_host_tests-exe "* || " $* " == *" ra8_tests-exe "* || " $* " == *" ra8_mcp_tests-exe "* || " $* " == *" ra8_host_unit_tests-exe "* || " $* " == *" unit-tests-exe "* ]]; then
    mkdir -p zig-out/bin
    for target in \
        ra8_host_tests ra8_tests ra8_mcp_tests \
        ra8_host_unit_tests ra8_snapshot_unit_tests ra8_chip_unit_tests \
        ra8_components_unit_tests ra8_board_unit_tests ra8_session_unit_tests \
        ra8_render_unit_tests ra8_rpc_unit_tests ra8_gdb_unit_tests \
        ra8_dap_unit_tests ra8_usbip_unit_tests ra8_web_unit_tests \
        ra8_mcp_unit_tests ra8_cli_unit_tests ra8_wasm_unit_tests; do
        cat > "zig-out/bin/${target}" <<'BIN'
#!/bin/bash
echo "1/1 history.session.test.host lifecycle keep refuses symlink dangling link and unexpected directory without outside writes...OK"
echo "All 1 tests passed."
BIN
        chmod +x "zig-out/bin/${target}"
    done
fi
ZIGSTUB
chmod +x "$work/bin/zig"

# 1. windows_suites.sh: unbound $1 / $@ after shift, ReleaseFast flag forwarding, temp cleanup, cache preservation
win_log="$work/win_zig.log"
(
    cd "$work/repo"
    PATH="$work/bin:$PATH" \
        TMPDIR="$work/tmp" \
        ZIG_GLOBAL_CACHE_DIR="$work/gcache" \
        STUB_ZIG_LOG="$win_log" \
        bash tools/validation/windows_suites.sh > "$work/win_stdout.log"
)
grep -qx 'build' "$win_log"
grep -qx 'build ra8_tests-exe -Dtest-filter=host.camera' "$win_log"
grep -qx 'build ra8_host_unit_tests-exe -Dtest-filter=sock.afd' "$win_log"
grep -qx 'build ra8_host_unit_tests-exe -Dtest-filter=stops' "$win_log"
grep -qx 'build ra8_host_unit_tests-exe -Dtest-filter=camera.webcam' "$win_log"
grep -qx 'build ra8_host_tests-exe -Dtest-filter=host.sock' "$win_log"
grep -qx 'build ra8_host_tests-exe -Dtest-filter=host.history.windows_lifecycle' "$win_log"
grep -qx 'build ra8_host_tests-exe -Dtest-filter=host.history.move' "$win_log"
grep -qx 'build ra8_host_unit_tests-exe -Dtest-filter=history.session' "$win_log"
grep -qx 'build ra8_host_unit_tests-exe -Dtest-filter=history.session -Doptimize=ReleaseFast' "$win_log"
if grep -qE 'debug|releasefast' "$win_log"; then
    echo "profile label leaked into zig build args" >&2
    exit 1
fi
[ -f "$work/gcache/p/marker.txt" ]
if find "$work/tmp" -maxdepth 1 -name 'tmp.*' -o -name 'sr2-*' | grep -q .; then
    echo "windows_suites.sh leaked temp directory in $work/tmp" >&2
    exit 1
fi

# 2. suites.sh: uses test_batch.sh with 800s/1800s timeouts and preserves ZIG_GLOBAL_CACHE_DIR
suites_log="$work/suites_zig.log"
(
    cd "$work/repo"
    PATH="$work/bin:$PATH" \
        ZIG_GLOBAL_CACHE_DIR="$work/gcache" \
        STUB_ZIG_LOG="$suites_log" \
        RA8_SKIP_VALIDATION_SELFTEST=1 \
        bash tools/validation/suites.sh > "$work/suites_stdout.log"
)
grep -q '^START .*binary=.*/zig-out/bin/ra8_tests timeout=800s$' "$work/repo/artifacts/ra8_tests.log"
grep -q '^START .*binary=.*/zig-out/bin/ra8_chip_unit_tests timeout=800s$' "$work/repo/artifacts/ra8_chip_unit_tests.log"
grep -q '^COMPLETE .*exit=0$' "$work/repo/artifacts/ra8_chip_unit_tests.log"
grep -q '^COMPLETE .*exit=0$' "$work/repo/artifacts/ra8_tests.log"
grep -qx 'build wasm' "$suites_log"
for extra_unit in ra8_web_unit_tests ra8_mcp_unit_tests ra8_wasm_unit_tests; do
    grep -q "^START .*binary=.*/zig-out/bin/${extra_unit} timeout=800s$" "$work/repo/artifacts/${extra_unit}.log"
    grep -q '^COMPLETE .*exit=0$' "$work/repo/artifacts/${extra_unit}.log"
done
grep -q '^START .*binary=.*/zig-out/bin/ra8_host_tests timeout=1800s$' "$work/repo/artifacts/ra8_host_tests.log"
grep -q '^COMPLETE .*exit=0$' "$work/repo/artifacts/ra8_host_tests.log"
grep -qx 'build ra8_mcp_tests-exe' "$suites_log"
grep -q '^START .*binary=.*/zig-out/bin/ra8_mcp_tests timeout=800s$' "$work/repo/artifacts/ra8_mcp_tests.log"
grep -q '^COMPLETE .*exit=0$' "$work/repo/artifacts/ra8_mcp_tests.log"
grep -qx 'build ra8_tests-exe -Doptimize=ReleaseFast -Dtest-filter=session.boot_auth' "$suites_log"
grep -q '^START .*binary=.*/zig-out/bin/ra8_tests timeout=1800s$' "$work/repo/artifacts/signed-boot-releasefast.log"
grep -q '^COMPLETE .*exit=0$' "$work/repo/artifacts/signed-boot-releasefast.log"
[ -f "$work/gcache/p/marker.txt" ]

# 3. zig_retry: retries transient HTTP 504 once and succeeds; does not retry compile errors
retry_log="$work/retry_zig.log"
(
    cd "$work/repo"
    # shellcheck disable=SC1091
    source tools/validation/lib.sh
    PATH="$work/bin:$PATH" \
        STUB_ZIG_LOG="$retry_log" \
        STUB_TRANSIENT_ONCE=1 \
        STUB_ONCE_FLAG="$work/once.flag" \
        zig_retry build gate 2>"$work/retry.stderr"
)
[ "$(wc -l < "$retry_log")" -eq 2 ]
grep -q 'retrying in' "$work/retry.stderr"

hard_log="$work/hard_zig.log"
hard_rc=0
(
    cd "$work/repo"
    # shellcheck disable=SC1091
    source tools/validation/lib.sh
    PATH="$work/bin:$PATH" \
        STUB_ZIG_LOG="$hard_log" \
        STUB_HARD_FAIL=1 \
        zig_retry build gate 2>"$work/hard.stderr"
) || hard_rc=$?
[ "$hard_rc" -eq 2 ]
[ "$(wc -l < "$hard_log")" -eq 1 ]

echo 'validation_scripts: all checks passed'
