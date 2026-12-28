# UART fixtures

`uart_irq_echo.elf` (141968 bytes, sha256 `cf9134e09186aa0ab079b8576c52b0b5084ca63fbf12f2eb61e63e752fc5ce4f`) is the
pinned golden multi-CU DWARF/decomp binary fixture originally built from
ra8-firmware `uart_irq_echo` (`39bf91816e348b10e585493d5b3500259c5487df`).
Canonical pure-Zig firmware source lives in `bsikar/ra8-firmware` at
`examples/ek_ra8d2/uart_irq_echo/`.
To rebuild a fresh fixture from current `ra8-firmware` with Zig 0.17.0:

```sh
zig build arm
cp zig-out/arm/uart_irq_echo.elf uart_irq_echo.elf
```

On the Zig core it prints `uart_irq_echo ready` on SCI8 after about 17,500
instructions, then echoes every byte it receives. Its option-setting segments (OFS, SAS, BPS, OTP) make it the session
load test image, and `ctl events --until` waits on its banner. See [uart_irq_echo/README.md](uart_irq_echo/README.md) for firmware behavior.
