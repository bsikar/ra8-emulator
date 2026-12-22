<!--
Copyright (c) 2026 Brighton Sikarskie
SPDX-License-Identifier: MIT
-->

# ra8_emulator

[![ra8-ci](https://img.shields.io/github/actions/workflow/status/bsikar/ra8-emulator/ci.yml?branch=main&label=ra8-ci)](https://github.com/bsikar/ra8-emulator/actions/workflows/ci.yml)
![Hosts](https://img.shields.io/badge/Hosts-Linux%20%C2%B7%20macOS%20%C2%B7%20Windows-blue)
![CI Suites](https://img.shields.io/badge/CI%20Suites-Linux%20%C2%B7%20Windows-blue)
![Targets](https://img.shields.io/badge/Targets-RA8D2%20%C2%B7%20RA8P1%20%C2%B7%20RA8E1%20%C2%B7%20RA4T1%20%C2%B7%20HX6538-blue)
![Boards](https://img.shields.io/badge/Boards-EK--RA8D2%20%C2%B7%20FPB--RA8E1%20%C2%B7%20FPB--RA4T1%20%C2%B7%20Grove%20Vision%20AI%20V2-teal)
![Cores](https://img.shields.io/badge/Cores-Cortex--M85%20%C2%B7%20Cortex--M55%20%C2%B7%20Cortex--M33-informational)
![Zig](https://img.shields.io/badge/Zig-0.17.0-f7a41d)
![License](https://img.shields.io/badge/License-MIT-green)

Runs real, unmodified firmware `.elf` images on emulated Cortex-M85, Cortex-M55, and Cortex-M33 cores over modelled Renesas RA8, RA4T1, and Himax HX6538 peripheral spaces. Supports dual-core **EK-RA8D2** (`ra8d2`, default), **RA8P1** (`ra8p1`, with Ethos-U55 NPU), and **Grove Vision AI V2** (`hx6538`, dual Cortex-M55), single-core **FPB-RA8E1** (`ra8e1`, Cortex-M85) and **FPB-RA4T1** (`ra4t1`, Cortex-M33), plus standalone generic `cortex-m85`, `cortex-m55`, and `cortex-m33` targets.

It is three things in one repository: a headless CLI emulator, a **time-travel debugger** (persistent dual-core record, rewind, seek, branch, GDB/DAP), and an embeddable Zig library (`@import("ra8")`). The execution engine, CPU cores, disassembler, and RPC/GDB/DAP/WASM backends are written in Zig.

<p align="center">
  <img src="docs/diagrams/emulator_architecture.svg" alt="ra8-emulator layered architecture and ADR 0004 host boundary" width="1060">
</p>

## Install

Requires **Zig 0.17.0**.

```sh
zig build                       # builds zig-out/bin/ra8_emulator
```

Run `ra8_emulator` with no arguments (or `<subcommand> --help`) to list all flags and subcommands.

## Emulator

```sh
ra8_emulator app.elf                         # EK-RA8D2 (ra8d2, dual-core CM85+CM33, default)
ra8_emulator app.elf --part ra8p1            # RA8P1 (dual-core CM85+CM33 + Ethos-U55 NPU)
ra8_emulator app.elf --part ra8e1            # FPB-RA8E1 (alias fpb-ra8e1, single-core CM85)
ra8_emulator app.elf --part ra4t1            # FPB-RA4T1 (alias fpb-ra4t1, single-core CM33)
ra8_emulator app.elf --part hx6538           # Grove Vision AI V2 (alias grove-vision-ai-v2, dual-core CM55)
ra8_emulator app.elf --part cortex-m55       # generic single-core CM55 (also cortex-m85, cortex-m33)
ra8_emulator app.elf --cpu1 cpu1.elf         # dual-core (CPU0 + CPU1)
ra8_emulator app.elf --ms 2000 --frame-out panel.png
```

Pass `--part NAME` (or `--device NAME`) to select a silicon target, board alias, or generic core, and `--board-profile PATH` to load a custom version-1 `.board` profile. The end-of-run report summarizes core activity, peripherals touched, and any mapped-but-unmodelled accesses.

Runnable example images and their source live in [examples/](examples/). Build them with `make -C examples` (or `make -C examples IMAGES='gpio/blink'`).

## Debugger & Time Travel

```sh
ra8_emulator app.elf --debug                 # interactive terminal debugger
ra8_emulator app.elf --debug-script run.gdb  # replay script and print transcript
ra8_emulator app.elf --gdb 3333              # GDB RSP server (each core is a thread)
ra8_emulator dap 4711 app.elf                # DAP attach on 127.0.0.1:4711
ra8_emulator dap 4711                        # DAP launch (client supplies program)
```

`--cpu1` brings up the second core in terminal and GDB modes (`core 1` selects it). Ordinary runs also accept `--break-sym`, `--watch`, `--dump-regs`, and `--dump-mem`. The DAP listener serves one TCP client with instruction-granularity stepping, DWARF breakpoints, registers, and innermost-frame locals.

For remote or scripted control, `serve` and `ctl` run a session in one process and drive it from another over TCP or WebSocket. `ra8_emulator` also includes `probe-agent`, `project`, `history` (time-travel record, rewind, seek, branch), `toolchain`, and `cluster` (multi-board [Virtual Lab](docs/VIRTUAL_LAB.md)) subcommands, and `ctl targets`, for HIL flashing, remote probes, project build/run recipes, session replay, and managed Zig toolchains.

## Zig library

Depend on this repository in `build.zig.zon` and `build.zig` to import `ra8`:

```zig
// build.zig.zon
.dependencies = .{ .ra8_emulator = .{ .path = "../ra8-emulator" } },

// build.zig
const ra8 = b.dependency("ra8_emulator", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("ra8", ra8.module("ra8"));
```

Drive a firmware image and inspect its rendered frames from Zig:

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

For UI firmware with widget metadata, `Options.input_script` replays scripted input and `session.tapWidget` / `session.tapWidgetPart` dispatch touch events. Unlike the CLI (which defaults to `ra8d2`), `Options.device` defaults to `ra8p1` and `settle_window_ns` defaults to 50 ms.

## Documentation

| Guide | Covers |
| :--- | :--- |
| [AGENTS.md](AGENTS.md) | Module layout (ADR 0004), coding conventions, test batching, and gate/lint rules |
| [docs/HOST_LAYER.md](docs/HOST_LAYER.md) | `ra8_host` (`src/host/`) OS boundary and subsystem inventory |
| [docs/RPC_AND_SERVE.md](docs/RPC_AND_SERVE.md) | `ra8_rpc` (`src/interfaces/rpc/`), `serve` transports, Observer guard, and non-loopback `--listen` / `--auth-token` security posture |
| [docs/VIRTUAL_LAB.md](docs/VIRTUAL_LAB.md) | Multi-board `cluster`, PCAP-NG / Wireshark, VCD / Sigrok, audio WAV/PCM, and `0x01AD`/`0x01AE` wire schemas |
| [docs/TIMING_AND_COSIM.md](docs/TIMING_AND_COSIM.md) | Optional Cortex-M85 cycle-accurate timing engine and ESP32-C6 RV32IMC co-simulation |
| [docs/ide-debugging.md](docs/ide-debugging.md) | Attaching VS Code, CLion, Zed, or `gdb` to a `--discover` session |
| [tools/README.md](tools/README.md) | Build helpers, linters, CI validation runners, smoke/conformance harnesses, and corpus goldens |

### Architecture Diagrams (`docs/diagrams/`)

| Diagram | Shows |
| :--- | :--- |
| [emulator_architecture.svg](docs/diagrams/emulator_architecture.svg) | Layered Zig modules, ADR 0004 pure-core boundary, and `ra8_host` callback injection |
| [cpu_execution_memory.svg](docs/diagrams/cpu_execution_memory.svg) | Armv8-M & RV32IMC execution, TrustZone SAU/IDAU + PMSAv8 MPU, `MemoryMap`, and peripheral fabric |
| [session_history_rewind.svg](docs/diagrams/session_history_rewind.svg) | Session deltas/checkpoints, `host/history/` pack & branch store, and deterministic rewind/fork |
| [cosim_timing_peripherals.svg](docs/diagrams/cosim_timing_peripherals.svg) | Dual-core scheduler, `CycleEngine` timing model, ESP32-C6 co-sim, and virtual device bridges |
| [virtual_lab_rpc.svg](docs/diagrams/virtual_lab_rpc.svg) | `serve` transports, `--auth-token` / non-loopback gates, 1-Controller + N-Observer mux, and Virtual Lab |
| [debug_ide_transports.svg](docs/diagrams/debug_ide_transports.svg) | GDB RSP, DAP, `RA8PH2` probe-agent / J-Link HIL, and `wasm32` browser runtime |

## Checks and linting

```sh
zig build gate                  # formatting, file/function length, terminology
zig build lint -j1              # Zig style, line width, complexity against baseline
zig build lint-test -j1         # linter regression tests
```

See [AGENTS.md](AGENTS.md) for the canonical gate/lint thresholds, baseline workflow, and batched test-runner rules, and [tools/README.md](tools/README.md) for validation scripts.

## RA8 Ecosystem

| Repository | Description |
| :--- | :--- |
| [`bsikar/ra8-firmware`](https://github.com/bsikar/ra8-firmware) | Pure-Zig bare-metal firmware for Renesas RA MCUs (`EK-RA8D2`, `FPB-RA8E1`, `FPB-RA4T1`, `RA8P1`): register-level HAL, first-party RTOS/USB/TCP-IP/BLE/TLS stacks, EIL & HIL |
| [`bsikar/ra8-emulator`](https://github.com/bsikar/ra8-emulator) | Cortex-M85/M55/M33 emulator & time-travel debugger in Zig (Ethos-U55 NPU, GDB/DAP, WebSocket RPC) |
| [`bsikar/ra8-ci`](https://github.com/bsikar/ra8-ci) | Self-hosted multi-tier GitHub Actions scale-set plane (Azure, GCP Spot, Proxmox, Hyper-V), shared Zig cache, telemetry dashboard & leased HIL bench |
| [`bsikar/ra8-hardware`](https://github.com/bsikar/ra8-hardware) | Rev 1 RA8P1 e-reader & portable/desktop audiophile DAP hardware design (KiCad schematics, PCB, math checks & `ngspice` sims) |
