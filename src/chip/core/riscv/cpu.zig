//! Standalone RISC-V RV32IMC CPU core (RA8EMU-1466).
//!
//! Supports RV32I base ISA, RV32M multiply/divide, RV32C 16-bit compressed
//! instructions (including unaligned 32-bit fetches on 2-byte boundaries),
//! Zicsr Machine-mode CSRs, synchronous traps, MRET, WFI, and Machine
//! software/timer/external interrupts. Zero heap allocation, zero host I/O.
const std = @import("std");

const bus = @import("bus.zig");
const csr = @import("csr.zig");
const decode_c = @import("decode_c.zig");
const exec_m = @import("exec_m.zig");

pub const StepOutcome = enum(u3) {
    ok,
    ebreak,
    trap,
    wfi,
    halted,
};

pub const Cpu = struct {
    x: [32]u32 = @splat(0),
    pc: u32 = 0,
    csrs: csr.CsrFile = .{},
    wfi: bool = false,
    halted: bool = false,
    ebreak_halts: bool = true,

    pub fn reset(self: *Cpu, entry_pc: u32) void {
        self.x = @splat(0);
        self.pc = entry_pc;
        self.csrs = .{};
        self.wfi = false;
        self.halted = false;
    }

    pub fn readReg(self: Cpu, idx: u5) u32 {
        return if (idx == 0) 0 else self.x[idx];
    }

    pub fn writeReg(self: *Cpu, idx: u5, val: u32) void {
        if (idx != 0) self.x[idx] = val;
    }

    /// Execute a single instruction (or take a pending interrupt / idle in WFI).
    pub fn step(self: *Cpu, mem: bus.Bus) StepOutcome {
        if (self.halted) return .halted;
        if (self.wfi) {
            if (self.csrs.pendingUnmasked() != null) {
                self.wfi = false;
            } else {
                self.csrs.mcycle +%= 1;
                return .wfi;
            }
        }
        if (self.csrs.pendingInterrupt()) |irq_cause| {
            self.pc = self.csrs.enterTrap(self.pc, irq_cause, 0);
            self.csrs.mcycle +%= 1;
            return .trap;
        }
        return self.fetchAndExec(mem);
    }

    /// Execute up to `max_steps` instructions, stopping early on EBREAK or halt.
    pub fn run(self: *Cpu, mem: bus.Bus, max_steps: u32) struct { steps: u32, last: StepOutcome } {
        var count: u32 = 0;
        var last: StepOutcome = .ok;
        while (count < max_steps) : (count += 1) {
            last = self.step(mem);
            if (last == .ebreak or last == .halted) return .{ .steps = count + 1, .last = last };
        }
        return .{ .steps = count, .last = last };
    }

    fn fetchAndExec(self: *Cpu, mem: bus.Bus) StepOutcome {
        if ((self.pc & 1) != 0) return self.takeTrap(csr.cause.insn_misaligned, self.pc);
        const lo = mem.read16(self.pc) catch return self.takeTrap(csr.cause.insn_access_fault, self.pc);
        var insn: u32 = 0;
        var len: u32 = 4;
        if ((lo & 0b11) != 0b11) {
            insn = decode_c.expand(lo) orelse return self.takeTrap(csr.cause.illegal_insn, lo);
            len = 2;
        } else {
            const hi = mem.read16(self.pc +% 2) catch
                return self.takeTrap(csr.cause.insn_access_fault, self.pc +% 2);
            insn = @as(u32, lo) | (@as(u32, hi) << 16);
        }
        const outcome = self.exec32(insn, self.pc +% len, mem);
        self.x[0] = 0;
        if (outcome != .trap) self.csrs.mcycle +%= 1;
        if (outcome == .ok or outcome == .wfi) self.csrs.minstret +%= 1;
        return outcome;
    }

    fn takeTrap(self: *Cpu, trap_cause: u32, tval: u32) StepOutcome {
        self.pc = self.csrs.enterTrap(self.pc, trap_cause, tval);
        self.csrs.mcycle +%= 1;
        return .trap;
    }

    fn exec32(self: *Cpu, insn: u32, next_pc: u32, mem: bus.Bus) StepOutcome {
        const opcode: u7 = @truncate(insn);
        const rd: u5 = @truncate(insn >> 7);
        const rs1: u5 = @truncate(insn >> 15);
        const rs2: u5 = @truncate(insn >> 20);
        const funct3: u3 = @truncate(insn >> 12);
        return switch (opcode) {
            0x37 => self.execLui(insn, rd, next_pc),
            0x17 => self.execAuipc(insn, rd, next_pc),
            0x6F => self.execJal(insn, rd, next_pc),
            0x67 => self.execJalr(insn, rd, rs1, funct3, next_pc),
            0x63 => self.execBranch(insn, rs1, rs2, funct3, next_pc),
            0x03 => self.execLoad(insn, rd, rs1, funct3, next_pc, mem),
            0x23 => self.execStore(insn, rs1, rs2, funct3, next_pc, mem),
            0x13 => self.execOpImm(insn, rd, rs1, funct3, next_pc),
            0x33 => self.execOpReg(insn, rd, rs1, rs2, funct3, next_pc),
            0x0F => self.execFence(funct3, insn, next_pc),
            0x73 => self.execSystem(insn, rd, rs1, funct3, next_pc),
            else => self.takeTrap(csr.cause.illegal_insn, insn),
        };
    }

    fn execLui(self: *Cpu, insn: u32, rd: u5, next_pc: u32) StepOutcome {
        self.writeReg(rd, insn & 0xFFFF_F000);
        self.pc = next_pc;
        return .ok;
    }

    fn execAuipc(self: *Cpu, insn: u32, rd: u5, next_pc: u32) StepOutcome {
        self.writeReg(rd, self.pc +% (insn & 0xFFFF_F000));
        self.pc = next_pc;
        return .ok;
    }

    fn execJal(self: *Cpu, insn: u32, rd: u5, next_pc: u32) StepOutcome {
        const target = self.pc +% immJ(insn);
        if ((target & 1) != 0) return self.takeTrap(csr.cause.insn_misaligned, target);
        self.writeReg(rd, next_pc);
        self.pc = target;
        return .ok;
    }

    fn execJalr(self: *Cpu, insn: u32, rd: u5, rs1: u5, funct3: u3, next_pc: u32) StepOutcome {
        if (funct3 != 0) return self.takeTrap(csr.cause.illegal_insn, insn);
        const target = (self.readReg(rs1) +% immI(insn)) & ~@as(u32, 1);
        self.writeReg(rd, next_pc);
        self.pc = target;
        return .ok;
    }

    fn execBranch(self: *Cpu, insn: u32, rs1: u5, rs2: u5, funct3: u3, next_pc: u32) StepOutcome {
        const a = self.readReg(rs1);
        const b = self.readReg(rs2);
        const sa: i32 = @bitCast(a);
        const sb: i32 = @bitCast(b);
        const taken = switch (funct3) {
            0b000 => a == b,
            0b001 => a != b,
            0b100 => sa < sb,
            0b101 => sa >= sb,
            0b110 => a < b,
            0b111 => a >= b,
            else => return self.takeTrap(csr.cause.illegal_insn, insn),
        };
        if (taken) {
            const target = self.pc +% immB(insn);
            if ((target & 1) != 0) return self.takeTrap(csr.cause.insn_misaligned, target);
            self.pc = target;
        } else {
            self.pc = next_pc;
        }
        return .ok;
    }

    fn execLoad(self: *Cpu, insn: u32, rd: u5, rs1: u5, funct3: u3, next_pc: u32, mem: bus.Bus) StepOutcome {
        const ea = self.readReg(rs1) +% immI(insn);
        const val: u32 = switch (funct3) {
            0b000 => blk: {
                const byte = mem.read8(ea) catch |e| return self.memTrap(true, e, ea);
                break :blk @bitCast(@as(i32, @as(i8, @bitCast(byte))));
            },
            0b001 => blk: {
                const half = mem.read16(ea) catch |e| return self.memTrap(true, e, ea);
                break :blk @bitCast(@as(i32, @as(i16, @bitCast(half))));
            },
            0b010 => mem.read32(ea) catch |e| return self.memTrap(true, e, ea),
            0b100 => mem.read8(ea) catch |e| return self.memTrap(true, e, ea),
            0b101 => mem.read16(ea) catch |e| return self.memTrap(true, e, ea),
            else => return self.takeTrap(csr.cause.illegal_insn, insn),
        };
        self.writeReg(rd, val);
        self.pc = next_pc;
        return .ok;
    }

    fn execStore(self: *Cpu, insn: u32, rs1: u5, rs2: u5, funct3: u3, next_pc: u32, mem: bus.Bus) StepOutcome {
        const ea = self.readReg(rs1) +% immS(insn);
        const val = self.readReg(rs2);
        switch (funct3) {
            0b000 => mem.write8(ea, @truncate(val)) catch |e| return self.memTrap(false, e, ea),
            0b001 => mem.write16(ea, @truncate(val)) catch |e| return self.memTrap(false, e, ea),
            0b010 => mem.write32(ea, val) catch |e| return self.memTrap(false, e, ea),
            else => return self.takeTrap(csr.cause.illegal_insn, insn),
        }
        self.pc = next_pc;
        return .ok;
    }

    fn memTrap(self: *Cpu, is_load: bool, err: bus.BusError, ea: u32) StepOutcome {
        const code: u32 = switch (err) {
            error.Misaligned => if (is_load) csr.cause.load_misaligned else csr.cause.store_misaligned,
            error.Unmapped, error.ReadOnly => if (is_load)
                csr.cause.load_access_fault
            else
                csr.cause.store_access_fault,
        };
        return self.takeTrap(code, ea);
    }

    fn execOpImm(self: *Cpu, insn: u32, rd: u5, rs1: u5, funct3: u3, next_pc: u32) StepOutcome {
        const a = self.readReg(rs1);
        const imm = immI(insn);
        const shamt: u5 = @truncate(insn >> 20);
        const funct7: u7 = @truncate(insn >> 25);
        const res: u32 = switch (funct3) {
            0b000 => a +% imm,
            0b010 => if (@as(i32, @bitCast(a)) < @as(i32, @bitCast(imm))) 1 else 0,
            0b011 => if (a < imm) 1 else 0,
            0b100 => a ^ imm,
            0b110 => a | imm,
            0b111 => a & imm,
            0b001 => if (funct7 == 0) a << shamt else return self.takeTrap(csr.cause.illegal_insn, insn),
            0b101 => switch (funct7) {
                0x00 => a >> shamt,
                0x20 => @bitCast(@as(i32, @bitCast(a)) >> shamt),
                else => return self.takeTrap(csr.cause.illegal_insn, insn),
            },
        };
        self.writeReg(rd, res);
        self.pc = next_pc;
        return .ok;
    }

    fn execOpReg(self: *Cpu, insn: u32, rd: u5, rs1: u5, rs2: u5, funct3: u3, next_pc: u32) StepOutcome {
        const a = self.readReg(rs1);
        const b = self.readReg(rs2);
        const funct7: u7 = @truncate(insn >> 25);
        const res: u32 = switch (funct7) {
            0x01 => exec_m.exec(funct3, a, b),
            0x00 => evalAluReg00(funct3, a, b),
            0x20 => evalAluReg20(funct3, a, b) orelse return self.takeTrap(csr.cause.illegal_insn, insn),
            else => return self.takeTrap(csr.cause.illegal_insn, insn),
        };
        self.writeReg(rd, res);
        self.pc = next_pc;
        return .ok;
    }

    fn execFence(self: *Cpu, funct3: u3, insn: u32, next_pc: u32) StepOutcome {
        if (funct3 == 0b000 or funct3 == 0b001) {
            self.pc = next_pc;
            return .ok;
        }
        return self.takeTrap(csr.cause.illegal_insn, insn);
    }

    fn execSystem(self: *Cpu, insn: u32, rd: u5, rs1: u5, funct3: u3, next_pc: u32) StepOutcome {
        if (funct3 == 0) return self.execPriv(insn, next_pc);
        if (funct3 == 0b100) return self.takeTrap(csr.cause.illegal_insn, insn);
        const csr_addr: u12 = @truncate(insn >> 20);
        const is_imm = (funct3 & 0b100) != 0;
        const src: u32 = if (is_imm) rs1 else self.readReg(rs1);
        const op: u2 = @truncate(funct3);
        const old = self.csrs.read(csr_addr) catch return self.takeTrap(csr.cause.illegal_insn, insn);
        const do_write = (op == 0b01) or (rs1 != 0);
        if (do_write) {
            const new_val: u32 = switch (op) {
                0b01 => src,
                0b10 => old | src,
                0b11 => old & ~src,
                0b00 => unreachable,
            };
            self.csrs.write(csr_addr, new_val) catch return self.takeTrap(csr.cause.illegal_insn, insn);
        }
        self.writeReg(rd, old);
        self.pc = next_pc;
        return .ok;
    }

    fn execPriv(self: *Cpu, insn: u32, next_pc: u32) StepOutcome {
        return switch (insn) {
            0x0000_0073 => self.takeTrap(csr.cause.ecall_m, 0),
            0x0010_0073 => if (self.ebreak_halts) .ebreak else self.takeTrap(csr.cause.breakpoint, self.pc),
            0x3020_0073 => blk: {
                self.pc = self.csrs.mret();
                break :blk .ok;
            },
            0x1050_0073 => blk: {
                self.pc = next_pc;
                self.wfi = true;
                break :blk .wfi;
            },
            else => self.takeTrap(csr.cause.illegal_insn, insn),
        };
    }
};

fn evalAluReg00(funct3: u3, a: u32, b: u32) u32 {
    const shamt: u5 = @truncate(b);
    return switch (funct3) {
        0b000 => a +% b,
        0b001 => a << shamt,
        0b010 => if (@as(i32, @bitCast(a)) < @as(i32, @bitCast(b))) 1 else 0,
        0b011 => if (a < b) 1 else 0,
        0b100 => a ^ b,
        0b101 => a >> shamt,
        0b110 => a | b,
        0b111 => a & b,
    };
}

fn evalAluReg20(funct3: u3, a: u32, b: u32) ?u32 {
    const shamt: u5 = @truncate(b);
    return switch (funct3) {
        0b000 => a -% b,
        0b101 => @bitCast(@as(i32, @bitCast(a)) >> shamt),
        else => null,
    };
}

fn immI(insn: u32) u32 {
    const signed: i32 = @bitCast(insn);
    return @bitCast(signed >> 20);
}

fn immS(insn: u32) u32 {
    const raw = ((insn >> 25) << 5) | ((insn >> 7) & 0x1F);
    const signed: i32 = @bitCast(raw << 20);
    return @bitCast(signed >> 20);
}

fn immB(insn: u32) u32 {
    const raw = (((insn >> 31) & 1) << 12) | (((insn >> 7) & 1) << 11) |
        (((insn >> 25) & 0x3F) << 5) | (((insn >> 8) & 0xF) << 1);
    const signed: i32 = @bitCast(raw << 19);
    return @bitCast(signed >> 19);
}

fn immJ(insn: u32) u32 {
    const raw = (((insn >> 31) & 1) << 20) | (((insn >> 12) & 0xFF) << 12) |
        (((insn >> 20) & 1) << 11) | (((insn >> 21) & 0x3FF) << 1);
    const signed: i32 = @bitCast(raw << 11);
    return @bitCast(signed >> 11);
}

test "Cpu executes RV32I + M + C program and stops on EBREAK" {
    var mem_buf: [256]u8 = @splat(0);
    var ram: bus.SliceRam = .{ .base = 0x4080_0000, .data = &mem_buf };
    // ADDI x10, x0, 6; ADDI x11, x0, 7; MUL x12, x10, x11; C.ADD x12, x10; C.EBREAK
    try ram.loadWords(0x4080_0000, &.{
        0x0060_0513, // addi x10, x0, 6
        0x0070_0593, // addi x11, x0, 7
        0x02B5_0633, // mul x12, x10, x11 (42)
    });
    // Pack two 16-bit compressed instructions: C.ADD x12, x10 (0x962A) + C.EBREAK (0x9002)
    try ram.bus().write16(0x4080_000C, 0x962A);
    try ram.bus().write16(0x4080_000E, 0x9002);

    var cpu: Cpu = .{};
    cpu.reset(0x4080_0000);
    const res = cpu.run(ram.bus(), 16);
    try std.testing.expectEqual(StepOutcome.ebreak, res.last);
    try std.testing.expectEqual(@as(u32, 48), cpu.readReg(12));
    try std.testing.expectEqual(@as(u32, 0), cpu.readReg(0));
}

test "Cpu wakes from WFI on pending timer interrupt and returns via MRET" {
    var mem_buf: [256]u8 = @splat(0);
    var ram: bus.SliceRam = .{ .base = 0x4080_0000, .data = &mem_buf };
    // Main at 0x00: WFI; ADDI x5, x5, 1; EBREAK
    try ram.loadWords(0x4080_0000, &.{ 0x1050_0073, 0x0012_8293, 0x0010_0073 });
    // Trap handler at 0x40: ADDI x6, x0, 99; MRET
    try ram.loadWords(0x4080_0040, &.{ 0x0630_0313, 0x3020_0073 });

    var cpu: Cpu = .{};
    cpu.reset(0x4080_0000);
    cpu.csrs.mtvec = 0x4080_0040;
    cpu.csrs.mstatus = csr.mstatus_bits.mie | csr.mstatus_bits.mpp_machine;
    cpu.csrs.mie = csr.irq_bits.mtip;

    try std.testing.expectEqual(StepOutcome.wfi, cpu.step(ram.bus()));
    try std.testing.expectEqual(StepOutcome.wfi, cpu.step(ram.bus()));
    cpu.csrs.mip |= csr.irq_bits.mtip;
    try std.testing.expectEqual(StepOutcome.trap, cpu.step(ram.bus()));
    cpu.csrs.mip &= ~csr.irq_bits.mtip;
    const res = cpu.run(ram.bus(), 10);
    try std.testing.expectEqual(StepOutcome.ebreak, res.last);
    try std.testing.expectEqual(@as(u32, 99), cpu.readReg(6));
    try std.testing.expectEqual(@as(u32, 1), cpu.readReg(5));
}

test "RV32I SYSTEM funct3=0b100 traps illegal_insn" {
    for ([_]u32{ 0, 1 }) |rs1| {
        var mem: [16]u8 = @splat(0);
        const insn: u32 = (0x300 << 20) | (rs1 << 15) | (0b100 << 12) | (5 << 7) | 0x73;
        var ram: bus.SliceRam = .{ .base = 0, .data = &mem };
        try ram.loadWords(0, &.{insn});
        var cpu: Cpu = .{};
        cpu.reset(0);
        cpu.csrs.mtvec = 0x100;
        try std.testing.expectEqual(StepOutcome.trap, cpu.step(ram.bus()));
        try std.testing.expectEqual(csr.cause.illegal_insn, cpu.csrs.mcause);
        try std.testing.expectEqual(insn, cpu.csrs.mtval);
        try std.testing.expectEqual(@as(u32, 0), cpu.readReg(5));
    }
}

test "synchronous execute-time trap increments mcycle once and leaves minstret unchanged" {
    var mem: [16]u8 = @splat(0);
    var ram: bus.SliceRam = .{ .base = 0, .data = &mem };
    // ECALL triggers a synchronous trap inside exec32.
    try ram.loadWords(0, &.{0x0000_0073});
    var cpu: Cpu = .{};
    cpu.reset(0);
    cpu.csrs.mtvec = 0x100;
    try std.testing.expectEqual(StepOutcome.trap, cpu.step(ram.bus()));
    try std.testing.expectEqual(@as(u64, 1), cpu.csrs.mcycle);
    try std.testing.expectEqual(@as(u64, 0), cpu.csrs.minstret);
}
