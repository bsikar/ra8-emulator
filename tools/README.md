<!--
Copyright (c) 2026 Brighton Sikarskie
SPDX-License-Identifier: MIT
-->

# `tools/` Layout & Entrypoints

Build wiring helpers, static gates and linters, benchmarks, CI validation wrappers, smoke/conformance harnesses, and firmware corpus golden checks. See [AGENTS.md](../AGENTS.md#build-and-test-gate) for canonical gate/lint thresholds, baseline workflow, and batched test-runner rules.

## Build Wiring, Gates & Linting

| Path | Entrypoint / Wiring | Purpose |
| :--- | :--- | :--- |
| `modules_build.zig` | imported by `build.zig` | Declares named Zig library modules and ADR 0004 dependency boundaries. |
| `gate_build.zig`, `gate.zig`, `terms.zig` | `zig build gate` | Enforces `zig fmt --check`, production length caps, and inclusive terminology. |
| `memory_writer_guard.zig` | `zig run tools/memory_writer_guard.zig -- src` | Scans `src/` to keep mutable memory-backing writes confined to allowlisted hooked-writer modules. |
| `lint/` (`build.zig`, `run.py`, `baseline.py`, `baseline.json`, `complexity.zig`, `import_style.zig`, `line_width.zig`) | `zig build lint`, `zig build lint-test` | Runs pinned `zlinter` plus import-style, line-width, and complexity checks against the reviewed baseline. |
| `debug_build.zig` | `zig build debug-fixtures` | Builds deterministic ARM Cortex-M85/M33 firmware ELFs used by GDB/DAP conformance suites. |
| `history_build.zig` | imported by `modules_build.zig` | Embeds source provenance hash into frozen history roots. |
| `bench/` | `zig build bench` | Measures CPU MIPS, real-time ratio, and `BlockCache` counters. |
| `example/`, `hil/` | `zig build examples -- EMULATOR DIR [INSNS]` | Runs firmware examples and `.hil.conf` specs to emit pass/verdict tables. |
| `usbip_attach.zig` | `zig build usbip-attach -- PORT [VID:PID] [LEN] [--tty]` | Loopback USB/IP client verifying `--usbip PORT` descriptors and bulk endpoints. |

## Validation, Packaging & Utility Scripts

| Path | Entrypoint | Purpose |
| :--- | :--- | :--- |
| `validation/suites.sh`, `validation/windows_suites.sh` | `ra8-ci emulator-suites` / `emulator-windows` | Primary Linux and Windows CI suite runners (fmt, gate, memory guard, inline unit suites, chip/host suites, consumer smoke). |
| `validation/debug_conformance.sh` | `ra8-ci emulator-debug-conformance` | Orchestrates DAP, real GDB, source, artifact, and target conformance runs. |
| `validation/lib.sh` | sourced by `validation/*.sh` | Shared retry, host-triplet detection, and SHA-256 verified archive download helpers. |
| `test_batch.sh` | `bash tools/test_batch.sh BINARY LOG` | Runs one compiled test binary with bounded virtual memory and timeout, logging terminal status. |
| `test_bundle.py` | `python3 tools/test_bundle.py --paths ... --suite ... --output DIR` | Packages a cross-built test binary and its relative runtime fixtures for standalone execution. |
| `gdb_batch.sh` | `bash tools/gdb_batch.sh EMULATOR [GDB]` or `--conformance ...` | Drives `--gdb` with real `gdb-multiarch` in single-core, dual-core, or prebuilt-fixture conformance mode. |
| `bump_firmware.sh` | `just bump-firmware` / `just test-firmware` | Updates or tests the emulator commit pinned in sibling `ra8-firmware`. |
| `ssh_host_e2e.py` | `python3 tools/ssh_host_e2e.py LOCAL_EMU SSH_DEST REMOTE_EMU` | Opt-in qualification of `ctl` profiles against a real SSH host. |

## Smoke & Conformance Harnesses (Python)

Each suite below uses an independent Python stdlib wire client to test public CLI, RPC, GDB, or DAP contracts without sharing implementation code with the emulator backend:

- `rpc_harness.py` — Minimal stdlib RPC framing client and `serve`-process harness shared by the Python smoke suites.
- `dap_conformance/` — Public DAP attach/launch, stepping, breakpoints, source/stack inspection, and error handling (`run.py`).
- `gdb_conformance/` — Independent ELF/DWARF4 oracle (`oracle.py`, `line_rows.py`) and real `gdb-multiarch` batch/MI conformance (`run.py`, `peripheral.py`, `loss.py`).
- `source_conformance/` — DWARF4 compilation-directory regression through a fresh Zig build and public DAP (`run.py`).
- `artifact_smoke/` — Session bundle export/import over CLI, raw TCP, and RFC 6455 WebSocket (`run.py`).
- `target_smoke/` — Configured target inventory, reservations, and loopback probe-agent (`run.py`).

## Corpus Goldens & Reference Oracles

- `dualcore_corpus.sh` + `dualcore_expected.md` — Dual-core CPU0/CPU1 firmware corpus comparison.
- `modules_corpus.sh` + `modules_expected.md` — RTOS modules (`txm_*_m85.elf`) corpus comparison.
- `fault_corpus.sh` + `fault_expected.md` — I2C `--fault` error-path corpus comparison.
- `plug_corpus.sh` + `plug_expected.md` + `plug/` — `--faults FILE` hot-unplug/replug schedule comparison.
- `npu_tflm/` (`oracle.sh`, `oracle.py`, `models/*.tflite`) — Cross-checks Ethos-U55 Vela replay tests in `tests/chip/periph/npu/` against host TensorFlow Lite Micro reference kernels.
