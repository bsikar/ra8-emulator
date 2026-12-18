//! Text for MVE vector maxnum/minnum, per DDI0553 B5.
const Instr = @import("../../../instr.zig").Instr;
const mve_int = @import("../../../ops/mve/int/int.zig");
const ops = @import("../../../ops/mve/float/maxnm.zig");
const text = @import("../../text.zig");

const v81m = @import("../../test_v81m.zig");

pub fn print(instr: Instr, out: *text.Text) void {
    printPredicated(instr, out, "");
}

pub fn printPredicated(instr: Instr, out: *text.Text, suffix: []const u8) void {
    const op = ops.which(instr) orelse return;
    const mnemonic = if (op == .min) "vminnm" else "vmaxnm";
    const width = if (instr.hw1 >> 4 & 1 == 1) "f16" else "f32";
    const r = mve_int.regs(instr);
    out.put("{s}{s}.{s} q{d}, q{d}, q{d}", .{ mnemonic, suffix, width, r[0], r[1], r[2] });
}

test "vector maxnum prints operation and lane type" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xFF02, .hw2 = 0x0F54, .text = "vmaxnm.f32 q0, q1, q2" },
        .{ .hw1 = 0xFF22, .hw2 = 0x0F54, .text = "vminnm.f32 q0, q1, q2" },
        .{ .hw1 = 0xFF12, .hw2 = 0x0F54, .text = "vmaxnm.f16 q0, q1, q2" },
    });
}

test "vector maxnum receives VPT T suffix" {
    try v81m.expectPredicated(.{ .hw1 = 0xFF02, .hw2 = 0x0F54, .text = "" }, "vmaxnmt.f32 q0, q1, q2");
}
