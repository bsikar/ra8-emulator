//! Text for VPNOT and VPSEL, per DDI0553 B5.5 and C2.4.426-428.
const std = @import("std");

const Instr = @import("../../instr.zig").Instr;
const text = @import("../text.zig");

const chip_root = @import("../../../../root.zig");
const v81m = @import("../test_v81m.zig");

pub fn print(instr: Instr, out: *text.Text) void {
    printPredicated(instr, out, "");
}

pub fn printPredicated(instr: Instr, out: *text.Text, suffix: []const u8) void {
    if (instr.hw1 == 0xFE31 and instr.hw2 == 0x0F4D) return out.put("vpnot", .{});
    const qd: u3 = @intCast(instr.hw2 >> 13);
    const qn: u3 = @intCast(instr.hw1 >> 1 & 7);
    const qm: u3 = @intCast(instr.hw2 >> 1 & 7);
    out.put("vpsel{s} q{d}, q{d}, q{d}", .{ suffix, qd, qn, qm });
}

const test_Instr = chip_root.core.cpu.instr.Instr;

const disasm = chip_root.core.cpu.decode.text.disasm;

test "VPNOT and VPSEL use the architectural UAL syntax" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xFE31, .hw2 = 0x0F4D, .text = "vpnot" },
        .{ .hw1 = 0xFE33, .hw2 = 0x0F05, .text = "vpsel q0, q1, q2" },
        .{ .hw1 = 0xFE3F, .hw2 = 0xEF01, .text = "vpsel q7, q7, q0" },
    });
    const hit = chip_root.core.cpu.decode.decode(.{
        .address = 0x0200_0100,
        .hw1 = 0xFE33,
        .hw2 = 0x0F05,
        .size = 4,
    }) orelse return error.NotDecoded;
    try std.testing.expectEqualStrings("mve_vpred", hit.group);
}

test "VPSEL receives the T or E suffix from the surrounding VPT block" {
    const vpst: test_Instr = .{ .address = 0x0200_0100, .hw1 = 0xFE71, .hw2 = 0x8F4D, .size = 4 };
    const select_t: test_Instr = .{ .address = 0x0200_0104, .hw1 = 0xFE33, .hw2 = 0x0F05, .size = 4 };
    const select_e: test_Instr = .{ .address = 0x0200_0108, .hw1 = 0xFE33, .hw2 = 0x0F05, .size = 4 };
    var stream: disasm.Stream = .{};
    try std.testing.expectEqualStrings("vpste", stream.format(vpst).?.slice());
    try std.testing.expectEqualStrings("vpselt q0, q1, q2", stream.format(select_t).?.slice());
    try std.testing.expectEqualStrings("vpsele q0, q1, q2", stream.format(select_e).?.slice());
}
