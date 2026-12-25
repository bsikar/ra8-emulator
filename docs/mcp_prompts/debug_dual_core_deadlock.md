# Dual-Core Deadlock Investigation Playbook

Observation window (ms): `{{window_ms}}`

1. Call `ra8_inspect_system` with `kind: "dual_core_sync_status"` to inspect Cortex-M85 (`cpu0`) and Cortex-M33 (`cpu1`) PCs, WFE/WFI/parked states, IPC mailboxes, and shared SRAM overlap.
2. Call `ra8_backtrace_and_locals` on both `cpu0` and `cpu1` to locate lock acquisition sites or spin loops.
3. Call `ra8_speculate_probe` to test a bounded intervention (e.g., releasing a contested IPC flag or injecting a wakeup event) over `{{window_ms}}` ms in an isolated CoW shadow without mutating live state.
4. Report the deadlock cycle, lock ordering inversion, and verified fix hypothesis.
