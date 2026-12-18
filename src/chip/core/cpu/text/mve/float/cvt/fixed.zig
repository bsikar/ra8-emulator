//! Text for MVE fixed point and floating point conversion, per DDI0553 C2.4.325.
const Instr = @import("../../../../instr.zig").Instr;
const ops = @import("../../../../ops/mve/float/cvt/fixed.zig");
const text = @import("../../../text.zig");

const v81m = @import("../../../test_v81m.zig");

pub fn print(instr: Instr, out: *text.Text) void {
    printPredicated(instr, out, "");
}

pub fn printPredicated(instr: Instr, out: *text.Text, suffix: []const u8) void {
    const f = ops.fields(instr) orelse return;
    const float_type = if (f.size == .word) "f32" else "f16";
    const int_type = if (f.unsigned) (if (f.size == .word) "u32" else "u16") else if (f.size == .word) "s32" else "s16";
    const dst = if (f.to_fixed) int_type else float_type;
    const src = if (f.to_fixed) float_type else int_type;
    out.put("vcvt{s}.{s}.{s} q{d}, q{d}, #{d}", .{ suffix, dst, src, f.qd, f.qm, f.fbits });
}

test "conversion receives VPT T suffix" {
    try v81m.expectPredicated(.{ .hw1 = 0xEFBF, .hw2 = 0x0E52, .text = "" }, "vcvtt.f32.s32 q0, q1, #1");
}

test "fixed conversion prints direction, signedness, width and fraction bits" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xEFBF, .hw2 = 0x0E52, .text = "vcvt.f32.s32 q0, q1, #1" },
        .{ .hw1 = 0xEFB0, .hw2 = 0x0F52, .text = "vcvt.s32.f32 q0, q1, #16" },
        .{ .hw1 = 0xFFBD, .hw2 = 0xEF5C, .text = "vcvt.u32.f32 q7, q6, #3" },
        .{ .hw1 = 0xEFBF, .hw2 = 0x0C52, .text = "vcvt.f16.s16 q0, q1, #1" },
        .{ .hw1 = 0xEFB8, .hw2 = 0x4D58, .text = "vcvt.s16.f16 q2, q4, #8" },
        .{ .hw1 = 0xFFBE, .hw2 = 0x0D52, .text = "vcvt.u16.f16 q0, q1, #2" },
    });
}
