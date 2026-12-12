# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Brighton Sikarskie
#
# Root justfile for ra8-emulator.

# Show help menu
default:
    @echo "ra8-emulator - Host emulator and workbench for Renesas RA8 firmware"
    @echo ""
    @echo "COMMANDS:"
    @echo "  just build                   Build ra8_emulator (ReleaseFast)"
    @echo "  just gate                    Run fmt check, gate, and memory_writer_guard"
    @echo "  just test-chip               Build and run batched ra8_tests suite"
    @echo "  just test-host               Build and run batched ra8_host_tests suite"
    @echo "  just test-tools              Run consumer-smoke and validation script tests"
    @echo "  just lint                    Run Zig lint tests and static checks"
    @echo "  just bump-firmware [args]    Bump sibling ra8-firmware tools/ra8_emulator pin and push"
    @echo "  just test-firmware [args]    Dispatch ra8-firmware CI with emulator_commit override"
    @echo ""
    @echo "Run 'just --list' for the machine-readable recipe list."

# Build the ra8_emulator binary (ReleaseFast)
build:
    zig build -Doptimize=ReleaseFast

# Run fast format, length/terminology gate, and memory writer guard
gate:
    zig fmt --check --exclude tests/consumer/zig-pkg build.zig build_tests.zig src tests tools
    zig build gate -j1
    zig run tools/memory_writer_guard.zig -- src

# Build and run the chip unit test suite in bounded batch mode
test-chip:
    zig build ra8_tests-exe -j1
    bash tools/test_batch.sh zig-out/bin/ra8_tests /tmp/ra8_tests.log

# Build and run the host unit test suite in bounded batch mode
test-host:
    zig build ra8_host_tests-exe -j1
    RA8_TEST_TIMEOUT_SECONDS="${RA8_TEST_TIMEOUT_SECONDS:-1800}" bash tools/test_batch.sh zig-out/bin/ra8_host_tests /tmp/ra8_host_tests.log

# Run public consumer smoke and test-runner self-tests
test-tools:
    zig build consumer-smoke -j1
    bash tests/tools/test_batch_test.sh
    bash tests/tools/validation_scripts_test.sh

# Run Zig lint tests and static checks
lint:
    zig build lint-test && zig build lint

# Bump sibling ra8-firmware's tools/ra8_emulator submodule to a pushed commit (default: HEAD)
bump-firmware *args:
    /bin/bash -p tools/bump_firmware.sh {{ args }}

# Trigger ra8-firmware CI against a pushed ra8-emulator commit without changing git history
test-firmware *args:
    /bin/bash -p tools/bump_firmware.sh --test-only {{ args }}
