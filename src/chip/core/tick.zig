//! Something for the run loop to run at a chunk boundary.
//!
//! A thin vtable rather than a concrete type, for the same reason the
//! peripheral bus takes one: the run loop has no business knowing what a
//! board is made of. The board hands one in; the run loop only calls it.
const std = @import("std");

const Guest = @import("cpu/memory/guest/guest.zig").Guest;

pub const Tick = struct {
    context: *anyopaque,
    tickFn: *const fn (context: *anyopaque, core: Guest, instructions: u32) anyerror!void,
    /// Cycles until the board's next queued event (RA8EMU-575), zero when
    /// nothing is queued. Null for a tick with no queue to ask.
    dueFn: ?*const fn (context: *anyopaque) u64 = null,

    pub fn run(self: Tick, core: Guest, instructions: u32) !void {
        return self.tickFn(self.context, core, instructions);
    }

    pub fn cyclesToDue(self: Tick) u64 {
        const due = self.dueFn orelse return 0;
        return due(self.context);
    }
};

test "Tick dispatches tickFn and optional dueFn cleanly" {
    const State = struct {
        calls: u32 = 0,
        total_insns: u32 = 0,
        due: u64 = 42,
        fail: bool = false,
        fn onTick(ctx: *anyopaque, _: Guest, insns: u32) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            self.total_insns += insns;
            if (self.fail) return error.TickFailed;
        }
        fn onDue(ctx: *anyopaque) u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.due;
        }
    };
    var st: State = .{};
    const dummy_guest: Guest = .{ .store = undefined };
    const no_due: Tick = .{ .context = &st, .tickFn = State.onTick };
    try std.testing.expectEqual(@as(u64, 0), no_due.cyclesToDue());
    try no_due.run(dummy_guest, 100);
    try std.testing.expectEqual(@as(u32, 1), st.calls);
    try std.testing.expectEqual(@as(u32, 100), st.total_insns);
    const with_due: Tick = .{ .context = &st, .tickFn = State.onTick, .dueFn = State.onDue };
    try std.testing.expectEqual(@as(u64, 42), with_due.cyclesToDue());
    st.fail = true;
    try std.testing.expectError(error.TickFailed, with_due.run(dummy_guest, 5));
}
