# Custom Board Plugin Template

Minimal standalone Zig package showing how an external repository defines a
`ra8.board.CustomPart`, registers it in `ra8.board.BoardRegistry`, pairs it
with a declarative `parts.toml` manifest (`--parts-dir`), and wires I2C, SPI,
UART (`UartLineBridge` + async RX URC injection), PWM (`readPwm`), ADC
(`injectAdcMillivolts`), telemetry, fault reporting, and control knobs.

See [docs/CUSTOM_BOARDS.md](../../docs/CUSTOM_BOARDS.md) for the full
`MountHost` / `TickHost` peripheral hook matrix (including SDHI, CEU, SSIE,
per-channel `RIIC0/1/2`, and GPIO pin-edge IRQs) and CLI/MCP flags.

## Build & Run

```sh
zig build test -j1
zig build run -j1
```

## Declarative Manifest (`parts.toml`)

```sh
ra8_emulator app.elf --parts-dir examples/custom_board
ra8_emulator mcp --parts-dir examples/custom_board app.elf
ra8_emulator serve --mcp-http --parts-dir examples/custom_board app.elf
```
