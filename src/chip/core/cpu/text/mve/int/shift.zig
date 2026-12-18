//! Text for MVE register controlled integer shifts, per DDI0553 B5.
const std = @import("std");

const Instr = @import("../../../instr.zig").Instr;
const mve_int = @import("../../../ops/mve/int/int.zig");
const shift = @import("../../../ops/mve/int/shift.zig");
const text = @import("../../text.zig");

const chip_root = @import("../../../../../root.zig");
const v81m = @import("../../test_v81m.zig");

const sizes = [_][]const u8{ "8", "16", "32" };

pub fn print(instr: Instr, out: *text.Text) void {
    printPredicated(instr, out, "");
}

fn mnemonicOf(round: bool, saturate: bool) []const u8 {
    return if (saturate) (if (round) "vqrshl" else "vqshl") else if (round) "vrshl" else "vshl";
}

pub fn printPredicated(instr: Instr, out: *text.Text, suffix: []const u8) void {
    const sign = if (instr.hw1 >> 12 & 1 == 1) "u" else "s";
    if (shift.isScalar(instr)) {
        const round = instr.hw1 & shift.encodings.scalar_round_bit != 0;
        const saturate = instr.hw2 & shift.encodings.scalar_saturate_bit != 0;
        const size = sizes[(instr.hw1 >> 2) & 3];
        out.put(
            "{s}{s}.{s}{s} q{d}, {s}",
            .{ mnemonicOf(round, saturate), suffix, sign, size, instr.hw2 >> 13, text.names[instr.hw2 & 15] },
        );
        return;
    }
    const tail = instr.hw2 & mve_int.encodings.hw2_mask;
    const round = tail & shift.encodings.round_bit != 0;
    const saturate = tail & shift.encodings.saturate_bit != 0;
    const size = sizes[(instr.hw1 >> 4) & 3];
    const r = mve_int.regs(instr);
    out.put(
        "{s}{s}.{s}{s} q{d}, q{d}, q{d}",
        .{ mnemonicOf(round, saturate), suffix, sign, size, r[0], r[2], r[1] },
    );
}

const test_Instr = chip_root.core.cpu.instr.Instr;

const disasm = chip_root.core.cpu.decode.text.disasm;

test "MVE register shifts print mode, signedness and source order" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xEF04, .hw2 = 0x0442, .text = "vshl.s8 q0, q1, q2" },
        .{ .hw1 = 0xEF04, .hw2 = 0x0542, .text = "vrshl.s8 q0, q1, q2" },
        .{ .hw1 = 0xFF04, .hw2 = 0x0452, .text = "vqshl.u8 q0, q1, q2" },
        .{ .hw1 = 0xEF14, .hw2 = 0x0552, .text = "vqrshl.s16 q0, q1, q2" },
    });
}

test "register shift receives VPT T suffix" {
    const vpst: test_Instr = .{ .address = 0x0200_0100, .hw1 = 0xFE71, .hw2 = 0x8F4D, .size = 4 };
    const t_shift: test_Instr = .{ .address = 0x0200_0104, .hw1 = 0xEF04, .hw2 = 0x0442, .size = 4 };
    var stream: disasm.Stream = .{};
    try std.testing.expectEqualStrings("vpste", stream.format(vpst).?.slice());
    try std.testing.expectEqualStrings("vshlt.s8 q0, q1, q2", stream.format(t_shift).?.slice());
}
