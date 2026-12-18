//! Text for the pac group (Armv8.1-M PACBTI), in Arm ARM syntax with the
//! house register names: `pac ip, lr, sp`, `pacbti ip, lr, sp`,
//! `aut ip, lr, sp`, `pacg rd, rn, rm`, `autg ra, rn, rm` and
//! `bxaut ra, rn, rm`. The hint forms always name R12, LR and SP; the
//! register forms take Rn from hw1[3:0], Rm from hw2[3:0], and Rd (PACG,
//! hw2[11:8]) or Ra (AUTG and BXAUT, hw2[15:12]).
const Instr = @import("../instr.zig").Instr;
const ops = @import("../ops/pac.zig");
const text = @import("text.zig");

const v81m = @import("test_v81m.zig");

pub fn print(instr: Instr, out: *text.Text) void {
    const e = ops.encodings;
    if (instr.hw1 == e.hint_hw1) {
        const mnemonic = switch (@as(u8, @truncate(instr.hw2))) {
            e.pacbti => "pacbti",
            e.pac => "pac",
            else => "aut",
        };
        return out.put("{s} ip, lr, sp", .{mnemonic});
    }
    const rn = text.names[instr.hw1 & 0xF];
    const rm = text.names[instr.hw2 & 0xF];
    if (instr.hw1 & e.pacg_mask == e.pacg) {
        return out.put("pacg {s}, {s}, {s}", .{ text.names[(instr.hw2 >> 8) & 0xF], rn, rm });
    }
    const mnemonic = if (instr.hw2 & 0x0FF0 == 0x0F10) "bxaut" else "autg";
    out.put("{s} {s}, {s}, {s}", .{ mnemonic, text.names[instr.hw2 >> 12], rn, rm });
}

test "PAC, PACBTI and AUT name R12, LR and SP" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xF3AF, .hw2 = 0x800D, .text = "pacbti ip, lr, sp" },
        .{ .hw1 = 0xF3AF, .hw2 = 0x801D, .text = "pac ip, lr, sp" },
        .{ .hw1 = 0xF3AF, .hw2 = 0x802D, .text = "aut ip, lr, sp" },
    });
}

test "PACG, AUTG and BXAUT print their three registers" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xFB61, .hw2 = 0xF002, .text = "pacg r0, r1, r2" },
        .{ .hw1 = 0xFB6C, .hw2 = 0xFB0E, .text = "pacg fp, ip, lr" },
        .{ .hw1 = 0xFB54, .hw2 = 0x3F05, .text = "autg r3, r4, r5" },
        .{ .hw1 = 0xFB5E, .hw2 = 0xCF1D, .text = "bxaut ip, lr, sp" },
    });
}
