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

Runs real, unmodified firmware `.elf` images on emulated Cortex-M85,
Cortex-M55, and Cortex-M33 cores over modelled Renesas RA8, RA4T1, and Himax
HX6538 peripheral spaces. Supports dual-core **EK-RA8D2** (`ra8d2`, default),
**RA8P1** (`ra8p1`, with Ethos-U55 NPU), and **Grove Vision AI V2** (`hx6538`,
dual Cortex-M55), single-core **FPB-RA8E1** (`ra8e1`, Cortex-M85) and
**FPB-RA4T1** (`ra4t1`, Cortex-M33), plus standalone generic `cortex-m85`,
`cortex-m55`, and `cortex-m33` targets, allowing firmware to be exercised
without physical hardware.

It is three things in one repository: an emulator you run from the command line,
a debugger for the firmware it runs, and a Zig library other programs embed. The
execution engine, CPU core, and disassembler are Zig (no C library is linked
beyond libc), and the browser workbench is an Angular TypeScript app.

## Install

The emulator backend requires **Zig 0.17.0**. The browser workbench also
requires **Node.js 22.13+** (22.x series) and npm.

```sh
# Linux x86_64 (swap the triple for aarch64-linux, x86_64-macos, or aarch64-macos)
curl -fsSLO https://ziglang.org/download/0.17.0/zig-x86_64-linux-0.17.0.tar.xz
sha256sum zig-x86_64-linux-0.17.0.tar.xz
# x86_64-linux:  1cbe9df9f27e6b78d14ccbca43b6703a404ef79ef1c463de901d7f088d4e2026
# aarch64-linux: 9e8d11661d4ae3bd57702a3832781e23ad151dde5798e16a5ccd503f65234ff8
# x86_64-macos:  4f9a1c5269aa17ebda5e6d3c2b89d6cbf36f7d2b22a0306e9ab98f25f95529c6
# aarch64-macos: b607e9b9234790a008116ae5bdb71c6243b84b9fb42a53a9e70fde41c06c536a
tar xf zig-x86_64-linux-0.17.0.tar.xz -C "$HOME/.local"
export PATH="$HOME/.local/zig-x86_64-linux-0.17.0:$PATH"
```

```sh
zig build                       # builds zig-out/bin/ra8_emulator
```

Run `ra8_emulator` with no arguments (or `<subcommand> --help`) to list all
flags and subcommands.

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

Pass `--part NAME` (or `--device NAME`) to select a silicon target, board
alias, or generic core (`ra8d2`, `ra8p1`, `ra8e1`/`fpb-ra8e1`,
`ra4t1`/`fpb-ra4t1`, `hx6538`/`grove-vision-ai-v2`, `cortex-m85`,
`cortex-m55`, `cortex-m33`), and `--board-profile PATH` to load a custom
version-1 `.board` profile. The end-of-run report summarizes core activity,
peripherals touched, and any mapped-but-unmodelled accesses.

Runnable example images and their source live in [examples/](examples/). Build
them with `make -C examples` (or `make -C examples IMAGES='gpio/blink'`).

## Browser workbench

The GUI is an Angular 19 app in `src/interfaces/gui/`. Run the backend RPC
server and the frontend dev server in two terminals:

```sh
# Terminal 1 (repository root)
zig build -j1
zig-out/bin/ra8_emulator serve --listen tcp:127.0.0.1:4567
```

```sh
# Terminal 2 (frontend)
cd src/interfaces/gui
npm ci
npm start
```

Open <http://localhost:4200/connect>, enter `ws://127.0.0.1:4567`, and click
**Connect**. From the debugger page, choose **Open firmware…** → **Browse Local
File…**, select an ARM `.elf` (for example `examples/gpio/blink.elf`) and one
of the board presets (**EK-RA8D2**, **EK-RA8P1**, **FPB-RA8E1**, or
**FPB-RA4T1**, covering Cortex-M85 and Cortex-M33 targets), and click
**Open**.

Optional `serve` flags:
- Pass a startup ELF (`serve --listen tcp:127.0.0.1:4567 examples/gpio/blink.elf`)
  to boot directly into a session.
- Pass `--workspace /abs/path/to/project` to grant connected RPC clients
  read/write access to that directory (and `--build-zig /abs/path/to/zig` to
  enable backend builds).

Frontend scripts (run from `src/interfaces/gui/`):

```sh
npm run build                 # production PWA in dist/ra8-gui/browser/
npm test                      # unit tests
npm run gate                  # frontend source checks
```

## Debugger

```sh
ra8_emulator app.elf --debug                 # interactive terminal debugger
ra8_emulator app.elf --debug-script run.gdb  # replay script and print transcript
ra8_emulator app.elf --gdb 3333              # GDB RSP server (each core is a thread)
ra8_emulator dap 4711 app.elf                # DAP attach on 127.0.0.1:4711
ra8_emulator dap 4711                        # DAP launch (client supplies program)
```

`--cpu1` brings up the second core in terminal and GDB modes (`core 1` selects
it). Ordinary runs also accept `--break-sym`, `--watch`, `--dump-regs`, and
`--dump-mem`.

The DAP listener serves one TCP client and supports instruction-granularity
stepping (`granularity: "instruction"`), DWARF source/instruction breakpoints,
registers, and innermost-frame locals.

For remote or scripted control, `serve` and `ctl` run a session in one process
and drive it from another over TCP or WebSocket. `ra8_emulator` also includes
`targets`, `probe-agent`, `project`, `history`, and `toolchain` subcommands for
hardware-in-the-loop flashing, remote probes, project build/run recipes, session replay,
and managed Zig toolchains.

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

For UI firmware with widget metadata, `Options.input_script` replays scripted
input and `session.tapWidget` / `session.tapWidgetPart` dispatch touch events.
Note: unlike the CLI (which defaults to `ra8d2`), `Options.device` defaults to
`ra8p1` and `settle_window_ns` defaults to 50 ms.

## Checks and linting

```sh
zig build gate                  # formatting, file/function length, terminology
zig build lint -j1              # Zig style, line width (120 cols), complexity
zig build lint-test -j1         # linter regression tests (requires Python 3.12+)
```

- **Gate**: enforces `zig fmt --check`, max 400 lines per file, max 80 lines per
  function, and inclusive terminology (`tools/terms.zig`).
- **Lint**: enforces named imports, 120-column width, and a per-function
  complexity cap of **branch score 15** and **nesting depth 3**. Each `if`,
  loop, `switch`, or `catch` adds `1 + nesting` (else-if chains stay flat), each
  boolean operator sequence adds 1, and nested functions are scored
  independently. After fixing pre-existing baselined lint findings, run
  `zig build lint -- --prune-baseline`.
