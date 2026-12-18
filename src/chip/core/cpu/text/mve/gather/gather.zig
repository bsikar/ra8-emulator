//! Text for MVE register-offset gather/scatter, per DDI0553 B5.
const std = @import("std");

const Instr = @import("../../../instr.zig").Instr;
const ops = @import("../../../ops/mve/gather/gather.zig");
const Size = @import("../../../mve/qreg.zig").Size;
const text = @import("../../text.zig");

const chip_root = @import("../../../../../root.zig");
const v81m = @import("../../test_v81m.zig");

fn width(size: Size) []const u8 {
    return switch (size) {
        .byte => "8",
        .half => "16",
        .word => "32",
    };
}

fn letter(size: Size) []const u8 {
    return switch (size) {
        .byte => "b",
        .half => "h",
        .word => "w",
    };
}

pub fn print(instr: Instr, out: *text.Text) void {
    printPredicated(instr, out, "");
}

pub fn printPredicated(instr: Instr, out: *text.Text, suffix: []const u8) void {
    const f = ops.formOf(instr) orelse return;
    const qd: u3 = @intCast(instr.hw2 >> 13 & 7);
    const qm: u3 = @intCast(instr.hw2 >> 1 & 7);
    const rn = text.names[instr.hw1 & 15];
    const root = if (f.store) "vstr" else "vldr";
    const os = if (!f.os) "" else switch (f.msize) {
        .byte => "",
        .half => ", uxtw #1",
        .word => ", uxtw #2",
    };
    if (f.store) {
        out.put(
            "{s}{s}{s}.{s} q{d}, [{s}, q{d}{s}]",
            .{ root, letter(f.msize), suffix, width(f.msize), qd, rn, qm, os },
        );
    } else {
        const sign = if (f.signed) "s" else "u";
        out.put(
            "{s}{s}{s}.{s}{s} q{d}, [{s}, q{d}{s}]",
            .{ root, letter(f.msize), suffix, sign, width(f.esize), qd, rn, qm, os },
        );
    }
}

const test_Instr = chip_root.core.cpu.instr.Instr;

const disasm = chip_root.core.cpu.decode.text.disasm;

test "gather loads print access type, signedness and scaled offsets" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xFC91, .hw2 = 0x0E02, .text = "vldrb.u8 q0, [r1, q1]" },
        .{ .hw1 = 0xFC91, .hw2 = 0x4E97, .text = "vldrh.u16 q2, [r1, q3, uxtw #1]" },
        .{ .hw1 = 0xFC91, .hw2 = 0x0F43, .text = "vldrw.u32 q0, [r1, q1, uxtw #2]" },
    });
}

test "gather receives VPT T suffix" {
    const vpst: test_Instr = .{ .address = 0x0200_0100, .hw1 = 0xFE71, .hw2 = 0x8F4D, .size = 4 };
    const load: test_Instr = .{ .address = 0x0200_0104, .hw1 = 0xFC91, .hw2 = 0x0E02, .size = 4 };
    var stream: disasm.Stream = .{};
    try std.testing.expectEqualStrings("vpste", stream.format(vpst).?.slice());
    try std.testing.expectEqualStrings("vldrbt.u8 q0, [r1, q1]", stream.format(load).?.slice());
}
