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
  catalog entries and resolves `--part` / `--board` selectors cleanly.
- **`ra8.board.parts_manifest` & `ra8.rpc.parts_dir`**
  (`src/board/parts_manifest.zig`, `src/interfaces/rpc/parts_dir.zig`): Parses
  declarative `parts.toml` (or `manifest.toml`) manifests passed via
  `--parts-dir <dir>` and resolves relative `profile`, `sd_image`, and
  `camera_image` asset paths across the CLI and MCP servers.
- **`ra8.session.openWithCustomPart` / `openWithRegistry`**
  (`src/session/custom_part.zig`): Opens a live `Harness` on top of the custom
  part's `base_mcu` (for example `ra8p1`) with clean custom-board bus ownership
  (no EK-RA8D2 soldered I2C parts, Pmod2 SD on `SCI0`, IT8951 on `SPI0`/`hrdy`,
  or AT modem on `SCI7`), mounts the custom part during `attachBlocks`, ticks it
  before pin-edge IRQ dispatch on every boundary, closes `capture.source` before
  `unmountFn` on `Board.deinit()`, and unmounts cleanly.

## Peripheral Hook Matrix (`MountHost` & `TickHost`)

| Bus / Domain | `MountHost` (`mountFn`) | `TickHost` (`tickFn`) | Helpers & Types (`ra8.board.custom_part`) |
| --- | --- | --- | --- |
| **I2C / I3C (`RIIC0/1/2`, `I3C`)** | `attachI2c(.riic \| .i3c, dev)` (shared, up to 16 targets), `attachI2cChannel(ch, dev)` (isolated per-channel `RIIC0/1/2`) | - | `I2cLine`, `ra8.chip.periph.riic.bus.Device` |
| **SDHI (`SDHI0/1`)** | `attachSdCard(line)`, `attachHostSdCard()`, `detachSdCard()`, fields `sdhi`, `host_card` | `attachSdCard(line)`, `attachHostSdCard()`, `detachSdCard()`, `sdhiStats()` | `SdhiSample` (`reads`, `writes`, `held_blocks`, `capacity_blocks`, `can_transfer`), `ra8.components.sd_card` |
| **CEU (Camera)** | `attachCameraSource(source)`, `detachCameraSource()`, field `ceu` | `attachCameraSource(source)`, `detachCameraSource()`, `ceuStats()` | `CeuSample` (`arms`, `frames`, `last_width`, `last_lines`, `last_bytes`, `declined`), `ra8.components.camera_ov5640` |
| **SSIE (I2S / TDM Audio)** | `attachAudioTap(ch, tap)`, `detachAudioTap(ch)`, `attachAudioRx(ch, rx_source)`, `detachAudioRx(ch)`, field `ssie` | `attachAudioTap(ch, tap)`, `detachAudioTap(ch)`, `attachAudioRx(ch, rx_source)`, `detachAudioRx(ch)`, `ssieStats(ch)` | `SsieSample`, `AudioTapMeter` (`words`, `frames`, `peakPermille()`, `rmsPermille()`, `dcOffsetPermille()`, `snrDbTenths()`), `ssie.tap.Tap` / `RxSource` |
| **GPIO & Pin-Edge IRQs** | `observeGpio(ctx, cb)`, `setPinInput`, `setPinInputWithIrq`, `pullUpPin`, fields `pins`, `pin_edges` | `pins: *gpio.Gpio`, `pin_edges`, `setPinInput`, `setPinInputWithIrq` | `setPinInputWithIrq` enqueues real ICU edges (`PFS.ISEL` + `IRQCR.IRQMD` -> ICU/ELC/DTC/NVIC) dispatched after `tickFn` |
| **PWM (GPT)** | `readPwm(ch)` (`0..13`) | `readPwm(ch)` | `PwmSample` (`channel`, `running`, `period`, `compare_a/b`, `duty_a/b_permille`, `overflows`) |
| **ADC (ADC_B)** | `injectAdcCode`, `injectAdcMillivolts`, `readAdcCode` | `injectAdcCode`, `injectAdcMillivolts`, `readAdcCode`, `adcScanCount` | Clamped `1..16`-bit conversion codes into `ADDR0..22` |
| **SPI (SPI_B)** | `attachSpi(ch, dev)`, `spiChannelActive(ch)` | `spiChannelActive(ch)` | `SpiCsTracker` (active-low CS edge tracker), `ra8.chip.periph.spi.Device` |
| **UART / SCI (`SCI0..9`)** | `attachUart(ch, dev)`, `injectUartRx(ch, bytes)` | `injectUartRx(ch, bytes)` | `UartLineBridge` (bounded 256-byte AT/line framing), `ra8.chip.periph.sci.device.Device` |

### Hook Notes

- **Per-channel `RIIC0/1/2` isolation:** Calling `attachI2cChannel(ch, dev)`
  attaches to that channel's dedicated bus registry (`ch` in `0..2`), so virtual
  ICs sharing a 7-bit address across separate buses (for example `0x48` on both
  `RIIC0` and `RIIC1`) do not collide. Any channel with no per-channel devices
  falls back to the shared registry populated by `attachI2c(.riic, dev)`.
- **SDHI host-backed vs. custom cards:** `attachHostSdCard()` binds the
  emulator's built-in `host_card` (preloaded from `--sd-image`, `--sd-dir`, or
  `parts.toml`) to `SDHI0/1`; `attachSdCard(line)` binds any custom
  `sdhi.line.Line` (for example via `ra8.components.sd_card.bus_line.line`).
- **CEU teardown safety:** `Board.deinit()` calls `capture.source.close()` and
  restores the built-in gradient source **before** invoking `VTable.unmountFn`,
  so plugin-owned `FrameSource` contexts remain valid during `close()`.
- **SSIE TX metering & RX injection:** `AudioTapMeter` attaches directly via
  `host.attachAudioTap(ch, meter.tap())` to compute live PCM `words`, `frames`,
  `peakPermille()`, `rmsPermille()`, `dcOffsetPermille()`, and an honest
  quantization/dynamic `snrDbTenths() ?i32` (`null` until non-silent samples
  arrive). `attachAudioRx(ch, rx_source)` supplies words returned on `SSIFRDR`
  reads while `SSICR.REN` is enabled.

## Declarative `parts/` Directory (`--parts-dir`) & SDHI Images

External board repositories can place a declarative `parts.toml` (falling back
to `manifest.toml`) inside a `parts/` directory and pass it alongside optional
SDHI image overrides to every CLI and MCP entrypoint:

```sh
# Headless CLI run
ra8_emulator app.elf --parts-dir parts/ --sd-image sdcard.img --sd-writable

# MCP stdio server (Mode 1)
ra8_emulator mcp --parts-dir parts/ --sd-image sdcard.img --sd-writable app.elf

# Hosted MCP Streamable HTTP server (Mode 3)
ra8_emulator serve --mcp-http --parts-dir parts/ --sd-image sdcard.img --sd-writable app.elf
```

### Manifest Schema (`parts.toml` / `manifest.toml`)

```toml
[board]
name = "demo-sensor-board"    # CustomPart name (resolved via BoardRegistry in MCP)
base_mcu = "ra8p1"            # Fallback built-in silicon target (alias: mcu)
profile = "board.profile"     # Optional relative/absolute .board profile (alias: board_profile)
sd_image = "sdcard.img"       # Optional relative/absolute raw SDHI image (whole 512 KiB units)
sd_writable = false           # Persist SDHI writes back to sd_image on clean shutdown
camera_image = "scene.png"    # Optional relative/absolute camera image path
attach = "lsm6dso@i2c:riic@0x6A" # Optional repeatable catalog attach spec

[[part]]
model = "max17048"            # Built-in catalog model + endpoint -> attached automatically
endpoint = "i2c:riic@0x36"

[[part]]
name = "es9039q2m"            # Custom Zig BOM entry (compiled into CustomPart plugin)
kind = "custom"
source = "es9039q2m.zig"
bus = "i2c:riic0@0x48"
```

- `parts.toml` takes precedence when both `parts.toml` and `manifest.toml` exist
  in `--parts-dir`.
- Explicit flags (`--part` / `--board`, `--board-profile`, `--sd-image`) always
  override manifest defaults; `--sd-writable` enables writeback if either the
  CLI flag or `sd_writable = true` is set.
- When writable, both the CLI and MCP loopback sessions flush the modified
  `host_card` back over `sd_image` on clean shutdown using atomic
  temp-file + `fsync` + rename (`ra8.host.disk_file.replace`).

## Reusable Component & Host Exports

External Zig board plugins importing `@import("ra8")` can reuse built-in
virtual components and host-side image helpers directly:

- **`ra8.components.sd_card`**: SD card emulation and FAT/image tooling:
  `bus_card` (SDHI-mode `Card`), `bus_line` (`line(card)` adapter for SDHI),
  `Card` (SPI-mode SD card), `format`, `image`, `mkimage`, `fat`, `dirent`, and
  `csd`.
- **`ra8.components.esp32c6_hosted`** (alias of `ra8.components.esp_hosted`,
  paired with `ra8.components.esp_tape`): ESP32-C6 esp-hosted companion MCU over
  SPI or UART.
- **`ra8.components.camera_ov5640`**: OV5640 camera package exposing `sccb`
  (`ra8.components.ov5640`), `convert` (pixel conversion), `converted`
  (`FrameSource` adapter), and `hosted` (host-backed image source).
- **`ra8.components.parts`** (plus `catalog`, `endpoint`, `request`, `fault`):
  Declarative plug-layer catalog and attach-request parser.
- **`ra8.host.disk_file`**: Host-layer raw disk image I/O:
  `read(allocator, io, path, max)` to load an image up to `max` bytes, and
  `replace(io, dir, path, image)` (plus `replaceFault`) for atomic
  temp-file + `fsync` + rename writeback preserving file permissions.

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

See the standalone, compile-tested template (including a minimal `parts.toml`
manifest) in `examples/custom_board/`:

```sh
cd examples/custom_board
zig build test -j1
zig build run -j1
```

To expose custom boards over MCP (`stdio` or Streamable HTTP `serve --mcp-http`),
register your `CustomPart` entries in a `ra8.board.BoardRegistry` and pass the
registry into `ra8.mcp.runWithRegistry` or `ra8.mcp.serveWithRegistry`.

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
