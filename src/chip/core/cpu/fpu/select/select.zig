//! VSEL from the Arm ARM (DDI0553): pick one of two registers on a
//! condition over the APSR flags. The encoding's two cc bits name EQ, VS,
//! GE or GT. The chosen value is moved as raw bits, so a NaN, signalling
//! or not, passes through untouched and no FPSCR flag is ever raised.

const std = @import("std");

pub const vectors = @import("vectors.zig");

/// The four conditions VSEL encodes, by their cc field.
pub const Cond = enum(u2) { eq = 0b00, vs = 0b01, ge = 0b10, gt = 0b11 };

/// ConditionPassed for a VSEL condition. `nzcv` holds N in bit 3, then Z,
/// C, and V in bit 0.
pub fn passed(cond: Cond, nzcv: u4) bool {
    const n = nzcv >> 3 & 1;
    const z = nzcv >> 2 & 1;
    const v = nzcv & 1;
    return switch (cond) {
        .eq => z == 1,
        .vs => v == 1,
        .ge => n == v,
        .gt => z == 0 and n == v,
    };
}

/// The VSEL result: `a` (Sn/Dn) when the condition holds, else `b`.
pub fn select(comptime B: type, cond: Cond, nzcv: u4, a: B, b: B) B {
    return if (passed(cond, nzcv)) a else b;
}

const test_select = @This();

test "the cc field values match the encoding" {
    try std.testing.expectEqual(@as(u2, 0b00), @backingInt(test_select.Cond.eq));
    try std.testing.expectEqual(@as(u2, 0b01), @backingInt(test_select.Cond.vs));
    try std.testing.expectEqual(@as(u2, 0b10), @backingInt(test_select.Cond.ge));
    try std.testing.expectEqual(@as(u2, 0b11), @backingInt(test_select.Cond.gt));
}

test "C never changes the outcome" {
    inline for (.{ test_select.Cond.eq, test_select.Cond.vs, test_select.Cond.ge, test_select.Cond.gt }) |cond| {
        var nzcv: u4 = 0;
        while (true) : (nzcv += 1) {
            try std.testing.expectEqual(test_select.passed(cond, nzcv), test_select.passed(cond, nzcv ^ 0b0010));
            if (nzcv == 15) break;
        }
    }
}

test "GT is GE without Z" {
    var nzcv: u4 = 0;
    while (true) : (nzcv += 1) {
        const z = nzcv & 0b0100 != 0;
        try std.testing.expectEqual(test_select.passed(.ge, nzcv) and !z, test_select.passed(.gt, nzcv));
        if (nzcv == 15) break;
    }
}

test {
    _ = vectors;
}
