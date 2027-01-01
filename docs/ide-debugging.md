# Debugging the emulator from your IDE

<p align="center">
  <img src="diagrams/debug_ide_transports.svg" alt="GDB RSP, DAP, RA8PH2 hardware probe, and WASM32 freestanding C-ABI transports" width="1060">
</p>

Start `ra8_emulator serve` with `--discover` enabled to publish a per-user RPC address and loopback GDB port (see [RPC_AND_SERVE.md](RPC_AND_SERVE.md) for `--listen`, `--auth-token`, and transport details). `ctl` reads that discovery file; remote RPC clients connect separately without owning the emulator process.

```sh
ra8_emulator serve --discover --listen tcp:127.0.0.1:4567 firmware.elf
```

```sh
# what is running
ra8_emulator ctl sessions
ra8_emulator ctl sessions --json

# a ready gdb target for a session (matches port or ELF name/suffix)
ra8_emulator ctl gdb-address
ra8_emulator ctl gdb-address rtos_blink
```

With no discoverable daemon running, both commands ask you to start
`ra8_emulator serve --discover` and exit 1.

## VS Code (cortex-debug)

`.vscode/launch.json` in this repository has two ready configurations.
The `Attach to hosted session (cortex-debug)` one uses the
`external` server type: copy the `target extended-remote 127.0.0.1:PORT`
line `ctl gdb-address` prints into its `overrideLaunchCommands` (and `gdbTarget`), and enter the session's ELF path when prompted.
The `Attach to hosted session (extended-remote)` one launches a plain
cppdbg-style gdb and is the fallback if the extension is not installed.

## gdb on the command line

```sh
gdb <the session's ELF>
(gdb) target extended-remote 127.0.0.1:PORT   # as ctl gdb-address prints
(gdb) monitor reset halt   # reboot the session from its ELF, stay paused
(gdb) monitor reload       # reload the ELF in place
(gdb) b main
(gdb) c
```

The port serves one client at a time; a second client waits or is
dropped, and run control (continue, step, interrupts) belongs to the
client that holds it. The daemon pumps GDB and RPC connections together, so RPC clients
(such as `ctl` or WebSocket RPC consumers; the built-in `--web` workbench runs as its own HTTP server)
can remain connected while GDB controls the shared session.

## CLion and Zed

CLion's "Remote Debug (GDB)" run configuration takes the same
`target extended-remote` line. Zed's debugger accepts it as a
`tcpConnection`-style gdb attach. Nothing here is exclusive to VS Code;
the discovery file and `ctl` are the whole interface.
