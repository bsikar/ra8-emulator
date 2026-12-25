//! The ITM as firmware drives it: the stimulus ports STIM0..31 at
//! 0xE000_0000, and the ITM_TER, ITM_TPR and ITM_TCR controls above them.
//!
//! CMSIS `ITM_SendChar` checks ITM_TCR.ITMENA and ITM_TER bit 0, waits for
//! STIM0 to read FIFOREADY, then stores the character to STIM0. That is
//! how firmware printf reaches a debugger with no UART, so the model keeps
//! what port 0 was sent as text, for the debugger to show. Stores to the
//! other enabled ports are only counted for now. A stimulus port always
//! reads FIFOREADY: the modelled FIFO never fills.
//!
//! The session writes the text out a line at a time after each run, and
//! the rest when it ends.
//!
//! Each core has its own ITM. The PPB is plain memory, so after a store the
//! debug core writes these registers back the way a read should see them.
const std = @import("std");

const Bounded = @import("../core/bounded.zig").Bounded;
const Until = @import("../core/until.zig").Until;

pub const base: u32 = 0xE000_0000;

pub const offsets = struct {
    pub const stim0: u32 = 0x000;
    pub const ter: u32 = 0xE00;
    const tpr: u32 = 0xE40;
    pub const tcr: u32 = 0xE80;
};

pub const limits = struct {
    pub const ports: u32 = 32;
    /// One past the last register, from `base`.
    pub const span: u32 = offsets.tcr + 4;
    /// Port 0 text kept before further characters are dropped.
    pub const capacity: usize = 4096;
};

pub const tcr_bits = struct {
    pub const itmena: u32 = 1 << 0;
    /// BUSY reads zero: nothing is ever in flight.
    pub const busy: u32 = 1 << 23;
};

/// What a stimulus port reads: FIFOREADY.
pub const fifo_ready: u32 = 1;

pub const Itm = struct {
    ter: u32 = 0,
    tpr: u32 = 0,
    tcr: u32 = 0,
    text: Bounded(u8, limits.capacity) = .{},
    /// Port 0 characters that arrived with the text already full.
    dropped: usize = 0,
    /// Stores that reached an enabled port other than 0.
    other_ports: usize = 0,
    /// A register changed since memory last showed the register file.
    changed: bool = false,

    /// The register at `offset` as a read sees it, or null when the
    /// offset is not one of the ITM's registers.
    pub fn peek(self: *const Itm, offset: u32) ?u32 {
        if (stimPort(offset)) |_| return fifo_ready;
        return switch (offset) {
            offsets.ter => self.ter,
            offsets.tpr => self.tpr,
            offsets.tcr => self.tcr,
            else => null,
        };
    }

    /// Store `width` bytes of `value` to the register at `offset`. False
    /// when it is not one of the ITM's registers.
    pub fn write(self: *Itm, offset: u32, value: u32, width: u8) bool {
        if (stimPort(offset)) |port| {
            self.stimulus(port, value, width);
        } else switch (offset) {
            offsets.ter => self.ter = value,
            offsets.tpr => self.tpr = value & 0xF,
            offsets.tcr => self.tcr = value & ~tcr_bits.busy,
            else => return false,
        }
        self.changed = true;
        return true;
    }

    /// Store `width` bytes of `value` to `offset`, feeding any completed port 0
    /// lines to `until` when present.
    pub fn writeWatched(self: *Itm, offset: u32, value: u32, width: u8, until: ?*Until) bool {
        const prev = self.text.len;
        if (!self.write(offset, value, width)) return false;
        if (until) |wait| feedCompletedLines(self.text.constSlice(), prev, wait);
        return true;
    }

    /// What port 0 has been sent so far.
    pub fn output(self: *const Itm) []const u8 {
        return self.text.constSlice();
    }

    /// Write each complete line port 0 has been sent as "itm: <line>",
    /// and keep an unfinished line for later. With `all`, or once the text
    /// is full, the unfinished line is written too.
    pub fn flush(self: *Itm, out: anytype, all: bool) !void {
        const text = self.text.constSlice();
        var done: usize = 0;
        defer {
            const rest = text.len - done;
            std.mem.copyForwards(u8, self.text.buffer[0..rest], text[done..]);
            self.text.len = rest;
        }
        while (std.mem.indexOfScalarPos(u8, text, done, '\n')) |end| {
            try out.print("itm: {s}\n", .{std.mem.trimEnd(u8, text[done..end], "\r")});
            done = end + 1;
        }
        if ((all or text.len == limits.capacity) and done < text.len) {
            try out.print("itm: {s}\n", .{std.mem.trimEnd(u8, text[done..], "\r")});
            done = text.len;
        }
        if (self.dropped != 0) try out.print("itm: ({d} characters dropped)\n", .{self.dropped});
        self.dropped = 0;
    }

    /// Forget the port 0 text, once the debugger has shown it.
    pub fn clear(self: *Itm) void {
        self.text.len = 0;
        self.dropped = 0;
    }

    fn stimulus(self: *Itm, port: u32, value: u32, width: u8) void {
        if (self.tcr & tcr_bits.itmena == 0) return;
        if ((self.ter >> @intCast(port)) & 1 == 0) return;
        if (port != 0) {
            self.other_ports +|= 1;
            return;
        }
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, value, .little);
        for (bytes[0..@min(width, bytes.len)]) |byte| {
            self.text.append(byte) catch {
                self.dropped +|= 1;
            };
        }
    }
};

fn feedCompletedLines(text: []const u8, prev: usize, wait: *Until) void {
    if (text.len <= prev) return;
    var start: usize = if (std.mem.lastIndexOfScalar(u8, text[0..prev], '\n')) |nl| nl + 1 else 0;
    var scan = prev;
    while (std.mem.indexOfScalarPos(u8, text, scan, '\n')) |end| {
        wait.line(std.mem.trimEnd(u8, text[start..end], "\r"));
        start = end + 1;
        scan = start;
    }
}

fn stimPort(offset: u32) ?u32 {
    if (offset >= limits.ports * 4 or offset % 4 != 0) return null;
    return offset / 4;
}

const itm = @This();

fn enabled() itm.Itm {
    var unit = itm.Itm{};
    _ = unit.write(itm.offsets.tcr, itm.tcr_bits.itmena, 4);
    _ = unit.write(itm.offsets.ter, 0xFFFF_FFFF, 4);
    return unit;
}

test "stimulus ports read FIFOREADY and the controls read back" {
    var unit = enabled();
    try std.testing.expectEqual(@as(?u32, itm.fifo_ready), unit.peek(itm.offsets.stim0));
    try std.testing.expectEqual(@as(?u32, itm.fifo_ready), unit.peek(31 * 4));
    try std.testing.expectEqual(@as(?u32, null), unit.peek(32 * 4));
    try std.testing.expectEqual(@as(?u32, null), unit.peek(2));
    try std.testing.expectEqual(@as(?u32, 0xFFFF_FFFF), unit.peek(itm.offsets.ter));
    _ = unit.write(itm.offsets.tcr, itm.tcr_bits.itmena | itm.tcr_bits.busy, 4);
    try std.testing.expectEqual(@as(?u32, itm.tcr_bits.itmena), unit.peek(itm.offsets.tcr));
    try std.testing.expect(!unit.write(0x100, 1, 4));
}

test "port 0 keeps the bytes each store carries" {
    var unit = enabled();
    _ = unit.write(itm.offsets.stim0, 'H', 1);
    _ = unit.write(itm.offsets.stim0, 'i' | (@as(u32, '!') << 8), 2);
    _ = unit.write(itm.offsets.stim0, 0x0A, 1);
    try std.testing.expectEqualStrings("Hi!\n", unit.output());
    unit.clear();
    try std.testing.expectEqualStrings("", unit.output());
}

test "nothing is kept with ITMENA clear or the port disabled" {
    var unit = itm.Itm{};
    _ = unit.write(itm.offsets.ter, 1, 4);
    _ = unit.write(itm.offsets.stim0, 'x', 1);
    _ = unit.write(itm.offsets.tcr, itm.tcr_bits.itmena, 4);
    _ = unit.write(itm.offsets.ter, 0b10, 4);
    _ = unit.write(itm.offsets.stim0, 'y', 1);
    _ = unit.write(4, 'z', 1);
    try std.testing.expectEqualStrings("", unit.output());
    try std.testing.expectEqual(@as(usize, 1), unit.other_ports);
}

test "text past the capacity is counted as dropped" {
    var unit = enabled();
    for (0..itm.limits.capacity + 3) |_| {
        _ = unit.write(itm.offsets.stim0, '.', 1);
    }
    try std.testing.expectEqual(itm.limits.capacity, unit.output().len);
    try std.testing.expectEqual(@as(usize, 3), unit.dropped);
}

fn sent(unit: *itm.Itm, text: []const u8) void {
    for (text) |byte| {
        _ = unit.write(itm.offsets.stim0, byte, 1);
    }
}

test "flush writes complete lines and keeps the unfinished one" {
    var unit = enabled();
    sent(&unit, "boot ok\r\nticks=3\nhalf");
    var buffer: [128]u8 = undefined;
    var stream: std.Io.Writer = .fixed(&buffer);
    try unit.flush(&stream, false);
    try std.testing.expectEqualStrings("itm: boot ok\nitm: ticks=3\n", stream.buffered());
    try std.testing.expectEqualStrings("half", unit.output());
    sent(&unit, " done");
    stream.end = 0;
    try unit.flush(&stream, true);
    try std.testing.expectEqualStrings("itm: half done\n", stream.buffered());
    try std.testing.expectEqualStrings("", unit.output());
}

test "flush says how much was dropped and writes a full line out" {
    var unit = enabled();
    for (0..itm.limits.capacity + 2) |_| {
        _ = unit.write(itm.offsets.stim0, 'a', 1);
    }
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try unit.flush(&counter.writer, false);
    try std.testing.expectEqual(
        @as(u64, itm.limits.capacity + 6 + "itm: (2 characters dropped)\n".len),
        counter.fullCount(),
    );
    try std.testing.expectEqual(@as(usize, 0), unit.output().len);
    try std.testing.expectEqual(@as(usize, 0), unit.dropped);
}

test "flush trims trailing CR on unfinished line and compacts emitted lines on write error" {
    var unit = enabled();
    sent(&unit, "ok\nsecond\r");
    var tiny: [8]u8 = undefined;
    var short_stream: std.Io.Writer = .fixed(&tiny);
    try std.testing.expectError(error.WriteFailed, unit.flush(&short_stream, true));
    try std.testing.expectEqualStrings("itm: ok\n", short_stream.buffered());
    // First line was already compacted so retrying flush emits only the second line without CR.
    var full: [64]u8 = undefined;
    var stream: std.Io.Writer = .fixed(&full);
    try unit.flush(&stream, true);
    try std.testing.expectEqualStrings("itm: second\n", stream.buffered());
    try std.testing.expectEqualStrings("", unit.output());
}
