//! Text for MVE fused vector arithmetic, per DDI0553 B5.
const Instr = @import("../../../instr.zig").Instr;
const mve_int = @import("../../../ops/mve/int/int.zig");
const ops = @import("../../../ops/mve/float/fma.zig");
const text = @import("../../text.zig");

const v81m = @import("../../test_v81m.zig");

pub fn print(instr: Instr, out: *text.Text) void {
    printPredicated(instr, out, "");
}

pub fn printPredicated(instr: Instr, out: *text.Text, suffix: []const u8) void {
    const op = ops.which(instr) orelse return;
    const mnemonic = if (op == .fms) "vfms" else "vfma";
    const width = if (instr.hw1 >> 4 & 1 == 1) "f16" else "f32";
    const r = mve_int.regs(instr);
    out.put("{s}{s}.{s} q{d}, q{d}, q{d}", .{ mnemonic, suffix, width, r[0], r[1], r[2] });
}

test "fused arithmetic prints operation and F16/F32 width" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xEF02, .hw2 = 0x0C54, .text = "vfma.f32 q0, q1, q2" },
        .{ .hw1 = 0xEF22, .hw2 = 0x0C54, .text = "vfms.f32 q0, q1, q2" },
        .{ .hw1 = 0xEF38, .hw2 = 0x6C52, .text = "vfms.f16 q3, q4, q1" },
    });
}

test "fused arithmetic receives VPT T suffix" {
    try v81m.expectPredicated(.{ .hw1 = 0xEF02, .hw2 = 0x0C54, .text = "" }, "vfmat.f32 q0, q1, q2");
}
