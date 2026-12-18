//! Text for VPST and its VPT-block suffix pattern, per DDI0553 B5.5.
const std = @import("std");

const Instr = @import("../../instr.zig").Instr;
const ops = @import("../../ops/mve/vpst.zig");
const text = @import("../text.zig");

const chip_root = @import("../../../../root.zig");
const v81m = @import("../test_v81m.zig");

pub const Pattern = struct {
    name: []const u8,
    suffixes: [4]u8,
    len: u3,
};

/// The architectural mask encodings and then/else decorators from DDI0553.
pub const patterns = [_]Pattern{
    .{ .name = "", .suffixes = .{ 0, 0, 0, 0 }, .len = 0 },
    .{ .name = "vpstttt", .suffixes = .{ 't', 't', 't', 't' }, .len = 4 },
    .{ .name = "vpsttt", .suffixes = .{ 't', 't', 't', 0 }, .len = 3 },
    .{ .name = "vpsttte", .suffixes = .{ 't', 't', 't', 'e' }, .len = 4 },
    .{ .name = "vpstt", .suffixes = .{ 't', 't', 0, 0 }, .len = 2 },
    .{ .name = "vpsttee", .suffixes = .{ 't', 't', 'e', 'e' }, .len = 4 },
    .{ .name = "vpstte", .suffixes = .{ 't', 't', 'e', 0 }, .len = 3 },
    .{ .name = "vpsttet", .suffixes = .{ 't', 't', 'e', 't' }, .len = 4 },
    .{ .name = "vpst", .suffixes = .{ 't', 0, 0, 0 }, .len = 1 },
    .{ .name = "vpsteee", .suffixes = .{ 't', 'e', 'e', 'e' }, .len = 4 },
    .{ .name = "vpstee", .suffixes = .{ 't', 'e', 'e', 0 }, .len = 3 },
    .{ .name = "vpsteet", .suffixes = .{ 't', 'e', 'e', 't' }, .len = 4 },
    .{ .name = "vpste", .suffixes = .{ 't', 'e', 0, 0 }, .len = 2 },
    .{ .name = "vpstett", .suffixes = .{ 't', 'e', 't', 't' }, .len = 4 },
    .{ .name = "vpstet", .suffixes = .{ 't', 'e', 't', 0 }, .len = 3 },
    .{ .name = "vpstete", .suffixes = .{ 't', 'e', 't', 'e' }, .len = 4 },
};

pub fn pattern(instr: Instr) Pattern {
    return patterns[ops.mask(instr)];
}

pub fn print(instr: Instr, out: *text.Text) void {
    out.put("{s}", .{pattern(instr).name});
}

const test_Instr = chip_root.core.cpu.instr.Instr;

const disasm = chip_root.core.cpu.decode.text.disasm;

const vpst_text = @This();

const test_Pattern = struct { mask: u4, name: []const u8, suffixes: []const u8 };

fn vpstInstr(mask: u4) test_Instr {
    return .{
        .address = 0x0200_0100,
        .hw1 = 0xFE31 | (@as(u16, mask >> 3) << 6),
        .hw2 = 0x0F4D | (@as(u16, mask & 7) << 13),
        .size = 4,
    };
}

test "VPST names and T/E decorators follow all DDI0553 B5.5 mask encodings" {
    const cases = [_]test_Pattern{
        .{ .mask = 8, .name = "vpst", .suffixes = "t" },
        .{ .mask = 4, .name = "vpstt", .suffixes = "tt" },
        .{ .mask = 12, .name = "vpste", .suffixes = "te" },
        .{ .mask = 2, .name = "vpsttt", .suffixes = "ttt" },
        .{ .mask = 6, .name = "vpstte", .suffixes = "tte" },
        .{ .mask = 10, .name = "vpstee", .suffixes = "tee" },
        .{ .mask = 14, .name = "vpstet", .suffixes = "tet" },
        .{ .mask = 1, .name = "vpstttt", .suffixes = "tttt" },
        .{ .mask = 3, .name = "vpsttte", .suffixes = "ttte" },
        .{ .mask = 5, .name = "vpsttee", .suffixes = "ttee" },
        .{ .mask = 7, .name = "vpsttet", .suffixes = "ttet" },
        .{ .mask = 9, .name = "vpsteee", .suffixes = "teee" },
        .{ .mask = 11, .name = "vpsteet", .suffixes = "teet" },
        .{ .mask = 13, .name = "vpstett", .suffixes = "tett" },
        .{ .mask = 15, .name = "vpstete", .suffixes = "tete" },
    };
    for (cases) |case| {
        const instr = vpstInstr(case.mask);
        const got = disasm.one(instr) orelse return error.NoPrinter;
        try std.testing.expectEqualStrings(case.name, got.slice());
        const rendered = vpst_text.pattern(instr);
        try std.testing.expectEqualStrings(case.suffixes, rendered.suffixes[0..rendered.len]);
    }
}

test "VPT compare opens the following predicated instruction block" {
    const vpt: test_Instr = .{ .address = 0x0200_0100, .hw1 = 0xFE41, .hw2 = 0x0F83, .size = 4 };
    const add: test_Instr = .{ .address = 0x0200_0104, .hw1 = 0xEF22, .hw2 = 0x0844, .size = 4 };
    var stream: disasm.Stream = .{};
    try std.testing.expectEqualStrings("vpt.u8 hi, q0, q1", stream.format(vpt).?.slice());
    try std.testing.expectEqualStrings("vaddt.i32 q0, q1, q2", stream.format(add).?.slice());
}

test "stream appends then and else decorators to the following MVE operations" {
    const vpst = vpstInstr(12);
    const add_t: test_Instr = .{ .address = 0x0200_0104, .hw1 = 0xEF22, .hw2 = 0x0844, .size = 4 };
    const add_e: test_Instr = .{ .address = 0x0200_0108, .hw1 = 0xEF22, .hw2 = 0x0844, .size = 4 };
    const outside: test_Instr = .{ .address = 0x0200_010C, .hw1 = 0xEF22, .hw2 = 0x0844, .size = 4 };
    var stream: disasm.Stream = .{};
    try std.testing.expectEqualStrings("vpste", stream.format(vpst).?.slice());
    try std.testing.expectEqualStrings("vaddt.i32 q0, q1, q2", stream.format(add_t).?.slice());
    try std.testing.expectEqualStrings("vadde.i32 q0, q1, q2", stream.format(add_e).?.slice());
    try std.testing.expectEqualStrings("vadd.i32 q0, q1, q2", stream.format(outside).?.slice());
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xFE41, .hw2 = 0x0F83, .text = "vpt.u8 hi, q0, q1" },
        .{ .hw1 = 0xFE01, .hw2 = 0x0F02, .text = "vcmp.i8 eq, q0, q1" },
        .{ .hw1 = 0xEE73, .hw2 = 0x1F04, .text = "vpt.f32 ge, q1, q2" },
        .{ .hw1 = 0xFE33, .hw2 = 0x0F04, .text = "vcmp.f16 eq, q1, q2" },
        .{ .hw1 = 0xEF22, .hw2 = 0x0844, .text = "vadd.i32 q0, q1, q2" },
    });
}
