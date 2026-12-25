# HardFault Triage Playbook

Target core: `{{core}}`

1. Call `ra8_inspect_core` for `{{core}}` to capture registers, decoded fault status (`CFSR`/`HFSR`/`DFSR`/`MMFAR`/`BFAR`/`SFSR`/`SFAR`), source location, and stack headroom in one atomic epoch.
2. Read `ra8://core/{{core}}/backtrace` and call `ra8_disasm_or_decomp` around the faulting PC to identify the offending instruction and function.
3. If a bad pointer or corrupted variable caused the fault, call `ra8_reverse_watch_bisect` on the faulting address or variable to pinpoint the exact instruction and backtrace that last wrote it without disturbing the live cursor.
4. Summarize root cause, faulting address, call stack, and recommended fix.
