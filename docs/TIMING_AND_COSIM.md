# Cortex-M85 Cycle-Accurate Timing Mode & Dual-ISA RISC-V Co-Simulation

This document covers the optional Cortex-M85 timing engine (`src/chip/core/timing/`), the standalone ESP32-C6 RISC-V RV32IMC co-processor core and dual-ISA co-simulation scheduler (`src/chip/core/riscv/`), and the multi-architecture GDB Remote Serial Protocol helper (`src/interfaces/gdb/rsp/multi_arch.zig`).

<p align="center">
  <img src="diagrams/cpu_execution_memory.svg" alt="CPU execution pipeline, TrustZone SAU/IDAU and PMSAv8 MPU gating, MemoryMap, and peripheral fabric" width="1060">
</p>

---

## 1. Cortex-M85 Optional Cycle-Accurate Timing Mode

By default the emulator runs in **ideal mode** (`CycleEngine.initIdeal()`, 1 cycle per retired instruction, zero wait states) so fast functional and CI runs pay no timing overhead. Opting into cycle-accurate mode via `CycleEngine.initAccurate(profile, icache, dcache)` enables three composable layers:

```text
Instruction Retire (InstrInfo)
  ├─► L1CacheModel.fetch(pc) ──────────► WaitStateModel (I-Cache miss line fill)
  ├─► L1CacheModel.data(addr, wr, len) ► WaitStateModel (D-Cache miss + dirty writeback)
  └─► PipelineModel.retire(...) ───────► Dual-issue pairing, load-use, BHT, exec latency
                                         └─► DWT CYCCNT wrapping accumulator
```

### 1.1 Memory Region Wait-State Model (`src/chip/core/timing/wait_state.zig`)

`wait_state.classify(addr)` folds Secure and Non-Secure IDAU aliases (`+0x1000_0000`) onto their underlying physical memory regions from `src/chip/core/memmap.zig`, `src/chip/core/part/map.zig`, and `src/chip/periph/dotf/region.zig`:

| Region | Address Range (Secure / NS Alias) | Cacheable | `ra8d2_1ghz` First-Beat WS | `ra8d2_1ghz` Burst Beat (8 B) | `ra8d2_480mhz` First-Beat WS | `ra8d2_480mhz` Burst Beat (8 B) |
|---|---|---:|---:|---:|---:|---:|
| **ITCM** | `0x0000_0000..0x0001_FFFF` | No (TCM) | 0 | 0 | 0 | 0 |
| **DTCM** | `0x2000_0000..0x2001_FFFF` | No (TCM) | 0 | 0 | 0 | 0 |
| **SRAM** | `0x2200_0000..0x2219_FFFF` / `0x3200_0000..` | Yes | 1 | 1 | 1 | 1 |
| **MRAM** | `0x0200_0000..0x020F_FFFF` / `0x1200_0000..` | Yes | 5 | 2 | 3 | 1 |
| **SDRAM** | `0x6800_0000..0x6BFF_FFFF` / `0x7800_0000..` | Yes | 10 | 2 | 6 | 1 |
| **OSPI XIP** | `0x8000_0000..0xBFFF_FFFF` | Yes | 18 | 3 | 10 | 2 |
| **Peripheral** | `0x4000_0000..0x5FFF_FFFF` | No (Device) | 4 | 4 | 3 | 3 |
| **PPB** | `0xE000_0000..0xE00F_FFFF` | No (Device) | 1 | 1 | 1 | 1 |

A 32-byte L1 cache line fill traverses 4 beats on a 64-bit AXI bus (`first_ws + 3 * burst_beat`), yielding e.g. 11 stall cycles for MRAM and 27 stall cycles for OSPI XIP at 1 GHz. Per-region access counts and stall totals are exposed via `WaitStateModel.regionStats(region)`.

### 1.2 L1 I-Cache & D-Cache Tag Model (`src/chip/core/timing/cache_model.zig`)

Cache geometry matches `src/chip/core/part/map.zig` (16 KiB per CPU0 L1 bank) and `src/chip/periph/cache/geometry.zig` (32-byte lines):

- **L1 I-Cache**: 16 KiB, 2-way set-associative, 256 sets, 32-byte lines.
- **L1 D-Cache**: 16 KiB, 4-way set-associative, 128 sets, 32-byte lines, write-back / write-allocate.
- **Replacement**: Deterministic per-set round-robin (zero heap allocation, fully reproducible).
- **Maintenance hooks**: `syncCcr(ccr)`, `invalidateAllI()`, `invalidateAllD()`, `invalidateDByAddr(addr)`, `cleanDByAddr(addr, ws)`, and `cleanInvalidateDByAddr(addr, ws)` mirror the SCB cache maintenance registers watched by `src/chip/periph/cache/cache.zig`.
- **Bypass**: ITCM, DTCM, Peripheral, and PPB accesses bypass L1 tags automatically; disabling `CCR.IC` or `CCR.DC` forces cacheable regions through direct wait-state transactions.

### 1.3 Dual-Issue Pipeline Approximation (`src/chip/core/timing/pipeline.zig`)

`PipelineModel` approximates Cortex-M85 in-order superscalar execution:

- **Dual-issue pairing**: Independent `ALU+ALU`, `ALU+Load/Store`, and `Load/Store+ALU` pairs with zero fetch/data/hazard stalls retire the second instruction in 0 additional cycles (enabling sub-1.0 CPI in ITCM loops).
- **Load-use hazard**: Immediate consumer of a load destination register incurs a 1-cycle stall.
- **Execution latencies**: `MUL` / `MVE` (+1 extra cycle), `FP` / `System` (+2), `Barrier` (+3), `DIV` (+5).
- **Branch prediction**: 64-entry 2-bit saturating Branch History Table (`BranchPredictor`); mispredicted branches incur a 3-cycle pipeline flush stall.

### 1.4 DWT `CYCCNT` Calibration Harness & Microbenchmark Table (`src/chip/core/timing/calibration.zig`)

`calibration.runSuite(profile)` executes six deterministic microbenchmarks in both ideal and cycle-accurate modes and formats a Markdown comparison table into a caller buffer (zero host I/O in `src/chip/`; see [HOST_LAYER.md](HOST_LAYER.md)).

Measured output from `calibration.runSuite(Profile.ra8d2_1ghz)`:

| Benchmark | Region | Instrs | Ideal CYCCNT | Accurate CYCCNT | CPI | Dual-Issue | I$ Hit | D$ Hit | EK-RA8D2 Silicon |
|---|---|---:|---:|---:|---:|---:|---:|---:|---|
| `itcm_alu_dual_issue` | ITCM | 320 | 320 | 198 | 0.618 | 40.0% | 0.0% | 0.0% | PENDING (physical hardware) |
| `dtcm_mac_loop` | ITCM+DTCM | 320 | 320 | 454 | 1.418 | 0.0% | 0.0% | 0.0% | PENDING (physical hardware) |
| `sram_stream_cached` | SRAM (L1 ON) | 512 | 512 | 522 | 1.019 | 25.0% | 99.8% | 87.5% | PENDING (physical hardware) |
| `sram_stream_uncached` | SRAM (L1 OFF) | 512 | 512 | 1286 | 2.511 | 0.0% | 0.0% | 0.0% | PENDING (physical hardware) |
| `mram_branch_loop` | MRAM (L1 ON) | 256 | 256 | 273 | 1.066 | 0.0% | 99.6% | 0.0% | PENDING (physical hardware) |
| `ospi_xip_cold_walk` | OSPI-XIP (Cold) | 128 | 128 | 1792 | 14.000 | 50.0% | 50.0% | 0.0% | PENDING (physical hardware) |

Measured output from `calibration.runSuite(Profile.ra8d2_480mhz)`:

| Benchmark | Region | Instrs | Ideal CYCCNT | Accurate CYCCNT | CPI | Dual-Issue | I$ Hit | D$ Hit | EK-RA8D2 Silicon |
|---|---|---:|---:|---:|---:|---:|---:|---:|---|
| `itcm_alu_dual_issue` | ITCM | 320 | 320 | 198 | 0.618 | 40.0% | 0.0% | 0.0% | PENDING (physical hardware) |
| `dtcm_mac_loop` | ITCM+DTCM | 320 | 320 | 454 | 1.418 | 0.0% | 0.0% | 0.0% | PENDING (physical hardware) |
| `sram_stream_cached` | SRAM (L1 ON) | 512 | 512 | 522 | 1.019 | 25.0% | 99.8% | 87.5% | PENDING (physical hardware) |
| `sram_stream_uncached` | SRAM (L1 OFF) | 512 | 512 | 1286 | 2.511 | 0.0% | 0.0% | 0.0% | PENDING (physical hardware) |
| `mram_branch_loop` | MRAM (L1 ON) | 256 | 256 | 268 | 1.046 | 0.0% | 99.6% | 0.0% | PENDING (physical hardware) |
| `ospi_xip_cold_walk` | OSPI-XIP (Cold) | 128 | 128 | 1088 | 8.500 | 50.0% | 50.0% | 0.0% | PENDING (physical hardware) |

> **Hardware Calibration Status (2026-12-19, `star` EK-RA8D2 `001086567198`):**
> Live Cortex-M85 `DWT->CYCCNT` reference measurements were captured on physical EK-RA8D2 silicon (`R7KA8D2KF_CPU0`, `cpu_hz=1000000000`, `pclka_hz=125000000`, `CCR=0x70211` [`IC=1, DC=1, BP=1`], `ITCMCR=0`, `DTCMCR=0`, back-to-back DWT read overhead = `4` cycles).
>
> Calibrated 1 GHz model (`wait_state.Profile.ra8d2_1ghz_silicon` + `calibration.runCalibratedSuite()`):
>
> | Benchmark | Instrs | Model CYCCNT | Live Silicon Net (Raw) | Rel. Error | Notes |
> |---|---:|---:|---:|---:|---|
> | `sram_stream_cached` | 640 | 272 | 265 (269) | 2.6% | Warm L1 dual-issue + branch fold |
> | `sram_stream_uncached` | 640 | 4096 | 4103 (4107) | 0.2% | `CCR.DC=0` uncached AXI round-trips (~15.5× slower) |
> | `mram_branch_loop` | 320 | 195 | 193 (197) | 1.0% | Warm L1 3-dep ALU + folded `subs+bne` |
> | `mram_icache_cold16` | 16 lines | 544 | 540 (544) | 0.7% | 33.8 cyc/line cold 32 B MRAM I$ fill |
> | `sram_dcache_cold16` | 16 lines | 304 | 314 (318) | 3.2% | 19.6 cyc/line cold 32 B SRAM D$ fill |
> | `mram_dcache_cold16` | 16 lines | 368 | 357 (361) | 3.1% | 22.3 cyc/line cold 32 B MRAM D$ fill |
> | `itcm_alu_dual_issue` | — | 198 | PENDING | — | Stock OFS boot reports `ITCMCR=0` |
> | `dtcm_mac_loop` | — | 454 | PENDING | — | Stock OFS boot reports `DTCMCR=0` |
> | `ospi_xip_cold_walk` | — | 1792 | PENDING | — | OSPI XIP uninitialized at reset |
>
> Every live measured EK-RA8D2 benchmark meets the `<= 10%` error target (worst case `3.2%`). Raw UART capture header: `DWT_CAL_BEGIN|cpu_hz=1000000000|pclka_hz=125000000|ccr=459281|itcmcr=0|dtcmcr=0` ... `DWT_CAL_END PASS`.

---

<p align="center">
  <img src="diagrams/cosim_timing_peripherals.svg" alt="Dual-core cycle-budgeted scheduling, cycle-accurate timing engine, ESP32-C6 co-simulation, and virtual peripheral bridges" width="1060">
</p>

## 2. Standalone RISC-V RV32IMC Core & ESP32-C6 Co-Simulation

### 2.1 RV32IMC CPU Architecture (`src/chip/core/riscv/`)

| Module | Responsibility |
|---|---|
| `bus.zig` | Vtable `Bus` (`read8/16/32`, `write8/16/32`) with alignment/bounds errors + `SliceRam` helper. |
| `csr.zig` | Machine-mode CSRs (`mstatus`, `misa=0x40001104`, `mie`, `mtvec`, `mscratch`, `mepc`, `mcause`, `mtval`, `mip`, 64-bit `mcycle`/`minstret`, IDs), direct & vectored trap entry, `MRET`. |
| `decode_c.zig` | Full RV32C 16-bit compressed expander (Q0/Q1/Q2) to canonical 32-bit RV32I encodings; rejects illegal/reserved encodings so the CPU traps accurately. |
| `exec_m.zig` | Full RV32M integer multiply/divide (`MUL`, `MULH`, `MULHSU`, `MULHU`, `DIV`, `DIVU`, `REM`, `REMU`) including division-by-zero and `INT32_MIN / -1` corner cases. |
| `cpu.zig` | Complete RV32IMC fetch/decode/execute loop supporting mixed 16-bit and unaligned 32-bit instruction fetches, Zicsr, `FENCE`, `ECALL`, `EBREAK`, `MRET`, `WFI`, and `MEI > MSI > MTI` interrupt priority. |
| `arch_test.zig` | Built-in `riscv-arch-test`-style signature-region conformance suite covering RV32I, RV32M, RV32C, Zicsr, traps, and interrupts. |

### 2.2 Minimal ESP32-C6 Peripheral & SPI/SDIO Device Transport (`src/chip/core/riscv/esp32c6.zig`)

`Esp32C6` implements `bus.Bus` with zero heap allocation, routing SRAM and four compact MMIO blocks:

| Block | Base Address | Purpose |
|---|---|---|
| **SRAM** | `0x4080_0000` | Caller-backed RV32IMC instruction and data RAM. |
| **UART0** | `0x6000_0000` | 256-byte diagnostic TX ring buffer (`+0x00` TX, `+0x04` count). |
| **SPI/SDIO Device Transport** | `0x6000_3000` | Bidirectional host↔C6 packet queues (`512 B` RX/TX FIFOs), `TX_COMMIT` host doorbell IRQ, `RX_IRQ` → RV32IMC `MEIP`, and SDIO CMD53 `(func, reg_addr)` metadata. |
| **SYSTIMER** | `0x6000_A000` | 64-bit cycle counter + compare alarm driving RV32IMC `MTIP`. |
| **INTC** | `0x600C_2000` | Interrupt enable/status and software trigger routing to `MEIP`/`MTIP`/`MSIP`. |

On the host (RA8 controller) side, callers interact through `hostSendSpiFrame`, `hostSpiTransfer`, `hostSdioCmd53Write`, `hostSdioCmd53Read`, `hostReadFrame`, and `hostIrqAsserted`.

### 2.3 Synchronized Dual-ISA Co-Simulation Scheduler (`src/chip/core/riscv/cosim.zig`)

```text
RA8 Armv8.1-M Run Loop (1000 MHz / 480 MHz)
   │  chunk boundary: Tick.run(guest, ra8_cycles)  OR  CoSim.stepRound(host, budget)
   ▼
CoSim Bresenham Accumulator (u128 exact rational scaling: ra8_hz : rv32_hz)
   │  computes exact deterministic RV32IMC step budget (zero drift)
   ▼
ESP32-C6 Tick + RV32IMC Cpu.step() loop
   │  updates SYSTIMER (MTIP), Transport RX IRQ (MEIP), executes RV32IMC steps
   ▼
Edge-triggered C6 TX_COMMIT doorbell ──► Host IRQ callback to RA8 controller
```

`CoSim.asTick()` directly adapts the co-simulator to `src/chip/core/tick.zig`'s `Tick` vtable (including `dueFn` projecting the C6 `SYSTIMER` deadline back into RA8 clock cycles). Integer Bresenham scaling (`accum += ra8_cycles * rv32_hz; steps = accum / ra8_hz; accum %= ra8_hz`) guarantees exact long-term clock ratio fidelity (e.g., 25,000 RA8 cycles at 1 GHz yield exactly 4,000 ESP32-C6 cycles at 160 MHz with 0 remainder).

---

## 3. Multi-Architecture GDB RSP Debugging

`src/interfaces/gdb/rsp/multi_arch.zig` attaches as an optional field (`Dispatch.multi_arch`) in `src/interfaces/gdb/rsp/dispatch.zig` without altering existing Arm-only behavior when unset.

### Thread & Architecture Mapping

| GDB Thread ID | Core | Target Architecture (`target.xml`) | Register Set (`g`/`G`/`p`/`P`) |
|---:|---|---|---|
| `1` | CPU0 Cortex-M85 | `armv8.1-m.main` (`org.gnu.gdb.arm.m-profile`) | 17 × 32-bit (`r0..r12, sp, lr, pc, xpsr`) |
| `2` *(optional)* | CPU1 Cortex-M33 | `armv8-m.main` (`org.gnu.gdb.arm.m-profile`) | 17 × 32-bit (`r0..r12, sp, lr, pc, xpsr`) |
| `3` | CO0 ESP32-C6 | `riscv:rv32` (`org.gnu.gdb.riscv.cpu`) | 33 × 32-bit (`zero..t6, pc`) |

### Supported Multi-Arch RSP Packets

- **Thread discovery & selection**: `qfThreadInfo` (`m1,3` or `m1,2,3`), `qsThreadInfo` (`l`), `qThreadExtraInfo,<id>`, `qC`, `Hg<id>`, `Hc<id>`, `T<id>`.
- **Dynamic target description**: `qXfer:features:read:target.xml:<off>,<len>` returns the Arm M-profile XML when thread 1/2 is selected and the `riscv:rv32` XML when thread 3 is selected.
- **RV32IMC inspection & control**: `g`/`G`, `p`/`P` (preserving `x0 == 0`), `m`/`M`/`X` against `riscv.bus.Bus`, `Z0`/`Z1`/`z0`/`z1` breakpoints (16 slots), `?`, `s`, `c`, and `vCont;s:<tid>` / `vCont;c:<tid>`.

---

## 4. Verification Commands

Run formatting, repository gates, memory-writer guard, and targeted unit tests for all timing, RV32IMC, co-simulation, and multi-arch GDB modules:

```sh
zig fmt --check src/chip/core.zig src/chip/core/timing src/chip/core/riscv src/interfaces/gdb/rsp
zig run tools/gate.zig -- src tests tools
zig run tools/memory_writer_guard.zig -- src
zig test --dep ra8_snapshot -Mroot=src/chip/root.zig -Mra8_snapshot=src/snapshot/root.zig --test-filter 'timing'
zig test --dep ra8_snapshot -Mroot=src/chip/root.zig -Mra8_snapshot=src/snapshot/root.zig --test-filter 'riscv'
```
