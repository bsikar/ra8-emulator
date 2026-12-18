//! Text for MVE complex multiply, per DDI0553 B5.
const Instr = @import("../../../instr.zig").Instr;
const mve_int = @import("../../../ops/mve/int/int.zig");
const ops = @import("../../../ops/mve/float/vcmul.zig");
const text = @import("../../text.zig");

const v81m = @import("../../test_v81m.zig");

pub fn print(instr: Instr, out: *text.Text) void {
    printPredicated(instr, out, "");
}

pub fn printPredicated(instr: Instr, out: *text.Text, suffix: []const u8) void {
    if (!ops.claims(instr)) return;
    const r = mve_int.regs(instr);
    const width = if (instr.hw1 >> 12 & 1 == 1) "f32" else "f16";
    const rotation: u32 = @as(u32, ops.rotation(instr)) * 90;
    out.put("vcmul{s}.{s} q{d}, q{d}, q{d}, #{d}", .{ suffix, width, r[0], r[1], r[2], rotation });
}

test "complex multiply prints all rotations" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xFE32, .hw2 = 0x0E04, .text = "vcmul.f32 q0, q1, q2, #0" },
        .{ .hw1 = 0xFE32, .hw2 = 0x0E05, .text = "vcmul.f32 q0, q1, q2, #90" },
        .{ .hw1 = 0xFE32, .hw2 = 0x1E04, .text = "vcmul.f32 q0, q1, q2, #180" },
        .{ .hw1 = 0xFE32, .hw2 = 0x1E05, .text = "vcmul.f32 q0, q1, q2, #270" },
    });
}

test "complex multiply receives VPT T suffix" {
    try v81m.expectPredicated(.{ .hw1 = 0xFE32, .hw2 = 0x0E04, .text = "" }, "vcmult.f32 q0, q1, q2, #0");
}
