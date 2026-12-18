//! Text for MVE multiply high operations, per DDI0553 B5.
const std = @import("std");

const Instr = @import("../../../instr.zig").Instr;
const mulh = @import("../../../ops/mve/int/mulh.zig");
const mve_int = @import("../../../ops/mve/int/int.zig");
const text = @import("../../text.zig");

const chip_root = @import("../../../../../root.zig");
const v81m = @import("../../test_v81m.zig");

const sizes = [_][]const u8{ "8", "16", "32" };

pub fn print(instr: Instr, out: *text.Text) void {
    printPredicated(instr, out, "");
}

pub fn printPredicated(instr: Instr, out: *text.Text, suffix: []const u8) void {
    const tail = instr.hw2 & mve_int.encodings.hw2_mask;
    const doubled = tail == mulh.encodings.vqdmulh;
    const rounded = if (doubled) instr.hw1 >> 12 & 1 == 1 else tail == mulh.encodings.vrmulh;
    const unsigned = !doubled and instr.hw1 >> 12 & 1 == 1;
    const mnemonic: []const u8 = if (doubled)
        (if (rounded)
            "vqrdmulh"
        else
            "vqdmulh")
    else if (rounded)
        "vrmulh"
    else
        "vmulh";
    const sign = if (doubled) "s" else if (unsigned) "u" else "s";
    const size = sizes[(instr.hw1 >> 4) & 3];
    const r = mve_int.regs(instr);
    out.put("{s}{s}.{s}{s} q{d}, q{d}, q{d}", .{ mnemonic, suffix, sign, size, r[0], r[1], r[2] });
}

const test_Instr = chip_root.core.cpu.instr.Instr;

const disasm = chip_root.core.cpu.decode.text.disasm;

test "MVE multiply high prints signedness, rounding and width" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xEE03, .hw2 = 0x0E05, .text = "vmulh.s8 q0, q1, q2" },
        .{ .hw1 = 0xFE03, .hw2 = 0x0E05, .text = "vmulh.u8 q0, q1, q2" },
        .{ .hw1 = 0xFE03, .hw2 = 0x1E05, .text = "vrmulh.u8 q0, q1, q2" },
        .{ .hw1 = 0xEF12, .hw2 = 0x0B44, .text = "vqdmulh.s16 q0, q1, q2" },
        .{ .hw1 = 0xFF12, .hw2 = 0x0B44, .text = "vqrdmulh.s16 q0, q1, q2" },
    });
}

test "multiply high receives VPT T suffix" {
    const vpst: test_Instr = .{ .address = 0x0200_0100, .hw1 = 0xFE71, .hw2 = 0x8F4D, .size = 4 };
    const mul: test_Instr = .{ .address = 0x0200_0104, .hw1 = 0xEE03, .hw2 = 0x0E05, .size = 4 };
    var stream: disasm.Stream = .{};
    try std.testing.expectEqualStrings("vpste", stream.format(vpst).?.slice());
    try std.testing.expectEqualStrings("vmulht.s8 q0, q1, q2", stream.format(mul).?.slice());
}
