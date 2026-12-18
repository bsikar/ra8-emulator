//! Text for MVE VABS/VNEG, per DDI0553 B5.
const Instr = @import("../../../instr.zig").Instr;
const ops = @import("../../../ops/mve/float/unary.zig");
const text = @import("../../text.zig");

const v81m = @import("../../test_v81m.zig");

pub fn print(instr: Instr, out: *text.Text) void {
    printPredicated(instr, out, "");
}

pub fn printPredicated(instr: Instr, out: *text.Text, suffix: []const u8) void {
    const f = ops.fields(instr) orelse return;
    const mnemonic = if (f.op == .abs) "vabs" else "vneg";
    const width = if (f.size == .half) "f16" else "f32";
    out.put("{s}{s}.{s} q{d}, q{d}", .{ mnemonic, suffix, width, f.qd, f.qm });
}

test "floating unary operations print F16/F32 widths" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xFFB9, .hw2 = 0x0742, .text = "vabs.f32 q0, q1" },
        .{ .hw1 = 0xFFB9, .hw2 = 0x07C2, .text = "vneg.f32 q0, q1" },
        .{ .hw1 = 0xFFB5, .hw2 = 0x0742, .text = "vabs.f16 q0, q1" },
    });
}

test "floating unary receives VPT T suffix" {
    try v81m.expectPredicated(.{ .hw1 = 0xFFB9, .hw2 = 0x0742, .text = "" }, "vabst.f32 q0, q1");
}
