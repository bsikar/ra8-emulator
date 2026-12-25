//! The FP loads and stores (T1/T2): VLDR/VSTR, VLDM/VSTM and their
//! VPUSH/VPOP aliases. src/chip/core/cpu/fpu/transfer/transfer.zig plans the run of S words; this
//! file reads or writes them through the bus, lowest address first, and
//! writes Rn back only once every access has succeeded.
//!
//!   hw1 1110 110 P U D W L Rn    hw2 Vd 101 sz imm8
//!
//! P set with W clear is VLDR/VSTR; the other P U W choices are VLDM/VSTM
//! except 000, the 64-bit transfers (fp_move). d is Vd:D for singles and
//! D:Vd for doubles. Whatever transfer.zig calls UNDEFINED or
//! UNPREDICTABLE stays unclaimed, which also leaves VSCCLRM (Rn = PC)
//! and VLLDM/VLSTM (P U W = 001) to their own groups. VLDR/VSTR.16 (hw2
//! bits 11:8 = 1001, P set, W clear) moves the halfword at imm8 << 1 from
//! the base: a load writes Zeros(16):value to S[Vd:D], a store writes
//! S[Vd:D]<15:0>; VSTR.16 with a PC base stays unclaimed, and there is no
//! 16-bit VLDM/VSTM. Alignment checks wait on the core lane's MemA support
//! (RA8EMU-85).
const std = @import("std");

const regs = @import("../../regs.zig");

const alignment = @import("../../alignment.zig");
const Cpu = @import("../../cpu.zig").Cpu;
const Fpscr = @import("../../fpu/fpscr.zig").Fpscr;
const Instr = @import("../../instr.zig").Instr;
const op = @import("../../op.zig");
const transfer = @import("../../fpu/transfer/transfer.zig");

const chip_root = @import("../../../../root.zig");

pub const group: op.Group = .{ .name = "fp_mem", .decode = decode, .oracle = false };

pub const Bits = struct { p: u1, u: u1, w: u1, load: bool, rn: u4, d: u5, imm8: u8, double: bool };

pub fn bits(instr: Instr) Bits {
    const double = instr.hw2 >> 8 & 1 == 1;
    const vd: u5 = @intCast(instr.hw2 >> 12);
    const dbit: u5 = @intCast(instr.hw1 >> 6 & 1);
    return .{
        .p = @intCast(instr.hw1 >> 8 & 1),
        .u = @intCast(instr.hw1 >> 7 & 1),
        .w = @intCast(instr.hw1 >> 5 & 1),
        .load = instr.hw1 >> 4 & 1 == 1,
        .rn = @intCast(instr.hw1 & 0xF),
        .d = if (double) dbit << 4 | vd else vd << 1 | dbit,
        .imm8 = @truncate(instr.hw2),
        .double = double,
    };
}

/// The system-register forms use regh:regl in hw1[6]:hw2[15:12].
const SystemBits = struct { p: u1, add: u1, regh: u1, w: u1, load: bool, rn: u4, regl: u4, imm: u7 };

pub fn systemBits(instr: Instr) SystemBits {
    return .{
        .p = @intCast(instr.hw1 >> 8 & 1),
        .add = @intCast(instr.hw1 >> 7 & 1),
        .regh = @intCast(instr.hw1 >> 6 & 1),
        .w = @intCast(instr.hw1 >> 5 & 1),
        .load = instr.hw1 >> 4 & 1 == 1,
        .rn = @intCast(instr.hw1 & 0xF),
        .regl = @intCast(instr.hw2 >> 12),
        .imm = @truncate(instr.hw2),
    };
}

/// FPCXT_NS VLDR/VSTR avoids ExecuteFPCheck when the FP context is inactive.
pub fn isInactiveFpcxtNs(instr: Instr) bool {
    if (!isSystemRegister(instr)) return false;
    const b = systemBits(instr);
    return systemRegister(b) == 14;
}

/// True for Secure-only FPCXT_NS or FPCXT_S memory system-register transfers.
pub fn isFpcxt(instr: Instr) bool {
    if (!isSystemRegister(instr)) return false;
    const reg = systemRegister(systemBits(instr));
    return reg == 14 or reg == 15;
}

fn systemRegister(b: SystemBits) u4 {
    return @as(u4, b.regh) << 3 | b.regl;
}

fn isSystemRegister(instr: Instr) bool {
    if (instr.size != 4 or instr.hw1 & 0xFE00 != 0xEC00) return false;
    if (instr.hw2 & 0x0F80 != 0x0F80) return false;
    const b = systemBits(instr);
    if (b.p == 0 and b.w == 0 or b.rn == 15) return false;
    return switch (systemRegister(b)) {
        1, 2, 12, 13, 14, 15 => true,
        else => false,
    };
}

fn isSingle(b: Bits) bool {
    return b.p == 1 and b.w == 0;
}

/// True for decoded floating-point load/store multiples, not VLDR/VSTR
/// or memory system-register forms.
pub fn isMultiple(instr: Instr) bool {
    if (isSystemRegister(instr)) return false;
    return !isSingle(bits(instr));
}

/// The plan for `base`, Rn's value (or, for a PC base, the PC it reads).
pub fn plan(b: Bits, base: u32) transfer.Plan {
    if (isSingle(b)) return transfer.single(
        .{
            .u = b.u,
            .rn = b.rn,
            .base = base,
            .d = b.d,
            .imm8 = b.imm8,
            .double = b.double,
            .store = !b.load,
        },
    );
    return transfer.multiple(
        .{
            .p = b.p,
            .u = b.u,
            .w = b.w,
            .rn = b.rn,
            .base = base,
            .d = b.d,
            .imm8 = b.imm8,
            .double = b.double,
        },
    );
}

fn decode(instr: Instr) ?op.Exec {
    if (instr.size != 4 or instr.hw1 & 0xFE00 != 0xEC00) return null;
    if (isSystemRegister(instr)) return &runSystem;
    if (instr.hw2 & 0x0F80 == 0x0F80) return null;
    if (instr.hw2 & 0x0F00 == 0x0900) return decodeHalf(instr);
    if (instr.hw2 & 0x0E00 != 0x0A00) return null;
    const b = bits(instr);
    if (b.p == 0 and b.u == 0 and b.w == 0) return null;
    if (plan(b, 0).fault != .none) return null;
    return &run;
}

fn runSystem(cpu: *Cpu, instr: Instr) op.Error!void {
    if (!cpu.profile.v8_1m) return error.Undefined;
    const b = systemBits(instr);
    const reg = systemRegister(b);
    if ((reg == 12 or reg == 13) and !cpu.profile.mve) return error.Undefined;
    if ((reg == 14 or reg == 15) and cpu.banked.current != .secure) return error.Undefined;

    const base = cpu.regs.get(b.rn);
    const delta: u32 = @as(u32, b.imm) << 2;
    const offset_addr = if (b.add == 1) base +% delta else base -% delta;
    const address = if (b.p == 1) offset_addr else base;
    if (b.w == 1 and b.rn == 13 and b.add == 0 and cpu.regs.spUnderflows(delta)) return error.StackOverflow;
    const inactive = cpu.fp.context.fpccr.aspen == 1 and cpu.regs.control & regs.control_bits.fpca == 0;
    if (b.load and reg == 14 and inactive) {
        // DDI0553's FPCXT_NS load case does not read memory for an inactive context.
        updateBase(cpu, b);
        return;
    }

    try alignment.memA(address, 4);

    try transferSystem(cpu, b.load, reg, address, inactive);
    updateBase(cpu, b);
}

fn transferSystem(cpu: *Cpu, load: bool, reg: u4, address: u32, inactive: bool) op.Error!void {
    if (load) {
        const value = try readWord(cpu, address);
        loadSystem(cpu, reg, value, inactive);
        return;
    }
    const value = storeSystem(cpu, reg, inactive);
    try writeWord(cpu, address, value);
    if (reg == 15 or (reg == 14 and !inactive and cpu.regs.control & regs.control_bits.sfpa == 0)) {
        cpu.fp.fpscr = cpu.fp.context.defaultFpscr();
        if (reg == 15) cpu.regs.control &= ~regs.control_bits.sfpa;
    }
}

fn updateBase(cpu: *Cpu, b: SystemBits) void {
    if (b.w == 1) {
        const base = cpu.regs.get(b.rn);
        const delta: u32 = @as(u32, b.imm) << 2;
        cpu.regs.set(b.rn, if (b.add == 1) base +% delta else base -% delta);
    }
}

fn loadSystem(cpu: *Cpu, reg: u4, value: u32, inactive: bool) void {
    switch (reg) {
        1 => cpu.fp.fpscr = Fpscr.fromBits(value),
        2 => cpu.fp.fpscr = Fpscr.fromBits((cpu.fp.fpscr.bits() & 0x07FF_FFFF) | (value & 0xF800_0000)),
        12 => {
            var vpr: @TypeOf(cpu.fp.vpr) = @bitCast(value);
            vpr.reserved = 0;
            cpu.fp.vpr = vpr;
        },
        13 => cpu.fp.vpr.p0 = @truncate(value),
        14 => if (!inactive) loadFpcxt(cpu, value),
        15 => loadFpcxt(cpu, value),
        else => unreachable,
    }
}

fn loadFpcxt(cpu: *Cpu, payload: u32) void {
    const control_bits = regs.control_bits;
    cpu.regs.control = (cpu.regs.control & ~control_bits.sfpa) | (@as(u32, @truncate(payload >> 31)) << 3);
    cpu.fp.fpscr = Fpscr.fromBits(payload & 0x0FFF_FFFF);
}

fn storeSystem(cpu: *Cpu, reg: u4, inactive: bool) u32 {
    return switch (reg) {
        1 => cpu.fp.fpscr.bits(),
        2 => cpu.fp.fpscr.bits() & 0xF800_0000,
        12 => @bitCast(cpu.fp.vpr),
        13 => cpu.fp.vpr.p0,
        14 => if (inactive)
            cpu.fp.context.defaultFpscr().bits() & 0x0FFF_FFFF
        else
            (@as(u32, @truncate(cpu.regs.control >> 3)) << 31) | (cpu.fp.fpscr.bits() & 0x0FFF_FFFF),
        15 => (@as(u32, @truncate(cpu.regs.control >> 3)) << 31) | (cpu.fp.fpscr.bits() & 0x0FFF_FFFF),
        else => unreachable,
    };
}

fn run(cpu: *Cpu, instr: Instr) op.Error!void {
    const b = bits(instr);
    const base = if (b.rn == 15) instr.address +% 4 else cpu.regs.get(b.rn);
    const p = plan(b, base);
    // Every word is MemA (RA8EMU-85); the transfer is contiguous from start.
    try alignment.memA(p.start, 4);
    if (p.wback != null and b.rn == 13 and b.u == 0 and cpu.regs.spUnderflows(@as(u32, b.imm8) << 2)) {
        return error.StackOverflow;
    }
    var words: [32]u32 = undefined;
    if (b.load) {
        for (words[0..p.words], 0..) |*word, k| {
            word.* = try readWord(cpu, p.start +% @as(u32, @intCast(k)) * 4);
        }
        transfer.load(p, &cpu.fp.bank, &words);
    } else {
        transfer.store(p, &cpu.fp.bank, &words);
        for (words[0..p.words], 0..) |word, k| {
            try writeWord(cpu, p.start +% @as(u32, @intCast(k)) * 4, word);
        }
    }
    if (p.wback) |value| cpu.regs.set(b.rn, value);
}

fn decodeHalf(instr: Instr) ?op.Exec {
    const p = instr.hw1 >> 8 & 1;
    const w = instr.hw1 >> 5 & 1;
    if (p != 1 or w != 0) return null;
    const load = instr.hw1 >> 4 & 1 == 1;
    if (!load and instr.hw1 & 0xF == 15) return null;
    return &runHalf;
}

/// The address VLDR/VSTR.16 reaches: a PC base is Align(PC, 4).
fn halfAddress(instr: Instr, base: u32) u32 {
    const aligned = if (instr.hw1 & 0xF == 15) base & ~@as(u32, 3) else base;
    const imm32: u32 = @as(u32, instr.hw2 & 0xFF) << 1;
    return if (instr.hw1 >> 7 & 1 == 1) aligned +% imm32 else aligned -% imm32;
}

fn runHalf(cpu: *Cpu, instr: Instr) op.Error!void {
    const rn: u4 = @intCast(instr.hw1 & 0xF);
    const base = if (rn == 15) instr.address +% 4 else cpu.regs.get(rn);
    const address = halfAddress(instr, base);
    try alignment.memA(address, 2);
    const d: u5 = @intCast((instr.hw2 >> 12) << 1 | (instr.hw1 >> 6 & 1));
    var bytes: [2]u8 = undefined;
    if (instr.hw1 >> 4 & 1 == 1) {
        try cpu.bus.read(address, &bytes);
        cpu.fp.bank.writeS(d, std.mem.readInt(u16, &bytes, .little));
    } else {
        std.mem.writeInt(u16, &bytes, @truncate(cpu.fp.bank.readS(d)), .little);
        try cpu.bus.write(address, &bytes);
    }
}

fn readWord(cpu: *Cpu, address: u32) op.Error!u32 {
    var bytes: [4]u8 = undefined;
    try cpu.bus.read(address, &bytes);
    return std.mem.readInt(u32, &bytes, .little);
}

fn writeWord(cpu: *Cpu, address: u32, value: u32) op.Error!void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    try cpu.bus.write(address, &bytes);
}

const test_bus = chip_root.core.cpu.bus;

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const test_Instr = chip_root.core.cpu.instr.Instr;

const fp_mem = @This();

const test_Fpscr = chip_root.core.cpu.fpu.fpscr.Fpscr;

/// 64 bytes of RAM at 0x2000_0000.
const Ram = struct {
    const base: u32 = 0x2000_0000;
    bytes: [64]u8 = @splat(0),

    fn view(self: *Ram) test_bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn slot(self: *Ram, address: u32, len: usize) test_bus.Error![]u8 {
        if (address < base or address - base + len > self.bytes.len) return test_bus.Error.Unmapped;
        return self.bytes[address - base ..][0..len];
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) test_bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        @memcpy(into, try self.slot(address, into.len));
    }

    fn write(ctx: *anyopaque, address: u32, from: []const u8) test_bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        @memcpy(try self.slot(address, from.len), from);
    }

    fn word(self: *Ram, address: u32) u32 {
        return std.mem.readInt(u32, self.bytes[address - base ..][0..4], .little);
    }

    fn put(self: *Ram, address: u32, value: u32) void {
        std.mem.writeInt(u32, self.bytes[address - base ..][0..4], value, .little);
    }
};

fn at(address: u32, hw1: u16, hw2: u16) test_Instr {
    return .{ .address = address, .hw1 = hw1, .hw2 = hw2, .size = 4 };
}

fn test_run(cpu: *test_Cpu, instr: test_Instr) !void {
    const exec = fp_mem.group.decode(instr) orelse return error.NotClaimed;
    try exec(cpu, instr);
}

fn claimed(hw1: u16, hw2: u16) bool {
    return fp_mem.group.decode(at(0, hw1, hw2)) != null;
}

test "vstr s1, [r0, #4] then vldr s2, [r0, #4]" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(0, Ram.base);
    cpu.fp.bank.writeS(1, 0x3F80_0000);
    try test_run(&cpu, at(0, 0xEDC0, 0x0A01));
    try std.testing.expectEqual(@as(u32, 0x3F80_0000), ram.word(Ram.base + 4));
    try test_run(&cpu, at(0, 0xED90, 0x1A01));
    try std.testing.expectEqual(@as(u32, 0x3F80_0000), cpu.fp.bank.readS(2));
}

test "vldr d1, [r1, #-8] reads low word first" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    ram.put(Ram.base + 8, 0x5566_7788);
    ram.put(Ram.base + 12, 0x1122_3344);
    cpu.regs.set(1, Ram.base + 16);
    try test_run(&cpu, at(0, 0xED11, 0x1B02));
    try std.testing.expectEqual(@as(u64, 0x1122_3344_5566_7788), cpu.fp.bank.readD(1));
}

test "vldr s0, [pc, #8] aligns the PC" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    ram.put(Ram.base + 12, 0xCAFE_F00D);
    try test_run(&cpu, at(Ram.base + 2, 0xED9F, 0x0A02));
    try std.testing.expectEqual(@as(u32, 0xCAFE_F00D), cpu.fp.bank.readS(0));
}

test "vpush {d0-d1} then vpop {d0-d1} round-trips and moves SP" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(13, Ram.base + 32);
    cpu.fp.bank.writeD(0, 0x0102_0304_0506_0708);
    cpu.fp.bank.writeD(1, 0x1112_1314_1516_1718);
    try test_run(&cpu, at(0, 0xED2D, 0x0B04));
    try std.testing.expectEqual(Ram.base + 16, cpu.regs.get(13));
    try std.testing.expectEqual(@as(u32, 0x0506_0708), ram.word(Ram.base + 16));
    try std.testing.expectEqual(@as(u32, 0x1112_1314), ram.word(Ram.base + 28));
    cpu.fp.bank.writeD(0, 0);
    cpu.fp.bank.writeD(1, 0);
    try test_run(&cpu, at(0, 0xECBD, 0x0B04));
    try std.testing.expectEqual(Ram.base + 32, cpu.regs.get(13));
    try std.testing.expectEqual(@as(u64, 0x1112_1314_1516_1718), cpu.fp.bank.readD(1));
}

test "vstmia r2, {s3-s5} without writeback" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(2, Ram.base);
    for (3..6) |n| {
        cpu.fp.bank.writeS(@intCast(n), @intCast(n * 0x10));
    }
    try test_run(&cpu, at(0, 0xECC2, 0x1A03));
    try std.testing.expectEqual(Ram.base, cpu.regs.get(2));
    try std.testing.expectEqual(@as(u32, 0x50), ram.word(Ram.base + 8));
}

test "a faulting access leaves Rn alone" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(13, Ram.base + 4);
    try std.testing.expectError(test_bus.Error.Unmapped, test_run(&cpu, at(0, 0xED2D, 0x0B04)));
    try std.testing.expectEqual(Ram.base + 4, cpu.regs.get(13));
}

test "unclaimed: 64-bit transfers, VLLDM, VSCCLRM, VSTR to PC, D16+, 16-bit VLDM and PC VSTR.16, empty lists" {
    try std.testing.expect(!claimed(0xEC47, 0x6B13));
    try std.testing.expect(!claimed(0xEC30, 0x0A00));
    try std.testing.expect(!claimed(0xEC9F, 0x0A04));
    try std.testing.expect(!claimed(0xED8F, 0x0A01));
    try std.testing.expect(!claimed(0xEDD0, 0x0B00));
    try std.testing.expect(!claimed(0xEC90, 0x0901));
    try std.testing.expect(!claimed(0xED8F, 0x0901));
    try std.testing.expect(!claimed(0xEDB0, 0x0901));
    try std.testing.expect(!claimed(0xECBD, 0x0B00));
    try std.testing.expect(!claimed(0xEDBD, 0x0B04));
    try std.testing.expect(claimed(0xED2D, 0x8A08));
}

test "vstr.16 s1, [r0, #6] then vldr.16 s2, [r0, #6] zero the top half" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(0, Ram.base);
    ram.put(Ram.base + 8, 0x5555_5555);
    cpu.fp.bank.writeS(1, 0xFFFF_3C00);
    try test_run(&cpu, at(0, 0xEDC0, 0x0903));
    try std.testing.expectEqual(@as(u32, 0x3C00_0000), ram.word(Ram.base + 4));
    try std.testing.expectEqual(@as(u32, 0x5555_5555), ram.word(Ram.base + 8));
    cpu.fp.bank.writeS(2, 0xFFFF_FFFF);
    try test_run(&cpu, at(0, 0xED90, 0x1903));
    try std.testing.expectEqual(@as(u32, 0x3C00), cpu.fp.bank.readS(2));
}

test "vldr.16 s0, [r1, #-2] and vldr.16 s0, [pc, #4]" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    ram.put(Ram.base + 4, 0xBEEF_0000);
    ram.put(Ram.base + 8, 0xAAAA_1234);
    cpu.regs.set(1, Ram.base + 8);
    try test_run(&cpu, at(0, 0xED11, 0x0901));
    try std.testing.expectEqual(@as(u32, 0xBEEF), cpu.fp.bank.readS(0));
    try test_run(&cpu, at(Ram.base + 2, 0xED9F, 0x0902));
    try std.testing.expectEqual(@as(u32, 0x1234), cpu.fp.bank.readS(0));
}

const SystemRegister = struct { name: []const u8, regh: u1, regl: u4 };

const system_registers = [_]SystemRegister{
    .{ .name = "FPSCR", .regh = 0, .regl = 1 },
    .{ .name = "FPSCR_nzcvqc", .regh = 0, .regl = 2 },
    .{ .name = "VPR", .regh = 1, .regl = 4 },
    .{ .name = "P0", .regh = 1, .regl = 5 },
    .{ .name = "FPCXT_NS", .regh = 1, .regl = 6 },
    .{ .name = "FPCXT_S", .regh = 1, .regl = 7 },
};

const AddressForm = struct { name: []const u8, p: u1, w: u1 };

const address_forms = [_]AddressForm{
    .{ .name = "offset", .p = 1, .w = 0 },
    .{ .name = "pre-index", .p = 1, .w = 1 },
    .{ .name = "post-index", .p = 0, .w = 1 },
};

fn systemInstr(reg: SystemRegister, form: AddressForm, load: bool) test_Instr {
    const hw1: u16 = 0xEC00 | (@as(u16, form.p) << 8) | (1 << 7) |
        (@as(u16, reg.regh) << 6) | (@as(u16, form.w) << 5) |
        (@as(u16, @intFromBool(load)) << 4);
    const hw2: u16 = (@as(u16, reg.regl) << 12) | 0x0F80 | 2;
    return at(0, hw1, hw2);
}

fn expectedAddress(base: u32, form: AddressForm) u32 {
    return if (form.p == 1) base + 8 else base;
}

fn expectedBase(base: u32, form: AddressForm) u32 {
    return if (form.w == 1) base + 8 else base;
}

test "VLDR and VSTR system registers cover each register and addressing form" {
    const stored: u32 = 0x8000_0015;
    const loaded: u32 = 0xA5C3_5A69;
    for (system_registers) |reg| {
        for (address_forms) |form| {
            var ram: Ram = .{};
            var cpu: test_Cpu = .{ .bus = ram.view() };
            const base = Ram.base + 16;
            const address = expectedAddress(base, form);
            cpu.regs.set(0, base);
            cpu.regs.control |= chip_root.core.cpu.regs.control_bits.fpca | chip_root.core.cpu.regs.control_bits.sfpa;
            cpu.fp.fpscr = test_Fpscr.fromBits(stored);
            cpu.fp.vpr = @bitCast(stored);

            const store = systemInstr(reg, form, false);
            try std.testing.expect(claimed(store.hw1, store.hw2));
            try test_run(&cpu, store);
            const expected_store = switch (reg.regl | (@as(u4, reg.regh) << 3)) {
                2 => stored & 0xF800_0000,
                13 => stored & 0xFFFF,
                6, 7 => stored,
                else => stored,
            };
            try std.testing.expectEqual(expected_store, ram.word(address));
            try std.testing.expectEqual(expectedBase(base, form), cpu.regs.get(0));

            cpu.regs.set(0, base);
            ram.put(address, loaded);
            cpu.fp.fpscr = test_Fpscr.fromBits(0x0123_4567);
            cpu.fp.vpr = @bitCast(@as(u32, 0x1234_5678));
            const load = systemInstr(reg, form, true);
            try test_run(&cpu, load);
            try std.testing.expectEqual(expectedBase(base, form), cpu.regs.get(0));
            switch (reg.regl | (@as(u4, reg.regh) << 3)) {
                1 => try std.testing.expectEqual(loaded & 0xFFCF_009F, cpu.fp.fpscr.bits()),
                2 => try std.testing.expectEqual(
                    (@as(u32, 0x0123_4567) & 0xFFCF_009F & 0x07FF_FFFF) | (loaded & 0xF800_0000),
                    cpu.fp.fpscr.bits(),
                ),
                12 => try std.testing.expectEqual(loaded & 0x00FF_FFFF, @as(u32, @bitCast(cpu.fp.vpr))),
                13 => try std.testing.expectEqual(@as(u16, @truncate(loaded)), cpu.fp.vpr.p0),
                14, 15 => {
                    try std.testing.expectEqual(
                        @as(u1, @truncate(loaded >> 31)),
                        @as(u1, @truncate(cpu.regs.control >> 3)),
                    );
                    try std.testing.expectEqual(loaded & 0x0FFF_FFFF & 0xFFCF_009F, cpu.fp.fpscr.bits());
                },
                else => unreachable,
            }
            _ = reg.name;
            _ = form.name;
        }
    }
}

test "inactive FPCXT_NS VLDR skips ExecuteFPCheck and memory access" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.set(0, Ram.base + 16);
    cpu.fp.fpscr = test_Fpscr.fromBits(0x1234_5678);
    const instr = systemInstr(system_registers[4], address_forms[1], true);
    const exec = chip_root.core.cpu.decode.decode(instr).?.exec;
    try exec(&cpu, instr);
    try std.testing.expectEqual(@as(u32, 0x1234_5678) & 0xFFCF_009F, cpu.fp.fpscr.bits());
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.control & chip_root.core.cpu.regs.control_bits.fpca);
    try std.testing.expectEqual(Ram.base + 24, cpu.regs.get(0));
}

test "VLDR VPR runs unprivileged and keeps the reserved bits zero" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    const base = Ram.base + 16;
    cpu.regs.set(0, base);
    cpu.regs.control |= chip_root.core.cpu.regs.control_bits.fpca | chip_root.core.cpu.regs.control_bits.npriv;
    ram.put(base + 8, 0xFF12_3456);
    try test_run(&cpu, systemInstr(system_registers[2], address_forms[0], true));
    try std.testing.expectEqual(@as(u32, 0x0012_3456), @as(u32, @bitCast(cpu.fp.vpr)));
}

test "inactive VSTR FPCXT_NS stores FPDSCR without activating FPCA" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    const base = Ram.base + 16;
    cpu.regs.set(0, base);
    cpu.fp.context.fpdscr = 0x03C0_0000;
    const instr = systemInstr(system_registers[4], address_forms[0], false);
    try chip_root.core.cpu.decode.decode(instr).?.exec(&cpu, instr);
    try std.testing.expectEqual(@as(u32, 0x03C0_0000), ram.word(base + 8));
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.control & chip_root.core.cpu.regs.control_bits.fpca);
}

test "active Non-secure VSTR FPCXT_NS via table preserves NS FPSCR and SFPA=0" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    const base = Ram.base + 16;
    cpu.regs.set(0, base);
    cpu.regs.control = chip_root.core.cpu.regs.control_bits.fpca;
    cpu.fp.fpscr = test_Fpscr.fromBits(0x0000_0015);
    const instr = systemInstr(system_registers[4], address_forms[0], false);
    try chip_root.core.cpu.decode.decode(instr).?.exec(&cpu, instr);
    try std.testing.expectEqual(@as(u32, 0x0000_0015), ram.word(base + 8));
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.control & chip_root.core.cpu.regs.control_bits.sfpa);
}

test "Non-secure VLDR/VSTR FPCXT_NS returns Undefined before NOCP" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.banked.current = .non_secure;
    cpu.fp.cpacr = 0;
    cpu.regs.set(0, Ram.base + 16);
    const load_ns = systemInstr(system_registers[4], address_forms[0], true);
    const store_ns = systemInstr(system_registers[4], address_forms[0], false);
    try std.testing.expectError(error.Undefined, chip_root.core.cpu.decode.decode(load_ns).?.exec(&cpu, load_ns));
    try std.testing.expectError(error.Undefined, chip_root.core.cpu.decode.decode(store_ns).?.exec(&cpu, store_ns));
}

test "VPUSH crossing MSPLIM fails with StackOverflow before writing memory" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.msp = Ram.base + 12;
    cpu.regs.msplim = Ram.base + 8;
    cpu.fp.bank.writeS(0, 0x1111_1111);
    cpu.fp.bank.writeS(1, 0x2222_2222);
    ram.put(Ram.base + 4, 0xDEAD_BEEF);
    try std.testing.expectError(error.StackOverflow, test_run(&cpu, at(0, 0xED2D, 0x0A02)));
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), ram.word(Ram.base + 4));
    try std.testing.expectEqual(Ram.base + 12, cpu.regs.msp);
}

test "VLDMDB SP! crossing MSPLIM fails with StackOverflow before loading" {
    var ram: Ram = .{};
    var cpu: test_Cpu = .{ .bus = ram.view() };
    cpu.regs.msp = Ram.base + 12;
    cpu.regs.msplim = Ram.base + 8;
    ram.put(Ram.base + 4, 0x3F80_0000);
    // vldmdb sp!, {s0, s1} -> hw1 0xED3D, hw2 0x0A02
    try std.testing.expectError(error.StackOverflow, test_run(&cpu, at(0, 0xED3D, 0x0A02)));
    try std.testing.expectEqual(@as(u32, 0), cpu.fp.bank.readS(0));
    try std.testing.expectEqual(Ram.base + 12, cpu.regs.msp);
}
