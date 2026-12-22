<!--
Copyright (c) 2026 Brighton Sikarskie
SPDX-License-Identifier: MIT
-->

# ra8_emulator

[![ra8-ci](https://img.shields.io/github/actions/workflow/status/bsikar/ra8-emulator/ci.yml?branch=main&label=ra8-ci)](https://github.com/bsikar/ra8-emulator/actions/workflows/ci.yml)
![Hosts](https://img.shields.io/badge/Hosts-Linux%20%C2%B7%20macOS%20%C2%B7%20Windows-blue)
![Targets](https://img.shields.io/badge/Targets-RA8D2%20%C2%B7%20RA8P1%20%C2%B7%20RA8E1%20%C2%B7%20RA4T1%20%C2%B7%20HX6538-blue)
![Boards](https://img.shields.io/badge/Boards-EK--RA8D2%20%C2%B7%20FPB--RA8E1%20%C2%B7%20FPB--RA4T1%20%C2%B7%20Grove%20Vision%20AI%20V2-teal)
![Cores](https://img.shields.io/badge/Cores-Cortex--M85%20%C2%B7%20Cortex--M55%20%C2%B7%20Cortex--M33-informational)
![Zig](https://img.shields.io/badge/Zig-0.17.0-f7a41d)
![License](https://img.shields.io/badge/License-MIT-green)

Runs unmodified Arm Cortex-M firmware `.elf` images over modelled Renesas RA8/RA4T1 and Himax HX6538 peripheral spaces, standalone generic Cortex-M machines, or custom `.board` profiles. Written in Zig, it combines a headless CLI emulator, a persistent dual-core time-travel debugger (record, rewind, seek, branch, GDB/DAP/RPC/WASM), and an embeddable library (`@import("ra8")`).

<p align="center">
  <img src="docs/diagrams/emulator_architecture.svg" alt="ra8-emulator layered architecture and ADR 0004 host boundary" width="1060">
</p>

## Install

Requires **Zig 0.17.0**:

```sh
zig build                       # builds zig-out/bin/ra8_emulator
```

Run `ra8_emulator` with no arguments (or `<subcommand> --help`) to list all flags and subcommands.

## Emulator

```sh
ra8_emulator app.elf                         # default target (EK-RA8D2, dual-core)
ra8_emulator app.elf --part ra8p1            # select silicon, board alias, or generic core
ra8_emulator app.elf --cpu1 cpu1.elf         # dual-core (CPU0 + CPU1)
ra8_emulator app.elf --ms 2000 --frame-out panel.png
```

Pass `--part NAME` (or `--device NAME`) to select a silicon target, board alias, or generic core (`cortex-m85`/`m55`/`m33`), and `--board-profile PATH` for a custom version-1 `.board` profile. Runnable examples live in [examples/](examples/) (`make -C examples`).

## Debugger & Time Travel

```sh
ra8_emulator app.elf --debug                 # interactive terminal debugger
ra8_emulator app.elf --debug-script run.gdb  # replay script and print transcript
ra8_emulator app.elf --gdb 3333              # GDB RSP server (one thread per core)
ra8_emulator dap 4711 [app.elf]              # DAP attach (with ELF) or launch (client supplies ELF)
```

`--cpu1` brings up the second core in terminal and GDB modes (`core 1` selects it); ordinary runs also accept `--break-sym`, `--watch`, `--dump-regs`, and `--dump-mem`. Additional subcommands provide remote/scripted RPC (`serve`, `ctl`), time-travel replay (`history`), multi-board [Virtual Lab](docs/VIRTUAL_LAB.md) (`cluster`), HIL/remote probes (`probe-agent`, `ctl targets`), `project`, and managed `toolchain` workflows.

## Zig library

Add `ra8_emulator` in `build.zig.zon` and import the `ra8` module in `build.zig` (`exe.root_module.addImport("ra8", b.dependency("ra8_emulator", .{ .target = target, .optimize = optimize }).module("ra8"))`):

```zig
const ra8 = @import("ra8");

var emulator = try ra8.session.harness.open(allocator, io, .{
    .elf_path = "examples/gpio/blink.elf",
});
defer emulator.deinit();

const session = emulator.session();
try session.waitSettled(2_000_000_000);
var frame = try session.frame(allocator);
defer frame.deinit(allocator);
```

`Options.input_script` and `session.tapWidget` / `tapWidgetPart` drive UI firmware with widget metadata. Unlike the CLI (`ra8d2`), `Options.device` defaults to `ra8p1` and `settle_window_ns` defaults to 50 ms.

## Documentation

| Guide | Covers | Diagram |
| :--- | :--- | :--- |
| [AGENTS.md](AGENTS.md) | Module layout (ADR 0004), conventions, batched tests, and canonical gate/lint thresholds | — |
| [docs/HOST_LAYER.md](docs/HOST_LAYER.md) | `ra8_host` (`src/host/`) OS boundary and subsystem inventory | [session_history_rewind.svg](docs/diagrams/session_history_rewind.svg) |
| [docs/RPC_AND_SERVE.md](docs/RPC_AND_SERVE.md) | `ra8_rpc` (`src/interfaces/rpc/`), `serve` transports, Observer guard, and `--listen` / `--auth-token` security | [virtual_lab_rpc.svg](docs/diagrams/virtual_lab_rpc.svg) |
| [docs/VIRTUAL_LAB.md](docs/VIRTUAL_LAB.md) | Multi-board `cluster`, PCAP-NG / Wireshark, VCD / Sigrok, audio WAV/PCM, and `0x01AD`/`0x01AE` wire schemas | — |
| [docs/TIMING_AND_COSIM.md](docs/TIMING_AND_COSIM.md) | Optional Cortex-M85 cycle-accurate timing engine and ESP32-C6 RV32IMC co-simulation | [cpu_execution_memory.svg](docs/diagrams/cpu_execution_memory.svg), [cosim_timing_peripherals.svg](docs/diagrams/cosim_timing_peripherals.svg) |
| [docs/ide-debugging.md](docs/ide-debugging.md) | Attaching VS Code, CLion, Zed, or `gdb` to a `--discover` session | [debug_ide_transports.svg](docs/diagrams/debug_ide_transports.svg) |
| [tools/README.md](tools/README.md) | Build helpers, linters, CI validation runners, smoke/conformance harnesses, and corpus goldens | — |

Run `zig build gate -j1`, `zig build lint -j1`, and `zig build lint-test -j1` for local formatting, length/terminology, and baseline lint checks (full rules and runners are indexed in the table above).

## RA8 Ecosystem

| Repository | Description |
| :--- | :--- |
| [`bsikar/ra8-firmware`](https://github.com/bsikar/ra8-firmware) | Pure-Zig bare-metal firmware for Renesas RA MCUs (`EK-RA8D2`, `FPB-RA8E1`, `FPB-RA4T1`, `RA8P1`): register-level HAL, first-party RTOS/USB/TCP-IP/BLE/TLS stacks, EIL & HIL |
| [`bsikar/ra8-emulator`](https://github.com/bsikar/ra8-emulator) | Cortex-M85/M55/M33 emulator & time-travel debugger in Zig (Ethos-U55 NPU, GDB/DAP, WebSocket RPC) |
| [`bsikar/ra8-ci`](https://github.com/bsikar/ra8-ci) | Self-hosted multi-tier GitHub Actions scale-set plane (Azure, GCP Spot, Proxmox, Hyper-V), shared Zig cache, telemetry dashboard & leased HIL bench |
| [`bsikar/ra8-hardware`](https://github.com/bsikar/ra8-hardware) | Rev 1 RA8P1 e-reader & portable/desktop audiophile DAP hardware design (KiCad schematics, PCB, math checks & `ngspice` sims) |
