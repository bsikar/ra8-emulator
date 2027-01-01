//! What `--audio-out` (RA8EMU-570) hears from an SSIE channel: every sample
//! the transmitter shifts out, handed to a listener as it goes, and the
//! stream's shape as SSICR states it.
//!
//! The tap sits on the shift, not on the store. A sample staged with TEN
//! clear reaches the listener when TEN drains it, and a store too narrow to
//! carry a sample never reaches it, matching what the report counts as
//! transmitted. The tap carries no time; the listener reads virtual time
//! from the board when it is called.
//!
//! SSICR fields, from ra8_hal/regs/ssie.zig and ra8_hal/ssie.zig on the firmware tree
//! (HUM Ch 46.2.1, p 3056 to 3058):
//! - DWL[21:19] is the data word: 8, 16, 18, 20, 22, 24 or 32 significant
//!   bits. 111b is prohibited, so it gives no shape.
//! - FRM[23:22] is words per frame: 2 for I2S, then 4, 6 or 8 for TDM.
//! - PDTA[9] set means the sample sits right-justified in the SSIFTDR word
//!   (the driver's right-justified format); clear means it sits at the top.
//!
//! NOT MODELLED: monaural mode. That is SSIOFR.OMOD, which this model only
//! shadows, so a monaural stream reads here as I2S with two words per frame.

const std = @import("std");

const chip_root = @import("../../root.zig");

/// A listener for shifted-out samples.
pub const Tap = struct {
    context: *anyopaque,
    sample: *const fn (context: *anyopaque, word: u32) void,

    pub fn call(self: Tap, word: u32) void {
        self.sample(self.context, word);
    }
};

pub const max_listeners: usize = 8;
pub const Error = error{ListenersFull};

/// Bounded fan-out registry for SSIE transmit sample taps (RA8EMU-1594).
pub const FanOut = struct {
    slots: [max_listeners]?Tap = @splat(null),

    pub fn add(self: *FanOut, listener: Tap) Error!void {
        for (self.slots) |slot| {
            const held = slot orelse continue;
            if (held.context == listener.context and held.sample == listener.sample) return;
        }
        for (&self.slots) |*slot| {
            if (slot.* == null) {
                slot.* = listener;
                return;
            }
        }
        return Error.ListenersFull;
    }

    pub fn remove(self: *FanOut, listener: Tap) bool {
        for (&self.slots) |*slot| {
            const held = slot.* orelse continue;
            if (held.context == listener.context and held.sample == listener.sample) {
                slot.* = null;
                return true;
            }
        }
        return false;
    }

    pub fn contains(self: *const FanOut, listener: Tap) bool {
        for (self.slots) |slot| {
            const held = slot orelse continue;
            if (held.context == listener.context and held.sample == listener.sample) return true;
        }
        return false;
    }

    pub fn count(self: *const FanOut) usize {
        var n: usize = 0;
        for (self.slots) |slot| {
            if (slot != null) n += 1;
        }
        return n;
    }

    pub fn isEmpty(self: *const FanOut) bool {
        for (self.slots) |slot| {
            if (slot != null) return false;
        }
        return true;
    }

    pub fn clear(self: *FanOut) void {
        self.slots = @splat(null);
    }

    pub fn call(self: *const FanOut, word: u32) void {
        for (self.slots) |slot| {
            if (slot) |held| held.call(word);
        }
    }
};

/// A supplier for received samples read from SSIFRDR while REN is enabled.
pub const RxSource = struct {
    context: *anyopaque,
    nextFn: *const fn (context: *anyopaque) u32,

    pub fn next(self: RxSource) u32 {
        return self.nextFn(self.context);
    }
};

/// The stream as SSICR describes it.
pub const Shape = struct {
    data_bits: u6,
    channels: u4,
    right_justified: bool,

    /// The significant bits of one SSIFTDR word, moved down to bit 0.
    pub fn value(self: Shape, word: u32) u32 {
        if (self.data_bits == 0) return 0;
        if (self.data_bits >= 32) return word;
        const bits: u5 = @intCast(self.data_bits);
        if (self.right_justified) return word & ((@as(u32, 1) << bits) - 1);
        return word >> @intCast(32 - @as(u6, bits));
    }

    /// Normalize one SSIFTDR word (`1..32` significant bits) into signed 16-bit PCM.
    /// Out-of-range widths (`0` or `> 32`) return silence (`0`).
    pub fn toI16(self: Shape, word: u32) i16 {
        if (self.data_bits == 0 or self.data_bits > 32) return 0;
        const raw = self.value(word);
        const shifted: u16 = if (self.data_bits < 16)
            @truncate(raw << @intCast(16 - self.data_bits))
        else if (self.data_bits > 16)
            @truncate(raw >> @intCast(self.data_bits - 16))
        else
            @truncate(raw);
        return @bitCast(shifted);
    }
};

pub const dwl_shift: u5 = 19;
pub const frm_shift: u5 = 22;
pub const pdta: u32 = 1 << 9;

const data_bits = [_]u6{ 8, 16, 18, 20, 22, 24, 32 };
const frame_words = [_]u4{ 2, 4, 6, 8 };

/// The shape SSICR names, or null for the prohibited DWL encoding.
pub fn shape(ssicr: u32) ?Shape {
    const dwl: usize = (ssicr >> dwl_shift) & 0x7;
    if (dwl >= data_bits.len) return null;
    return .{
        .data_bits = data_bits[dwl],
        .channels = frame_words[(ssicr >> frm_shift) & 0x3],
        .right_justified = ssicr & pdta != 0,
    };
}

const ssie = chip_root.periph.ssie;

const tap = ssie.tap;

const ch0 = ssie.channelAddress(0);

const Heard = struct {
    words: [8]u32 = undefined,
    count: usize = 0,

    fn hear(context: *anyopaque, word: u32) void {
        const self: *Heard = @ptrCast(@alignCast(context));
        self.words[self.count] = word;
        self.count += 1;
    }

    fn listener(self: *Heard) tap.Tap {
        return .{ .context = self, .sample = hear };
    }
};

fn test_ssicr(dwl: u32, frm: u32, right: bool) u32 {
    return (dwl << tap.dwl_shift) | (frm << tap.frm_shift) | (if (right) tap.pdta else 0);
}

test "DWL names the data word, and its prohibited encoding gives no shape" {
    const bits = [_]u6{ 8, 16, 18, 20, 22, 24, 32 };
    for (bits, 0..) |want, dwl| {
        const got = tap.shape(test_ssicr(@intCast(dwl), 0, false)) orelse return error.NoShape;
        try std.testing.expectEqual(want, got.data_bits);
    }
    try std.testing.expectEqual(@as(?tap.Shape, null), tap.shape(test_ssicr(7, 0, false)));
}

test "FRM names the words per frame: I2S two, TDM four, six, eight" {
    const words = [_]u4{ 2, 4, 6, 8 };
    for (words, 0..) |want, frm| {
        const got = tap.shape(test_ssicr(1, @intCast(frm), false)) orelse return error.NoShape;
        try std.testing.expectEqual(want, got.channels);
    }
}

test "PDTA picks where the sample sits in the word" {
    const left = tap.shape(test_ssicr(1, 0, false)).?;
    const right = tap.shape(test_ssicr(1, 0, true)).?;
    try std.testing.expect(!left.right_justified and right.right_justified);
    try std.testing.expectEqual(@as(u32, 0xABCD), left.value(0xABCD_1234));
    try std.testing.expectEqual(@as(u32, 0x1234), right.value(0xABCD_1234));
    const twenty = tap.shape(test_ssicr(3, 0, false)).?;
    try std.testing.expectEqual(@as(u32, 0xABCD1), twenty.value(0xABCD_1234));
    const full = tap.shape(test_ssicr(6, 0, false)).?;
    try std.testing.expectEqual(@as(u32, 0xABCD_1234), full.value(0xABCD_1234));
}

test "the listener hears each sample shifted out with TEN set, in order" {
    var block = ssie.Ssie.init();
    var heard: Heard = .{};
    try block.channels[0].addListener(heard.listener());
    block.write(ch0 + ssie.off_ssicr, 4, ssie.field.ten);
    block.write(ch0 + ssie.off_ssiftdr, 4, 0x1111);
    block.write(ch0 + ssie.off_ssiftdr, 4, 0x2222);
    try std.testing.expectEqualSlices(u32, &.{ 0x1111, 0x2222 }, heard.words[0..heard.count]);
}

test "staged samples reach the listener when TEN drains them, not before" {
    var block = ssie.Ssie.init();
    var heard: Heard = .{};
    try block.channels[0].addListener(heard.listener());
    block.write(ch0 + ssie.off_ssiftdr, 4, 0x0AAA);
    block.write(ch0 + ssie.off_ssiftdr, 4, 0x0BBB);
    try std.testing.expectEqual(@as(usize, 0), heard.count);
    block.write(ch0 + ssie.off_ssicr, 4, ssie.field.ten);
    try std.testing.expectEqualSlices(u32, &.{ 0x0AAA, 0x0BBB }, heard.words[0..heard.count]);
}

test "a store too narrow to carry a sample is never heard" {
    var block = ssie.Ssie.init();
    var heard: Heard = .{};
    try block.channels[0].addListener(heard.listener());
    block.write(ch0 + ssie.off_ssicr, 4, ssie.field.ten);
    block.write(ch0 + ssie.off_ssiftdr, 2, 0x7777);
    try std.testing.expectEqual(@as(usize, 0), heard.count);
    try std.testing.expectEqual(@as(u32, 1), block.channels[0].narrow_writes);
}

test "Shape.value handles zero and over-32 data_bits without shift panic" {
    const zero = tap.Shape{ .data_bits = 0, .channels = 2, .right_justified = false };
    try std.testing.expectEqual(@as(u32, 0), zero.value(0xDEAD_BEEF));
    try std.testing.expectEqual(@as(i16, 0), zero.toI16(0xFFFF_FFFF));
    const wide = tap.Shape{ .data_bits = 40, .channels = 2, .right_justified = true };
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), wide.value(0xDEAD_BEEF));
    try std.testing.expectEqual(@as(i16, 0), wide.toI16(0xFFFF_FFFF));
}

test "Shape.toI16 normalizes 8, 16, 24, and 32-bit SSIE words to signed PCM" {
    const s8_rj: tap.Shape = .{ .data_bits = 8, .channels = 2, .right_justified = true };
    try std.testing.expectEqual(@as(i16, 0x7F00), s8_rj.toI16(0x0000_007F));
    const s16_rj: tap.Shape = .{ .data_bits = 16, .channels = 2, .right_justified = true };
    try std.testing.expectEqual(@as(i16, 0x1234), s16_rj.toI16(0x0000_1234));
    try std.testing.expectEqual(@as(i16, -2), s16_rj.toI16(0x0000_FFFE));
    const s24_lj: tap.Shape = .{ .data_bits = 24, .channels = 2, .right_justified = false };
    try std.testing.expectEqual(@as(i16, 0x5678), s24_lj.toI16(0x5678_9A00));
    const s32: tap.Shape = .{ .data_bits = 32, .channels = 2, .right_justified = false };
    try std.testing.expectEqual(@as(i16, -1), s32.toI16(0xFFFF_0000));
}

test "SSIE channel fans out samples to multiple listeners, supports remove, and errors when full" {
    var block = ssie.Ssie.init();
    var sinks: [tap.max_listeners + 1]Heard = @splat(.{});
    for (0..tap.max_listeners) |i| {
        try block.channels[0].addListener(sinks[i].listener());
    }
    try std.testing.expectError(
        tap.Error.ListenersFull,
        block.channels[0].addListener(sinks[tap.max_listeners].listener()),
    );

    block.write(ch0 + ssie.off_ssicr, 4, ssie.field.ten);
    block.write(ch0 + ssie.off_ssiftdr, 4, 0xCAFE_0001);
    for (sinks[0..tap.max_listeners]) |s| {
        try std.testing.expectEqual(@as(usize, 1), s.count);
        try std.testing.expectEqual(@as(u32, 0xCAFE_0001), s.words[0]);
    }
    try std.testing.expectEqual(@as(usize, 0), sinks[tap.max_listeners].count);

    try std.testing.expect(block.channels[0].removeListener(sinks[0].listener()));
    try block.channels[0].addListener(sinks[tap.max_listeners].listener());
    block.write(ch0 + ssie.off_ssiftdr, 4, 0xCAFE_0002);
    try std.testing.expectEqual(@as(usize, 1), sinks[0].count);
    try std.testing.expectEqual(@as(usize, 1), sinks[tap.max_listeners].count);
    try std.testing.expectEqual(@as(u32, 0xCAFE_0002), sinks[tap.max_listeners].words[0]);
}
