//! What a run asked for on top of the machine (RA8EMU-1047): real-time
//! pacing against the host clock (RA8EMU-181) and what ends a `--run-for`
//! run early (RA8EMU-186). The session holds it beside the board and hears
//! the board's boundaries and watchdog resets through `run_hook`.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const pacing = @import("run.zig").pacing;
const run_hook = @import("ra8_board").run_hook;
const soak = @import("run.zig").soak;
const test_ra8_board = @import("ra8_board");

pub const RunPolicy = struct {
    pacing: ?pacing.Pacing = null,
    soak: soak.Soak = .{},

    /// Hear `board`'s boundaries and resets; `self` must outlive the run.
    pub fn attach(self: *RunPolicy, board: *Board) void {
        board.run_hook = .{ .context = self, .boundaryFn = boundary, .resetFn = reset };
    }

    fn boundary(context: *anyopaque, now_ns: u64) void {
        const self: *RunPolicy = @ptrCast(@alignCast(context));
        if (self.pacing) |*paced| paced.after(now_ns);
    }

    fn reset(context: *anyopaque, which: run_hook.Reset, now_ns: u64) void {
        const self: *RunPolicy = @ptrCast(@alignCast(context));
        const kind: soak.Kind = switch (which) {
            .watchdog => .watchdog_reset,
            .iwdt => .iwdt_reset,
        };
        self.soak.note(kind, now_ns);
    }
};

const test_self = @This();

const test_RunPolicy = test_self.RunPolicy;
const test_Board = test_ra8_board.board.Board;

test "a run's policy holds no pacing and no armed soak until a run asks" {
    const asked: test_RunPolicy = .{};
    try std.testing.expect(asked.pacing == null);
    try std.testing.expect(!asked.soak.armed);
}

test "a board with no policy attached reports to nobody" {
    var board = test_Board.init(std.testing.allocator);
    defer board.deinit();
    try std.testing.expect(board.run_hook == null);
}

test "an attached policy hears each watchdog reset as its own soak kind" {
    var board = test_Board.init(std.testing.allocator);
    defer board.deinit();
    var asked: test_RunPolicy = .{};
    asked.soak.armed = true;
    asked.attach(&board);
    const hook = board.run_hook orelse return error.NotAttached;
    hook.resetFn(hook.context, .iwdt, 7);
    hook.resetFn(hook.context, .watchdog, 9);
    const event = asked.soak.event orelse return error.NoEvent;
    try std.testing.expectEqual(@TypeOf(event.kind).iwdt_reset, event.kind);
    try std.testing.expectEqual(@as(u64, 7), event.at_ns);
}

test "an unpaced policy lets a boundary pass untouched" {
    var board = test_Board.init(std.testing.allocator);
    defer board.deinit();
    var asked: test_RunPolicy = .{};
    asked.attach(&board);
    const hook = board.run_hook orelse return error.NotAttached;
    hook.boundaryFn(hook.context, 1_000_000);
    try std.testing.expect(asked.pacing == null);
    try std.testing.expect(asked.soak.event == null);
}
