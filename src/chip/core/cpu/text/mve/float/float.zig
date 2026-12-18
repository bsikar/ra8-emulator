//! Text for MVE floating point add, subtract, multiply and absolute difference.
const std = @import("std");

const Instr = @import("../../../instr.zig").Instr;
const mve_int = @import("../../../ops/mve/int/int.zig");
const ops = @import("../../../ops/mve/float/float.zig");
const text = @import("../../text.zig");

const chip_root = @import("../../../../../root.zig");
const v81m = @import("../../test_v81m.zig");

pub fn print(instr: Instr, out: *text.Text) void {
    printPredicated(instr, out, "");
}

pub fn printPredicated(instr: Instr, out: *text.Text, suffix: []const u8) void {
    const operation = ops.which(instr) orelse return;
    const mnemonic: []const u8 = switch (operation) {
        .add => "vadd",
        .sub => "vsub",
        .mul => "vmul",
        .abd => "vabd",
    };
    const width = if (instr.hw1 >> 4 & 1 == 1) "f16" else "f32";
    const r = mve_int.regs(instr);
    out.put("{s}{s}.{s} q{d}, q{d}, q{d}", .{ mnemonic, suffix, width, r[0], r[1], r[2] });
}

const test_Instr = chip_root.core.cpu.instr.Instr;

const disasm = chip_root.core.cpu.decode.text.disasm;

test "MVE floating arithmetic prints operation and lane type" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xEF02, .hw2 = 0x0D44, .text = "vadd.f32 q0, q1, q2" },
        .{ .hw1 = 0xEF22, .hw2 = 0x0D44, .text = "vsub.f32 q0, q1, q2" },
        .{ .hw1 = 0xFF02, .hw2 = 0x0D54, .text = "vmul.f32 q0, q1, q2" },
        .{ .hw1 = 0xFF22, .hw2 = 0x0D44, .text = "vabd.f32 q0, q1, q2" },
        .{ .hw1 = 0xEF12, .hw2 = 0x0D44, .text = "vadd.f16 q0, q1, q2" },
    });
}

test "floating operations receive VPT T/E suffixes" {
    const vpst: test_Instr = .{ .address = 0x0200_0100, .hw1 = 0xFE71, .hw2 = 0x8F4D, .size = 4 };
    const add: test_Instr = .{ .address = 0x0200_0104, .hw1 = 0xEF02, .hw2 = 0x0D44, .size = 4 };
    const sub: test_Instr = .{ .address = 0x0200_0108, .hw1 = 0xEF22, .hw2 = 0x0D44, .size = 4 };
    var stream: disasm.Stream = .{};
    try std.testing.expectEqualStrings("vpste", stream.format(vpst).?.slice());
    try std.testing.expectEqualStrings("vaddt.f32 q0, q1, q2", stream.format(add).?.slice());
    try std.testing.expectEqualStrings("vsube.f32 q0, q1, q2", stream.format(sub).?.slice());
}
