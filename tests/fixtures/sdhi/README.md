# SDHI fixtures

`ra8_io_sdhi_demo.elf` (126472 bytes, sha256 `239eb9dc68c486f9fef34762f97c0b58db93ef9fe0d3e6b4df8dbfd8d2fd8a4f`) is the
`examples/ek_ra8d2/hw_pending/ra8_io_sdhi_demo` app from ra8-firmware
commit `5770c150468c14f7ee9a20a67d4818957f51ed65`, stripped of debug sections.
To rebuild a fresh fixture from current `ra8-firmware` with Zig 0.17.0:

```sh
zig build arm -Doptimize=ReleaseSmall
arm-none-eabi-strip -g -o ra8_io_sdhi_demo.elf zig-out/arm/ra8_io_sdhi_demo.elf
```

On the Zig core it initializes the card over native SDHI, mounts an existing
FAT volume without wiping it (formatting FAT16 only when blank), prints
`ra8_io_sdhi_demo: entry <name> <size> bytes` on SCI8 for every non-volume-label
entry in `sd:/`, and round-trips a 512-byte payload at `sd:/LOGS/A.TXT` before
printing `ra8_io_sdhi_demo: sd:/LOGS/A.TXT 512 bytes PASS`.
