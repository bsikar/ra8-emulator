//! Text for MVE complex multiply accumulate, per DDI0553 B5.
const Instr = @import("../../../instr.zig").Instr;
const mve_int = @import("../../../ops/mve/int/int.zig");
const ops = @import("../../../ops/mve/float/vcmla.zig");
const text = @import("../../text.zig");

const v81m = @import("../../test_v81m.zig");

pub fn print(instr: Instr, out: *text.Text) void {
    printPredicated(instr, out, "");
}

pub fn printPredicated(instr: Instr, out: *text.Text, suffix: []const u8) void {
    if (!ops.claims(instr)) return;
    const r = mve_int.regs(instr);
    const width = if (instr.hw1 >> 4 & 1 == 1) "f32" else "f16";
    const rotation: u32 = @as(u32, @intCast(instr.hw1 >> 7 & 3)) * 90;
    out.put("vcmla{s}.{s} q{d}, q{d}, q{d}, #{d}", .{ suffix, width, r[0], r[1], r[2], rotation });
}

test "complex multiply accumulate prints all rotations" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xFC32, .hw2 = 0x0844, .text = "vcmla.f32 q0, q1, q2, #0" },
        .{ .hw1 = 0xFCB2, .hw2 = 0x0844, .text = "vcmla.f32 q0, q1, q2, #90" },
        .{ .hw1 = 0xFD32, .hw2 = 0x0844, .text = "vcmla.f32 q0, q1, q2, #180" },
        .{ .hw1 = 0xFDB2, .hw2 = 0x0844, .text = "vcmla.f32 q0, q1, q2, #270" },
    });
}

test "complex multiply accumulate receives VPT T suffix" {
    try v81m.expectPredicated(.{ .hw1 = 0xFC32, .hw2 = 0x0844, .text = "" }, "vcmlat.f32 q0, q1, q2, #0");
}
