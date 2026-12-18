//! Tail-predicated low-overhead loops (RA8EMU-236): DLSTP, WLSTP, LETP and
//! LCTP. The arithmetic lives in mve/tail.zig; this group decodes the four
//! and applies it to LR, PC and FPSCR.LTPSIZE. Each runs ExecuteFPCheck()
//! through fp_gate, as the Arm ARM asks.
//!
//! The non-predicated DLS, WLS and LE stay with ops/lob.zig, whose decode
//! refuses every form claimed here. Refused here as well: SP or PC as the
//! count register (PC is a related encoding: LCTP, LE or LE forever).
const std = @import("std");

const Cpu = @import("../../cpu.zig").Cpu;
const Instr = @import("../../instr.zig").Instr;
const lob = @import("../../../lob.zig");
const op = @import("../../op.zig");
const tail = @import("../../mve/all.zig").tail;

const chip_root = @import("../../../../root.zig");

pub const encodings = struct {
    /// DLSTP, WLSTP and VCTP share 0xF0sn: s the element size, n Rn.
    pub const setup_mask: u16 = 0xFFC0;
    pub const setup: u16 = 0xF000;
    pub const size_shift: u4 = 4;
    pub const rn_mask: u16 = 0x000F;
    pub const dlstp_second: u16 = 0xE001;
    /// WLSTP and LETP carry a branch: 0b1100 xxxx xxxx xxx1.
    pub const branch_mask: u16 = 0xF001;
    pub const branch: u16 = 0xC001;
    pub const letp_first: u16 = 0xF01F;
    pub const lctp_first: u16 = 0xF00F;
    pub const lctp_second: u16 = 0xE001;
    pub const sp: u4 = 13;
    pub const pc: u4 = 15;
};

pub const Kind = enum { dlstp, wlstp, letp, lctp };

pub const Fields = struct {
    kind: Kind,
    size: u2 = 0,
    rn: u4 = 0,
    /// Branch distance in bytes: forward for WLSTP, backward for LETP.
    offset: u32 = 0,
};

pub const group: op.Group = .{ .name = "mve_lob_tp", .decode = decode, .oracle = false };

fn distance(hw2: u16) u32 {
    const e = lob.encoding;
    const halfwords: u32 = (hw2 & e.distance_mask) | ((hw2 >> e.distance_lsb) & 1);
    return halfwords * 2;
}

/// The decoded instruction, or null when this group does not claim it.
pub fn fields(instr: Instr) ?Fields {
    const e = encodings;
    if (instr.size != 4) return null;
    const hw1 = instr.hw1;
    const hw2 = instr.hw2;
    if (hw1 == e.letp_first and hw2 & e.branch_mask == e.branch) {
        return .{ .kind = .letp, .offset = distance(hw2) };
    }
    if (hw1 == e.lctp_first and hw2 == e.lctp_second) return .{ .kind = .lctp };
    if (hw1 & e.setup_mask != e.setup) return null;
    const rn: u4 = @truncate(hw1 & e.rn_mask);
    if (rn == e.sp or rn == e.pc) return null;
    const size: u2 = @truncate(hw1 >> e.size_shift);
    if (hw2 == e.dlstp_second) return .{ .kind = .dlstp, .size = size, .rn = rn };
    if (hw2 & e.branch_mask == e.branch) {
        return .{ .kind = .wlstp, .size = size, .rn = rn, .offset = distance(hw2) };
    }
    return null;
}

fn decode(instr: Instr) ?op.Exec {
    _ = fields(instr) orelse return null;
    return exec;
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = fields(instr).?;
    const after = instr.address +% 4;
    const fpscr = &cpu.fp.fpscr;
    switch (f.kind) {
        .dlstp, .wlstp => {
            const s = tail.start(f.size, cpu.regs.get(f.rn), f.kind == .wlstp, cpu.regs.lr, fpscr.ltpsize);
            cpu.regs.lr = s.lr;
            fpscr.ltpsize = s.ltpsize;
            cpu.regs.pc = if (s.enter) after else after +% f.offset;
        },
        .letp => {
            const e = tail.end(cpu.regs.lr, fpscr.ltpsize);
            cpu.regs.lr = e.lr;
            fpscr.ltpsize = e.ltpsize;
            cpu.regs.pc = if (e.again) after -% f.offset else after;
        },
        .lctp => {
            fpscr.ltpsize = tail.none;
            cpu.regs.pc = after;
        },
    }
}

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const tp = @This();

const test_decode = chip_root.core.cpu.decode;

fn at(address: u32, hw1: u16, hw2: u16) test_Instr {
    return .{ .address = address, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn run(cpu: *test_Cpu, instr: test_Instr) !void {
    const t_exec = tp.group.decode(instr) orelse return error.NotClaimed;
    try t_exec(cpu, instr);
}

test "the fields of each form" {
    const d = tp.fields(at(0x08, 0xF02C, 0xE001)).?;
    try std.testing.expectEqual(tp.Fields{ .kind = .dlstp, .size = 2, .rn = 12 }, d);
    const w = tp.fields(at(0x10, 0xF002, 0xC80F)).?;
    try std.testing.expectEqual(tp.Fields{ .kind = .wlstp, .size = 0, .rn = 2, .offset = 30 }, w);
    const w32 = tp.fields(at(0x14, 0xF020, 0xC80D)).?;
    try std.testing.expectEqual(@as(u32, 26), w32.offset);
    const l = tp.fields(at(0x1A, 0xF01F, 0xC80F)).?;
    try std.testing.expectEqual(tp.Fields{ .kind = .letp, .offset = 30 }, l);
    try std.testing.expectEqual(tp.Kind.lctp, tp.fields(at(0x2E, 0xF00F, 0xE001)).?.kind);
}

test "DLSTP loads LR and LTPSIZE and falls through" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.set(12, 10);
    try run(&cpu, at(0x08, 0xF02C, 0xE001));
    try std.testing.expectEqual(@as(u32, 10), cpu.regs.lr);
    try std.testing.expectEqual(@as(u3, 2), cpu.fp.fpscr.ltpsize);
    try std.testing.expectEqual(@as(u32, 0x0C), cpu.regs.pc);
    cpu.regs.set(1, 3);
    try run(&cpu, at(0x0C, 0xF031, 0xE001));
    try std.testing.expectEqual(@as(u3, 3), cpu.fp.fpscr.ltpsize);
}

test "WLSTP with a zero count skips the loop and keeps LR and LTPSIZE" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.lr = 0x99;
    try run(&cpu, at(0x10, 0xF002, 0xC80F));
    try std.testing.expectEqual(@as(u32, 0x32), cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 0x99), cpu.regs.lr);
    try std.testing.expectEqual(@as(u3, 4), cpu.fp.fpscr.ltpsize);
}

test "WLSTP with a count enters the loop" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.regs.set(2, 5);
    try run(&cpu, at(0x10, 0xF002, 0xC80F));
    try std.testing.expectEqual(@as(u32, 0x14), cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 5), cpu.regs.lr);
    try std.testing.expectEqual(@as(u3, 0), cpu.fp.fpscr.ltpsize);
}

test "LETP takes a vector off LR and branches back" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.fp.fpscr.ltpsize = 2;
    cpu.regs.lr = 10;
    try run(&cpu, at(0x1A, 0xF01F, 0xC80F));
    try std.testing.expectEqual(@as(u32, 0x00), cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 6), cpu.regs.lr);
    try std.testing.expectEqual(@as(u3, 2), cpu.fp.fpscr.ltpsize);
}

test "LETP on the last iteration falls through and resets LTPSIZE" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.fp.fpscr.ltpsize = 2;
    cpu.regs.lr = 3;
    try run(&cpu, at(0x1A, 0xF01F, 0xC80F));
    try std.testing.expectEqual(@as(u32, 0x1E), cpu.regs.pc);
    try std.testing.expectEqual(@as(u32, 3), cpu.regs.lr);
    try std.testing.expectEqual(@as(u3, 4), cpu.fp.fpscr.ltpsize);
}

test "LCTP resets LTPSIZE" {
    var cpu: test_Cpu = .{ .bus = undefined };
    cpu.fp.fpscr.ltpsize = 1;
    try run(&cpu, at(0x2E, 0xF00F, 0xE001));
    try std.testing.expectEqual(@as(u3, 4), cpu.fp.fpscr.ltpsize);
    try std.testing.expectEqual(@as(u32, 0x32), cpu.regs.pc);
}

test "SP, PC and the non-predicated loop forms are not claimed" {
    const refused = [_][2]u16{
        .{ 0xF02D, 0xE001 }, // DLSTP.32 with SP
        .{ 0xF01F, 0xE001 }, // DLSTP.16 with PC
        .{ 0xF00D, 0xC80F }, // WLSTP.8 with SP
        .{ 0xF00F, 0xC80F }, // LE
        .{ 0xF02F, 0xC80F }, // LE forever
        .{ 0xF040, 0xE001 }, // DLS
        .{ 0xF040, 0xC80F }, // WLS
    };
    for (refused) |e| {
        try std.testing.expect(tp.fields(at(0, e[0], e[1])) == null);
    }
}

test "the table routes the tail-predicated forms here and DLS to lob" {
    const mine = [_][2]u16{
        .{ 0xF000, 0xE001 },
        .{ 0xF013, 0xE001 },
        .{ 0xF020, 0xC80D },
        .{ 0xF01F, 0xC80F },
        .{ 0xF00F, 0xE001 },
    };
    for (mine) |e| {
        const hit = test_decode.decode(at(0, e[0], e[1])) orelse return error.NotClaimed;
        try std.testing.expectEqualStrings("mve_lob_tp", hit.group);
    }
    const dls = test_decode.decode(at(0, 0xF040, 0xE001)) orelse return error.NotClaimed;
    try std.testing.expectEqualStrings("lob", dls.group);
}
