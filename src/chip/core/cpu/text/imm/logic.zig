//! Text for the imm.logic group: AND, BIC, ORR, ORN and EOR with a modified
//! immediate, and their aliases TST and TEQ (Rd of PC with S set) and MOV
//! and MVN (Rn of PC). We write `.w` only on TST, TEQ and MOV, the
//! forms that also have a 16-bit encoding. We print the immediate of
//! TST, TEQ, MOV and ORN as signed (`#-1`), the rest as unsigned.
const Fields = @import("../../ops/imm/fields.zig").Fields;
const Instr = @import("../../instr.zig").Instr;
const opcodes = @import("../../ops/imm/logic.zig").opcodes;
const std = @import("std");
const text = @import("../text.zig");
const thumb_imm = @import("../../thumb_imm.zig");

const mnemonics = [5][]const u8{ "and", "bic", "orr", "orn", "eor" };

pub fn print(instr: Instr, out: *text.Text) void {
    const f = Fields.of(instr).?;
    const s: []const u8 = if (f.s) "s" else "";
    const tests = f.opcode == opcodes.and_ or f.opcode == opcodes.eor;
    if (tests and f.rd == 15 and f.s) {
        const mnemonic: []const u8 = if (f.opcode == opcodes.and_) "tst" else "teq";
        out.put("{s}.w {s}, ", .{ mnemonic, text.names[f.rn] });
        return out.signedImm(value(instr));
    }
    if (f.rn == 15 and f.opcode == opcodes.orr) {
        out.put("mov{s}.w {s}, ", .{ s, text.names[f.rd] });
        return out.signedImm(value(instr));
    }
    if (f.rn == 15 and f.opcode == opcodes.orn) {
        out.put("mvn{s} {s}, ", .{ s, text.names[f.rd] });
        return out.imm(value(instr));
    }
    out.put("{s}{s} {s}, {s}, ", .{ mnemonics[f.opcode], s, text.names[f.rd], text.names[f.rn] });
    // We read ORN's immediate as signed and the others as unsigned.
    if (f.opcode == opcodes.orn) out.signedImm(value(instr)) else out.imm(value(instr));
}

/// The expanded immediate; decode has already refused the null patterns.
pub fn value(instr: Instr) u32 {
    return thumb_imm.expandC(thumb_imm.imm12(instr), false).?.result;
}

fn encodeImmLogic(op: u4, s: u1, rn: u4, rd: u4, imm8: u8) Instr {
    const hw1: u16 = 0xF000 | (@as(u16, op) << 5) | (@as(u16, s) << 4) | rn;
    const hw2: u16 = (@as(u16, rd) << 8) | imm8;
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

test "cpu text imm logic print formats standard ops and aliases" {
    const cases = [_]struct { instr: Instr, want: []const u8 }{
        .{ .instr = encodeImmLogic(opcodes.and_, 0, 1, 2, 0x55), .want = "and r2, r1, #0x55" },
        .{ .instr = encodeImmLogic(opcodes.bic, 1, 3, 4, 0x0F), .want = "bics r4, r3, #0xf" },
        .{ .instr = encodeImmLogic(opcodes.orr, 0, 15, 0, 0x2A), .want = "mov.w r0, #0x2a" },
        .{ .instr = encodeImmLogic(opcodes.orn, 1, 15, 5, 0x10), .want = "mvns r5, #0x10" },
        .{ .instr = encodeImmLogic(opcodes.and_, 1, 6, 15, 0x08), .want = "tst.w r6, #8" },
        .{ .instr = encodeImmLogic(opcodes.eor, 1, 7, 15, 0x04), .want = "teq.w r7, #4" },
    };
    for (cases) |c| {
        var out: text.Text = .{};
        print(c.instr, &out);
        try std.testing.expectEqualStrings(c.want, out.slice());
    }
    try std.testing.expectEqual(@as(u32, 0x55), value(cases[0].instr));
}
