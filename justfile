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
    @echo "  just lint                    Run Zig lint tests and static checks"
    @echo "  just bump-firmware [args]    Bump sibling ra8-firmware tools/ra8_emulator pin and push"
    @echo "  just test-firmware [args]    Dispatch ra8-firmware CI with emulator_commit override"
    @echo ""
    @echo "Run 'just --list' for the machine-readable recipe list."

# Build the ra8_emulator binary (ReleaseFast)
build:
    zig build -Doptimize=ReleaseFast

# Run Zig lint tests and static checks
lint:
    zig build lint-test && zig build lint

# Bump sibling ra8-firmware's tools/ra8_emulator submodule to a pushed commit (default: HEAD)
bump-firmware *args:
    /bin/bash -p tools/bump_firmware.sh {{ args }}

# Trigger ra8-firmware CI against a pushed ra8-emulator commit without changing git history
test-firmware *args:
    /bin/bash -p tools/bump_firmware.sh --test-only {{ args }}
