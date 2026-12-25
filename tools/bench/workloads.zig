//! Deterministic Cortex-M85 micro-benchmarks and firmware workloads (RA8EMU-1417).
const std = @import("std");

const chip = @import("ra8_chip");

const Guest = chip.core.cpu.memory.guest.Guest;
const memmap = chip.core.memmap;

pub const Spec = struct {
    name: []const u8,
    kind: Kind,
    default_budget: u64,
};

pub const Kind = enum {
    alu_conflict,
    alu_chain,
    ui_blit,
    mve_vector,
    elf_nnf,
};

pub const all = [_]Spec{
    .{ .name = "alu_conflict", .kind = .alu_conflict, .default_budget = 400_000 },
    .{ .name = "alu_chain", .kind = .alu_chain, .default_budget = 400_000 },
    .{ .name = "ui_blit", .kind = .ui_blit, .default_budget = 400_000 },
    .{ .name = "mve_vector", .kind = .mve_vector, .default_budget = 250_000 },
    .{ .name = "elf_nnf", .kind = .elf_nnf, .default_budget = 300_000 },
};

pub const Prepared = struct {
    vector_base: u32,
    init_r0: u32 = 0,
    init_r1: u32 = 0,
    init_r2: u32 = 0,
    init_r3: u32 = 0,
    enable_fpu: bool = false,
};

pub fn prepare(kind: Kind, ram: Guest) !Prepared {
    return switch (kind) {
        .alu_conflict => try loadAluConflict(ram),
        .alu_chain => try loadAluChain(ram),
        .ui_blit => try loadUiBlit(ram),
        .mve_vector => try loadMveVector(ram),
        .elf_nnf => .{ .vector_base = memmap.mram_base, .enable_fpu = true },
    };
}

fn writeVectors(ram: Guest, sp: u32, entry: u32) !void {
    try ram.program(memmap.mram_base + 0x00, &u32Bytes(sp));
    try ram.program(memmap.mram_base + 0x04, &u32Bytes(entry | 1));
}

fn writeCode(ram: Guest, base: u32, halves: []const u16) !void {
    for (halves, 0..) |hw, i| {
        const byte_off = std.math.mul(usize, i, 2) catch return error.AddressOverflow;
        const off_u32 = std.math.cast(u32, byte_off) orelse return error.AddressOverflow;
        const at = std.math.add(u32, base, off_u32) catch return error.AddressOverflow;
        try ram.program(at, &u16Bytes(hw));
    }
}

fn u16Bytes(v: u16) [2]u8 {
    var out: [2]u8 = undefined;
    std.mem.writeInt(u16, &out, v, .little);
    return out;
}

fn u32Bytes(v: u32) [4]u8 {
    var out: [4]u8 = undefined;
    std.mem.writeInt(u32, &out, v, .little);
    return out;
}

fn branchDelta(pc: u32, target: u32, min_off: i64, max_off: i64) !i32 {
    const delta: i64 = @as(i64, target) - (@as(i64, pc) + 4);
    if ((delta & 1) != 0 or delta < min_off or delta > max_off) return error.BranchOutOfRange;
    return @intCast(delta);
}

fn encodeBl(pc: u32, target: u32) ![2]u16 {
    const delta_i32 = try branchDelta(pc, target, -16_777_216, 16_777_214);
    const delta: u32 = @bitCast(delta_i32);
    const s: u16 = @intCast((delta >> 24) & 1);
    const bit1: u16 = @intCast((delta >> 23) & 1);
    const bit2: u16 = @intCast((delta >> 22) & 1);
    const j1: u16 = (bit1 ^ 1) ^ s;
    const j2: u16 = (bit2 ^ 1) ^ s;
    const imm10: u16 = @intCast((delta >> 12) & 0x3FF);
    const imm11: u16 = @intCast((delta >> 1) & 0x7FF);
    return .{
        0xF000 | (s << 10) | imm10,
        0xD000 | (j1 << 13) | (j2 << 11) | imm11,
    };
}

fn encodeB(pc: u32, target: u32) !u16 {
    const delta = try branchDelta(pc, target, -2048, 2046);
    const imm11: u11 = @bitCast(@as(i11, @intCast(delta >> 1)));
    return 0xE000 | @as(u16, imm11);
}

fn encodeBne(pc: u32, target: u32) !u16 {
    const delta = try branchDelta(pc, target, -256, 254);
    const imm8: u8 = @bitCast(@as(i8, @intCast(delta >> 1)));
    return 0xD100 | @as(u16, imm8);
}

/// Three hot basic blocks spaced by 2048 bytes (exact 1024-slot direct-mapped
/// alias stride) calling each other in a tight ALU/branch loop.
fn loadAluConflict(ram: Guest) !Prepared {
    const blk_a = memmap.mram_base + 0x0100;
    const blk_b = memmap.mram_base + 0x0900;
    const blk_c = memmap.mram_base + 0x1100;
    try writeVectors(ram, memmap.dtcm_base + 0x8000, blk_a);

    const bl_b = try encodeBl(blk_a + 10, blk_b);
    const bl_c = try encodeBl(blk_b + 8, blk_c);
    const code_a = [_]u16{
        0x1840, // adds r0, r0, r1
        0x4048, // eors r0, r1
        0x0842, // lsrs r2, r0, #1
        0x1881, // adds r1, r0, r2
        0x3007, // adds r0, #7
        bl_b[0],
        bl_b[1],
        0x3B01, // subs r3, #1
        try encodeBne(blk_a + 16, blk_a),
        0xBE00, // bkpt #0
    };
    const code_b = [_]u16{
        0xB500, // push {lr}
        0x4051, // eors r1, r2
        0x008A, // lsls r2, r1, #2
        0x1809, // adds r1, r1, r0
        bl_c[0],
        bl_c[1],
        0xBD00, // pop {pc}
    };
    const code_c = [_]u16{
        0x4042, // eors r2, r0
        0x08D0, // lsrs r0, r2, #3
        0x1840, // adds r0, r0, r1
        0x310D, // adds r1, #13
        0x4770, // bx lr
    };
    try writeCode(ram, blk_a, &code_a);
    try writeCode(ram, blk_b, &code_b);
    try writeCode(ram, blk_c, &code_c);
    return .{
        .vector_base = memmap.mram_base,
        .init_r0 = 0x1357_9BDF,
        .init_r1 = 0x2468_ACE1,
        .init_r2 = 0x55AA_33CC,
        .init_r3 = 0x0FFF_FFFF,
    };
}

/// Multi-block ALU + conditional branch chain without set conflicts, isolating
/// direct block-to-block chaining and CPU step dispatch overhead.
fn loadAluChain(ram: Guest) !Prepared {
    const blk_a = memmap.mram_base + 0x0100;
    const blk_b = memmap.mram_base + 0x0120;
    const blk_c = memmap.mram_base + 0x0140;
    try writeVectors(ram, memmap.dtcm_base + 0x8000, blk_a);

    const code_a = [_]u16{
        0x3005, // adds r0, #5
        0x4048, // eors r0, r1
        0x4210, // tst r0, r2
        try encodeBne(blk_a + 6, blk_b),
        0x1841, // adds r1, r0, r1
        try encodeB(blk_a + 10, blk_c),
    };
    const code_b = [_]u16{
        0x0849, // lsrs r1, r1, #1
        0x4041, // eors r1, r0
        0x3103, // adds r1, #3
        try encodeB(blk_b + 6, blk_c),
    };
    const code_c = [_]u16{
        0x1808, // adds r0, r1, r0
        0x3B01, // subs r3, #1
        try encodeBne(blk_c + 4, blk_a),
        0xBE00, // bkpt #0
    };
    try writeCode(ram, blk_a, &code_a);
    try writeCode(ram, blk_b, &code_b);
    try writeCode(ram, blk_c, &code_c);
    return .{
        .vector_base = memmap.mram_base,
        .init_r0 = 0xCAFE_BABE,
        .init_r1 = 0x1020_3040,
        .init_r2 = 1,
        .init_r3 = 0x0FFF_FFFF,
    };
}

/// UI-like blit/blend loop: reads 32-bit pixels from DTCM tile + MRAM LUT,
/// blends and writes to SRAM framebuffer while keeping loop state in DTCM.
fn loadUiBlit(ram: Guest) !Prepared {
    const code_base = memmap.mram_base + 0x0100;
    const dtcm_src = memmap.dtcm_base + 0x0400;
    const dtcm_state = memmap.dtcm_base + 0x0200;
    const sram_dst = memmap.sram_base + 0x1000;
    const mram_lut = memmap.mram_base + 0x4000;
    try writeVectors(ram, memmap.dtcm_base + 0x8000, code_base);

    var i: u32 = 0;
    while (i < 64) : (i += 1) {
        const pix = 0xFF00_0000 | (i *% 0x0003_0507);
        try ram.write(dtcm_src + i * 4, &u32Bytes(pix));
        try ram.program(mram_lut + i * 4, &u32Bytes(pix ^ 0x0055_AA33));
    }
    try ram.write(dtcm_state, &u32Bytes(63 * 4));

    const code = [_]u16{
        0x27FC, // movs r7, #0xFC
        0x681C, // loop: ldr r4, [r3, #0]       (DTCM load)
        0x5905, // ldr r5, [r0, r4]             (DTCM pixel load)
        0x5916, // ldr r6, [r2, r4]             (MRAM LUT load)
        0x4075, // eors r5, r6
        0x19AD, // adds r5, r5, r6
        0x510D, // str r5, [r1, r4]             (SRAM framebuffer store)
        0x3C04, // subs r4, #4
        0x403C, // ands r4, r7
        0x601C, // str r4, [r3, #0]             (DTCM state store)
        try encodeB(code_base + 20, code_base + 2),
    };
    try writeCode(ram, code_base, &code);
    return .{
        .vector_base = memmap.mram_base,
        .init_r0 = dtcm_src,
        .init_r1 = sram_dst,
        .init_r2 = mram_lut,
        .init_r3 = dtcm_state,
    };
}

/// NPU/vector-style MVE (Helium) integer vector stream over DTCM and SRAM.
fn loadMveVector(ram: Guest) !Prepared {
    const code_base = memmap.mram_base + 0x0100;
    const vec_a = memmap.dtcm_base + 0x1000;
    const vec_b = memmap.sram_base + 0x2000;
    const vec_c = memmap.sram_base + 0x3000;
    try writeVectors(ram, memmap.dtcm_base + 0x8000, code_base);

    var i: u32 = 0;
    while (i < 64) : (i += 1) {
        try ram.write(vec_a + i * 4, &u32Bytes(i +% 1));
        try ram.write(vec_b + i * 4, &u32Bytes((i *% 3) +% 5));
    }

    const state = memmap.dtcm_base + 0x0200;
    try ram.write(state + 0, &u32Bytes(vec_a));
    try ram.write(state + 4, &u32Bytes(vec_b));
    try ram.write(state + 8, &u32Bytes(vec_c));

    const code = [_]u16{
        0x6820, // ldr r0, [r4, #0]
        0x6861, // ldr r1, [r4, #4]
        0x68A2, // ldr r2, [r4, #8]
        0x2310, // movs r3, #16
        0xECB0, 0x1F04, // inner: vldrw.32 q0, [r0], #16
        0xECB1, 0x3F04, // vldrw.32 q1, [r1], #16
        0xEF20, 0x4842, // vadd.i32 q2, q0, q1
        0xEF26, 0x6844, // vadd.i32 q3, q3, q2
        0xECA2, 0x7F04, // vstrw.32 q3, [r2], #16
        0x3B01, // subs r3, #1
        try encodeBne(code_base + 30, code_base + 8),
        try encodeB(code_base + 32, code_base),
    };
    try writeCode(ram, code_base, &code);
    return .{
        .vector_base = memmap.mram_base,
        .init_r0 = state,
        .enable_fpu = true,
    };
}

test "branch encoders reject misaligned and out-of-range targets" {
    try std.testing.expectError(error.BranchOutOfRange, encodeB(0x100, 0x105));
    try std.testing.expectError(error.BranchOutOfRange, encodeB(0x100, 0x1000));
    try std.testing.expectError(error.BranchOutOfRange, encodeBne(0x100, 0x300));
    try std.testing.expectError(error.BranchOutOfRange, encodeBl(0x100, 0x0200_0000));

    try std.testing.expectEqual(@as(u16, 0xE000), try encodeB(0x100, 0x104));
    try std.testing.expectEqual(@as(u16, 0xD100), try encodeBne(0x100, 0x104));
    const bl = try encodeBl(0x100, 0x104);
    try std.testing.expectEqual([2]u16{ 0xF000, 0xF800 }, bl);
}

test "byte encoders and workload catalog invariants hold" {
    try std.testing.expectEqual([2]u8{ 0x34, 0x12 }, u16Bytes(0x1234));
    try std.testing.expectEqual([4]u8{ 0x78, 0x56, 0x34, 0x12 }, u32Bytes(0x1234_5678));
    try std.testing.expectEqual(@as(usize, 5), all.len);
    for (all) |spec| {
        try std.testing.expect(spec.name.len > 0);
        try std.testing.expect(spec.default_budget > 0);
    }
}
