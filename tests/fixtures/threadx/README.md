# ThreadX fixtures

`threadx_stkof.elf` is the ThreadX stack-overflow fixture from ra8-firmware
(`examples/ek_ra8d2/hil_needs_revalidation/threadx_stkof`), built at
ra8-firmware `26bd698` and stripped of debug sections. See
[threadx_stkof/README.md](threadx_stkof/README.md) for firmware behavior and
expected SCI8 console output.

Rebuild from ra8-firmware with Arm GNU 13.3.rel1 on `PATH`:

```sh
zig build arm
arm-none-eabi-strip -g -o threadx_stkof.elf zig-out/arm/threadx_stkof.elf
```
