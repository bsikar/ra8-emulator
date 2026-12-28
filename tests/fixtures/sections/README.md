# Section-table fixtures

`fault_crashlog_hil.elf` (138936 bytes, sha256 `96e6a425dbbf2287cd69c54b908f0fd9ce8d7d67aeff98a39c2d472daee14ef1`) is the
pinned golden section-table binary fixture originally built from
ra8-firmware `fault_crashlog_hil` (`39bf91816e348b10e585493d5b3500259c5487df`).
Canonical pure-Zig firmware source lives in `bsikar/ra8-firmware` at
`examples/ek_ra8d2/fault_crashlog_hil/`.
To rebuild a fresh fixture from current `ra8-firmware` with Zig 0.17.0:

```sh
zig build arm
cp zig-out/arm/fault_crashlog_hil.elf fault_crashlog_hil.elf
```

It is the image with every section kind the memory-layout view places: code,
read-only, `.data` stored in MRAM and run in SRAM, `.bss`, and a `.noinit`
section at the top of SRAM (0x220FFF00). The section table test checks it against `arm-none-eabi-objdump -h`. See [fault_crashlog_hil/README.md](fault_crashlog_hil/README.md) for firmware behavior.
