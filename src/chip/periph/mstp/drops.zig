//! What the module-stop gate dropped, kept per peripheral.
//!
//! The counters alone cannot tell two very different runs apart. A driver
//! that never cancels module stop touches a dead window and keeps going: the
//! reads give zero on silicon and the writes vanish, and the run should say
//! so loudly. An image that deliberately pokes a stopped window to prove it
//! is dead, then clears the bit and carries on, dropped exactly the same
//! accesses and did nothing wrong at all.
//!
//! What separates them is not the access, it is the gate afterwards. So the
//! drops are recorded per peripheral with one address inside that peripheral
//! kept alongside them, and at the end of the run the gate is asked again:
//! a peripheral still stopped is the bug, one since ungated was the probe.
const std = @import("std");

/// One peripheral that the gate refused, and how much it refused.
pub const Entry = struct {
    /// The family name, as the report prints it.
    name: []const u8,
    /// An address inside that peripheral, so the gate can be asked about it
    /// again once the run is over.
    address: u32,
    reads: u32 = 0,
    writes: u32 = 0,
};

/// Room for one entry per gated family. A run that overflows this keeps its
/// counts in `reads`/`writes` and loses only the per-peripheral split, which
/// is the part that was not there before.
pub const capacity: usize = 32;

/// What the whole log says about a run, once the gate has been consulted.
pub const Verdict = struct {
    /// Accesses dropped on a peripheral that is still stopped now.
    stopped_reads: u32 = 0,
    stopped_writes: u32 = 0,
    /// Accesses dropped on a peripheral the firmware ungated afterwards.
    probed_reads: u32 = 0,
    probed_writes: u32 = 0,
    /// The last peripheral in each group, for the line the report prints.
    last_stopped: []const u8 = "-",
    last_probed: []const u8 = "-",

    pub fn anyStopped(self: Verdict) bool {
        return self.stopped_reads != 0 or self.stopped_writes != 0;
    }

    pub fn anyProbed(self: Verdict) bool {
        return self.probed_reads != 0 or self.probed_writes != 0;
    }
};

/// Whether a peripheral is still unclocked, asked of whoever holds the gate.
pub const StillStopped = *const fn (context: *const anyopaque, address: u32) bool;

pub const Log = struct {
    entries: [capacity]Entry = @splat(.{ .name = "", .address = 0 }),
    len: usize = 0,
    /// Drops that arrived after the table was full: counted, not split.
    overflow_reads: u32 = 0,
    overflow_writes: u32 = 0,

    pub fn empty(self: *const Log) bool {
        return self.len == 0 and self.overflow_reads == 0 and self.overflow_writes == 0;
    }

    pub fn noteRead(self: *Log, name: []const u8, address: u32) void {
        if (self.slot(name, address)) |entry| entry.reads +%= 1 else self.overflow_reads +%= 1;
    }

    pub fn noteWrite(self: *Log, name: []const u8, address: u32) void {
        if (self.slot(name, address)) |entry| entry.writes +%= 1 else self.overflow_writes +%= 1;
    }

    /// The entry for a peripheral, adding one the first time it is refused.
    fn slot(self: *Log, name: []const u8, address: u32) ?*Entry {
        for (self.entries[0..self.len]) |*entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry;
        }
        if (self.len >= capacity) return null;
        self.entries[self.len] = .{ .name = name, .address = address };
        self.len += 1;
        return &self.entries[self.len - 1];
    }

    /// Split the drops by whether the gate is still closed over them. The
    /// overflow, which has no address to ask about, is read as still stopped:
    /// the loud answer is the safe one for a drop nothing can place.
    pub fn verdict(self: *const Log, context: *const anyopaque, gate: StillStopped) Verdict {
        var out = Verdict{};
        for (self.entries[0..self.len]) |entry| {
            if (gate(context, entry.address)) {
                out.stopped_reads +%= entry.reads;
                out.stopped_writes +%= entry.writes;
                out.last_stopped = entry.name;
            } else {
                out.probed_reads +%= entry.reads;
                out.probed_writes +%= entry.writes;
                out.last_probed = entry.name;
            }
        }
        out.stopped_reads +%= self.overflow_reads;
        out.stopped_writes +%= self.overflow_writes;
        return out;
    }
};

const mod = @This();

const test_Log = mod.Log;

/// A gate the test drives directly: the addresses listed here are still
/// stopped, everything else has been ungated.
const Gate = struct {
    stopped: []const u32,

    fn ask(context: *const anyopaque, address: u32) bool {
        const self: *const Gate = @ptrCast(@alignCast(context));
        for (self.stopped) |one| {
            if (one == address) return true;
        }
        return false;
    }
};

const adc = 0x4033_8000;

const dac = 0x4023_3000;

test "a log with nothing in it is empty" {
    const log = test_Log{};
    try std.testing.expect(log.empty());
}

test "drops on one peripheral land in one entry" {
    var log = test_Log{};
    log.noteRead("ADC_B", adc);
    log.noteWrite("ADC_B", adc);
    log.noteRead("ADC_B", adc + 4);
    try std.testing.expect(!log.empty());
    try std.testing.expectEqual(@as(usize, 1), log.len);
    try std.testing.expectEqual(@as(u32, 2), log.entries[0].reads);
    try std.testing.expectEqual(@as(u32, 1), log.entries[0].writes);
    // The address kept is the first one refused, which is enough to ask the
    // gate about the peripheral later.
    try std.testing.expectEqual(@as(u32, adc), log.entries[0].address);
}

test "two peripherals get an entry each" {
    var log = test_Log{};
    log.noteRead("ADC_B", adc);
    log.noteRead("DAC_B", dac);
    try std.testing.expectEqual(@as(usize, 2), log.len);
}

test "a peripheral still stopped is the loud half of the verdict" {
    var log = test_Log{};
    log.noteRead("ADC_B", adc);
    log.noteWrite("ADC_B", adc);
    const gate = Gate{ .stopped = &.{adc} };
    const verdict = log.verdict(&gate, Gate.ask);
    try std.testing.expect(verdict.anyStopped());
    try std.testing.expect(!verdict.anyProbed());
    try std.testing.expectEqual(@as(u32, 1), verdict.stopped_reads);
    try std.testing.expectEqual(@as(u32, 1), verdict.stopped_writes);
    try std.testing.expectEqualStrings("ADC_B", verdict.last_stopped);
}

test "a peripheral ungated afterwards was probing, not forgetting" {
    var log = test_Log{};
    log.noteRead("ADC_B", adc);
    log.noteWrite("ADC_B", adc);
    const gate = Gate{ .stopped = &.{} };
    const verdict = log.verdict(&gate, Gate.ask);
    try std.testing.expect(!verdict.anyStopped());
    try std.testing.expect(verdict.anyProbed());
    try std.testing.expectEqual(@as(u32, 1), verdict.probed_reads);
    try std.testing.expectEqual(@as(u32, 1), verdict.probed_writes);
    try std.testing.expectEqualStrings("ADC_B", verdict.last_probed);
}

test "one run can hold both halves at once" {
    var log = test_Log{};
    log.noteRead("ADC_B", adc);
    log.noteWrite("DAC_B", dac);
    const gate = Gate{ .stopped = &.{dac} };
    const verdict = log.verdict(&gate, Gate.ask);
    try std.testing.expectEqual(@as(u32, 1), verdict.probed_reads);
    try std.testing.expectEqual(@as(u32, 1), verdict.stopped_writes);
    try std.testing.expectEqualStrings("ADC_B", verdict.last_probed);
    try std.testing.expectEqualStrings("DAC_B", verdict.last_stopped);
}

test "drops past the table are counted, and counted as stopped" {
    var log = test_Log{};
    var name_store: [mod.capacity + 2][8]u8 = undefined;
    var i: usize = 0;
    while (i < mod.capacity + 2) : (i += 1) {
        const name = std.fmt.bufPrint(&name_store[i], "P{d}", .{i}) catch unreachable;
        log.noteRead(name, @intCast(0x4000_0000 + i * 0x100));
    }
    try std.testing.expectEqual(@as(usize, mod.capacity), log.len);
    try std.testing.expectEqual(@as(u32, 2), log.overflow_reads);
    const gate = Gate{ .stopped = &.{} };
    const verdict = log.verdict(&gate, Gate.ask);
    // Nothing in the table is still stopped, so only the overflow is loud.
    try std.testing.expectEqual(@as(u32, 2), verdict.stopped_reads);
    try std.testing.expectEqual(@as(u32, mod.capacity), verdict.probed_reads);
}
