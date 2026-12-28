//! Scalar scheduler state shared by the plain run and debugger adapters.
const std = @import("std");

const ram = @import("../cpu/exception/test_ram.zig");

pub const position = @import("position.zig");
pub const stretch = @import("stretch.zig");

pub const Position = position.Position;
pub const Stretch = stretch.Stretch;
const Cpu = @import("../cpu/cpu.zig").Cpu;
const Pending = @import("../cpu/systick_cut.zig").Pending;
const rate = @import("../rate.zig");

// The divider can change during CPU1's turn. Validate against every rate
// openTurn could have latched, rather than recomputing from today's divider.
pub fn validTurnShare(carry: u32, share: u32) bool {
    for (0..256) |word| if (rate.turn(carry, @intCast(word)) == share) return true;
    return false;
}

pub fn pairEvents(a: *Cpu, b: *Cpu) void {
    a.event_sender = .{ .context = b, .sendFn = sendEvent };
    b.event_sender = .{ .context = a, .sendFn = sendEvent };
}

fn sendEvent(context: *anyopaque) void {
    const cpu: *Cpu = @ptrCast(@alignCast(context));
    cpu.event = true;
    if (cpu.quiet) |quiet| quiet.stirAll();
}

pub const State = struct {
    at: Position = .{},
    stretch: Stretch = .{},
    base: [2]u64 = .{ 0, 0 },
    lengths: [2]u32 = .{ 0, 0 },
    cut: bool = false,
    cut_pending: Pending = .{},

    pub fn open(self: *State, width: u32, slots: u64) void {
        if (self.stretch.full != 0) return;
        self.base[0] = slots;
        self.stretch.open(width);
    }

    pub fn advance(self: *State, elapsed: u32, slots: u32) void {
        self.stretch.carry +|= elapsed;
        self.lengths[0] +|= slots;
        self.at.o = self.lengths[0];
        self.at.gap = .retired;
    }

    pub fn endCpu0(self: *State, cut: bool, dual: bool) void {
        self.cut = cut;
        self.at.phase = if (dual and !cut) .cpu1 else .board;
        self.at.o = 0;
        self.at.gap = .retired;
    }

    pub fn next(self: *State) void {
        self.at.r +|= 1;
        self.at.phase = .cpu0;
        self.at.o = 0;
        self.at.gap = .retired;
        for (&self.base, self.lengths) |*base, length| {
            base.* +|= length;
        }
        self.lengths = .{ 0, 0 };
        self.stretch = .{};
        self.cut = false;
        self.cut_pending = .{};
    }

    /// Whether this is a state a round can stop in. CPU0's phase ends only on
    /// a cut or a spent interval, CPU1 runs only after an uncut one, and
    /// `next` must still have a round to count to.
    pub fn valid(self: State) bool {
        if (self.at.r == std.math.maxInt(u64)) return false;
        for (self.base, self.lengths) |base, length| if (base > std.math.maxInt(u64) - @as(u64, length)) return false;
        if (self.stretch.carry > self.stretch.full or self.lengths[0] > self.stretch.carry) return false;
        if (!self.cutValid()) return false;
        const spent = self.stretch.full != 0 and self.stretch.left() == 0;
        return switch (self.at.phase) {
            .cpu0 => self.at.o == self.lengths[0] and self.lengths[1] == 0,
            .cpu1 => spent and !self.cut and self.at.o == self.lengths[1],
            .board => (spent or self.cut) and self.at.o <= 1 and self.at.gap == .retired,
        };
    }

    fn cutValid(self: State) bool {
        if (!self.cut_pending.valid()) return false;
        if (self.cut) return self.stretch.carry != 0 and self.lengths[1] == 0;
        return self.cut_pending.bank == .secure and
            self.cut_pending.old_reload == 0 and
            self.cut_pending.old_control == 0 and
            self.cut_pending.old_current == 0 and
            !self.cut_pending.current_written;
    }
};

const scheduler = @This();

test "grid strict scheduler rejects impossible offsets and wraps and closes once" {
    var saved: scheduler.State = .{};
    saved.open(9, 100);
    saved.advance(9, 4);
    saved.endCpu0(false, false);
    try std.testing.expect(saved.valid());
    saved.next();
    try std.testing.expectEqual(@as(u64, 1), saved.at.r);
    try std.testing.expectEqual(@as(u64, 104), saved.base[0]);
    saved.stretch = .{ .full = 1, .carry = 2 };
    try std.testing.expect(!saved.valid());
    saved.stretch = .{ .full = 2, .carry = 2 };
    saved.base[0] = std.math.maxInt(u64);
    saved.lengths[0] = 1;
    try std.testing.expect(!saved.valid());
}

test "grid strict both cores send SEV through the scheduler wiring" {
    var a: ram.Ram = .{};
    var b: ram.Ram = .{};
    var cpu0 = try ram.boot(&a);
    var cpu1 = try ram.boot(&b);
    scheduler.pairEvents(&cpu0, &cpu1);
    a.putHalf(ram.code, 0xbf40);
    b.putHalf(ram.code, 0xbf40);
    try std.testing.expect(cpu0.step() == null);
    try std.testing.expect(cpu1.event);
    cpu0.event = false;
    try std.testing.expect(cpu1.step() == null);
    try std.testing.expect(cpu0.event);
}

test {
    _ = position;
    _ = rate;
    _ = stretch;
}

test "scheduler validTurnShare accepts divider-produced shares and rejects impossible values" {
    const share = rate.turn(100, 0);
    try std.testing.expect(scheduler.validTurnShare(100, share));
    try std.testing.expect(!scheduler.validTurnShare(100, 100_000));
}

test "scheduler State.valid covers cpu0, cpu1, board, and cut phases accurately" {
    var s: scheduler.State = .{};
    try std.testing.expect(s.valid());

    // Open stretch and advance partially inside cpu0.
    s.open(10, 50);
    s.advance(4, 4);
    try std.testing.expect(s.valid());
    s.lengths[1] = 1; // cpu1 length non-zero during cpu0 phase is invalid
    try std.testing.expect(!s.valid());
    s.lengths[1] = 0;

    // Spend full stretch and transition to dual-core cpu1 phase.
    s.advance(6, 6);
    s.endCpu0(false, true);
    try std.testing.expectEqual(scheduler.position.Phase.cpu1, s.at.phase);
    try std.testing.expect(s.valid());

    // A cut stretch skips cpu1 and transitions straight to board phase.
    var cut_s: scheduler.State = .{};
    cut_s.open(10, 0);
    cut_s.advance(3, 3);
    cut_s.endCpu0(true, true);
    try std.testing.expectEqual(scheduler.position.Phase.board, cut_s.at.phase);
    try std.testing.expect(cut_s.valid());
}

test "scheduler State.valid rejects max round, dirty cut_pending without cut, and length > carry" {
    var s: scheduler.State = .{};
    s.at.r = std.math.maxInt(u64);
    try std.testing.expect(!s.valid());

    s = .{};
    s.cut_pending.old_reload = 100; // non-zero cut_pending when cut=false is invalid
    try std.testing.expect(!s.valid());

    s = .{};
    s.open(10, 0);
    s.advance(3, 5); // lengths[0] (5) > carry (3) is invalid
    try std.testing.expect(!s.valid());
}

test "scheduler advance and next saturate near integer limits instead of panicking" {
    var s: scheduler.State = .{};
    s.at.r = std.math.maxInt(u64);
    s.base[0] = std.math.maxInt(u64) - 2;
    s.stretch.carry = std.math.maxInt(u32) - 1;
    s.lengths[0] = std.math.maxInt(u32) - 1;

    s.advance(10, 10);
    try std.testing.expectEqual(std.math.maxInt(u32), s.stretch.carry);
    try std.testing.expectEqual(std.math.maxInt(u32), s.lengths[0]);

    s.next();
    try std.testing.expectEqual(std.math.maxInt(u64), s.at.r);
    try std.testing.expectEqual(std.math.maxInt(u64), s.base[0]);
    try std.testing.expectEqual(@as(u32, 0), s.lengths[0]);
}
