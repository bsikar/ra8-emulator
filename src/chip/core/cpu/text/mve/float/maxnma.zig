//! Text for MVE absolute maxnum/minnum accumulation, per DDI0553 B5.
const Instr = @import("../../../instr.zig").Instr;
const ops = @import("../../../ops/mve/float/maxnma.zig");
const text = @import("../../text.zig");

const v81m = @import("../../test_v81m.zig");

pub fn print(instr: Instr, out: *text.Text) void {
    printPredicated(instr, out, "");
}

pub fn printPredicated(instr: Instr, out: *text.Text, suffix: []const u8) void {
    const op = ops.which(instr) orelse return;
    const mnemonic = if (op == .min) "vminnma" else "vmaxnma";
    const width = if (instr.hw1 >> 12 & 1 == 1) "f16" else "f32";
    const qd: u3 = @intCast(instr.hw2 >> 13 & 7);
    const qm: u3 = @intCast(instr.hw2 >> 1 & 7);
    out.put("{s}{s}.{s} q{d}, q{d}", .{ mnemonic, suffix, width, qd, qm });
}

test "maxnma prints operation and width" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xEE3F, .hw2 = 0x0E81, .text = "vmaxnma.f32 q0, q0" },
        .{ .hw1 = 0xEE3F, .hw2 = 0x1E81, .text = "vminnma.f32 q0, q0" },
        .{ .hw1 = 0xFE3F, .hw2 = 0x0E81, .text = "vmaxnma.f16 q0, q0" },
    });
}

test "maxnma receives VPT T suffix" {
    try v81m.expectPredicated(.{ .hw1 = 0xEE3F, .hw2 = 0x0E81, .text = "" }, "vmaxnmat.f32 q0, q0");
}
