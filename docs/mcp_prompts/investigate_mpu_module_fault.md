# MPU / TXM Module Fault Playbook

Target module: `{{module_name}}`

1. Call `ra8_inspect_system` with `kind: "rtos_snapshot"` to inspect loaded TXM module `{{module_name}}` bounds, MPU region configuration, fault status, and active ThreadX threads.
2. Call `ra8_seek` to jump to the nearest `module_faulted` event if the timeline moved past the fault.
3. Call `ra8_inspect_core` and `ra8_backtrace_and_locals` to compare the faulting address (`MMFAR`) against the module's MPU code/data windows.
4. Summarize which region rule was violated and whether the fix belongs in module permissions, stack sizing, or pointer validation.
