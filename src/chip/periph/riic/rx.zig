//! The controller receive path: what the addressed device staged for this
//! read, and the reads that take it back out one byte at a time.
//!
//! The flow does one dummy ICDRR read to start the data clock before the
//! first real byte (HUM Ch 39.3.4 "Controller Receive Operation", p 2400 and
//! Ch 39.2.18 "ICDRR", p 2393), so the first access after the address phase
//! carries nothing. RDRF stands while a byte is waiting and goes away with
//! the last one.
//!
//! A part that stretches the clock (RA8EMU-532) makes each byte land a
//! virtual deadline after the last: RDRF only reads back once the board's
//! time base has passed it. Without a clock or a stretch the deadline is
//! zero and nothing waits.
const std = @import("std");

const flag = @import("flags.zig");
const timebase = @import("../time/timebase.zig");

const chip_root = @import("../../root.zig");

/// How much of a device's answer one transfer can hold.
const stage_bytes = 64;

pub const Rx = struct {
    /// What the addressed device staged for this read.
    staged: [stage_bytes]u8 = @splat(0),
    staged_len: usize = 0,
    served: usize = 0,
    /// The dummy read that starts the clock has not happened yet.
    primed: bool = false,

    /// Reads past what the device had to say. dev served zeros, so a driver
    /// reading too far got data that looked real.
    overread: u32 = 0,

    /// The board's virtual time; set once by the board's wiring.
    clock: ?*const timebase.TimeBase = null,
    /// How long the addressed part stretches each byte, and when the next
    /// one lands.
    stretch_ns: u64 = 0,
    due_ns: u64 = 0,
    /// ICDRR reads made before the stretched byte landed, so with RDRF
    /// still clear. The byte stays put for the read that waits.
    early: u32 = 0,

    /// A STOP request terminates the receive frame after its in-flight byte.
    /// Devices may expose more data than the controller asked to clock; those
    /// bytes are not pending bus traffic once the controller requests STOP.
    pub fn stopAfterNext(self: *Rx) void {
        self.staged_len = @min(self.staged_len, self.served +| 1);
    }

    /// Start a frame empty: nothing staged, nothing served, clock not yet
    /// running.
    pub fn open(self: *Rx) void {
        self.staged_len = 0;
        self.served = 0;
        self.primed = false;
    }

    /// Take what the device has to say for this frame.
    pub fn stage(self: *Rx, len: usize, stretch_ns: u64) void {
        self.staged_len = @min(len, stage_bytes);
        self.served = 0;
        self.primed = false;
        self.stretch_ns = stretch_ns;
        self.due_ns = self.now() +| stretch_ns;
    }

    fn now(self: *const Rx) u64 {
        const clock = self.clock orelse return 0;
        return clock.now();
    }

    /// The stretched byte has landed, or nothing is stretching.
    /// With no clock there is no time to wait for, so it always has.
    pub fn landed(self: *const Rx) bool {
        const clock = self.clock orelse return true;
        return clock.now() >= self.due_ns;
    }

    /// ICSR2 as the driver sees it: RDRF waits for the byte to land.
    pub fn visible(self: *const Rx, status: u8) u8 {
        return if (self.landed()) status else status & ~flag.icsr2.rdrf;
    }

    /// A byte is still waiting to be handed over.
    pub fn holding(self: *const Rx) bool {
        return self.served < @min(self.staged_len, stage_bytes);
    }

    /// The next ICDRR access. `status` is the channel's ICSR2, since RDRF
    /// moves with the data. Answers null when the access was the dummy read
    /// that only starts the clock.
    pub fn take(self: *Rx, status: *u8) ?u8 {
        if (!self.primed) {
            self.primed = true;
            return null;
        }
        if (!self.holding()) {
            // Nothing left on the line. RDRF goes away with the data.
            self.overread +|= 1;
            status.* &= ~flag.icsr2.rdrf;
            return null;
        }
        if (!self.landed()) {
            self.early +|= 1;
            return null;
        }
        const byte = self.staged[self.served];
        self.served += 1;
        self.due_ns = self.now() +| self.stretch_ns;
        if (self.holding()) {
            status.* |= flag.icsr2.rdrf;
        } else {
            status.* &= ~flag.icsr2.rdrf;
        }
        return byte;
    }

    pub fn quiet(self: *const Rx) bool {
        return self.overread == 0 and self.early == 0;
    }
};

const rx = @This();

const test_flag = chip_root.periph.riic.flags;

test "a fresh path holds nothing and is quiet" {
    var path = rx.Rx{};
    try std.testing.expect(!path.holding());
    try std.testing.expect(path.quiet());
}

test "the first access is the dummy read that starts the clock" {
    var path = rx.Rx{};
    path.staged[0] = 0xA5;
    path.stage(1, 0);

    var status: u8 = test_flag.icsr2.rdrf;
    try std.testing.expectEqual(@as(?u8, null), path.take(&status));
    try std.testing.expect(path.holding());
    try std.testing.expectEqual(@as(?u8, 0xA5), path.take(&status));
}

test "RDRF stands while a byte is waiting and goes away with the last" {
    var path = rx.Rx{};
    path.staged[0] = 1;
    path.staged[1] = 2;
    path.stage(2, 0);

    var status: u8 = 0;
    _ = path.take(&status);
    _ = path.take(&status);
    try std.testing.expectEqual(test_flag.icsr2.rdrf, status & test_flag.icsr2.rdrf);
    _ = path.take(&status);
    try std.testing.expectEqual(@as(u8, 0), status & test_flag.icsr2.rdrf);
    try std.testing.expect(!path.holding());
}

test "a read past the end answers nothing and is counted" {
    var path = rx.Rx{};
    path.staged[0] = 7;
    path.stage(1, 0);

    var status: u8 = 0;
    _ = path.take(&status);
    _ = path.take(&status);
    try std.testing.expectEqual(@as(?u8, null), path.take(&status));
    try std.testing.expectEqual(@as(u32, 1), path.overread);
    try std.testing.expect(!path.quiet());
}

test "opening a frame empties the path and arms the dummy read again" {
    var path = rx.Rx{};
    path.staged[0] = 9;
    path.stage(1, 0);
    var status: u8 = 0;
    _ = path.take(&status);
    _ = path.take(&status);

    path.open();
    try std.testing.expect(!path.holding());
    try std.testing.expectEqual(@as(?u8, null), path.take(&status));
}

test "an empty answer holds nothing at all" {
    var path = rx.Rx{};
    path.stage(0, 0);
    try std.testing.expect(!path.holding());
}

test "a stretched byte raises RDRF at its virtual deadline and not before" {
    var clock = chip_root.periph.clocks.timebase.TimeBase{};
    var path = rx.Rx{ .clock = &clock };
    path.staged[0] = 0x11;
    path.staged[1] = 0x22;
    path.stage(2, 500);
    const status: u8 = test_flag.icsr2.rdrf;
    try std.testing.expectEqual(@as(u8, 0), path.visible(status) & test_flag.icsr2.rdrf);
    clock.advance(499);
    try std.testing.expect(!path.landed());
    clock.advance(1);
    try std.testing.expectEqual(test_flag.icsr2.rdrf, path.visible(status) & test_flag.icsr2.rdrf);
}

test "each byte of a stretched read waits its own stretch" {
    var clock = chip_root.periph.clocks.timebase.TimeBase{};
    var path = rx.Rx{ .clock = &clock };
    path.staged[0] = 0x11;
    path.staged[1] = 0x22;
    path.stage(2, 100);
    var status: u8 = test_flag.icsr2.rdrf;
    try std.testing.expectEqual(@as(?u8, null), path.take(&status)); // dummy read
    clock.advance(100);
    try std.testing.expectEqual(@as(?u8, 0x11), path.take(&status));
    try std.testing.expect(!path.landed());
    try std.testing.expectEqual(@as(u8, 0), path.visible(status) & test_flag.icsr2.rdrf);
    clock.advance(100);
    try std.testing.expectEqual(@as(?u8, 0x22), path.take(&status));
    try std.testing.expect(path.quiet());
}

test "reading ICDRR before the stretched byte lands keeps it and counts" {
    var clock = chip_root.periph.clocks.timebase.TimeBase{};
    var path = rx.Rx{ .clock = &clock };
    path.staged[0] = 0x5A;
    path.stage(1, 200);
    var status: u8 = test_flag.icsr2.rdrf;
    _ = path.take(&status); // dummy read
    try std.testing.expectEqual(@as(?u8, null), path.take(&status));
    try std.testing.expectEqual(@as(u32, 1), path.early);
    try std.testing.expect(!path.quiet());
    clock.advance(200);
    try std.testing.expectEqual(@as(?u8, 0x5A), path.take(&status));
}

test "without a clock a stretch never waits" {
    var path = rx.Rx{};
    path.staged[0] = 0x01;
    path.stage(1, 1_000_000);
    try std.testing.expectEqual(test_flag.icsr2.rdrf, path.visible(test_flag.icsr2.rdrf));
}

test "stage clamps length to buffer capacity and saturates due_ns" {
    var base: timebase.TimeBase = .{ .hz = 1_000_000_000 };
    base.advance(10);
    var unit = Rx{ .clock = &base };
    unit.stage(stage_bytes + 50, std.math.maxInt(u64));
    try std.testing.expectEqual(stage_bytes, unit.staged_len);
    try std.testing.expectEqual(std.math.maxInt(u64), unit.due_ns);
}

test "stopAfterNext, holding and fault counters saturate and stay in bounds" {
    const max_u32 = std.math.maxInt(u32);
    var unit = Rx{
        .staged_len = stage_bytes + 10,
        .served = stage_bytes,
        .primed = true,
        .overread = max_u32,
        .early = max_u32,
    };
    try std.testing.expect(!unit.holding());
    var status: u8 = test_flag.icsr2.rdrf;
    try std.testing.expectEqual(@as(?u8, null), unit.take(&status));
    try std.testing.expectEqual(max_u32, unit.overread);

    unit.served = std.math.maxInt(usize);
    unit.stopAfterNext();
    try std.testing.expectEqual(stage_bytes + 10, unit.staged_len);
}
