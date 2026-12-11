# SDHI fixtures

`ra8_io_sdhi_demo.elf` (126472 bytes, sha256 `239eb9dc68c486f9fef34762f97c0b58db93ef9fe0d3e6b4df8dbfd8d2fd8a4f`) is the
`examples/ek_ra8d2/hw_pending/ra8_io_sdhi_demo` app from ra8-firmware
commit `5770c150468c14f7ee9a20a67d4818957f51ed65`, built standalone (`MinSizeRel`)
with Arm GNU Toolchain 15.2.Rel1 and Zig 0.17.0, then stripped of debug sections:

```sh
cmake -G Ninja -S examples/ek_ra8d2/hw_pending/ra8_io_sdhi_demo -B build \
  -DCMAKE_TOOLCHAIN_FILE=$PWD/cmake/toolchain-ra8d2.cmake \
  -DCMAKE_BUILD_TYPE=MinSizeRel
cmake --build build
arm-none-eabi-strip -g -o ra8_io_sdhi_demo.elf build/ra8_io_sdhi_demo.elf
```

On the Zig core it initializes the card over native SDHI, mounts an existing
FAT volume without wiping it (formatting FAT16 only when blank), prints
`ra8_io_sdhi_demo: entry <name> <size> bytes` on SCI8 for every non-volume-label
entry in `sd:/`, and round-trips a 512-byte payload at `sd:/LOGS/A.TXT` before
printing `ra8_io_sdhi_demo: sd:/LOGS/A.TXT 512 bytes PASS`.
