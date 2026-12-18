//! Text for VMAXV, VMINV, VMAXAV and VMINAV, per DDI0553 B5.4.
const std = @import("std");

const Instr = @import("../../instr.zig").Instr;
const ops = @import("../../ops/mve/vmaxv.zig");
const text = @import("../text.zig");

const chip_root = @import("../../../../root.zig");
const v81m = @import("../test_v81m.zig");

const sizes = [_][]const u8{ "8", "16", "32" };

pub fn print(instr: Instr, out: *text.Text) void {
    printPredicated(instr, out, "");
}

pub fn printPredicated(instr: Instr, out: *text.Text, suffix: []const u8) void {
    const f = ops.fieldsOf(instr) orelse return;
    const rda: u4 = @intCast(instr.hw2 >> 12);
    const qm: u3 = @intCast(instr.hw2 >> 1 & 7);
    const root = if (f.form.abs)
        (if (f.form.kind == .max) "vmaxav" else "vminav")
    else
        (if (f.form.kind == .max) "vmaxv" else "vminv");
    const sign = if (f.form.unsigned) "u" else "s";
    const width = sizes[@backingInt(f.size)];
    out.put("{s}{s}.{s}{s} {s}, q{d}", .{ root, suffix, sign, width, text.names[rda], qm });
}

const test_Instr = chip_root.core.cpu.instr.Instr;

const disasm = chip_root.core.cpu.decode.text.disasm;

test "VMAXV, VMINV, VMAXAV and VMINAV print signedness and widths" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xEEE2, .hw2 = 0x1F00, .text = "vmaxv.s8 r1, q0" },
        .{ .hw1 = 0xFEEA, .hw2 = 0xCF8E, .text = "vminv.u32 ip, q7" },
        .{ .hw1 = 0xEEE0, .hw2 = 0x1F00, .text = "vmaxav.s8 r1, q0" },
        .{ .hw1 = 0xEEE4, .hw2 = 0x2F86, .text = "vminav.s16 r2, q3" },
    });
}

test "VMAXV gets the T/E decorator inside a VPST block" {
    const vpst: test_Instr = .{ .address = 0x0200_0100, .hw1 = 0xFE71, .hw2 = 0x8F4D, .size = 4 };
    const maximum: test_Instr = .{ .address = 0x0200_0104, .hw1 = 0xEEE2, .hw2 = 0x1F00, .size = 4 };
    const minimum: test_Instr = .{ .address = 0x0200_0108, .hw1 = 0xFEE2, .hw2 = 0x1F80, .size = 4 };
    var stream: disasm.Stream = .{};
    try std.testing.expectEqualStrings("vpste", stream.format(vpst).?.slice());
    try std.testing.expectEqualStrings("vmaxvt.s8 r1, q0", stream.format(maximum).?.slice());
    try std.testing.expectEqualStrings("vminve.u8 r1, q0", stream.format(minimum).?.slice());
}
