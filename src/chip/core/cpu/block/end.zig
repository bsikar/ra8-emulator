//! Where a decoded block stops (RA8EMU-403): after the first instruction
//! that can write the PC or change how the next one runs.
//!
//! The test reads the encoding, not the decode group, so a group added later
//! needs no flag here. It is conservative on purpose: a block that ends early
//! only costs a lookup, and the run loop still checks the PC after each
//! instruction, so an instruction this misses cannot run the wrong code.
const std = @import("std");

const Instr = @import("../instr.zig").Instr;

const chip_root = @import("../../../root.zig");

/// Whether `instr` ends a block.
pub fn endsBlock(instr: Instr) bool {
    return if (instr.size == 2) narrowEnds(instr.hw1) else wideEnds(instr.hw1, instr.hw2);
}

fn narrowEnds(hw1: u16) bool {
    if (hw1 & 0xFF00 == 0xBF00) return hw1 & 0x000F != 0; // IT; NOP-class hints go on
    if (hw1 & 0xFF00 == 0xBE00) return true; // BKPT
    if (hw1 & 0xF000 == 0xD000) return true; // B<cond>, UDF, SVC
    if (hw1 & 0xF800 == 0xE000) return true; // B
    if (hw1 & 0xFF00 == 0x4700) return true; // BX, BLX, BXNS, BLXNS
    if (hw1 & 0xFC00 == 0x4400) return hw1 & 0x0087 == 0x0087; // ADD/MOV/CMP, Rdn = PC
    if (hw1 & 0xFF00 == 0xBD00) return true; // POP {..., pc}
    return hw1 & 0xF500 == 0xB100; // CBZ, CBNZ
}

fn wideEnds(hw1: u16, hw2: u16) bool {
    // Branches, BL, LOB, MSR/MRS, barriers and the other misc control forms.
    if (hw1 & 0xF800 == 0xF000) return hw2 & 0x8000 != 0;
    // Loads from the multiple/dual/exclusive/table block listing the PC,
    // which also covers TBB/TBH and SG.
    if (hw1 & 0xFE00 == 0xE800 or hw1 & 0xFE00 == 0xE900) return hw1 & 0x0010 != 0 and hw2 & 0x8000 != 0;
    // Single loads into the PC (PLD shares Rt = 15 and ends a block too).
    if (hw1 & 0xFE00 == 0xF800) return hw1 & 0x0010 != 0 and hw2 & 0xF000 == 0xF000;
    return false;
}

const ends = chip_root.core.cpu.decode.block.ends;

const test_Instr = chip_root.core.cpu.instr.Instr;

fn narrow(hw1: u16) bool {
    return ends(.{ .address = 0, .hw1 = hw1, .size = 2 });
}

fn wide(hw1: u16, hw2: u16) bool {
    return ends(.{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 });
}

test "narrow flow changes end a block" {
    for ([_]u16{
        0xD001,
        0xE7FE,
        0x4770,
        0x4780,
        0x46F7,
        0x44FF,
        0xBD10,
        0xB118,
        0xB918,
        0xBF08,
        0xBE00,
        0xDF00,
        0xDE00,
    }) |hw1| {
        try std.testing.expect(narrow(hw1));
    }
}

test "narrow straight-line work does not" {
    for ([_]u16{ 0x2001, 0x4601, 0x4408, 0xBF00, 0xBF30, 0xB510, 0x6800, 0xB672 }) |hw1| {
        try std.testing.expect(!narrow(hw1));
    }
}

test "wide flow changes end a block" {
    try std.testing.expect(wide(0xF000, 0xF800)); // bl
    try std.testing.expect(wide(0xF040, 0xC001)); // wls
    try std.testing.expect(wide(0xF380, 0x8814)); // msr control
    try std.testing.expect(wide(0xE8BD, 0x8010)); // pop.w {r4, pc}
    try std.testing.expect(wide(0xE8D0, 0xF000)); // tbb
    try std.testing.expect(wide(0xF8DD, 0xF004)); // ldr.w pc, [sp, #4]
    try std.testing.expect(wide(0xE97F, 0xE97F)); // sg
}

test "wide straight-line work does not" {
    try std.testing.expect(!wide(0xE92D, 0x4010)); // push.w {r4, lr}
    try std.testing.expect(!wide(0xF8D0, 0x1004)); // ldr.w r1, [r0, #4]
    try std.testing.expect(!wide(0xFB00, 0xF001)); // mul.w
    try std.testing.expect(!wide(0xE8BD, 0x4010)); // pop.w {r4, lr}
}
