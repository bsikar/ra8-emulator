//! Fork routing and branch line management for the reverse window (Slice 21.4).
//!
//! The reverse window belongs to one canonical line. An intervention inside
//! the window routes through the Row 20 fork router and creates a new line,
//! preserving the parent line's future. On a fork, the window is cut at the
//! fork point (future slots discarded, window line updated to the child).
//! On a branch switch, the window drops or rebuilds for the new active line.

const std = @import("std");

const chip = @import("ra8_chip");
const engine = @import("window_engine.zig");
const port_mod = @import("window_port.zig");
const rebuild = @import("window_rebuild.zig");
const trail_mod = @import("trail.zig");

const ReverseWindow = engine.ReverseWindow;
const Position = engine.Position;

/// Cuts the window at the fork point: drops any future slots past the cursor,
/// and reassigns the window to `new_branch`.
pub fn cutWindowAtFork(w: *ReverseWindow, new_branch: u32) void {
    w.cutAtFork(new_branch);
}

/// Handler invoked when a fork is executed in Session: cuts the window
/// at the fork point.
pub fn noteFork(session: anytype, new_branch: u32) void {
    if (session.window) |w| {
        cutWindowAtFork(w, new_branch);
    }
}

/// Handler invoked on a branch switch in Session: rebuilds or drops
/// the window for `target_branch`.
pub fn noteBranchSwitch(session: anytype, target_branch: u32) !void {
    const w = session.window orelse return;
    if (w.line) |own| {
        if (own == target_branch) return;
    }
    try rebuildWindowForLine(session, target_branch);
}

/// Rebuilds the reverse window for `target_branch` at the session's position.
fn rebuildWindowForLine(session: anytype, target_branch: u32) !void {
    const w = session.window orelse return;
    w.drop();
    try w.plant();
    w.line = target_branch;
}

/// Rebuilds the window from a specified base checkpoint up to `end`.
pub fn rebuildWindowFromBase(
    w: *ReverseWindow,
    target_branch: u32,
    base: rebuild.Base,
    end: Position,
) !void {
    w.drop();
    errdefer w.drop();
    try rebuild.run(w, .{
        .base = base,
        .core = .cpu0,
        .end = end,
    });
    w.line = target_branch;
}

const FakePort = struct {
    pos: Position = .{ .branch = 0, .r = 0, .phase = .cpu0, .o = 0, .gap = .retired },
    branch: u32 = 0,
    plants: usize = 0,
    fail_save: bool = false,
    fail_restore: bool = false,

    const vtable: port_mod.Port.VTable = .{
        .position = position,
        .line = getLine,
        .cpu = cpu,
        .step = step,
        .saveFull = saveFull,
        .restoreFull = restoreFull,
        .saveSide = saveSide,
        .loadSide = loadSide,
    };

    fn port(self: *FakePort) port_mod.Port {
        return .{ .context = @ptrCast(self), .vtable = &vtable };
    }
    fn position(ctx: *anyopaque) Position {
        return @as(*FakePort, @ptrCast(@alignCast(ctx))).pos;
    }
    fn getLine(ctx: *anyopaque) u32 {
        return @as(*FakePort, @ptrCast(@alignCast(ctx))).branch;
    }
    fn cpu(_: *anyopaque, _: port_mod.Core) ?*chip.core.cpu.cpu.Cpu {
        return null;
    }
    fn step(ctx: *anyopaque, _: port_mod.Core) anyerror!void {
        const self: *FakePort = @ptrCast(@alignCast(ctx));
        self.pos.r += 1;
    }
    fn saveFull(ctx: *anyopaque, writer: *std.Io.Writer) anyerror!void {
        const self: *FakePort = @ptrCast(@alignCast(ctx));
        self.plants += 1;
        if (self.fail_save) return error.PlantFailed;
        try writer.writeAll("full");
    }
    fn restoreFull(ctx: *anyopaque, _: []const u8) anyerror!void {
        const self: *FakePort = @ptrCast(@alignCast(ctx));
        if (self.fail_restore) return error.RestoreFailed;
    }
    fn saveSide(_: *anyopaque, writer: *std.Io.Writer) anyerror!void {
        try writer.writeAll("side");
    }
    fn loadSide(_: *anyopaque, _: []const u8, _: bool) anyerror!void {}
};

test "window_fork handles noteFork, noteBranchSwitch, and rebuildWindowFromBase cleanup" {
    var store: chip.core.cpu.memory.store.Store = undefined;
    var slot_zero: u64 = 0;
    var rec: trail_mod.Recording = .{
        .allocator = std.testing.allocator,
        .store = &store,
        .slots = .{ &slot_zero, &slot_zero },
    };
    var fp: FakePort = .{};
    var w = ReverseWindow.init(std.testing.allocator, fp.port(), &rec, &store, 1024);
    defer w.deinit();

    var sess: struct { window: ?*ReverseWindow } = .{ .window = null };
    noteFork(&sess, 2);
    try noteBranchSwitch(&sess, 2);

    sess.window = &w;
    try w.plant();
    try std.testing.expectEqual(@as(?u32, 0), w.line);
    try std.testing.expectEqual(@as(usize, 1), fp.plants);

    // Same-branch switch is a no-op (no drop/replant).
    try noteBranchSwitch(&sess, 0);
    try std.testing.expectEqual(@as(usize, 1), fp.plants);

    // Fork updates the window line without dropping planted state.
    noteFork(&sess, 3);
    try std.testing.expectEqual(@as(?u32, 3), w.line);

    // Cross-branch switch drops and replants on the new branch.
    try noteBranchSwitch(&sess, 4);
    try std.testing.expectEqual(@as(?u32, 4), w.line);
    try std.testing.expectEqual(@as(usize, 2), fp.plants);

    // Failing replant leaves the window dropped (line == null).
    fp.fail_save = true;
    try std.testing.expectError(error.PlantFailed, noteBranchSwitch(&sess, 5));
    try std.testing.expectEqual(@as(?u32, null), w.line);

    // Failing rebuildWindowFromBase cleans up cleanly via errdefer drop().
    fp.fail_save = false;
    fp.fail_restore = true;
    const end_pos = Position{ .branch = 6, .r = 2, .phase = .cpu0, .o = 0, .gap = .retired };
    try std.testing.expectError(
        error.RestoreFailed,
        rebuildWindowFromBase(&w, 6, .{ .bytes = "snap" }, end_pos),
    );
    try std.testing.expectEqual(@as(?u32, null), w.line);
}
