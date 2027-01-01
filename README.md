<!--
Copyright (c) 2026 Brighton Sikarskie
SPDX-License-Identifier: MIT
-->

# ra8_emulator

[![ra8-ci](https://img.shields.io/github/actions/workflow/status/bsikar/ra8-emulator/ci.yml?branch=main&label=ra8-ci)](https://github.com/bsikar/ra8-emulator/actions/workflows/ci.yml)
![Hosts](https://img.shields.io/badge/Hosts-Linux%20%C2%B7%20macOS%20%C2%B7%20Windows-blue)
![CI Suites](https://img.shields.io/badge/CI%20Suites-Linux%20(full)%20%C2%B7%20Windows%20(smoke)-blue)
![Targets](https://img.shields.io/badge/Targets-RA8D2%20%C2%B7%20RA8P1%20%C2%B7%20RA8E1%20%C2%B7%20RA4T1%20%C2%B7%20HX6538-blue)
![Boards](https://img.shields.io/badge/Boards-EK--RA8D2%20%C2%B7%20FPB--RA8E1%20%C2%B7%20FPB--RA4T1%20%C2%B7%20Grove%20Vision%20AI%20V2-teal)
![Cores](https://img.shields.io/badge/Cores-Cortex--M85%20%C2%B7%20Cortex--M55%20%C2%B7%20Cortex--M33-informational)
![Zig](https://img.shields.io/badge/Zig-0.17.0-f7a41d)
![License](https://img.shields.io/badge/License-MIT-green)

Runs unmodified Arm Cortex-M firmware `.elf` images over modelled Renesas RA8/RA4T1 and Himax HX6538 peripheral spaces, standalone generic Cortex-M machines, or custom `.board` profiles. Written in Zig, it combines a headless CLI emulator, a persistent dual-core time-travel debugger (record, rewind, seek, branch via terminal/GDB/RPC/`history`, plus DAP attach/launch and WASM32 C-ABI), and an embeddable library (`@import("ra8")`).

<p align="center">
  <img src="docs/diagrams/emulator_architecture.svg" alt="ra8-emulator layered architecture and ADR 0004 host boundary" width="1060">
</p>

## Install

Requires **Zig 0.17.0**:

```sh
zig build  # builds zig-out/bin/ra8_emulator
```

Run `ra8_emulator` with no arguments (or `<subcommand> --help`) to list all flags and subcommands. For local static checks, run `zig build gate -j1`, `zig build lint -j1`, and `zig build lint-test -j1` (see [AGENTS.md](AGENTS.md#build-and-test-gate) and [tools/README.md](tools/README.md)).

## Emulator

```sh
ra8_emulator app.elf  # default target (EK-RA8D2, dual-core)
ra8_emulator app.elf --part ra8p1  # select silicon, board alias, or generic core
ra8_emulator app.elf --cpu1 cpu1.elf  # dual-core (CPU0 + CPU1)
ra8_emulator app.elf --ms 2000 --frame-out panel.png
```

Pass `--part NAME` (or `--device NAME`) to select a silicon target, board alias, or generic core (`cortex-m85`/`m55`/`m33`), `--board-profile PATH` for a custom version-1 `.board` profile, and `--parts-dir DIR` (plus optional `--sd-image PATH [--sd-writable]`) to load a declarative `parts.toml` / `manifest.toml` across CLI and MCP (`mcp`, `serve --mcp-http`). External PCB and virtual IC plugins use the [`CustomPart` & `BoardRegistry` SDK](docs/CUSTOM_BOARDS.md) (see [examples/custom_board/](examples/custom_board/)). Runnable examples live in [examples/](examples/) (`make -C examples`).

## Debugger & Time Travel

```sh
ra8_emulator app.elf --debug  # interactive terminal debugger
ra8_emulator app.elf --debug-script run.gdb  # replay script and print transcript
ra8_emulator app.elf --gdb 3333  # GDB RSP server (one thread per core)
ra8_emulator dap 4711 [app.elf]  # DAP attach/launch (live run control; history disabled in CLI dap)
```

`--cpu1` brings up the second core in terminal and GDB modes (`core 1` selects it); ordinary runs also accept `--break-sym`, `--watch`, `--dump-regs`, and `--dump-mem`. Additional subcommands provide remote/scripted RPC (`serve`, `ctl`), time-travel replay (`history`), multi-board [Virtual Lab](docs/VIRTUAL_LAB.md) (`cluster`), and HIL/remote probes (`probe-agent`, `ctl targets`).

## Web Workbench

Launch the built-in browser workbench (live display PNG stream, interactive controls, ELF upload, SD card mount, and SSIE PCM audio):

```sh
ra8_emulator --web app.elf --part ra8d2 --port 8080
ra8_emulator --web app.elf --cpu1 cpu1.elf --sd-image card.img --sd-writable
```

Supports `--bind ADDR` (default `127.0.0.1`), `--port PORT` (default `8080`), `--token SECRET` (or `RA8_WEB_TOKEN`), `--html PATH` (custom UI override), and `--paused`.

Custom board projects (such as [`ra8-espresso-controller`](https://github.com/bsikar/ra8-espresso-controller) and [`ra8-dap-ereader`](https://github.com/bsikar/ra8-dap-ereader)) embed the same workbench in their own `emu/web_main.zig` by registering a `CustomPart` and `ControlDescriptor` schema in a `ra8.board.BoardRegistry` and calling `ra8.web.serveWithRegistry`:

```zig
var reg = try parts.buildRegistry();
defer reg.deinit();

try ra8.web.serveWithRegistry(allocator, io, &reg, .{
    .board_name = "my_board",
    .port = 8080,
    .cpu0_elf_path = "zig-out/bin/cpu0.elf",
    .cpu1_elf_path = "zig-out/bin/cpu1.elf",
    .html_override = null, // defaults to the built-in schema-driven UI
});
```

## Zig library

Fetch and pin a release tag or commit SHA in `build.zig.zon`:

```sh
# Pin a release tag (or substitute a 40-char commit SHA on dev):
zig fetch --save https://github.com/bsikar/ra8-emulator/archive/<COMMIT_OR_TAG>.tar.gz
```

Wire the `ra8` module in `build.zig` with `.link_libc = true` on `exe.root_module` (see [tests/consumer/build.zig](tests/consumer/build.zig)):

```zig
const ra8_dep = b.dependency("ra8_emulator", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("ra8", ra8_dep.module("ra8"));
```

Then import and drive the emulator harness from Zig:

```zig
const ra8 = @import("ra8");

var emulator = try ra8.session.harness.open(allocator, io, .{
    .elf_path = "examples/gpio/blink.elf",
    .files = ra8.host.session_files.cwd(ra8.session.file_ops.Ops),
});
defer emulator.deinit();

const session = emulator.session();
try session.waitSettled(2_000_000_000);
var frame = try session.frame(allocator);
defer frame.deinit(allocator);
```

`Options.input_script` and `session.tapWidget` / `tapWidgetPart` drive UI firmware with widget metadata. Unlike the CLI (`ra8d2`), `Options.device` defaults to `ra8p1` and `settle_window_ns` defaults to 50 ms.

## Documentation

- [Custom Boards & External Virtual IC Plugins](docs/CUSTOM_BOARDS.md) -- `CustomPart` & `BoardRegistry` SDK, `--parts-dir` manifests, and contract validator
- [Session RPC & `serve` Architecture](docs/RPC_AND_SERVE.md) -- `--stdio`, `--listen` (raw/WebSocket auto-detect), observers, and auth gates
- [Canonical RPC Superpower Routes](docs/RPC_SUPERPOWERS.md) -- `0x01D0..0x01DF` & `0x012F` single-RTT inspection and speculative CoW execution
- [Hosting `serve --mcp-http`](docs/mcp_deployment.md) -- Mode 3 Streamable HTTP MCP server, OAuth 2.1 JWKS, and reverse-proxy deployment
- [IDE Debugging](docs/ide-debugging.md) -- `--discover`, `ctl gdb-address`, VS Code (`cortex-debug`), GDB, CLion, and Zed
- [Virtual Lab Guide](docs/VIRTUAL_LAB.md) -- multi-board `cluster`, PCAP-NG, VCD/Sigrok `.sr`, and audio streaming
- [Timing & Dual-ISA Co-Simulation](docs/TIMING_AND_COSIM.md) -- cycle-accurate Cortex-M85 timing and ESP32-C6 RV32IMC co-sim
- [Host Layer (`ra8_host`)](docs/HOST_LAYER.md) -- ADR 0004 OS boundary, persistent time-travel store, and hardware probe layer
- [`tools/` Layout & Entrypoints](tools/README.md) -- static gates, linter, benchmarks, and conformance suites

Part of the [RA8 ecosystem](https://github.com/search?q=user%3Absikar+topic%3Ara8&type=repositories).

## License

MIT. See [`LICENSE`](LICENSE).
