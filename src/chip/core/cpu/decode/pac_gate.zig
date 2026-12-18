//! Per-core Armv8.1-M PACBTI decoding gate.
//!
//! Keeps `ops/table.zig` group membership untouched while enforcing PACBTI
//! requirements per core profile:
//!   - Hint-space PAC, PACBTI, and AUT (0xF3AF 0x800D/801D/802D) decode on any
//!     Armv8-M Mainline core and execute as NOPs when `Profile.pacbti` is false.
//!   - General PACG, AUTG, and BXAUT instructions and `MRS`/`MSR PAC_KEY_*`
//!     encodings require `Profile.pacbti` and otherwise fall through as UNDEFINED.
const Instr = @import("../instr.zig").Instr;
const pac = @import("../ops/pac.zig");
const profile = @import("../profile.zig");
const std = @import("std");
const sysreg = @import("../sysreg.zig");

const chip_root = @import("../../../root.zig");

pub fn allows(core: profile.Profile, group_name: []const u8, instr: Instr) bool {
    if (core.pacbti or instr.size != 4) return true;
    if (std.mem.eql(u8, group_name, "pac")) return isPacHint(instr);
    if (isPacKeyMove(instr) and std.mem.eql(u8, group_name, "mrs_msr")) return false;
    return true;
}

fn isPacHint(instr: Instr) bool {
    return instr.size == 4 and instr.hw1 == pac.encodings.hint_hw1 and instr.hw2 & 0xFF00 == 0x8000;
}

fn isPacKeyMove(instr: Instr) bool {
    if (instr.size != 4) return false;
    return sysreg.isPacKey(@truncate(instr.hw2));
}

const decode = chip_root.core.cpu.decode;

const test_Instr = chip_root.core.cpu.instr.Instr;

const pac_gate = decode.pac_gate;

const test_Profile = decode.profile.Profile;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

test "M55 and M33 allow PAC/PACBTI/AUT hint space while refusing PACG/AUTG/BXAUT" {
    const pac_hint = wide(0xF3AF, 0x801D);
    const pacbti_hint = wide(0xF3AF, 0x800D);
    const aut_hint = wide(0xF3AF, 0x802D);
    const pacg = wide(0xFB61, 0xF203);
    const autg = wide(0xFB51, 0x2F03);
    const bxaut = wide(0xFB5C, 0xCF1D);

    for ([_]test_Profile{ test_Profile.m55, test_Profile.m33 }) |p| {
        try std.testing.expect(pac_gate.allows(p, "pac", pac_hint));
        try std.testing.expect(pac_gate.allows(p, "pac", pacbti_hint));
        try std.testing.expect(pac_gate.allows(p, "pac", aut_hint));
        try std.testing.expect(!pac_gate.allows(p, "pac", pacg));
        try std.testing.expect(!pac_gate.allows(p, "pac", autg));
        try std.testing.expect(!pac_gate.allows(p, "pac", bxaut));
    }

    for ([_]test_Instr{ pac_hint, pacbti_hint, aut_hint, pacg, autg, bxaut }) |i| {
        try std.testing.expect(pac_gate.allows(test_Profile.m85, "pac", i));
    }
}

test "M55 and M33 refuse MRS and MSR targeting PAC_KEY_* while M85 allows them" {
    const mrs_p0 = wide(0xF3EF, 0x8020);
    const msr_u3 = wide(0xF380, 0x8827);
    const mrs_control = wide(0xF3EF, 0x8014);

    for ([_]test_Profile{ test_Profile.m55, test_Profile.m33 }) |p| {
        try std.testing.expect(!pac_gate.allows(p, "mrs_msr", mrs_p0));
        try std.testing.expect(!pac_gate.allows(p, "mrs_msr", msr_u3));
        try std.testing.expect(pac_gate.allows(p, "mrs_msr", mrs_control));
        try std.testing.expect(pac_gate.allows(p, "dp_reg", mrs_p0));
    }
    try std.testing.expect(pac_gate.allows(test_Profile.m85, "mrs_msr", mrs_p0));
    try std.testing.expect(pac_gate.allows(test_Profile.m85, "mrs_msr", msr_u3));
}
