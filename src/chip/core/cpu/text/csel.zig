//! Text for the csel group (Armv8.1-M), in Arm ARM syntax: CSEL, CSINC,
//! CSINV and CSNEG, or the alias the Arm ARM prefers. With Rn == Rm (not the
//! zero register) CSINC, CSINV and CSNEG print as CINC, CINV and CNEG; with
//! both the zero register, CSINC and CSINV print as CSET and CSETM. An alias
//! carries the inverted condition. Register 0b1111 in Rn or Rm prints `zr`.
//! the reference disassembler had no Armv8.1-M, so these are tested against the Arm ARM.
const csel = @import("../../csel.zig");
const Instr = @import("../instr.zig").Instr;
const text = @import("text.zig");

const v81m = @import("test_v81m.zig");

const zr = csel.encoding.zero_register;

pub fn print(instr: Instr, out: *text.Text) void {
    const f = csel.decode(instr.hw1, instr.hw2) orelse return;
    const rd = text.names[f.destination];
    const inverted = text.conds[f.condition ^ 1];
    if (f.then_source == f.else_source and f.kind != .sel) {
        if (f.then_source != zr) {
            return out.put("{s} {s}, {s}, {s}", .{ alias(f.kind), rd, text.names[f.then_source], inverted });
        }
        if (f.kind == .inc) return out.put("cset {s}, {s}", .{ rd, inverted });
        if (f.kind == .inv) return out.put("csetm {s}, {s}", .{ rd, inverted });
    }
    out.put(
        "{s} {s}, {s}, {s}, {s}",
        .{
            mnemonic(f.kind),
            rd,
            name(f.then_source),
            name(f.else_source),
            text.conds[f.condition],
        },
    );
}

fn name(r: u4) []const u8 {
    return if (r == zr) "zr" else text.names[r];
}

fn mnemonic(kind: csel.Kind) []const u8 {
    return switch (kind) {
        .sel => "csel",
        .inc => "csinc",
        .inv => "csinv",
        .neg => "csneg",
    };
}

fn alias(kind: csel.Kind) []const u8 {
    return switch (kind) {
        .sel => "csel",
        .inc => "cinc",
        .inv => "cinv",
        .neg => "cneg",
    };
}

test "CSEL, CSINC, CSINV and CSNEG print in full when no alias applies" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xEA51, .hw2 = 0x8023, .text = "csel r0, r1, r3, hs" },
        .{ .hw1 = 0xEA5F, .hw2 = 0x8013, .text = "csel r0, zr, r3, ne" },
        .{ .hw1 = 0xEA51, .hw2 = 0x9032, .text = "csinc r0, r1, r2, lo" },
        .{ .hw1 = 0xEA5C, .hw2 = 0xAB83, .text = "csinv fp, ip, r3, hi" },
        .{ .hw1 = 0xEA5F, .hw2 = 0xB01F, .text = "csneg r0, zr, zr, ne" },
    });
}

test "Rn == Rm prints as CINC, CINV or CNEG on the inverted condition" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xEA54, .hw2 = 0x9C04, .text = "cinc ip, r4, ne" },
        .{ .hw1 = 0xEA54, .hw2 = 0xA5B4, .text = "cinv r5, r4, ge" },
        .{ .hw1 = 0xEA54, .hw2 = 0xB5D4, .text = "cneg r5, r4, gt" },
        .{ .hw1 = 0xEA5C, .hw2 = 0xAB8C, .text = "cinv fp, ip, ls" },
    });
}

test "both sources the zero register print as CSET and CSETM" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xEA5F, .hw2 = 0x901F, .text = "cset r0, eq" },
        .{ .hw1 = 0xEA5F, .hw2 = 0xA2CF, .text = "csetm r2, le" },
    });
}
