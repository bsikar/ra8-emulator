//! Text for MVE complex add, per DDI0553 B5.
const Instr = @import("../../../instr.zig").Instr;
const mve_int = @import("../../../ops/mve/int/int.zig");
const ops = @import("../../../ops/mve/float/vcadd.zig");
const text = @import("../../text.zig");

const v81m = @import("../../test_v81m.zig");

pub fn print(instr: Instr, out: *text.Text) void {
    printPredicated(instr, out, "");
}

pub fn printPredicated(instr: Instr, out: *text.Text, suffix: []const u8) void {
    if (!ops.claims(instr)) return;
    const r = mve_int.regs(instr);
    const width = if (instr.hw1 >> 4 & 1 == 1) "f32" else "f16";
    const rotation: u32 = if (instr.hw1 >> 8 & 1 == 1) 270 else 90;
    out.put("vcadd{s}.{s} q{d}, q{d}, q{d}, #{d}", .{ suffix, width, r[0], r[1], r[2], rotation });
}

test "complex add prints 90 and 270 degree rotations" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xFC92, .hw2 = 0x0844, .text = "vcadd.f32 q0, q1, q2, #90" },
        .{ .hw1 = 0xFD92, .hw2 = 0x0844, .text = "vcadd.f32 q0, q1, q2, #270" },
    });
}

test "complex add receives VPT T suffix" {
    try v81m.expectPredicated(.{ .hw1 = 0xFC92, .hw2 = 0x0844, .text = "" }, "vcaddt.f32 q0, q1, q2, #90");
}
