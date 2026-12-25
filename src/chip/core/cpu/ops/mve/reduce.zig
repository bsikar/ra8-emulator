//! MVE across-vector reductions into the decoder (RA8EMU-632): VADDV{A},
//! VADDLV{A}, VMLADAV{A}{X}, VMLSDAV{A}{X}, VMLALDAV{A}{X} and
//! VMLSLDAV{A}{X}. Encodings per GNU as for armv8.1-m.main+mve.
//! hw1 111U 1110 1111 low writes one register (Rda, even): with hw2[8] set,
//! low sz01 is VADDV and Qn:0 is the 8-bit VMLADAV; with hw2[8] clear,
//! Qn:sz is VMLADAV .16/.32, and U with the subtract bit is the 8-bit
//! VMLSDAV. hw1 111U 1110 1 RdaHi low writes a pair (RdaHi odd): low 1001
//! with hw2[8] set is VADDLV, Qn:sz with hw2[8] clear is VMLALDAV.
//! hw2 Rda X 111 b8 0 0 A 0 Qm sub. U with X, U with a 16/32 subtract,
//! RdaHi of SP and the VRMLALDAVH space stay unclaimed. Only active
//! elements of Qm add in; the instruction advances the VPT block.
const std = @import("std");

const Cpu = @import("../../cpu.zig").Cpu;
const Instr = @import("../../instr.zig").Instr;
const mve = @import("../../mve/all.zig");
const mve_beats = @import("beats.zig");
const op = @import("../../op.zig");

const chip_root = @import("../../../../root.zig");

const Size = mve.qreg.Size;
const reduce = mve.reduce;

pub const group: op.Group = .{ .name = "mve_reduce", .decode = decode, .oracle = false };

pub const encodings = struct {
    /// U and everything below bit 8 masked out.
    pub const hw1_mask: u16 = 0xEF00;
    pub const hw1: u16 = 0xEE00;
    /// Rda, X, b8, A, Qm and sub masked out.
    pub const hw2_mask: u16 = 0x0ED0;
    pub const hw2: u16 = 0x0E00;
};

pub const Kind = enum { addv, addlv, mladav, mlaldav };

pub const Fields = struct {
    kind: Kind,
    size: Size,
    unsigned: bool = false,
    accumulate: bool,
    dual: reduce.Dual = .{},
    rda: u4,
    rda_hi: u4 = 0,
    qn: u3 = 0,
    qm: u3,
};

fn bit(v: u16, n: u4) bool {
    return v >> n & 1 == 1;
}

/// The form an encoding names, or null when this group does not claim it.
pub fn fieldsOf(instr: Instr) ?Fields {
    if (instr.size != 4) return null;
    if (instr.hw1 & encodings.hw1_mask != encodings.hw1) return null;
    if (instr.hw2 & encodings.hw2_mask != encodings.hw2) return null;
    var f: Fields = .{
        .kind = .addv,
        .size = .word,
        .accumulate = bit(instr.hw2, 5),
        .rda = @intCast((instr.hw2 >> 13) * 2),
        .qm = @intCast(instr.hw2 >> 1 & 7),
    };
    if (instr.hw1 & 0x00F0 == 0x00F0) return single(instr, &f);
    if (bit(instr.hw1, 7)) return pair(instr, &f);
    return null;
}

fn single(instr: Instr, f: *Fields) ?Fields {
    const u = bit(instr.hw1, 12);
    const x = bit(instr.hw2, 12);
    const sub = bit(instr.hw2, 0);
    const low = instr.hw1 & 0xF;
    f.qn = @intCast(low >> 1);
    f.kind = .mladav;
    if (bit(instr.hw2, 8)) return singleHigh(f, low, u, x, sub);
    if (sub and u) {
        if (low & 1 == 1) return null;
        f.size = .byte;
    } else {
        if (u and x) return null;
        f.size = if (low & 1 == 1) .word else .half;
        f.unsigned = u;
    }
    f.dual = .{ .unsigned = f.unsigned, .exchange = x, .subtract = sub };
    return f.*;
}

fn singleHigh(f: *Fields, low: u16, u: bool, x: bool, sub: bool) ?Fields {
    if (low & 1 == 1) {
        if (low & 2 != 0 or x or sub) return null;
        f.kind = .addv;
        f.size = sizeOf(low >> 2) orelse return null;
        f.unsigned = u;
        return f.*;
    }
    if (sub or (u and x)) return null;
    f.size = .byte;
    f.unsigned = u;
    f.dual = .{ .unsigned = f.unsigned, .exchange = x, .subtract = sub };
    return f.*;
}

fn pair(instr: Instr, f: *Fields) ?Fields {
    const u = bit(instr.hw1, 12);
    const x = bit(instr.hw2, 12);
    const sub = bit(instr.hw2, 0);
    const hi: u4 = @intCast(instr.hw1 >> 4 & 7);
    if (hi == 6) return null;
    f.rda_hi = hi * 2 + 1;
    f.unsigned = u;
    const low = instr.hw1 & 0xF;
    if (bit(instr.hw2, 8)) {
        if (low != 0b1001 or x or sub) return null;
        f.kind = .addlv;
        return f.*;
    }
    if (u and (x or sub)) return null;
    f.kind = .mlaldav;
    f.qn = @intCast(low >> 1);
    f.size = if (low & 1 == 1) .word else .half;
    f.dual = .{ .unsigned = u, .exchange = x, .subtract = sub };
    return f.*;
}

fn sizeOf(sz: u16) ?Size {
    return switch (sz) {
        0 => .byte,
        1 => .half,
        2 => .word,
        else => null,
    };
}

/// `a` with the elements `mask` leaves inactive cleared, so they add 0.
fn activeOnly(a: u128, size: Size, mask: u16) u128 {
    const n = mve.qreg.lanes(size);
    const width: u4 = @intCast(16 / n);
    var bytes: u16 = 0;
    for (0..n) |k| {
        const e: u8 = @intCast(k);
        if (!mve.predicate.active(mask, size, e)) continue;
        const ones: u16 = (@as(u16, 1) << width) - 1;
        bytes |= ones << @intCast(@as(u16, e) * width);
    }
    return mve.predicate.merge(0, a, bytes);
}

fn decode(instr: Instr) ?op.Exec {
    _ = fieldsOf(instr) orelse return null;
    return exec;
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = fieldsOf(instr).?;
    const bank = &cpu.fp.bank;
    const mask = mve_beats.mask(cpu);
    const qm = activeOnly(mve.qreg.read(bank, f.qm), f.size, mask);
    const qn = mve.qreg.read(bank, f.qn);
    const keep_acc = f.accumulate or (mve_beats.pending(cpu) & 0x000F == 0);
    switch (f.kind) {
        .addv, .mladav => {
            const acc: u32 = if (keep_acc) cpu.regs.get(f.rda) else 0;
            const r = if (f.kind == .addv)
                reduce.addv(acc, qm, f.size, f.unsigned)
            else
                reduce.mladav(acc, qm, qn, f.size, f.dual);
            cpu.regs.set(f.rda, r);
        },
        .addlv, .mlaldav => {
            const old = @as(u64, cpu.regs.get(f.rda_hi)) << 32 | cpu.regs.get(f.rda);
            const acc: u64 = if (keep_acc) old else 0;
            const r = if (f.kind == .addlv)
                reduce.addlv(acc, qm, f.unsigned)
            else
                reduce.mlaldav(acc, qm, qn, f.size, f.dual);
            cpu.regs.set(f.rda, @truncate(r));
            cpu.regs.set(f.rda_hi, @truncate(r >> 32));
        },
    }
    mve_beats.finish(cpu);
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_reduce = @This();

const test_qreg = chip_root.core.cpu.mve.qreg;

const vpt = chip_root.core.cpu.mve.vpt;

const test_decode = chip_root.core.cpu.decode;

fn wide(hw1: u16, hw2: u16) test_Instr {
    return .{ .address = 0, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr = wide(hw1, hw2);
    const t_exec = test_reduce.group.decode(instr) orelse return error.NotClaimed;
    try t_exec(cpu, instr);
}

const test_bytes: u128 = 0x0101_0101_0101_0101_0101_0101_0101_01FF;

test "vaddva.u8 r2, q0 adds every byte to r2" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 0, test_bytes);
    cpu.regs.set(2, 1000);
    try run(&cpu, 0xFEF1, 0x2F20);
    try std.testing.expectEqual(@as(u32, 1000 + 255 + 15), cpu.regs.get(2));
}

test "vmlav.u16 r0, q0, q0 sums the squares" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 0, 0x0000_0000_0000_0000_0000_0000_0003_0002);
    cpu.regs.set(0, 99);
    try run(&cpu, 0xFEF0, 0x0E00);
    try std.testing.expectEqual(@as(u32, 13), cpu.regs.get(0));
}

test "vmlalva.s32 r0, r1 accumulates into the pair" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 1, 0xFFFF_FFFF);
    test_qreg.write(&cpu.fp.bank, 2, 1);
    cpu.regs.set(0, 0);
    cpu.regs.set(1, 1);
    try run(&cpu, 0xEE83, 0x0E24);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), cpu.regs.get(0));
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.get(1));
}

test "inside a VPT block only active elements count and the block advances" {
    var cpu: test_Cpu = .{ .bus = undefined };
    test_qreg.write(&cpu.fp.bank, 0, test_bytes);
    cpu.fp.vpr = vpt.open(.{ .p0 = 0x0003 }, 0b1000);
    try run(&cpu, 0xFEF1, 0x0F00);
    try std.testing.expectEqual(@as(u32, 256), cpu.regs.get(0));
    try std.testing.expect(!vpt.inBlock(cpu.fp.vpr));
}

test "activeOnly clears the inactive elements" {
    try std.testing.expectEqual(@as(u128, 0xFFFF_0000), test_reduce.activeOnly(0xFFFF_FFFF, .half, 0x000C));
}

test "the table routes every form here" {
    const forms = [_][2]u16{
        .{ 0xEEF1, 0x0F00 }, .{ 0xFEF9, 0x2F20 }, .{ 0xEE89, 0x0F00 }, .{ 0xEEF0, 0x0F00 },
        .{ 0xEEF1, 0x0E00 }, .{ 0xEEF2, 0x1E05 }, .{ 0xFEF2, 0x0E25 }, .{ 0xEE82, 0x0E04 },
        .{ 0xFE83, 0x0E04 }, .{ 0xEED3, 0xDE25 },
    };
    for (forms) |e| {
        const hit = test_decode.decode(wide(e[0], e[1])) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_reduce", hit.group);
    }
}

test "unclaimed: u with x, vaddv size 11, rdahi of sp" {
    try std.testing.expect(test_reduce.group.decode(wide(0xFEF4, 0x1E02)) == null);
    try std.testing.expect(test_reduce.group.decode(wide(0xEEFD, 0x0F02)) == null);
    try std.testing.expect(test_reduce.group.decode(wide(0xEEE4, 0x0E02)) == null);
}

test "non-accumulating vaddv preserves partial Rda sum when resumed mid-beats via ECI" {
    const it_state = chip_root.core.cpu.it_state;
    var cpu: test_Cpu = .{ .bus = undefined };
    // High 8 bytes are 0x01 each (sum = 8), low 8 bytes already summed as 100 in beat 0-1.
    test_qreg.write(&cpu.fp.bank, 0, test_bytes);
    cpu.regs.set(0, 100);
    cpu.regs.xpsr = it_state.put(cpu.regs.xpsr, 0x20); // ECI = a0a1
    try run(&cpu, 0xFEF1, 0x0F00); // vaddv.u8 r0, q0 (non-accumulating)
    try std.testing.expectEqual(@as(u32, 108), cpu.regs.get(0));
}
