//! Text for vector saturating and pairwise integer operations, per DDI0553 B5.
const std = @import("std");

const Instr = @import("../../../instr.zig").Instr;
const mve_int = @import("../../../ops/mve/int/int.zig");
const ops = @import("../../../ops/mve/int/pair.zig");
const text = @import("../../text.zig");

const chip_root = @import("../../../../../root.zig");
const v81m = @import("../../test_v81m.zig");

const sizes = [_][]const u8{ "8", "16", "32" };

fn mnemonic(instr: Instr) []const u8 {
    const tail = instr.hw2 & mve_int.encodings.hw2_mask;
    if (tail == ops.encodings.vqadd) return "vqadd";
    if (tail == ops.encodings.vqsub) return "vqsub";
    if (tail == ops.encodings.vhadd) return "vhadd";
    if (tail == ops.encodings.vrhadd) return "vrhadd";
    if (tail == ops.encodings.vhsub) return "vhsub";
    if (tail == ops.encodings.vmax) return "vmax";
    if (tail == ops.encodings.vmin) return "vmin";
    return "vabd";
}

pub fn print(instr: Instr, out: *text.Text) void {
    printPredicated(instr, out, "");
}

pub fn printPredicated(instr: Instr, out: *text.Text, suffix: []const u8) void {
    const r = mve_int.regs(instr);
    const size = (instr.hw1 >> 4) & 3;
    const signedness = if (instr.hw1 >> 12 & 1 == 1) "u" else "s";
    out.put("{s}{s}.{s}{s} q{d}, q{d}, q{d}", .{ mnemonic(instr), suffix, signedness, sizes[size], r[0], r[1], r[2] });
}

const test_Instr = chip_root.core.cpu.instr.Instr;

const disasm = chip_root.core.cpu.decode.text.disasm;

test "saturating and pairwise integer operations print mnemonic, type, and Q registers" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xEF02, .hw2 = 0x0054, .text = "vqadd.s8 q0, q1, q2" },
        .{ .hw1 = 0xFF02, .hw2 = 0x0254, .text = "vqsub.u8 q0, q1, q2" },
        .{ .hw1 = 0xFF02, .hw2 = 0x0044, .text = "vhadd.u8 q0, q1, q2" },
        .{ .hw1 = 0xFF02, .hw2 = 0x0144, .text = "vrhadd.u8 q0, q1, q2" },
        .{ .hw1 = 0xEF02, .hw2 = 0x0244, .text = "vhsub.s8 q0, q1, q2" },
        .{ .hw1 = 0xEF02, .hw2 = 0x0644, .text = "vmax.s8 q0, q1, q2" },
        .{ .hw1 = 0xFF02, .hw2 = 0x0654, .text = "vmin.u8 q0, q1, q2" },
        .{ .hw1 = 0xEF02, .hw2 = 0x0744, .text = "vabd.s8 q0, q1, q2" },
    });
}

test "pairwise MVE instructions receive the VPT T/E suffix" {
    const vpst: test_Instr = .{ .address = 0x0200_0100, .hw1 = 0xFE71, .hw2 = 0x8F4D, .size = 4 };
    const add: test_Instr = .{ .address = 0x0200_0104, .hw1 = 0xEF02, .hw2 = 0x0054, .size = 4 };
    const sub: test_Instr = .{ .address = 0x0200_0108, .hw1 = 0xFF02, .hw2 = 0x0254, .size = 4 };
    var stream: disasm.Stream = .{};
    try std.testing.expectEqualStrings("vpste", stream.format(vpst).?.slice());
    try std.testing.expectEqualStrings("vqaddt.s8 q0, q1, q2", stream.format(add).?.slice());
    try std.testing.expectEqualStrings("vqsube.u8 q0, q1, q2", stream.format(sub).?.slice());
}
