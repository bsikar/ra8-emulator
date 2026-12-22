<!--
Copyright (c) 2026 Brighton Sikarskie
SPDX-License-Identifier: MIT
-->

# Host Layer (`src/host/` — `ra8_host`)

`ra8_host` is the sole Zig library module in `ra8-emulator` permitted to touch host OS APIs (filesystem, sockets, subprocesses, PTYs, camera devices, and hardware probes).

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
| `console.zig`, `read.zig`, `pipe_pair.zig`, `stops.zig`, `win32.zig`, `worker.zig` | Interactive terminal/console I/O, bounded handle readers, signal/stop coordination, Windows Win32 wrappers, and background execution worker helpers. |
| `disk_file.zig`, `folder.zig`, `session_files.zig`, `tape_dir.zig` | Host file-backed block/SDHI media, directory staging, session state persistence, and tape storage helpers. |
| `camera/` (`source/`, `v4l2/`, `mf/`, `av/`, `webcam/`, `pipe/`, `y4m/`, `*_decode.zig`) | Pluggable camera capture backends (Linux V4L2, Windows Media Foundation, macOS AVFoundation), opt-in webcam consent/privacy gating, pipe input, and BMP/PNG/PPM/Y4M image & video decoders. |
| `history/` (`root.zig`, `catalog.zig`, `layout.zig`, `pack_file.zig`, `branches_file.zig`, `budget.zig`, `lease.zig`, `lock.zig`, `move/`, `recover.zig`, `prune.zig`, `sweep.zig`, ...) | Persistent time-travel session storage on disk: pack files, branch manifests, disk-budget enforcement, advisory locks/leases, crash recovery, and cross-directory moves. |
| `workspace/` (`workspace.zig`, `ops.zig`, `path.zig`, `entry.zig`, `save.zig`, `observe.zig`, `search.zig`, `regex.zig`, `registry.zig`, `tree.zig`, `scaffold.zig`) | Explicitly rooted workspace filesystem operations, optimistic saves, text/regex search, and file watching. Path resolution confines access inside the root and never follows symlinks for descendants. |
| `build/` (`root.zig`, `runner.zig`, `execute.zig`, `process.zig`, `queue.zig`, `request.zig`, `diagnostic.zig`, `output.zig`, `store.zig`) | Backend Zig build execution queue, bounded output capture, cancellation, and compiler-path validation (requires an explicit absolute compiler path; never falls back to `PATH`). |
| `project/` (`root.zig`, `project.zig`, `config.zig`, `files.zig`, `sources.zig`, `receipt.zig`, `handoff.zig`, `map.zig`) | Project configuration loading, build lifecycle, SHA-256 verified build receipts, and immutable debugger handoff records. |
| `toolchain/` (`root.zig`, `policy.zig`, `plan.zig`, `provision.zig`, `archive.zig`, `digest.zig`, `manifest.zig`, `ownership.zig`, `paths.zig`, `target.zig`) | Managed Zig toolchain planning, SHA-256 verified archive extraction, ownership/integrity checks, and offline cache validation. |
| `targets.zig`, `target_lease.zig`, `board_profile.zig`, `profiles.zig` | Configured target inventory, reservation leases, manufacturer-sourced board/probe hardware profiles, and saved `ctl` connection profiles. |
| `probe_host/` (`auth.zig`, `wire.zig`, `lease_token.zig`, `matrix.zig`) | `RA8PH2` mutual HMAC-SHA256 challenge-response authentication, per-frame `SEQ MAC JSON\n` signed framing, signed custodian lease tokens with monotonic fencing, and OS/probe transport capability matrix. |
| `jlink/` (`commander.zig`, `emu_list.zig`, `identity.zig`, `elf_image.zig`, `memprobe.zig`, `serial/`, `uart/`) | Onboard SEGGER J-Link discovery by USB serial, identity verification, ELF flashing, and CDC-ACM UART capture across Linux, macOS, and Windows. |
| `custodian/` (`root.zig`, `client.zig`, `config.zig`, `lease_ops.zig`, `protocol.zig`, `transport.zig`) | Bench custodian client for exclusive managed-hardware reservations and lease heartbeats. |
| `shell/` (`root.zig`, `manager.zig`, `pty.zig`) | Opt-in host pseudoterminal (PTY) session manager for IDE terminal integration. |
| `metrics/` (`metrics.zig`, `linux.zig`, `macos.zig`, `windows.zig`) | Allocation-free host process health sampling (CPU, RSS). |
