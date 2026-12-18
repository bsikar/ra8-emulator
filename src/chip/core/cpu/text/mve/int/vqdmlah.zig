//! Text for MVE doubling multiply-accumulate by scalar, per DDI0553 B5.
const Instr = @import("../../../instr.zig").Instr;
const ops = @import("../../../ops/mve/int/vqdmlah.zig");
const text = @import("../../text.zig");

const v81m = @import("../../test_v81m.zig");

const sizes = [_][]const u8{ "8", "16", "32" };

pub fn print(instr: Instr, out: *text.Text) void {
    printPredicated(instr, out, "");
}

pub fn printPredicated(instr: Instr, out: *text.Text, suffix: []const u8) void {
    const form = ops.formOf(instr) orelse return;
    const mnemonic: []const u8 = if (form.scalar_addend)
        (if (form.round)
            "vqrdmlash"
        else
            "vqdmlash")
    else if (form.round)
        "vqrdmlah"
    else
        "vqdmlah";
    const qda: u3 = @intCast(instr.hw2 >> 13);
    const qn: u3 = @intCast(instr.hw1 >> 1 & 7);
    const rm = text.names[instr.hw2 & 15];
    out.put("{s}{s}.s{s} q{d}, q{d}, {s}", .{ mnemonic, suffix, sizes[(instr.hw1 >> 4) & 3], qda, qn, rm });
}

test "VQDMLAH family prints scalar-add and rounding variants" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xEE02, .hw2 = 0x0E62, .text = "vqdmlah.s8 q0, q1, r2" },
        .{ .hw1 = 0xEE12, .hw2 = 0x0E42, .text = "vqrdmlah.s16 q0, q1, r2" },
        .{ .hw1 = 0xEE22, .hw2 = 0x1E62, .text = "vqdmlash.s32 q0, q1, r2" },
        .{ .hw1 = 0xEE0C, .hw2 = 0xFE4C, .text = "vqrdmlash.s8 q7, q6, ip" },
    });
}

test "VQDMLAH receives VPT T suffix" {
    try v81m.expectPredicated(.{ .hw1 = 0xEE02, .hw2 = 0x0E62, .text = "" }, "vqdmlaht.s8 q0, q1, r2");
}
