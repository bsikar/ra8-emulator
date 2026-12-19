//! Built-in `riscv-arch-test`-style RV32I/M/C + Zicsr/trap ISA conformance
//! harness and inline test suite (RA8EMU-1470).
//!
//! Follows the signature-region pattern of `riscv-arch-test`: each test
//! program writes computed architectural results into a dedicated signature
//! region (`x31`-based), terminates via `EBREAK`, and the harness compares
//! every signature word against exact reference values.
const std = @import("std");

const bus = @import("bus.zig");
const cpu_mod = @import("cpu.zig");
const csr = @import("csr.zig");

pub const code_base: u32 = 0x4080_0000;
pub const data_base: u32 = 0x4080_0600;
pub const sig_base: u32 = 0x4080_0800;

/// Minimal RV32I/M/Zicsr instruction encoders for programmatic conformance tests.
pub const asm32 = struct {
    pub const ecall: u32 = 0x0000_0073;
    pub const ebreak: u32 = 0x0010_0073;
    pub const mret: u32 = 0x3020_0073;
    pub const fence: u32 = 0x0000_000F;

    pub fn r(opcode: u7, funct3: u3, funct7: u7, rd: u5, rs1: u5, rs2: u5) u32 {
        return (@as(u32, funct7) << 25) | (@as(u32, rs2) << 20) | (@as(u32, rs1) << 15) |
            (@as(u32, funct3) << 12) | (@as(u32, rd) << 7) | opcode;
    }

    pub fn i(opcode: u7, funct3: u3, rd: u5, rs1: u5, imm: i12) u32 {
        const raw: u12 = @bitCast(imm);
        return (@as(u32, raw) << 20) | (@as(u32, rs1) << 15) | (@as(u32, funct3) << 12) |
            (@as(u32, rd) << 7) | opcode;
    }

    pub fn s(funct3: u3, rs1: u5, rs2: u5, imm: i12) u32 {
        const raw: u12 = @bitCast(imm);
        return (@as(u32, raw >> 5) << 25) | (@as(u32, rs2) << 20) | (@as(u32, rs1) << 15) |
            (@as(u32, funct3) << 12) | (@as(u32, raw & 0x1F) << 7) | 0x23;
    }

    pub fn b(funct3: u3, rs1: u5, rs2: u5, imm: i13) u32 {
        const raw: u32 = @as(u13, @bitCast(imm));
        return (((raw >> 12) & 1) << 31) | (((raw >> 5) & 0x3F) << 25) | (@as(u32, rs2) << 20) |
            (@as(u32, rs1) << 15) | (@as(u32, funct3) << 12) | (((raw >> 1) & 0xF) << 8) |
            (((raw >> 11) & 1) << 7) | 0x63;
    }

    pub fn u(opcode: u7, rd: u5, imm_hi20: u32) u32 {
        return (imm_hi20 & 0xFFFF_F000) | (@as(u32, rd) << 7) | opcode;
    }

    pub fn j(rd: u5, imm: i21) u32 {
        const raw: u32 = @as(u21, @bitCast(imm));
        return (((raw >> 20) & 1) << 31) | (((raw >> 1) & 0x3FF) << 21) |
            (((raw >> 11) & 1) << 20) | (((raw >> 12) & 0xFF) << 12) |
            (@as(u32, rd) << 7) | 0x6F;
    }

    pub fn csrOp(funct3: u3, rd: u5, rs1_or_uimm: u5, csr_addr: u12) u32 {
        return (@as(u32, csr_addr) << 20) | (@as(u32, rs1_or_uimm) << 15) |
            (@as(u32, funct3) << 12) | (@as(u32, rd) << 7) | 0x73;
    }
};

/// Signature-region conformance test runner.
pub const Harness = struct {
    mem: [4096]u8 = @splat(0),
    cpu: cpu_mod.Cpu = .{},

    pub fn ram(self: *Harness) bus.SliceRam {
        return .{ .base = code_base, .data = &self.mem };
    }

    pub fn runWords(self: *Harness, words: []const u32, max_steps: u32) !cpu_mod.StepOutcome {
        var r = self.ram();
        try r.loadWords(code_base, words);
        self.cpu.reset(code_base);
        self.cpu.writeReg(31, sig_base);
        self.cpu.writeReg(30, data_base);
        return self.cpu.run(r.bus(), max_steps).last;
    }

    pub fn sigWord(self: *Harness, index: u32) !u32 {
        var r = self.ram();
        return r.bus().read32(sig_base + index * 4);
    }

    pub fn expectSignature(self: *Harness, expected: []const u32) !void {
        for (expected, 0..) |want, idx| {
            const got = try self.sigWord(@intCast(idx));
            try std.testing.expectEqual(want, got);
        }
    }
};

// --- tests ---

fn swSig(reg: u5, slot: i12) u32 {
    return asm32.s(0b010, 31, reg, slot * 4);
}

test "riscv-arch-test RV32I ALU, shifts, comparisons, and x0 immutability" {
    var h: Harness = .{};
    const prog = [_]u32{
        asm32.i(0x13, 0, 0, 0, 123), // addi x0, x0, 123 (must stay 0)
        swSig(0, 0),
        asm32.i(0x13, 0, 1, 0, -16), // x1 = -16 (0xFFFF_FFF0)
        asm32.i(0x13, 0, 2, 0, 5), // x2 = 5
        asm32.r(0x33, 0, 0x00, 3, 1, 2), // ADD -> -11
        swSig(3, 1),
        asm32.r(0x33, 0, 0x20, 4, 2, 1), // SUB -> 21
        swSig(4, 2),
        asm32.r(0x33, 0b001, 0x00, 5, 2, 2), // SLL 5 << 5 = 160
        swSig(5, 3),
        asm32.r(0x33, 0b101, 0x20, 6, 1, 2), // SRA -16 >> 5 = -1
        swSig(6, 4),
        asm32.r(0x33, 0b101, 0x00, 7, 1, 2), // SRL 0xFFFF_FFF0 >> 5 = 0x07FF_FFFF
        swSig(7, 5),
        asm32.r(0x33, 0b010, 0x00, 8, 1, 2), // SLT -16 < 5 -> 1
        swSig(8, 6),
        asm32.r(0x33, 0b011, 0x00, 9, 1, 2), // SLTU 0xFFFF_FFF0 < 5 -> 0
        swSig(9, 7),
        asm32.r(0x33, 0b100, 0x00, 10, 1, 2), // XOR
        swSig(10, 8),
        asm32.r(0x33, 0b110, 0x00, 11, 1, 2), // OR
        swSig(11, 9),
        asm32.r(0x33, 0b111, 0x00, 12, 1, 2), // AND
        swSig(12, 10),
        asm32.i(0x13, 0b010, 13, 1, -20), // SLTI -16 < -20 -> 0
        swSig(13, 11),
        asm32.i(0x13, 0b011, 14, 2, -1), // SLTIU 5 < 0xFFFF_FFFF -> 1
        swSig(14, 12),
        asm32.fence,
        asm32.ebreak,
    };
    try std.testing.expectEqual(cpu_mod.StepOutcome.ebreak, try h.runWords(&prog, 64));
    try h.expectSignature(&.{
        0,
        @bitCast(@as(i32, -11)),
        21,
        160,
        0xFFFF_FFFF,
        0x07FF_FFFF,
        1,
        0,
        0xFFFF_FFF0 ^ 5,
        0xFFFF_FFF0 | 5,
        0xFFFF_FFF0 & 5,
        0,
        1,
    });
}

test "riscv-arch-test RV32I LUI, AUIPC, JAL, JALR, and all 6 branches" {
    var h: Harness = .{};
    const prog = [_]u32{
        asm32.u(0x37, 1, 0x1234_5000), // 0x00: LUI x1
        swSig(1, 0), // 0x04
        asm32.u(0x17, 2, 0x0000_2000), // 0x08: AUIPC x2 = code_base + 0x2008
        swSig(2, 1), // 0x0C
        asm32.i(0x13, 0, 3, 0, -5), // 0x10: x3 = -5
        asm32.i(0x13, 0, 4, 0, 5), // 0x14: x4 = 5
        asm32.i(0x13, 0, 5, 0, 0), // 0x18: bitmask x5 = 0
        asm32.b(0b000, 3, 3, 8), // BEQ taken -> skip next
        asm32.i(0x13, 0, 5, 5, 0x10), // skipped
        asm32.b(0b001, 3, 4, 8), // BNE taken
        asm32.i(0x13, 0, 5, 5, 0x20), // skipped
        asm32.b(0b100, 3, 4, 8), // BLT (-5 < 5) taken
        asm32.i(0x13, 0, 5, 5, 0x40), // skipped
        asm32.b(0b101, 4, 3, 8), // BGE (5 >= -5) taken
        asm32.i(0x13, 0, 5, 5, 0x80), // skipped
        asm32.b(0b110, 4, 3, 8), // BLTU (5 < 0xFFFF_FFFB) taken
        asm32.i(0x13, 0, 5, 5, 0x100), // skipped
        asm32.b(0b111, 3, 4, 8), // BGEU (0xFFFF_FFFB >= 5) taken
        asm32.i(0x13, 0, 5, 5, 0x200), // skipped
        asm32.i(0x13, 0, 5, 5, 0x3F), // all 6 branches passed
        swSig(5, 2),
        asm32.j(6, 12), // JAL x6, +12 (jumps over 2 insns)
        asm32.i(0x13, 0, 7, 0, 99), // skipped
        asm32.ebreak, // return landing target
        asm32.i(0x13, 0, 7, 0, 77), // callee sets x7 = 77
        swSig(7, 3),
        asm32.i(0x67, 0, 0, 6, 4), // JALR x0, 4(x6) -> lands on ebreak above
    };
    try std.testing.expectEqual(cpu_mod.StepOutcome.ebreak, try h.runWords(&prog, 64));
    try h.expectSignature(&.{ 0x1234_5000, code_base + 0x2008, 0x3F, 77 });
}

test "riscv-arch-test RV32I byte, halfword, and word loads and stores" {
    var h: Harness = .{};
    const prog = [_]u32{
        asm32.u(0x37, 1, 0x80FE_D000),
        asm32.i(0x13, 0, 1, 1, -0x456), // x1 = 0x80FE_CBAA
        asm32.s(0b010, 30, 1, 0), // SW x1, 0(x30)
        asm32.i(0x03, 0b000, 2, 30, 0), // LB -> 0xFFFF_FFAA
        swSig(2, 0),
        asm32.i(0x03, 0b100, 3, 30, 0), // LBU -> 0x0000_00AA
        swSig(3, 1),
        asm32.i(0x03, 0b001, 4, 30, 0), // LH -> 0xFFFF_CBAA
        swSig(4, 2),
        asm32.i(0x03, 0b101, 5, 30, 0), // LHU -> 0x0000_CBAA
        swSig(5, 3),
        asm32.i(0x13, 0, 6, 0, 0x55),
        asm32.s(0b000, 30, 6, 1), // SB 0x55 at +1 -> word becomes 0x80FE_55AA
        asm32.i(0x03, 0b010, 7, 30, 0), // LW
        swSig(7, 4),
        asm32.i(0x13, 0, 8, 0, 0x123),
        asm32.s(0b001, 30, 8, 2), // SH 0x0123 at +2 -> word becomes 0x0123_55AA
        asm32.i(0x03, 0b010, 9, 30, 0), // LW
        swSig(9, 5),
        asm32.ebreak,
    };
    try std.testing.expectEqual(cpu_mod.StepOutcome.ebreak, try h.runWords(&prog, 64));
    try h.expectSignature(&.{
        0xFFFF_FFAA,
        0x0000_00AA,
        0xFFFF_CBAA,
        0x0000_CBAA,
        0x80FE_55AA,
        0x0123_55AA,
    });
}

test "riscv-arch-test RV32M full multiply and divide conformance" {
    var h: Harness = .{};
    const prog = [_]u32{
        asm32.u(0x37, 1, 0x8000_0000), // x1 = INT32_MIN
        asm32.i(0x13, 0, 2, 0, -1), // x2 = -1
        asm32.i(0x13, 0, 3, 0, 7), // x3 = 7
        asm32.i(0x13, 0, 4, 0, -20), // x4 = -20
        asm32.r(0x33, 0b000, 0x01, 5, 3, 4), // MUL 7 * -20 = -140
        swSig(5, 0),
        asm32.r(0x33, 0b001, 0x01, 6, 1, 2), // MULH INT32_MIN * -1 -> hi = 0
        swSig(6, 1),
        asm32.r(0x33, 0b010, 0x01, 7, 2, 2), // MULHSU -1 * 0xFFFF_FFFF -> hi = -1
        swSig(7, 2),
        asm32.r(0x33, 0b011, 0x01, 8, 1, 1), // MULHU 0x80000000^2 -> hi = 0x40000000
        swSig(8, 3),
        asm32.r(0x33, 0b100, 0x01, 9, 1, 2), // DIV INT32_MIN / -1 -> INT32_MIN
        swSig(9, 4),
        asm32.r(0x33, 0b110, 0x01, 10, 1, 2), // REM INT32_MIN % -1 -> 0
        swSig(10, 5),
        asm32.r(0x33, 0b101, 0x01, 11, 3, 0), // DIVU 7 / 0 -> 0xFFFF_FFFF
        swSig(11, 6),
        asm32.r(0x33, 0b111, 0x01, 12, 3, 0), // REMU 7 % 0 -> 7
        swSig(12, 7),
        asm32.r(0x33, 0b100, 0x01, 13, 4, 3), // DIV -20 / 7 = -2
        swSig(13, 8),
        asm32.r(0x33, 0b110, 0x01, 14, 4, 3), // REM -20 % 7 = -6
        swSig(14, 9),
        asm32.ebreak,
    };
    try std.testing.expectEqual(cpu_mod.StepOutcome.ebreak, try h.runWords(&prog, 64));
    try h.expectSignature(&.{
        @bitCast(@as(i32, -140)),
        0,
        0xFFFF_FFFF,
        0x4000_0000,
        0x8000_0000,
        0,
        0xFFFF_FFFF,
        7,
        @bitCast(@as(i32, -2)),
        @bitCast(@as(i32, -6)),
    });
}

test "riscv-arch-test RV32C compressed stream including unaligned 32-bit fetch" {
    var h: Harness = .{};
    var r = h.ram();
    const b = r.bus();
    // Stream starts at code_base:
    // +0x00 (2B): C.LI x8, 10         (0x4429)
    // +0x02 (4B): ADDI x9, x8, 32     (unaligned 32-bit insn at +2! = 0x0204_0493)
    // +0x06 (2B): C.ADD x8, x9        (0x9426) -> x8 = 10 + 42 = 52
    // +0x08 (2B): C.SLLI x8, 1        (0x0406) -> x8 = 104
    // +0x0A (2B): C.ADDI16SP -16      (0x1141) -> sp = sp - 16
    // +0x0C (2B): C.SWSP x8, 0(sp)    (0xC022)
    // +0x0E (2B): C.LWSP x10, 0(sp)   (0x4502) -> x10 = 104
    // +0x10 (2B): C.BNEZ x10, +4      (0xE111) -> skips C.LI x10, 0
    // +0x12 (2B): C.LI x10, 0         (0x4501) (skipped)
    // +0x14 (2B): C.SUB x10, x9       (0x8D05) -> x10 = 104 - 42 = 62
    // +0x16 (2B): C.EBREAK            (0x9002)
    const halfwords = [_]u16{
        0x4429,
        0x0493, 0x0204, // unaligned ADDI x9, x8, 32
        0x9426, 0x0406,
        0x1141, 0xC022,
        0x4502, 0xE111,
        0x4501, 0x8D05,
        0x9002,
    };
    for (halfwords, 0..) |hw, idx| {
        try b.write16(code_base + @as(u32, @intCast(idx * 2)), hw);
    }
    h.cpu.reset(code_base);
    h.cpu.writeReg(2, data_base + 0x100); // SP in SRAM
    const res = h.cpu.run(b, 32);
    try std.testing.expectEqual(cpu_mod.StepOutcome.ebreak, res.last);
    try std.testing.expectEqual(@as(u32, 104), h.cpu.readReg(8));
    try std.testing.expectEqual(@as(u32, 42), h.cpu.readReg(9));
    try std.testing.expectEqual(@as(u32, 62), h.cpu.readReg(10));
}

test "riscv-arch-test Zicsr read/write/set/clear and ECALL/illegal trap handlers" {
    var h: Harness = .{};
    var r = h.ram();
    const trap_pc: u32 = code_base + 0x80;
    const main_prog = [_]u32{
        asm32.u(0x37, 1, trap_pc),
        asm32.i(0x13, 0, 1, 1, @intCast(trap_pc & 0xFFF)), // x1 = trap_pc
        asm32.csrOp(0b001, 0, 1, csr.addr.mtvec), // CSRRW mtvec, x1
        asm32.csrOp(0b101, 2, 0x15, csr.addr.mscratch), // CSRRWI x2, mscratch, 0x15
        asm32.csrOp(0b110, 3, 0x0A, csr.addr.mscratch), // CSRRSI x3, mscratch, 0x0A -> old=0x15, new=0x1F
        asm32.csrOp(0b111, 4, 0x05, csr.addr.mscratch), // CSRRCI x4, mscratch, 0x05 -> old=0x1F, new=0x1A
        asm32.csrOp(0b010, 5, 0, csr.addr.mscratch), // CSRRS x5, mscratch, x0 -> 0x1A
        swSig(3, 0),
        swSig(4, 1),
        swSig(5, 2),
        asm32.ecall, // triggers trap_cause = 11; handler writes mcause to sig[3] and skips +4
        0xFFFF_FFFF, // illegal instruction -> trap_cause = 2; handler writes mcause to sig[4]
        asm32.ebreak,
    };
    // Trap handler at code_base + 0x80: reads mcause, stores into 0(x29), bumps x29+=4,
    // advances mepc by 4, and returns via MRET.
    const trap_prog = [_]u32{
        asm32.csrOp(0b010, 28, 0, csr.addr.mcause),
        asm32.s(0b010, 29, 28, 0),
        asm32.i(0x13, 0, 29, 29, 4),
        asm32.csrOp(0b010, 28, 0, csr.addr.mepc),
        asm32.i(0x13, 0, 28, 28, 4),
        asm32.csrOp(0b001, 0, 28, csr.addr.mepc),
        asm32.mret,
    };
    try r.loadWords(code_base, &main_prog);
    try r.loadWords(trap_pc, &trap_prog);
    h.cpu.reset(code_base);
    h.cpu.writeReg(31, sig_base);
    h.cpu.writeReg(29, sig_base + 12); // trap log starts at sig[3]
    const res = h.cpu.run(r.bus(), 64);
    try std.testing.expectEqual(cpu_mod.StepOutcome.ebreak, res.last);
    try h.expectSignature(&.{
        0x15,
        0x1F,
        0x1A,
        csr.cause.ecall_m,
        csr.cause.illegal_insn,
    });
}
