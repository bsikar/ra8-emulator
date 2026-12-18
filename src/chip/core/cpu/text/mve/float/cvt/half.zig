//! Text for MVE F16/F32 narrowing and widening, per DDI0553 C2.4.327.
const Instr = @import("../../../../instr.zig").Instr;
const ops = @import("../../../../ops/mve/float/cvt/half.zig");
const text = @import("../../../text.zig");

const v81m = @import("../../../test_v81m.zig");

pub fn print(instr: Instr, out: *text.Text) void {
    printPredicated(instr, out, "");
}

pub fn printPredicated(instr: Instr, out: *text.Text, suffix: []const u8) void {
    const f = ops.fields(instr) orelse return;
    const mnemonic = if (f.top) "vcvtt" else "vcvtb";
    const types = if (f.widen) ".f32.f16" else ".f16.f32";
    out.put("{s}{s}{s} q{d}, q{d}", .{ mnemonic, suffix, types, f.qd, f.qm });
}

test "conversion receives VPT T suffix" {
    try v81m.expectPredicated(.{ .hw1 = 0xEE3F, .hw2 = 0x0E03, .text = "" }, "vcvtbt.f16.f32 q0, q1");
}

test "VCVTB and VCVTT print narrowing and widening types" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xEE3F, .hw2 = 0x0E03, .text = "vcvtb.f16.f32 q0, q1" },
        .{ .hw1 = 0xEE3F, .hw2 = 0x1E03, .text = "vcvtt.f16.f32 q0, q1" },
        .{ .hw1 = 0xFE3F, .hw2 = 0x0E03, .text = "vcvtb.f32.f16 q0, q1" },
        .{ .hw1 = 0xFE3F, .hw2 = 0xFE0D, .text = "vcvtt.f32.f16 q7, q6" },
    });
}
