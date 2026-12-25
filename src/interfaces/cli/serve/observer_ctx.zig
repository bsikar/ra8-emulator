//! Observer context cloning and live session pointer synchronization (`serve/mux.zig`).
const std = @import("std");

const caps = @import("ra8_rpc").session.capabilities;
const served = @import("ra8_rpc").session.server;

pub fn clone(ctrl: *const served.Context) served.Context {
    var out = ctrl.*;
    out.read_only = true;
    out.pending = null;
    out.session_change_pending = false;
    out.artifact_transfer = .{};
    out.workspace_watches = .{};
    out.chunks = .{};
    out.target_flash = .{};
    out.metrics_state = .{};
    out.quota_tracker = .{};
    out.topics = .{ 0, 0 };
    out.uart_feed = null;
    out.lcd_feed = null;
    out.lcd_rate = .{ 0, 0 };
    out.lcd_pending = .{ null, null };
    out.lcd_last_ns = .{ 0, 0 };
    out.lcd_holds = 0;
    out.session_feed = null;
    out.trace_feed = null;
    out.advance_ticket = null;
    out.advance_from_ns = 0;
    out.advance_target_ns = 0;
    out.transport_epoch = 0;
    out.transport_last_emit_ns = 0;
    return out;
}

pub fn sync(obs: *served.Context, ctrl: *const served.Context) void {
    if (obs.session != ctrl.session) {
        obs.topics = .{ 0, 0 };
        obs.pending = null;
        obs.uart_feed = null;
        obs.lcd_feed = null;
        obs.lcd_pending = .{ null, null };
        obs.lcd_holds = 0;
        obs.session_feed = null;
        obs.trace_feed = null;
    }
    inline for (.{
        "session",   "lifecycle",              "targets",             "artifacts",    "project",
        "workspace", "project_base_workspace", "project_base_runner", "build_runner", "workspace_registry",
        "custodian", "shell_manager",          "state",               "listing",      "board_profile",
        "camera",    "mapping",                "peripherals",         "folding",      "profile_toggle",
        "clock",     "modules",                "trace_on",            "thread_names", "host_clock",
        "transport", "wall",                   "worker",              "nav",          "coverage",
        "lab",
    }) |field| {
        @field(obs, field) = @field(ctrl, field);
    }
    obs.read_only = true;
}

pub fn applyControllerPrincipal(active: *served.Context, p: ?caps.Principal) void {
    active.principal = p orelse .{};
    active.quota_tracker = .{};
}

pub fn cloneWithPrincipal(ctrl: *const served.Context, p: ?caps.Principal) served.Context {
    var out = clone(ctrl);
    if (p) |principal| out.principal = principal;
    return out;
}

test "clone isolates per-connection owned buffers and sync tracks session replacement" {
    var ctrl: served.Context = .{ .scratch = &.{}, .gpa = std.testing.allocator };
    try ctrl.chunks.begin(std.testing.allocator, 16, 0);
    try ctrl.chunks.chunk(0, "0123456789abcdef");
    defer ctrl.chunks.drop();

    var obs = clone(&ctrl);
    try std.testing.expect(obs.read_only);
    try std.testing.expectEqual(@as(usize, 0), obs.chunks.buffer.len);
    served.forget(&obs);
    try std.testing.expectEqual(@as(usize, 16), ctrl.chunks.buffer.len);

    var dummy_session: @TypeOf(ctrl.session.?.*) = .{ .live = undefined };
    ctrl.session = &dummy_session;
    obs.session = &dummy_session;
    obs.uart_feed = 1;
    obs.lcd_feed = 2;
    ctrl.session = null;
    ctrl.worker = null;
    sync(&obs, &ctrl);
    try std.testing.expect(obs.session == null);
    try std.testing.expect(obs.worker == null);
    try std.testing.expect(obs.uart_feed == null);
    try std.testing.expect(obs.lcd_feed == null);
}
