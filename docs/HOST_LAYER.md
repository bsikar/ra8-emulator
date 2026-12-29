<!--
Copyright (c) 2026 Brighton Sikarskie
SPDX-License-Identifier: MIT
-->

# Host Layer (`src/host/` — `ra8_host`)

`ra8_host` is the sole Zig library module in `ra8-emulator` permitted to touch host OS APIs (filesystem, sockets, subprocesses, camera devices, and hardware probes).

## Architectural Boundary (ADR 0004)

As declared in [AGENTS.md](../AGENTS.md) and enforced by `tools/modules_build.zig`, `ra8_host` imports only `std` (plus OS bindings via `std.posix` / `win32.zig`). Core simulation libraries never import it; outer adapters ([RPC_AND_SERVE.md](RPC_AND_SERVE.md), `ra8_gdb`, `ra8_usbip`) and `cli_app` inject host-backed callbacks into `ra8_session` and `ra8_components`.

## Persistent Time-Travel & Rewind Store

<p align="center">
  <img src="diagrams/session_history_rewind.svg" alt="Session snapshots, host persistent pack/branch history store, and deterministic rewind architecture" width="1060">
</p>

## Subsystem Inventory

| Path | Responsibility |
| :--- | :--- |
| `app_dirs.zig` | Pure path resolution for per-user cache (ephemeral history), data (kept history), and runtime socket directories across Linux, macOS, and Windows. |
| `sock/` (`sock.zig`, `unix.zig`, `ready.zig`, `posix_connect.zig`, `windows.zig`, `afd.zig`, `path.zig`), `socket_flags.zig` | Nonblocking TCP and Unix domain sockets, cross-platform readiness polling (including Windows `ws2_32` / AFD), and socket option helpers. |
| `console.zig`, `read.zig`, `os_pipe.zig`, `pipe_pair.zig`, `process.zig`, `stops.zig`, `win32.zig`, `worker.zig` | Interactive terminal/console I/O, bounded handle readers, child process/pipe helpers, signal/stop coordination, Windows Win32 wrappers, and background execution worker helpers. |
| `disk_file.zig`, `folder.zig`, `session_files.zig`, `tape_dir.zig` | Host file-backed block/SDHI media, directory staging, session state persistence, and tape storage helpers. |
| `camera/` (`source/`, `v4l2/`, `mf/`, `av/`, `webcam/`, `pipe/`, `y4m/`, `*_decode.zig`) | Pluggable camera capture backends (Linux V4L2, Windows Media Foundation, macOS AVFoundation), opt-in webcam consent/privacy gating, pipe input, and BMP/PNG/PPM/Y4M image & video decoders. |
| `history/` (`root.zig`, `catalog.zig`, `layout.zig`, `pack_file.zig`, `branches_file.zig`, `budget.zig`, `lease.zig`, `lock.zig`, `move/`, `recover.zig`, `prune.zig`, `sweep.zig`, ...) | Persistent time-travel session storage on disk: pack files, branch manifests, disk-budget enforcement, advisory locks/leases, crash recovery, and cross-directory moves (note: `move/` native-peer relocation bridge is Linux-only; see below). |
| `targets.zig`, `target_lease.zig`, `board_profile.zig`, `profiles.zig` | Configured target inventory, reservation leases, manufacturer-sourced board/probe hardware profiles, and saved `ctl` connection profiles. |
| `probe_host/` (`auth.zig`, `wire.zig`, `lease_token.zig`, `matrix.zig`) | `RA8PH2` mutual HMAC-SHA256 challenge-response authentication, per-frame `SEQ MAC JSON\n` signed framing, signed custodian lease tokens with monotonic fencing, and OS/probe transport capability matrix. |
| `jlink/` (`commander.zig`, `emu_list.zig`, `identity.zig`, `elf_image.zig`, `memprobe.zig`, `serial/`, `uart/`) | Onboard SEGGER J-Link discovery by USB serial, identity verification, ELF flashing, and CDC-ACM UART capture across Linux, macOS, and Windows. |
| `custodian/` (`root.zig`, `client.zig`, `config.zig`, `lease_ops.zig`, `protocol.zig`, `transport.zig`) | Bench custodian client for exclusive managed-hardware reservations and lease heartbeats. |
| `metrics/` (`metrics.zig`, `linux.zig`, `macos.zig`, `windows.zig`) | Allocation-free host process health sampling (CPU, RSS). |

## Platform Constraints (`history/move/`)

Standard persistent history roots (`ra8_emulator history`, pack files, branch manifests, locks, and same-volume non-overwriting renames via `move.preserve` / `tree.directory`) are supported on Linux, macOS, and Windows.

The native-peer relocation bridge under `src/host/history/move/` (`bridge.zig`, `collector.zig`, `deadline.zig`, `dispatch.zig`, and the `linkat`/`statx` fallback in `file.zig`) is **Linux-only**: it relies on Linux `pidfd_open`, `renameat2(RENAME_NOREPLACE)`, `statx`, and `/proc/self/stat` semantics (for WSL-to-Windows cross-mount relocation where `windows.zig` acts as the `--internal-host-move` child peer). Calling those Linux-only relocation primitives directly on macOS or Windows returns `error.OperationUnsupported`, and `dispatch.directory` falls back to `tree.directoryProbed` / `renamePreserve`.
