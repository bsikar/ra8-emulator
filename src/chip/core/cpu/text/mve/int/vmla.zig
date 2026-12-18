//! Text for MVE integer vector multiply accumulate by scalar, per DDI0553 B5.
const Instr = @import("../../../instr.zig").Instr;
const ops = @import("../../../ops/mve/int/vmla.zig");
const text = @import("../../text.zig");

const v81m = @import("../../test_v81m.zig");

const sizes = [_][]const u8{ "8", "16", "32" };

pub fn print(instr: Instr, out: *text.Text) void {
    printPredicated(instr, out, "");
}

pub fn printPredicated(instr: Instr, out: *text.Text, suffix: []const u8) void {
    const mnemonic = if (instr.hw2 & ops.encodings.hw2_mask == ops.encodings.vmlas) "vmlas" else "vmla";
    const qda: u3 = @intCast(instr.hw2 >> 13);
    const qn: u3 = @intCast(instr.hw1 >> 1 & 7);
    const rm = text.names[instr.hw2 & 15];
    out.put("{s}{s}.i{s} q{d}, q{d}, {s}", .{ mnemonic, suffix, sizes[(instr.hw1 >> 4) & 3], qda, qn, rm });
}

test "VMLA and VMLAS print integer widths and scalar registers" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xEE03, .hw2 = 0x0E42, .text = "vmla.i8 q0, q1, r2" },
        .{ .hw1 = 0xEE13, .hw2 = 0x1E42, .text = "vmlas.i16 q0, q1, r2" },
        .{ .hw1 = 0xEE2F, .hw2 = 0x0E4C, .text = "vmla.i32 q0, q7, ip" },
    });
}

test "VMLA receives VPT T suffix" {
    try v81m.expectPredicated(.{ .hw1 = 0xEE03, .hw2 = 0x0E42, .text = "" }, "vmlat.i8 q0, q1, r2");
}
