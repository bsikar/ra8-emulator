# threadx_stkof

RTOS (`fw_rtos` / legacy `_tx_*` ABI; ELF keeps its legacy `threadx_stkof`
fixture name) on CPU0 (Cortex-M85) with one thread that overflows its stack on
purpose. It is the firmware image behind the emulator's RTOS stack-limit check.

## What it does

1. `main` brings up the clocks and the SCI8 console, prints `stkof: start`
   and enters the RTOS kernel.
2. `tx_application_define` registers a stack-error callback and creates one
   thread with a 1 KiB stack.
3. The thread recurses well past that stack. The port has PSPLIM set to the
   stack start, so the first push below it raises a UsageFault with
   UFSR.STKOF.
4. The image's `UsageFault_Handler` follows the RTOS port's STKOF path
   into `_tx_thread_stack_error_handler`, which calls the callback. Any other
   UsageFault still goes to the board's fault reporter.

## Expected console

```
stkof: start
stkof: thread=overflow caught
stkof: PASS
```

If the recursion returns without a fault, the thread prints `stkof: FAIL`
instead. The image parks after its verdict either way.

## Build

`zig build arm` builds it with the rest of the cross table.
