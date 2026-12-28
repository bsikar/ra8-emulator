# HX6538 / Grove Vision AI V2 dual-Cortex-M55 fixtures

Source-built deterministic bare-metal Zig ELF pair for the Himax HX6538
(`hx6538` / `grove-vision-ai-v2`) machine profile in loader-established
TCM/SRAM mode (no BootROM emulation).

Addresses, IRQs, and register layouts follow the Himax HX6538 memory map,
Cortex-M55 TRM, and TrustZone Secure-only TCM/SRAM layout (`cm55m.ld` /
`cm55s.ld`).

## Artifacts and checksums

| Artifact | Core | Link Regions | Size | SHA-256 |
|---|---|---|---:|---|
| `cm55m.elf` | `CM55M` (Cortex-M55, `400 MHz`) | `ITCM_S` `0x1000_0000` (256 KiB), stack `DTCM_S` `0x3004_0000` | 22,484 B | `a9eac2998aff6ef4771264dd6a4f4ae708c70b5d42fdf43b4901d3f211a49213` |
| `cm55s.elf` | `CM55S` (Cortex-M55, `150 MHz`) | `SRAM0_S` `0x3400_0000` (256 KiB), stack `DTCM_S` `0x3004_0000` | 16,608 B | `f7c8f294151c4fb7126ed349184d386173dd4aa184c042aa9cd7350936b72df9` |

## Reproducible rebuild (`zig 0.17.0`)

From `tests/fixtures/hx6538/`:

```sh
zig build-exe cm55m.zig -target thumb-freestanding-eabihf -mcpu=cortex_m55+fp_armv8d16+mve_fp -OReleaseSmall -fno-strip -fno-stack-check -fno-unwind-tables -fno-compiler-rt -fentry=Reset_Handler -z max-page-size=4 --gc-sections --build-id=none -T cm55m.ld -femit-bin=cm55m.elf
zig build-exe cm55s.zig -target thumb-freestanding-eabihf -mcpu=cortex_m55+fp_armv8d16+mve_fp -OReleaseSmall -fno-strip -fno-stack-check -fno-unwind-tables -fno-compiler-rt -fentry=Reset_Handler -z max-page-size=4 --gc-sections --build-id=none -T cm55s.ld -femit-bin=cm55s.elf
```

## Exercised behaviors and shared state (`0x3408_0000` / NS `0x2408_0000`)

1. **Identity, DWT/FPB, MVE/LOB, and inverted IDAU**: `CM55M` records `SCB->CPUID`,
   `DWT->CTRL[31:28] = 4`, `FP_CTRL = 8`, runs Helium MVE (`VLDRW`/`VADD.I32`)
   plus hardware low-overhead loops (`DLS`/`LE`), and queries `TT` with
   `SAU_CTRL.ALLNS = 1` to prove inverted HX bit-28 polarity (`0x1000_0000` &
   `0x5400_A000` Secure; `0x0000_0000` & `0x4400_A000` Non-secure).
2. **Ethos-U55-64 & negative boundaries**:
   - Reading mapped Ethos-U55-64 MMIO (`0x5302_0000` ID `0x1006_0000` and
     `0x5302_0028` CONFIG `0x0000_1006`) succeeds without faulting.
   - Reading unmapped MMIO (`0x5303_0000`) takes a precise `BusFault`
     (`BFAR = 0x5303_0000`).
   - Executing `MRS r0, PAC_KEY_P_0` (`0xF3EF 0x8020`) takes `UsageFault.UNDEFINSTR`,
     verifying Cortex-M55 omits PACBTI.
3. **Timer0 IRQ34 + DW APB UART0 console**: programs `TIMER0` (`0x5500_A000`) for
   IRQ 34 and emits `HX6538 M55 DUAL BOOT` then `HX6538 M55 DUAL PASS` on
   `UART0` (`0x5400_3000`).
4. **Cold hold, SCU release, Mailbox IRQ7, and exclusive monitor**: verifies
   `CM55S_STATE == 0` & `CM55S_CPUWAIT == 1` at boot (`cm55s_boot_seq == 0`),
   programs `CM55S_INITSVTOR = 0x3400_0000` + `CM55S_STATE = 1` + `CM55S_CPUWAIT = 0`,
   exchanges commands over Mailbox mutex `0`, shared words `0/1`, and `MBOX_IRQn = 7`,
   updates shared `LDREX`/`STREX` counter (`excl_counter == 2`), writes
   `magic = 0x4858_4D35` and `status = 1`, and parks in `hx_done_park` while
   `CM55S` advances `cm55s_loop_ticks` in `cm55s_idle_loop`.
