# RTOS fixtures

`threadx_stkof.elf` is the legacy-named RTOS stack-overflow fixture (`fw_rtos` / `_tx_*` ABI) from ra8-firmware
(`examples/ek_ra8d2/hil_needs_revalidation/threadx_stkof`), built at
ra8-firmware `26bd698` and stripped of debug sections. See
[threadx_stkof/README.md](threadx_stkof/README.md) for firmware behavior and
expected SCI8 console output.

Rebuild from `ra8-firmware` with Zig 0.17.0:

```sh
zig build arm
arm-none-eabi-strip -g -o threadx_stkof.elf zig-out/arm/threadx_stkof.elf
```
