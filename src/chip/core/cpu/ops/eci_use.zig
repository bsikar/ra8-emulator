//! The encodings of a mixed group that leave EPSR.ECI for the next
//! instruction (RA8EMU-453): LE in the lob group and LETP in mve_lob_tp.
//! The rest of each group (DLS, WLS, DLSTP, WLSTP, LCTP) refuses a
//! nonzero ECI and takes INVSTATE, as QEMU's translate.c has it.
const std = @import("std");

const fp_mem = @import("fp/mem.zig");
const Instr = @import("../instr.zig").Instr;
const lob_group = @import("lob.zig");
const lob_tp = @import("mve/lob_tp.zig");
const op = @import("../op.zig");

const chip_root = @import("../../../root.zig");

pub fn lob(instr: Instr) op.Eci {
    const f = lob_group.fields(instr) orelse return .refuses;
    return if (f.kind == .le) .keeps else .refuses;
}

pub fn lobTp(instr: Instr) op.Eci {
    const f = lob_tp.fields(instr) orelse return .refuses;
    return if (f.kind == .letp) .keeps else .refuses;
}

/// VLDM/VSTM and VPUSH/VPOP restart from the first register with ICI cleared.
pub fn fpMem(instr: Instr) op.Eci {
    return if (fp_mem.isMultiple(instr)) .restarts else .refuses;
}

const decode = chip_root.core.cpu.decode;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_Eci = chip_root.core.cpu.op.Eci;

fn narrow(hw1: u16) test_Instr {
    return .{ .address = 0x100, .hw1 = hw1, .hw2 = 0, .size = 2 };
}

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0x100, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn test_kind(instr: test_Instr) !test_Eci {
    const hit = decode.decode(instr) orelse return error.NotClaimed;
    return hit.eci;
}

test "plain instructions refuse ECI" {
    try std.testing.expectEqual(test_Eci.refuses, try test_kind(narrow(0xBF00))); // nop
    try std.testing.expectEqual(test_Eci.refuses, try test_kind(narrow(0x1888))); // adds r0, r1, r2
}

test "load and store multiples restart" {
    try std.testing.expectEqual(test_Eci.restarts, try test_kind(narrow(0xC802))); // ldmia r0!, {r1}
    try std.testing.expectEqual(test_Eci.restarts, try test_kind(narrow(0xB403))); // push {r0, r1}
    try std.testing.expectEqual(test_Eci.restarts, try test_kind(wide(0xE8BD, 0x0003))); // pop.w {r0, r1}
}

test "BKPT, LE and LETP keep ECI; DLS, DLSTP and LCTP refuse it" {
    try std.testing.expectEqual(test_Eci.keeps, try test_kind(narrow(0xBE00)));
    try std.testing.expectEqual(test_Eci.keeps, try test_kind(wide(0xF00F, 0xC007))); // le
    try std.testing.expectEqual(test_Eci.keeps, try test_kind(wide(0xF01F, 0xC80F))); // letp
    try std.testing.expectEqual(test_Eci.refuses, try test_kind(wide(0xF042, 0xE001))); // dls lr, r2
    try std.testing.expectEqual(test_Eci.refuses, try test_kind(wide(0xF022, 0xE001))); // dlstp.32 lr, r2
    try std.testing.expectEqual(test_Eci.refuses, try test_kind(wide(0xF00F, 0xE001))); // lctp
}

test "beat-wise MVE groups honour ECI" {
    for ([_]test_Instr{
        wide(0xEF22, 0x0844), // vadd.i32
        wide(0xFE71, 0x0F4D), // vpst
        wide(0xEEA0, 0x1B10), // vdup.32
        wide(0xFE41, 0x0F83), // vpt.u8
        wide(0xEE73, 0x1F04), // vpt.f32
    }) |instr| {
        try std.testing.expectEqual(test_Eci.beat_wise, try test_kind(instr));
    }
}

test "FP multiples restart while single transfers refuse ECI" {
    for ([_]test_Instr{
        wide(0xEC92, 0x0A02), // vldmia r2, {s0-s1}
        wide(0xEC82, 0x0A02), // vstmia r2, {s0-s1}
        wide(0xED2D, 0x0A02), // vpush {s0-s1}
        wide(0xECBD, 0x0A02), // vpop {s0-s1}
    }) |instr| {
        try std.testing.expectEqual(test_Eci.restarts, try test_kind(instr));
    }
    for ([_]test_Instr{
        wide(0xED90, 0x0A00), // vldr s0, [r0]
        wide(0xED80, 0x0A00), // vstr s0, [r0]
    }) |instr| {
        try std.testing.expectEqual(test_Eci.refuses, try test_kind(instr));
    }
}
