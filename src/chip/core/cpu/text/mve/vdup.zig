//! Text for VDUP (T1), per DDI0553 B5.4.
const std = @import("std");

const Instr = @import("../../instr.zig").Instr;
const ops = @import("../../ops/mve/vdup.zig");
const text = @import("../text.zig");

const chip_root = @import("../../../../root.zig");
const v81m = @import("../test_v81m.zig");

pub fn print(instr: Instr, out: *text.Text) void {
    printPredicated(instr, out, "");
}

pub fn printPredicated(instr: Instr, out: *text.Text, suffix: []const u8) void {
    const f = ops.sizeOf(instr) orelse return;
    const qd: u3 = @intCast(instr.hw1 >> 1 & 7);
    const rt: u4 = @intCast(instr.hw2 >> 12);
    const size = switch (f) {
        .word => "32",
        .half => "16",
        .byte => "8",
    };
    out.put("vdup{s}.{s} q{d}, {s}", .{ suffix, size, qd, text.names[rt] });
}

const test_Instr = chip_root.core.cpu.instr.Instr;

const disasm = chip_root.core.cpu.decode.text.disasm;

test "VDUP prints its element width, vector register, and scalar register" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xEEA0, .hw2 = 0x1B10, .text = "vdup.32 q0, r1" },
        .{ .hw1 = 0xEEA0, .hw2 = 0x1B30, .text = "vdup.16 q0, r1" },
        .{ .hw1 = 0xEEE4, .hw2 = 0x1B10, .text = "vdup.8 q2, r1" },
        .{ .hw1 = 0xEEAE, .hw2 = 0xCB10, .text = "vdup.32 q7, ip" },
    });
}

test "VDUP receives the T suffix in a VPST block" {
    const vpst: test_Instr = .{ .address = 0x0200_0100, .hw1 = 0xFE71, .hw2 = 0x0F4D, .size = 4 };
    const vdup: test_Instr = .{ .address = 0x0200_0104, .hw1 = 0xEEA0, .hw2 = 0x1B10, .size = 4 };
    var stream: disasm.Stream = .{};
    try std.testing.expectEqualStrings("vpst", stream.format(vpst).?.slice());
    try std.testing.expectEqualStrings("vdupt.32 q0, r1", stream.format(vdup).?.slice());
}
