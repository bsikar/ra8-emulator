//! ra8_rpc: the remote adapter onto the Session (ADR 0004 sections 2 and
//! 3, knowledge base article RA8EMU-A-2). The session wire, the server and
//! its handlers, the served setup for one opened image, and the transports
//! (stdio, sockets, a child process). A local application calls the Session
//! in-process; this is for a session in another process or on another host.
//!
//! It imports the session, the components (whose endpoint, request and
//! fault types the wire carries), the host, and the `fw_rpc` wire library
//! as `ra8_rpc_wire`.
pub const artifacts = @import("artifacts/root.zig");
pub const audit = @import("audit.zig");
pub const auth = @import("auth.zig");
pub const auth_jwks = @import("auth_jwks.zig");
pub const auth_policy = @import("auth_policy.zig");
pub const backtrace_wire = @import("backtrace_wire.zig");
pub const budget_allocator = @import("budget_allocator.zig");
pub const build = @import("build.zig");
pub const build_wire = @import("build_wire.zig");
pub const bundle_import = @import("bundle/import.zig");
pub const card_apps = @import("card_apps.zig");
pub const catalog = @import("catalog.zig");
pub const child_transport = @import("child_transport.zig");
pub const custodian = @import("custodian.zig");
pub const custodian_wire = @import("custodian_wire.zig");
pub const frame_pipeline = @import("frame_pipeline.zig");
pub const history_bind = @import("history_bind.zig");
pub const history_bridge = @import("history_bridge.zig");
pub const history_live = @import("history_live.zig");
pub const history_maint = @import("history_maint.zig");
const history_pending = @import("history_pending.zig");
pub const history_ram = @import("history_ram.zig");
pub const history_restore = @import("history_restore.zig");
pub const history_segments = @import("history_segments.zig");
pub const history_validity = @import("history_validity.zig");
pub const host_listener = @import("host_listener.zig");
pub const lease = @import("lease.zig");
pub const locals_wire = @import("locals_wire.zig");
pub const object_read = @import("object_read.zig");
pub const object_reuse = @import("object_reuse.zig");
pub const pack_store = @import("pack_store.zig");
pub const prefetch_hook = @import("prefetch_hook.zig");
pub const prefetch_pool = @import("prefetch_pool.zig");
pub const project = @import("project.zig");
pub const project_wire = @import("project_wire.zig");
pub const regression_replay = @import("regression_replay.zig");
pub const served_camera = @import("served_camera.zig");
pub const served_card = @import("served_card.zig");
pub const served_history = @import("served_history.zig");
pub const served_initial = @import("served_initial.zig");
pub const served_media = @import("served_media.zig");
pub const served_prefetch = @import("served_prefetch.zig");
const served_rewind = @import("served_rewind.zig");
pub const served_setup = @import("served_setup.zig");
pub const served_worker = @import("served_worker.zig");
pub const session = @import("session/session.zig");
pub const session_slot = @import("session_slot.zig");
pub const shadow_cow = @import("shadow_cow.zig");
pub const shadow_pool = @import("shadow_pool.zig");
pub const shell = @import("shell.zig");
pub const shell_wire = @import("shell_wire.zig");
pub const socket_transport = @import("socket_transport.zig");
pub const stdio_transport = @import("stdio_transport.zig");
pub const target_progress = @import("target_progress.zig");
pub const targets = @import("targets.zig");
pub const targets_wire = @import("targets_wire.zig");
pub const workspace = @import("workspace.zig");
pub const workspace_watch = @import("workspace_watch.zig");
pub const workspace_wire = @import("workspace_wire.zig");
pub const ws_frame = @import("ws_frame.zig");
pub const ws_handshake = @import("ws_handshake.zig");
pub const ws_policy = @import("ws_policy.zig");
pub const ws_tickets = @import("ws_tickets.zig");
pub const ws_transport = @import("ws_transport.zig");

/// Underlying `fw_rpc` leaf module for downstream comptime diamond guards.
pub const wire = @import("ra8_rpc_wire");

test {
    _ = audit;
    _ = auth;
    _ = auth_jwks;
    _ = auth_policy;
    _ = backtrace_wire;
    _ = budget_allocator;
    _ = build;
    _ = card_apps;
    _ = catalog;
    _ = custodian_wire;
    _ = history_bind;
    _ = history_pending;
    _ = history_ram;
    _ = lease;
    _ = locals_wire;
    _ = object_reuse;
    _ = pack_store;
    _ = served_camera;
    _ = served_initial;
    _ = served_prefetch;
    _ = served_rewind;
    _ = served_setup;
    _ = served_worker;
    _ = session;
    _ = shadow_pool;
    _ = socket_transport;
    _ = stdio_transport;
    _ = target_progress;
    _ = targets;
    _ = targets_wire;
    _ = workspace;
    _ = workspace_watch;
    _ = workspace_wire;
    _ = ws_frame;
    _ = ws_handshake;
    _ = ws_policy;
    _ = ws_tickets;
    _ = ws_transport;
}
