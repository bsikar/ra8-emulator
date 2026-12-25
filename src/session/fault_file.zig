//! `--faults FILE` on a Zig run (RA8EMU-207): the schedule is read and
//! checked before the run starts, so a soak with a typo on its last line
//! fails in the first second rather than days in. A bad file says
//! `--faults FILE:LINE: reason` and the run ends with status 2, as a bad
//! flag does. A good one drives a session of its own over the board's
//! plug and fault hooks (src/session/board/schedule.zig), and the run's
//! boundary is wrapped so each event lands on its exact virtual time.
const std = @import("std");

const api = @import("api.zig");
const Board = @import("ra8_board").board.Board;
const boot = @import("ra8_chip").core.cpu.boot;
const fault_schedule = @import("ra8_components").fault.schedule;
const file_ops = @import("file_ops.zig");
const session_faults = @import("board/faults/faults.zig");
const session_plug = @import("board/plug.zig");
const session_schedule = @import("board/schedule.zig");

pub const Applier = session_schedule.Applier;

/// Bigger than any schedule a person writes by hand.
pub const max_bytes: usize = 1024 * 1024;

/// One run's schedule and what it drives. Lives where `open` put it until
/// `deinit`: the session points into it.
pub const Run = struct {
    arena: std.heap.ArenaAllocator,
    plan: fault_schedule.Schedule,
    plugs: session_plug.Plugs,
    faults: session_faults.Faults,
    session: api.Session,
    applier: Applier,

    pub fn open(self: *Run, board: *Board, io: std.Io, reader: file_ops.Reader, path: []const u8) !void {
        self.arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        errdefer self.arena.deinit();
        const arena = self.arena.allocator();
        const text = reader.readAlloc(io, path, arena, max_bytes) catch |err| {
            std.debug.print("--faults {s}: {s}\n", .{ path, @errorName(err) });
            return err;
        };
        try self.initParsed(board, arena, path, text);
    }

    pub fn openText(self: *Run, board: *Board, path: []const u8, text: []const u8) !void {
        self.arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        errdefer self.arena.deinit();
        if (text.len > max_bytes) return error.StreamTooLong;
        try self.initParsed(board, self.arena.allocator(), path, text);
    }

    fn initParsed(self: *Run, board: *Board, arena: std.mem.Allocator, path: []const u8, text: []const u8) !void {
        var diag = fault_schedule.Diagnostic{};
        self.plan = fault_schedule.parse(arena, text, &diag) catch |err| {
            std.debug.print("--faults {s}:{d}: {s}\n", .{ path, diag.line, @errorName(err) });
            return err;
        };
        self.plugs = session_plug.Plugs.init(board, arena);
        self.faults = session_faults.Faults.init(board, arena);
        self.session = .{ .live = undefined };
        self.session.attachTimeBase(&board.time.base);
        self.session.attachPlugs(self.plugs.hook());
        self.session.attachFaults(&self.faults);
        // The run's own boundary is only known once it starts: `boundary`.
        self.applier = .{
            .events = self.plan.events,
            .session = &self.session,
            .clock = &board.time.base,
            .inner = undefined,
        };
    }

    pub fn deinit(self: *Run) void {
        self.arena.deinit();
    }
};

/// The boundary a run uses: its own, or, with a schedule, its own wrapped
/// by the schedule once the 0s events are applied.
pub fn boundary(schedule: ?*Applier, inner: boot.Boundary) !boot.Boundary {
    const applier = schedule orelse return inner;
    applier.inner = inner;
    try applier.start();
    return applier.boundary();
}

fn dummyWidth(_: *anyopaque) u32 {
    return 100;
}

fn dummyClose(_: *anyopaque, _: u32) anyerror!void {}

test "fault_file boundary passes inner through when schedule is null" {
    var ctx: u8 = 0;
    const inner: boot.Boundary = .{ .context = &ctx, .widthFn = dummyWidth, .closeFn = dummyClose };
    const out = try boundary(null, inner);
    try std.testing.expectEqual(inner.context, out.context);
    try std.testing.expectEqual(inner.widthFn, out.widthFn);
}

test "fault_file openText enforces max_bytes, rejects bad syntax, and wraps boundary on valid plan" {
    const board = try std.testing.allocator.create(Board);
    defer std.testing.allocator.destroy(board);
    board.* = Board.init(std.testing.allocator);
    defer board.deinit();

    var run: Run = undefined;
    // Oversized text fails before parsing.
    const huge = try std.testing.allocator.alloc(u8, max_bytes + 1);
    defer std.testing.allocator.free(huge);
    @memset(huge, ' ');
    try std.testing.expectError(error.StreamTooLong, run.openText(board, "huge.faults", huge));

    // Malformed schedule fails cleanly and tears down its arena.
    try std.testing.expect(std.meta.isError(run.openText(board, "bad.faults", "not_a_timestamp invalid_action\n")));

    // Valid empty/comment schedule opens and wraps the inner boundary.
    try run.openText(board, "empty.faults", "# comment only\n\n");
    defer run.deinit();
    var ctx: u8 = 0;
    const inner: boot.Boundary = .{ .context = &ctx, .widthFn = dummyWidth, .closeFn = dummyClose };
    const wrapped = try boundary(&run.applier, inner);
    try std.testing.expect(wrapped.context != inner.context);
}
