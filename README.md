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

Pure-Zig emulator and persistent dual-core time-travel debugger for unmodified Arm Cortex-M `.elf` firmware across Renesas RA8/RA4T1, Himax HX6538, generic Cortex-M cores, and custom `.board` profiles. Ships as a headless CLI, GDB/DAP/RPC/MCP server, and embeddable Zig library (`@import("ra8")`).

<img src="docs/diagrams/emulator_architecture.svg" alt="ra8-emulator layered architecture and ADR 0004 host boundary" width="100%">

## Install & Run

Requires **Zig 0.17.0**:

```sh
zig build                                            # builds zig-out/bin/ra8_emulator (--help for all flags)
ra8_emulator app.elf                                 # default target (EK-RA8D2, dual-core)
ra8_emulator app.elf --part ra8p1                    # select silicon, board alias, or generic core
ra8_emulator app.elf --cpu1 cpu1.elf                 # dual-core (CPU0 + CPU1)
ra8_emulator app.elf --ms 2000 --frame-out panel.png
```

Pass `--board-profile PATH` for custom `.board` profiles, `--parts-dir DIR` (with optional `--sd-image`) for declarative virtual hardware, or use the [`CustomPart` & `BoardRegistry` SDK](docs/CUSTOM_BOARDS.md) for external IC plugins. Runnable demos live in [examples/](examples/).

## Debugger & Time Travel

```sh
ra8_emulator app.elf --debug                # interactive terminal debugger
ra8_emulator app.elf --debug-script run.gdb # scripted replay
ra8_emulator app.elf --gdb 3333             # GDB RSP server (one thread per core)
ra8_emulator dap 4711 [app.elf]             # DAP server for IDE attach/launch
```

Additional subcommands provide scripted RPC and MCP (`serve`, `ctl`, `mcp`), time-travel replay (`history`), multi-board labs (`cluster`), and hardware probes (`probe-agent`).

## Zig Library

Fetch `v0.1.0` (`zig fetch --save https://github.com/bsikar/ra8-emulator/archive/refs/tags/v0.1.0.tar.gz`), wire `ra8_dep.module("ra8")` with `.link_libc = true` (see [tests/consumer/build.zig](tests/consumer/build.zig)), and drive the harness (`Options.device` defaults to `ra8p1` and `settle_window_ns` to 50 ms):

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

## Documentation

- [Custom Boards & Virtual IC Plugins](docs/CUSTOM_BOARDS.md) -- `CustomPart` SDK, `--parts-dir` manifests, and contract validator
- [Session RPC & `serve` Architecture](docs/RPC_AND_SERVE.md) -- `--stdio`, `--listen` (raw/WebSocket), observers, and auth
- [Canonical RPC Superpower Routes](docs/RPC_SUPERPOWERS.md) -- single-RTT inspection and speculative CoW execution
- [Hosting `serve --mcp-http`](docs/mcp_deployment.md) -- Streamable HTTP MCP server, OAuth 2.1 JWKS, and reverse-proxy setup
- [IDE Debugging](docs/ide-debugging.md) -- `--discover`, VS Code (`cortex-debug`), GDB, CLion, and Zed
- [Virtual Lab Guide](docs/VIRTUAL_LAB.md) -- multi-board `cluster`, PCAP-NG, VCD/Sigrok, and audio streaming
- [Timing & Dual-ISA Co-Simulation](docs/TIMING_AND_COSIM.md) -- cycle-accurate Cortex-M85 timing and ESP32-C6 co-sim
- [Host Layer (`ra8_host`)](docs/HOST_LAYER.md) -- ADR 0004 OS boundary, time-travel store, and hardware probe layer
- [`tools/` Entrypoints](tools/README.md) -- static gates, linter, benchmarks, and conformance suites

## License

MIT. See [`LICENSE`](LICENSE).
