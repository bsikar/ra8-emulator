//! Physical pad capabilities shared by RA8P1 and RA8D2. The emulator has no
//! package selector: use the BGA289 non-MIPI GPIO superset (see pads.zig).
//! Reserved ISEL/ASEL bits read zero (HUM 20.2.5). Unsupported PSEL values
//! have unspecified behavior (20.6); retain them rather than invent a refusal.
const std = @import("std");

pub const pads = @import("pads.zig");

pub const field = struct {
    pub const pdr: u32 = 1 << 2;
    pub const isel: u32 = 1 << 14;
    pub const asel: u32 = 1 << 15;
};

pub const Pad = struct {
    present: bool = false,
    input: bool = false,
    output: bool = false,
    analog: bool = false,
    irq: ?u5 = null,
    functions: u32 = 0,

    pub fn supportsFunction(self: Pad, select: u5) bool {
        return self.functions & (@as(u32, 1) << select) != 0;
    }

    /// Input/output capability applies to both independent PDR write paths.
    /// Absent pads and input-only pads cannot drive; output-only pads cannot
    /// switch to input (none occur in the current RA8P1 table).
    pub fn direction(self: Pad, output: bool) bool {
        return self.present and self.output and (output or !self.input);
    }

    pub fn sanitize(self: Pad, value: u32) u32 {
        if (!self.present) return 0;
        var next = value;
        if (self.direction(value & field.pdr != 0)) next |= field.pdr else next &= ~field.pdr;
        if (self.irq == null) next &= ~field.isel;
        if (!self.analog) next &= ~field.asel;
        return next;
    }
};

/// Bounds are checked before arithmetic, including callers with large inputs.
pub fn get(port: u32, pin: u32) Pad {
    if (port > 13 or pin > 15) return .{};
    if ((port == 11 or port == 13) and pin > 7) return .{};
    const index = port * 16 + pin - (if (port >= 12) @as(u32, 8) else 0);
    const record = pads.records[index];
    return .{
        .present = true,
        .input = true,
        .output = record.output,
        .analog = record.analog,
        .irq = record.irq,
        .functions = record.functions,
    };
}

const caps = @This();

test "the BGA289 GPIO superset has 208 inputs and three input-only pads" {
    var present: usize = 0;
    var outputs: usize = 0;
    var irqs: usize = 0;
    for (0..15) |port| {
        for (0..16) |pin| {
            const pad = caps.get(@intCast(port), @intCast(pin));
            if (!pad.present) continue;
            present += 1;
            outputs += @intFromBool(pad.output);
            irqs += @intFromBool(pad.irq != null);
            try std.testing.expect(pad.input);
            try std.testing.expect(pad.supportsFunction(0));
        }
    }
    try std.testing.expectEqual(@as(usize, 208), present);
    try std.testing.expectEqual(@as(usize, 205), outputs);
    try std.testing.expectEqual(@as(usize, 207), irqs);
    for ([_]u32{ 0, 14, 15 }) |pin| {
        try std.testing.expect(!caps.get(2, pin).output);
    }
}

test "pad lookup rejects unbonded and overflowing coordinates" {
    const coordinates = [_][2]u32{
        .{ 11, 8 },
        .{ 13, 8 },
        .{ 14, 0 },
        .{ 0, 16 },
        .{ 0xFFFF_FFFF, 0 },
        .{ 0, 0xFFFF_FFFF },
    };
    for (coordinates) |at| {
        const pad = caps.get(at[0], at[1]);
        try std.testing.expect(!pad.present);
        try std.testing.expect(!pad.input and !pad.output and !pad.analog);
        try std.testing.expectEqual(@as(?u5, null), pad.irq);
        try std.testing.expectEqual(@as(u32, 0), pad.sanitize(0xFFFF_FFFF));
        try std.testing.expect(!pad.supportsFunction(0));
    }
}

test "known IRQ channels include switches clocks and the NMI-only pad" {
    try std.testing.expectEqual(@as(?u5, 13), caps.get(0, 9).irq);
    try std.testing.expectEqual(@as(?u5, 12), caps.get(0, 8).irq);
    try std.testing.expectEqual(@as(?u5, 31), caps.get(1, 15).irq);
    try std.testing.expectEqual(@as(?u5, 21), caps.get(2, 14).irq);
    try std.testing.expectEqual(@as(?u5, 20), caps.get(2, 15).irq);
    try std.testing.expectEqual(@as(?u5, null), caps.get(2, 0).irq);
    try std.testing.expectEqual(@as(?u5, 24), caps.get(6, 6).irq);
}

test "analog enables and PSEL values follow the per-pad tables" {
    try std.testing.expect(caps.get(0, 9).analog);
    try std.testing.expect(caps.get(5, 13).analog);
    try std.testing.expect(!caps.get(1, 12).analog);
    try std.testing.expect(caps.get(1, 12).supportsFunction(4)); // TXD0_A
    try std.testing.expect(caps.get(1, 12).supportsFunction(25)); // LCD_DATA10_A
    try std.testing.expect(!caps.get(1, 12).supportsFunction(5));
    try std.testing.expect(!caps.get(0, 9).supportsFunction(3));
    const enables = caps.field.isel | caps.field.asel;
    try std.testing.expectEqual(enables, caps.get(0, 9).sanitize(enables));
    try std.testing.expectEqual(caps.field.isel, caps.get(1, 12).sanitize(enables));
    try std.testing.expectEqual(@as(u32, 0), caps.get(2, 0).sanitize(enables));
    // Undefined PSEL encodings and direction stay visible; do not invent a refusal.
    try std.testing.expectEqual(@as(u32, 0x1F01_0004), caps.get(0, 9).sanitize(0x1F01_0004));
}

test "direction normalization handles input-only output-only and absent pads" {
    const input = caps.Pad{ .present = true, .input = true };
    const output = caps.Pad{ .present = true, .output = true };
    const both = caps.Pad{ .present = true, .input = true, .output = true };
    try std.testing.expect(!input.direction(true) and !input.direction(false));
    try std.testing.expect(output.direction(true) and output.direction(false));
    try std.testing.expect(both.direction(true) and !both.direction(false));
    try std.testing.expect(!caps.get(14, 0).direction(true));
    try std.testing.expectEqual(@as(u32, 0), input.sanitize(caps.field.pdr));
    try std.testing.expectEqual(caps.field.pdr, output.sanitize(0));
}

test {
    _ = pads;
}
