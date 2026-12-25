# Canonical RPC Superpower Routes (`0x01D0..0x01DF` & `0x012F`)

The `ra8_rpc` session server exposes 16 high-level superpower routes (`0x01D0..0x01DF`) plus canonical `disasm` (`0x012F`) for single-RTT inspection, speculative CoW execution, and `.ra8bundle` failure analysis. Legacy `disassemble` (`0x01A0`) remains on the binary wire for backwards compatibility and is excluded from MCP projection.

## Route Catalog

| Opcode | Name | Capability | Live Lease | Shadow OK | Audit | Observer RO | Purpose |
| :--- | :--- | :--- | :---: | :---: | :--- | :---: | :--- |
| `0x012F` | `disasm` | `emu_read_core` | No | Yes | `none` | Allowed | Bounded annotated disassembly at address or PC |
| `0x01D0` | `read_registers_batch` | `emu_read_core` | No | Yes | `none` | Allowed | Atomic read of GPRs, FPU/MVE, banked NS, and SCB fault regs |
| `0x01D1` | `list_points` | `emu_read_core` | No | Yes | `none` | Allowed | Active breakpoints, deferred named points, and watchpoints (`PointsView`) |
| `0x01D2` | `display_snapshot` | `emu_read_media` | No | Yes | `none` | Allowed | Current virtual display framebuffer as PNG (`ra8_render.png`) or RGBA8888 |
| `0x01D3` | `decomp_function` | `emu_read_core` | No | Yes | `none` | Allowed | CFG reconstruction and pseudocode-lite (`CfgCache.getEmit`) |
| `0x01D4` | `rtos_snapshot` | `emu_read_analysis` | No | Yes | `none` | Allowed | ThreadX thread list and loaded TXM modules |
| `0x01D5` | `fault_report` | `emu_read_core` | No | Yes | `none` | Allowed | Structured SCB, MPU, SAU, ECC, WDT/IWDT, POEG, bus, and stacked frame |
| `0x01D6` | `symbols_query` | `emu_read_core` | No | Yes | `none` | Allowed | ELF symbol lookup by substring or covering address (`SymbolsView`) |
| `0x01D7` | `memory_search` | `emu_read_core` | No | Yes | `none` | Allowed | Bounded server-side byte search (4 MiB scan cap, 256 hit cap) |
| `0x01D8` | `uart_tail` | `emu_read_media` | No | Yes | `none` | Allowed | Cursor-based read over 64 KiB `ConsoleRing` (UART/SCI & ITM) |
| `0x01D9` | `regression_compare` | `emu_read_analysis` | No | Yes | `meta` | Allowed | `history_elf_compare` plus isolated RAM dual-run comparison |
| `0x01DA` | `speculate_probe` | `emu_speculative_fork` | No | Yes | `full` | Blocked | Atomic CoW `ShadowPool` sandbox with packed `InterventionView` |
| `0x01DB` | `reverse_watch_bisect` | `emu_read_analysis` | No | Yes | `meta` | Allowed | Read-only reverse mutation search across recorded frames |
| `0x01DC` | `dual_core_sync_status` | `emu_read_analysis` | No | Yes | `none` | Allowed | Lockstep M85 + M33 PCs, wait/held state, retired counts, IPC, SRAM pages |
| `0x01DD` | `session_timeline_summary` | `emu_read_analysis` | No | Yes | `none` | Allowed | Compact `<500`-token situational summary of branches, time, and frames |
| `0x01DE` | `open_failure_capsule` | `emu_lifecycle` | Yes | Yes | `full` | Blocked | Mount `.ra8bundle` snapshot primed at crash cycle with rewind armed |
| `0x01DF` | `verify_scenario` | `emu_speculative_fork` | No | Yes | `full` | Blocked | Declarative scenario and fault schedule check in isolated CoW shadow |

## Isolation, Bounds, and Observer Semantics

- **Zero live mutation on speculative routes (`0x01DA`, `0x01DF`):** Both fork a quota-bounded CoW `Shadow` from `ShadowPool`, execute with a mandatory finite instruction budget (`1..10_000_000`), and destroy the shadow via `defer`. The parent timeline `state_digest` remains byte-identical.
- **Observer read-only guard (`observer_guard.zig`):** Connections with `context.read_only = true` may invoke all 13 read-only superpower routes (`0x01D0..0x01D9`, `0x01DB..0x01DD`) and `0x012F`, while mutating/forking routes (`0x01DA`, `0x01DE`, `0x01DF`) return `err_read_only`.
- **Bounded memory and token caps:** `memory_search` clamps scans to `4 MiB` and `256` hits (`truncated = 1`); `symbols_query` caps replies at `256` entries; `uart_tail` uses a fixed 64 KiB monotonic-sequence ring reporting exact `dropped` counts across wraparound; `open_failure_capsule` streams `.ra8bundle` entries with a `16 MiB` snapshot cap before committing; `session_timeline_summary` emits a compact single-line summary strictly under 500 tokens.
- **Catalog parity:** `ext_catalog.zig` mirrors the `Cap`, `AuditLevel`, `RoutePolicy`, and `RouteSpec` definitions of `RA8EMU-1504` so RPC dispatch and MCP projection share one source of truth.
