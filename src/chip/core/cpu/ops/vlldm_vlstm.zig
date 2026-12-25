//! VLLDM and VLSTM (T1, and the Armv8.1-M T2 forms), the lazy FP context
//! load and store Secure code runs around a call into Non-secure code.
//!
//!   hw1 1110 1100 001 L Rn    hw2 0000 1010 T 000 0000
//!
//! L set is VLLDM. T set is the T2 form (D0-D31 in the register list), which
//! needs Armv8.1-M; the two forms behave the same here, as in QEMU's
//! trans_VLLDM_VLSTM. Rn = PC is UNPREDICTABLE and stays unclaimed.
//!
//! Per DDI0553: from Non-secure state both are UNDEFINED. With
//! CONTROL.SFPA clear both are NOPs. Rn must be 8-byte aligned. The frame
//! is the extended one: S0-S15 at 0, FPSCR at 0x40, VPR at 0x44 (MVE),
//! S16-S31 from 0x48 when FPCCR.TS is set.
//! - VLSTM with FPCCR.LSPEN clear stores the context now (and with TS set
//!   clears the registers, FPSCR and VPR); with LSPEN set it only arms lazy
//!   preservation: FPCAR = Rn, LSPACT, S, USER and THREAD. Either way it
//!   clears CONTROL.FPCA.
//! - VLLDM with LSPACT set just clears it (nothing was stored); otherwise
//!   it loads the context back. Either way it sets CONTROL.FPCA.
//!
//! The checks run in QEMU's v7m_vlstm/v7m_vlldm order (RA8EMU-351), all
//! before any memory access or state change: SFPA clear is a NOP, then a
//! CPACR refusal is a NOCP UsageFault, then VLSTM with LSPACT already set is
//! a SecureFault with LSERR, then a misaligned Rn is an UNALIGNED fault.
//! VLLDM with LSPACT set only clears it, so it never checks alignment.
//! NSACR is not read: both forms are UNDEFINED from Non-secure state.
const std = @import("std");

const control_bits = @import("../regs.zig").control_bits;
const cpacr = @import("../fpu/cpacr.zig");
const Cpu = @import("../cpu.zig").Cpu;
const Fpscr = @import("../fpu/fpscr.zig").Fpscr;
const Instr = @import("../instr.zig").Instr;
const op = @import("../op.zig");
const sysreg = @import("../sysreg.zig");

const chip_root = @import("../../../root.zig");
const fixture = @import("../exception/test_ram.zig");

pub const encodings = struct {
    pub const mask: u16 = 0xFFE0;
    pub const first: u16 = 0xEC20;
    const load_bit: u16 = 1 << 4;
    const second_mask: u16 = 0xFF7F;
    pub const second: u16 = 0x0A00;
    const t2_bit: u16 = 1 << 7;
    pub const pc: u4 = 15;
};

pub const offset = struct {
    pub const fpscr: u32 = 0x40;
    pub const vpr: u32 = 0x44;
    pub const high: u32 = 0x48;
};

pub const Fields = struct { load: bool, t2: bool, rn: u4 };

/// T1 runs on every Armv8-M core with an FPU; T2 is registered behind v8_1m.
pub const group: op.Group = .{ .name = "vlldm_vlstm", .decode = decodeT1, .oracle = false };
pub const group_t2: op.Group = .{ .name = "vlldm_vlstm_t2", .decode = decodeT2, .oracle = false };

/// The decoded instruction, or null when neither form claims it.
pub fn fields(instr: Instr) ?Fields {
    const e = encodings;
    if (instr.size != 4 or instr.hw1 & e.mask != e.first) return null;
    if (instr.hw2 & e.second_mask != e.second) return null;
    const rn: u4 = @truncate(instr.hw1);
    if (rn == e.pc) return null;
    return .{ .load = instr.hw1 & e.load_bit != 0, .t2 = instr.hw2 & e.t2_bit != 0, .rn = rn };
}

fn decodeT1(instr: Instr) ?op.Exec {
    const f = fields(instr) orelse return null;
    return if (f.t2) null else exec;
}

fn decodeT2(instr: Instr) ?op.Exec {
    const f = fields(instr) orelse return null;
    return if (f.t2) exec else null;
}

fn exec(cpu: *Cpu, instr: Instr) op.Error!void {
    const f = fields(instr).?;
    if (cpu.banked.current != .secure) return error.Undefined;
    if (cpu.regs.control & control_bits.sfpa == 0) return;
    const verdict = cpacr.check(.{ .cpacr = cpu.fp.cpacr, .privileged = sysreg.privileged(&cpu.regs) });
    if (!verdict.enabled) return error.NoCoprocessor;
    const at = cpu.regs.get(f.rn);
    if (f.load) return load(cpu, at);
    if (cpu.fp.context.fpccr.lspact == 1) return error.LazyStateError;
    if (at & 7 != 0) return error.Unaligned;
    return store(cpu, at);
}

fn store(cpu: *Cpu, at: u32) op.Error!void {
    const fp = &cpu.fp;
    if (fp.context.fpccr.lspen == 1) {
        fp.context.writeFpcar(at);
        const handler = cpu.regs.handlerMode();
        fp.context.fpccr.lspact = 1;
        fp.context.fpccr.s = 1;
        fp.context.fpccr.thread = @intFromBool(!handler);
        fp.context.fpccr.user = @intFromBool(!handler and cpu.regs.control & control_bits.npriv != 0);
    } else {
        const ts = fp.context.fpccr.ts == 1;
        for (0..words(ts)) |i| {
            try put(cpu, at +% slot(i), fp.bank.readS(@intCast(i)));
        }
        try put(cpu, at +% offset.fpscr, fp.fpscr.bits());
        if (cpu.profile.mve) try put(cpu, at +% offset.vpr, @bitCast(fp.vpr));
        if (ts) {
            for (0..32) |i| {
                fp.bank.writeS(@intCast(i), 0);
            }
            fp.fpscr = Fpscr.fromBits(0);
            fp.vpr = @bitCast(@as(u32, 0));
        }
    }
    cpu.regs.control &= ~control_bits.fpca;
}

fn load(cpu: *Cpu, at: u32) op.Error!void {
    const fp = &cpu.fp;
    if (fp.context.fpccr.lspact == 1) {
        fp.context.fpccr.lspact = 0;
    } else {
        if (at & 7 != 0) return error.Unaligned;
        const ts = fp.context.fpccr.ts == 1;
        for (0..words(ts)) |i| {
            fp.bank.writeS(@intCast(i), try get(cpu, at +% slot(i)));
        }
        fp.fpscr = Fpscr.fromBits(try get(cpu, at +% offset.fpscr));
        if (cpu.profile.mve) fp.vpr = @bitCast((try get(cpu, at +% offset.vpr)) & 0x00FF_FFFF);
    }
    cpu.regs.control |= control_bits.fpca;
}

/// S registers in the frame: 16, or all 32 when FPCCR.TS is set.
fn words(ts: bool) usize {
    return if (ts) 32 else 16;
}

/// Frame offset of S[i]: S16-S31 sit after the FPSCR and VPR words.
pub fn slot(i: usize) u32 {
    const n: u32 = @intCast(i);
    return if (n < 16) n * 4 else offset.high + (n - 16) * 4;
}

fn put(cpu: *Cpu, address: u32, value: u32) op.Error!void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    try cpu.bus.write(address, &bytes);
}

fn get(cpu: *Cpu, address: u32) op.Error!u32 {
    var bytes: [4]u8 = undefined;
    try cpu.bus.read(address, &bytes);
    return std.mem.readInt(u32, &bytes, .little);
}

const vl = @This();

const table = chip_root.core.cpu.ops.table;

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const test_control_bits = chip_root.core.cpu.regs.control_bits;

const test_cpacr = chip_root.core.cpu.fpu.cpacr;

const vlstm = [2]u16{ 0xEC20, 0x0A00 };

const vlldm = [2]u16{ 0xEC30, 0x0A00 };

const vlstm_t2 = [2]u16{ 0xEC23, 0x0A80 };

const vlldm_t2 = [2]u16{ 0xEC33, 0x0A80 };

const frame: u32 = fixture.base + 0x200;

fn wide(pair: [2]u16) test_Instr {
    return .{ .address = fixture.code, .hw1 = pair[0], .hw2 = pair[1], .size = 4 };
}

fn run(cpu: *test_Cpu, pair: [2]u16) !void {
    const g = if (pair[1] & vl.encodings.t2_bit != 0) vl.group_t2 else vl.group;
    try g.decode(wide(pair)).?(cpu, wide(pair));
}

/// Secure, CP10 enabled, SFPA and FPCA set, LSPEN clear, every S register
/// and VPR non-zero, R0 and R3 at the frame.
fn ready(ram: *fixture.Ram) !test_Cpu {
    var cpu = try fixture.boot(ram);
    cpu.fp.cpacr = test_cpacr.full_access;
    cpu.regs.control |= test_control_bits.sfpa | test_control_bits.fpca;
    cpu.fp.context.fpccr.lspen = 0;
    for (0..32) |i| {
        cpu.fp.bank.writeS(@intCast(i), 0x3F80_0000 + @as(u32, @intCast(i)));
    }
    cpu.fp.fpscr = @TypeOf(cpu.fp.fpscr).fromBits(0x0004_0000);
    cpu.fp.vpr = @bitCast(@as(u32, 0x0000_ABCD));
    cpu.regs.set(0, frame);
    cpu.regs.set(3, frame);
    return cpu;
}

test "vlstm stores S0-S15, FPSCR and VPR and clears FPCA, registers kept with TS clear" {
    var ram: fixture.Ram = .{};
    var cpu = try ready(&ram);
    try run(&cpu, vlstm);
    for (0..16) |i| {
        try std.testing.expectEqual(0x3F80_0000 + @as(u32, @intCast(i)), ram.word(frame + vl.slot(i)));
    }
    try std.testing.expectEqual(cpu.fp.fpscr.bits(), ram.word(frame + vl.offset.fpscr));
    try std.testing.expectEqual(@as(u32, 0xABCD), ram.word(frame + vl.offset.vpr));
    try std.testing.expectEqual(@as(u32, 0), ram.word(frame + vl.slot(16)));
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.control & test_control_bits.fpca);
    try std.testing.expectEqual(@as(u32, 0x3F80_0005), cpu.fp.bank.readS(5));
}

test "vlstm with TS set stores S16-S31 after VPR and clears the context" {
    var ram: fixture.Ram = .{};
    var cpu = try ready(&ram);
    cpu.fp.context.fpccr.ts = 1;
    try run(&cpu, vlstm_t2);
    try std.testing.expectEqual(@as(u32, 0x3F80_0010), ram.word(frame + 0x48));
    try std.testing.expectEqual(@as(u32, 0x3F80_001F), ram.word(frame + 0x84));
    try std.testing.expectEqual(@as(u32, 0), cpu.fp.bank.readS(31));
    try std.testing.expectEqual(@as(u32, 0), cpu.fp.fpscr.bits());
    try std.testing.expectEqual(@as(u32, 0), @as(u32, @bitCast(cpu.fp.vpr)));
}

test "vlldm loads back what vlstm stored and sets FPCA" {
    var ram: fixture.Ram = .{};
    var cpu = try ready(&ram);
    cpu.fp.context.fpccr.ts = 1;
    try run(&cpu, vlstm);
    try run(&cpu, vlldm_t2);
    try std.testing.expectEqual(@as(u32, 0x3F80_0007), cpu.fp.bank.readS(7));
    try std.testing.expectEqual(@as(u32, 0x3F80_001E), cpu.fp.bank.readS(30));
    try std.testing.expectEqual(@as(u32, 0x0004_0000), cpu.fp.fpscr.bits());
    try std.testing.expectEqual(@as(u32, 0xABCD), @as(u32, @bitCast(cpu.fp.vpr)));
    try std.testing.expect(cpu.regs.control & test_control_bits.fpca != 0);
}

test "vlstm with LSPEN set arms lazy preservation and writes nothing" {
    var ram: fixture.Ram = .{};
    var cpu = try ready(&ram);
    cpu.fp.context.fpccr.lspen = 1;
    try run(&cpu, vlstm);
    try std.testing.expectEqual(frame, cpu.fp.context.fpcar);
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.context.fpccr.lspact);
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.context.fpccr.s);
    try std.testing.expectEqual(@as(u32, 0), ram.word(frame));
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.control & test_control_bits.fpca);
}

test "vlldm with LSPACT set only clears it" {
    var ram: fixture.Ram = .{};
    var cpu = try ready(&ram);
    cpu.fp.context.fpccr.lspact = 1;
    try run(&cpu, vlldm);
    try std.testing.expectEqual(@as(u1, 0), cpu.fp.context.fpccr.lspact);
    try std.testing.expectEqual(@as(u32, 0x3F80_0002), cpu.fp.bank.readS(2));
    try std.testing.expect(cpu.regs.control & test_control_bits.fpca != 0);
}

test "SFPA clear is a NOP, Non-secure is UNDEFINED, Rn must be 8-byte aligned" {
    var ram: fixture.Ram = .{};
    var cpu = try ready(&ram);
    cpu.regs.control &= ~test_control_bits.sfpa;
    try run(&cpu, vlstm);
    try std.testing.expectEqual(@as(u32, 0), ram.word(frame));
    try std.testing.expect(cpu.regs.control & test_control_bits.fpca != 0);
    cpu.regs.control |= test_control_bits.sfpa;
    cpu.regs.set(0, frame + 4);
    try std.testing.expectError(error.Unaligned, run(&cpu, vlstm));
    cpu.banked.current = .non_secure;
    try std.testing.expectError(error.Undefined, run(&cpu, vlldm));
}

test "T1 and T2 split by group, Rn = PC unclaimed, and the table routes each once" {
    try std.testing.expect(vl.group.decode(wide(vlstm_t2)) == null);
    try std.testing.expect(vl.group_t2.decode(wide(vlstm)) == null);
    try std.testing.expect(vl.fields(wide(.{ 0xEC2F, 0x0A00 })) == null);
    for ([_][2]u16{ vlstm, vlldm, vlstm_t2, vlldm_t2 }) |pair| {
        var claimed: usize = 0;
        for (table.groups) |g| {
            if (g.decode(wide(pair)) != null) claimed += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), claimed);
    }
}

test "CPACR refusing CP10 is NOCP before any store or state change" {
    var ram: fixture.Ram = .{};
    var cpu = try ready(&ram);
    cpu.fp.cpacr = 0;
    try std.testing.expectError(error.NoCoprocessor, run(&cpu, vlstm));
    try std.testing.expectError(error.NoCoprocessor, run(&cpu, vlldm_t2));
    try std.testing.expectEqual(@as(u32, 0), ram.word(frame));
    try std.testing.expect(cpu.regs.control & test_control_bits.fpca != 0);
    try std.testing.expectEqual(@as(u32, 0x3F80_0002), cpu.fp.bank.readS(2));
}

test "privileged-only CP10 refuses unprivileged Thread mode" {
    var ram: fixture.Ram = .{};
    var cpu = try ready(&ram);
    cpu.fp.cpacr = 0x0050_0000;
    try run(&cpu, vlstm);
    try std.testing.expect(cpu.regs.control & test_control_bits.fpca == 0);
    if (!cpu.regs.handlerMode()) {
        cpu.regs.control |= test_control_bits.npriv | test_control_bits.fpca;
        try std.testing.expectError(error.NoCoprocessor, run(&cpu, vlstm));
    }
}

test "VLSTM with LSPACT already set is LSERR before any store" {
    var ram: fixture.Ram = .{};
    var cpu = try ready(&ram);
    cpu.fp.context.fpccr.lspact = 1;
    try std.testing.expectError(error.LazyStateError, run(&cpu, vlstm));
    try std.testing.expectError(error.LazyStateError, run(&cpu, vlstm_t2));
    try std.testing.expectEqual(@as(u32, 0), ram.word(frame));
    try std.testing.expect(cpu.regs.control & test_control_bits.fpca != 0);
    try std.testing.expectEqual(@as(u1, 1), cpu.fp.context.fpccr.lspact);
}

test "LSERR is checked before alignment; VLLDM with LSPACT skips alignment" {
    var ram: fixture.Ram = .{};
    var cpu = try ready(&ram);
    cpu.fp.context.fpccr.lspact = 1;
    cpu.regs.set(0, frame + 4);
    try std.testing.expectError(error.LazyStateError, run(&cpu, vlstm));
    try run(&cpu, vlldm);
    try std.testing.expectEqual(@as(u1, 0), cpu.fp.context.fpccr.lspact);
    try std.testing.expectError(error.Unaligned, run(&cpu, vlldm));
}

test "vlldm clears reserved VPR[31:24] bits loaded from memory" {
    var ram: fixture.Ram = .{};
    var cpu = try ready(&ram);
    try run(&cpu, vlstm);
    ram.putWord(frame + vl.offset.vpr, 0xFF84_1234);
    try run(&cpu, vlldm);
    try std.testing.expectEqual(@as(u32, 0x0084_1234), @as(u32, @bitCast(cpu.fp.vpr)));
}
