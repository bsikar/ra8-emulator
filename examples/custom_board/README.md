# Custom Board Plugin Template

Minimal standalone Zig package showing how an external repository defines a
`ra8.board.CustomPart`, registers it in `ra8.board.BoardRegistry`, and wires
I2C, SPI, UART (`UartLineBridge` + async RX URC injection), PWM (`readPwm`),
ADC (`injectAdcMillivolts`), telemetry, fault reporting, and control knobs.

## Build & Run

```sh
zig build test -j1
zig build run -j1
```