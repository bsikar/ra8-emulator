<!--
Copyright (c) 2026 Brighton Sikarskie
SPDX-License-Identifier: MIT
-->

# Session RPC & `serve` Architecture (`src/interfaces/rpc/`)

`ra8_rpc` exposes a running (or idle) emulator session, persistent history, workbench filesystem, backend build runner, project/artifact transfer, PTY shell, and hardware target inventory over the shared binary `ra8_rpc_wire` framing protocol. See [HOST_LAYER.md](HOST_LAYER.md) for the underlying `ra8_host` OS layer, [VIRTUAL_LAB.md](VIRTUAL_LAB.md) for `0x01AD`/`0x01AE` Virtual Lab schemas, and [ide-debugging.md](ide-debugging.md) for GDB/IDE attach workflows.

<p align="center">
  <img src="diagrams/virtual_lab_rpc.svg" alt="ra8_emulator serve transports, auth boundary, and Virtual Lab / IDE clients" width="1060">
</p>

## Transport & Multiplexing Model

`ra8_emulator serve` accepts one transport selector:

| Flag | Implementation | Behavior |
| :--- | :--- | :--- |
| `--stdio` | `src/interfaces/rpc/stdio_transport.zig` | Single binary-framed client on `stdin`/`stdout` (diagnostics go to `stderr`). |
| `--listen unix:PATH` | `src/interfaces/cli/serve/listen.zig`, `mux.zig` | Unix domain socket listener (path removed on clean exit), multiplexed up to `max_peers` (8) concurrent peers. |
| `--listen tcp:[HOST]:PORT` | `src/interfaces/cli/serve/listen.zig`, `mux.zig` | TCP listener. Empty host or `localhost` binds `127.0.0.1`; any other host must be an IP literal. |

### Auto-Detected Wire Transport (`ws_transport.zig`)

Every accepted socket in `serve --listen` starts in `.detect` mode:

- If incoming bytes begin with `GET `, `ws_transport.Connection` parses an RFC 6455 HTTP WebSocket upgrade (`ws_handshake.zig`), responds with `101 Switching Protocols`, and exchanges binary WebSocket frames (`ws_frame.zig`) with periodic server `Ping` keepalives (15 s interval, 45 s stale-pong threshold for custodian liveness).
- Otherwise, the connection switches to `.raw` mode and speaks length-framed `ra8_rpc_wire` bytes directly (the same framing used over `--stdio` and `socket_transport.zig`).

### Controller vs. Read-Only Observers (`mux.zig`, `observer_guard.zig`)

- Up to **8 concurrent peers** (`mux.max_peers`) may attach to a `--listen` daemon.
- The first non-observer client becomes the single **Controller** with full read/write access; any additional concurrent peer — or a WebSocket client connecting with `?role=observer` — is assigned `context.read_only = true` (**Observer**).
- `src/interfaces/rpc/session/observer_guard.zig` wraps every RPC route at comptime (`wrapAll`). Mutating methods invoked by an Observer are rejected server-side with `err_read_only`; read-only inspection routes (registers, memory reads, map/stack/backtrace/locals/disasm, subscriptions, workspace reads/search, target list, coverage/lab snapshots, custodian overview) remain allowed.
- Session events emitted to the Controller are fanned out to subscribed Observers via `fanout_vtable`.

### Per-User Discovery (`host_listener.zig`, `host_gdb.zig`)

Passing `--discover` (with an ELF) publishes per-user RPC and per-session loopback GDB discovery records under `$HOME/.config/ra8_emulator` on Unix (or loopback TCP on Windows) so `ctl` and IDE clients can locate active sessions without manual ports.

## RPC Module Map (`src/interfaces/rpc/`)

| Area | Key Files | Coverage |
| :--- | :--- | :--- |
| Transports & framing | `ws_transport.zig`, `ws_handshake.zig`, `ws_frame.zig`, `socket_transport.zig`, `stdio_transport.zig`, `child_transport.zig` | Auto-detected raw/WebSocket streams, RFC 6455 handshake/auth, stdio & child-process transports. |
| Session lifecycle & wiring | `served_setup.zig`, `served_*.zig`, `session_slot.zig`, `frame_pipeline.zig`, `prefetch_*.zig`, `history_*.zig` | Session ownership, async execution worker callbacks, LCD/camera/USB-IP taps, and persistent history binding/restore. |
| Core session routes (`0x0100..0x013F`, `0x01A0..0x01AE`) | `session/method.zig`, `session/server.zig`, `session/handlers.zig`, `session/observer_guard.zig`, `session/*.zig` | Load/run/pause/step/rcont/seek, registers/memory/breakpoints/watchpoints, DWARF locals/backtrace/source, branches/markers/diffs, coverage, and Virtual Lab logic/audio feeds. |
| Workbench & builds | `workspace.zig`, `workspace_watch.zig`, `build.zig`, `project.zig` | Rooted file ops & watches (`--workspace`), backend Zig builds (`--build-zig` / `--build-toolchain-cache`), and verified-receipt project builds. |
| Session artifacts | `artifacts/` (`service.zig`, `handlers.zig`, `capture.zig`, `spool.zig`, `transfer.zig`), `bundle/` | Bounded archive export/import over RPC and WebSocket (`--artifacts-root`). |
| Hardware targets & custodian | `targets.zig`, `target_progress.zig`, `custodian.zig` | Operator-configured target inventory (`--targets`), exclusive reservations, verified ELF/receipt flashing, and custodian lease heartbeats (`--custodian-url`). |
| Opt-in shell | `shell.zig`, `shell_wire.zig` | Interactive host PTY streams (`--allow-shell`). |

## Security & Non-Loopback Auth Posture

### Loopback-First Default

Bind loopback (`--listen tcp:127.0.0.1:PORT`, `--listen tcp::PORT`) or a permission-restricted Unix socket (`--listen unix:PATH`) by default. For remote hosts, prefer **SSH port forwarding** or a private mesh/TLS reverse proxy terminating onto a loopback listener.

### `--listen` + `--auth-token` Behavior

When exposing a WebSocket listener (especially on a non-loopback address such as `tcp:0.0.0.0:PORT` or a LAN IP):

1. **Always pass `--auth-token <TOKEN>`** (non-empty, up to 256 bytes).
   - `ws_handshake.verifyBearer` validates the token in constant time (`std.crypto.timing_safe.eql` over a fixed 256-byte buffer) during the WebSocket HTTP upgrade.
   - Clients supply the token either in the `Authorization: Bearer <TOKEN>` header (preferred; avoids token exposure in URLs/logs) or via the `?token=<TOKEN>` query parameter.
   - Missing or invalid tokens receive `HTTP/1.1 401 Unauthorized` and the connection is immediately closed.
2. **Browser `Origin` check**: `ws_handshake.isOriginAllowed` rejects browser upgrades whose `Origin` is not `http(s)://localhost[:port]`, `http(s)://127.0.0.1[:port]`, absent, or `"null"`.
3. **Critical non-loopback caveat (raw TCP & cleartext)**:
   - Because `ws_transport.Connection.detectAndReceive` switches any connection not starting with `GET ` into `.raw` binary mode, **`--auth-token` is enforced on WebSocket upgrades only** — raw binary TCP connections do not present an HTTP handshake and bypass bearer verification.
   - `serve --listen` speaks plaintext TCP/WS (no built-in TLS).
   - Therefore, **never expose a `--listen tcp:0.0.0.0:...` port directly on an untrusted network**. Pair `--auth-token` with TLS termination + firewall/reverse-proxy filtering (allowing only WebSocket upgrade paths or trusted peers), or bind loopback and tunnel over SSH/WireGuard/Tailscale.

### Non-Loopback & Opt-In Capability Gates

| Gate Flag | Default Posture | Effect |
| :--- | :--- | :--- |
| `--allow-state-files` | **Off** on non-loopback TCP (`!listen.isLoopback(addr)`); on for loopback/Unix/stdio | Blocks `snapshot`/`restore` state-file I/O and `--artifacts-root` bundle spooling on non-loopback TCP listeners unless explicitly opted in. |
| `--allow-shell` | **Off** | Required to enable host PTY shell RPC methods (`shell.open/write/resize/close`). |
| `--allow-webcam` | **Off** | Required to open a live host webcam capture device. |
| `--workspace DIR` | **Off** | Enables rooted workspace RPC; descendants never follow symlinks. |
| `--build-zig ABS` / `--build-toolchain-cache ABS` | **Off** | Requires an explicit absolute compiler path or verified managed toolchain cache; never resolves `zig` from `PATH`. |
| `probe-agent` (`--secret-file`, `--lease-key-file`) | **Required** for remote probe agents | Mutual `RA8PH2` HMAC-SHA256 handshake + per-frame authenticated `SEQ MAC JSON\n` stream + optional signed custodian lease fencing. |
