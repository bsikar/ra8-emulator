# Custom Boards & External Virtual IC Plugins

`ra8-emulator` keeps built-in Renesas and Arm MCU silicon definitions inside the
core repository, while product-specific PCBs and off-chip virtual ICs live in
their own repositories using the **`CustomPart` & `BoardRegistry` Plugin SDK**.

## Architecture

- **`ra8.board.CustomPart`** (`src/board/custom_part.zig`): Declares board
  metadata (`name`, `aliases`, `label`, `base_mcu`, optional `panel_dims`,
  optional `external_memory`) and a `VTable` of lifecycle, peripheral,
  telemetry, fault, and control hooks.
- **`ra8.board.BoardRegistry`** (`src/board/registry.zig`): Bounded runtime
  registry that validates custom board names/aliases against built-in MCU
  catalog entries and resolves `--part` selectors cleanly.
- **`ra8.session.openWithCustomPart` / `openWithRegistry`**
  (`src/session/custom_part.zig`): Opens a live `Harness` on top of the custom
  part's `base_mcu` (for example `ra8p1`), provides clean controller-only I2C
  lines without EK-RA8D2 soldered components, mounts the custom part during
  `attachBlocks`, ticks it before pin-edge IRQ dispatch on every boundary, and
  unmounts cleanly on `Board.deinit()`.

## Peripheral Hook Matrix (`MountHost` & `TickHost`)

| Bus / Domain | `MountHost` (`mountFn`) | `TickHost` (`tickFn`) | Helper (`ra8.board.custom_part.hooks`) |
| --- | --- | --- | --- |
| **I2C / I3C** | `attachI2c(.riic \| .i3c, dev)` (up to 16 targets) | - | `ra8.chip.periph.riic.bus.Device` |
| **SPI** | `attachSpi(ch, dev)`, `spiChannelActive(ch)` | `spiChannelActive(ch)` | `SpiCsTracker` (active-low CS edge tracker) |
| **UART / SCI** | `attachUart(ch, dev)`, `injectUartRx(ch, bytes)` | `injectUartRx(ch, bytes)` | `UartLineBridge` (bounded AT/line framing) |
| **GPIO** | `observeGpio(ctx, cb)`, `setPinInput`, `pullUpPin` | `pins: *gpio.Gpio` | Pin-edge IRQs fire after `tickFn` |
| **PWM (GPT)** | `readPwm(ch)` (`0..13`) | `readPwm(ch)` | `PwmSample` (`running`, `period`, `duty_a/b_permille`) |
| **ADC** | `injectAdcCode`, `injectAdcMillivolts`, `readAdcCode` | `injectAdcCode`, `injectAdcMillivolts`, `readAdcCode`, `adcScanCount` | Clamped `1..16`-bit conversion codes into `ADDR0..22` |

## Observability, Faults & Control Knobs

- **Display & Touch (`VTable.display`):** Expose `DisplaySnapshot` (dimensions,
  refresh count, dirty rect, dual cool/warm frontlight state), raw framebuffer
  readback (`copyFrameFn`), and host touch injection (`injectTouchFn`).
- **Audio (`VTable.audio`):** Expose `AudioSnapshot` (sample rate, bit depth,
  volume, mute, route, amp mode, filter, relay safety status).
- **Telemetry (`VTable.telemetryFn`):** Emit up to 64 typed `TelemetryEntry`
  records (`int`, `uint`, `milli`, `boolean`, `text`) per snapshot.
- **Unsafe-State Faults (`VTable.faultReportFn`):** Emit up to 32 `CustomFault`
  records (`.warning`, `.critical`, `.fatal`) surfaced directly through
  `ra8.session.custom_part.faultReport` / `sessionInfo` and their JSON encoders
  (`writeFaultReportJson`, `writeSessionInfoJson`).
- **Control Knobs (`VTable.controlFn`):** Accept runtime `(command, arg)`
  mutations (for example thermal/PD/jack/touch test knobs) without modifying
  emulator internals.

## Quickstart

See the standalone, compile-tested template in `examples/custom_board/`:

```sh
cd examples/custom_board
zig build test -j1
zig build run -j1
```

To expose custom boards over MCP (`stdio` or Streamable HTTP `serve --mcp-http`),
register your `CustomPart` entries in a `ra8.board.BoardRegistry` and pass the
registry into the canonical `ra8.session.custom_part.RunnerFn` entrypoint
(`mcp.runWithRegistry` / `serve.serveWithRegistry`).
## Contract Self-Test Validator

External board repositories can invoke the built-in contract validator inside
`zig build test`:

```zig
test "custom board contract" {
    _ = try ra8.session.custom_part_selftest.validateSessionContract(
        std.testing.allocator,
        std.testing.io,
        &MyBoard.part,
        null,
    );
}
```

This verifies `BoardRegistry` name/alias/reserved rules, `Mounted.unmount()`
idempotence, `TelemetrySink`/`FaultSink` overflow clamping, unknown/malformed
`controlFn` rejection, `history_frames = 240` stepping + rewind/restore
preserving external I2C/SPI/UART/PWM/ADC slots, valid JSON telemetry/fault
output, and zero memory leaks.
