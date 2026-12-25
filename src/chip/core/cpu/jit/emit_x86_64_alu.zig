//! x86_64 ALU, shift, flag, compare, and extend codegen (RA8EMU-1428).
const std = @import("std");

const ir = @import("ir.zig");
const mem_emit = @import("emit_x86_64_mem.zig");
const x86 = @import("x86_asm.zig");
const x86_ext = @import("x86_asm_ext.zig");

const Buf = x86.Buf;

pub fn emitMovImm(a: *Buf, m: ir.MovImm, op_idx: usize, op_pc: u32) x86.Error!void {
    try a.movRImm32(.rax, m.imm);
    if (m.flags != .none) {
        try a.testRR(false, .rax, .rax);
        try emitUpdateNz(a);
        if (m.flags == .nzc) {
            if (m.carry_out) |c| try emitSetConstCarry(a, c);
        }
    }
    try mem_emit.emitStoreReg(a, m.rd, .rax, op_idx, op_pc);
}

pub fn emitMovReg(a: *Buf, m: ir.MovReg, op_idx: usize, op_pc: u32) x86.Error!void {
    try a.movRM(false, .rax, .rbx, @as(i32, m.rm) * 4);
    if (m.flags != .none) {
        try a.testRR(false, .rax, .rax);
        try emitUpdateNz(a);
    }
    try mem_emit.emitStoreReg(a, m.rd, .rax, op_idx, op_pc);
}

pub fn emitMovt(a: *Buf, m: ir.Movt) x86.Error!void {
    try a.movRM(false, .rax, .rbx, @as(i32, m.rd) * 4);
    try a.aluRImm32(false, 4, .rax, 0xFFFF);
    try a.aluRImm32(false, 1, .rax, @bitCast(@as(u32, m.imm16) << 16));
    try a.movMR(false, .rbx, @as(i32, m.rd) * 4, .rax);
}

pub fn emitAluImm(a: *Buf, m: ir.AluImm, op_idx: usize, op_pc: u32) x86.Error!void {
    try a.movRM(false, .rax, .rbx, @as(i32, m.rn) * 4);
    var invert_carry = false;
    switch (m.op) {
        .add => try a.aluRImm32(false, 0, .rax, @bitCast(m.imm)),
        .sub => {
            try a.aluRImm32(false, 5, .rax, @bitCast(m.imm));
            invert_carry = true;
        },
        .rsb => {
            try a.movRImm32(.rcx, m.imm);
            try a.aluRR(false, 0x29, .rcx, .rax);
            try a.movRR(false, .rax, .rcx);
            invert_carry = true;
        },
        .and_ => try a.aluRImm32(false, 4, .rax, @bitCast(m.imm)),
        .orr => try a.aluRImm32(false, 1, .rax, @bitCast(m.imm)),
        .eor => try a.aluRImm32(false, 6, .rax, @bitCast(m.imm)),
        .bic => try a.aluRImm32(false, 4, .rax, @bitCast(~m.imm)),
        else => {},
    }
    try emitAluFlags(a, m.flags, invert_carry, m.carry_out);
    try mem_emit.emitStoreReg(a, m.rd, .rax, op_idx, op_pc);
}

pub fn emitAluReg(a: *Buf, m: ir.AluReg, op_idx: usize, op_pc: u32) x86.Error!void {
    try a.movRM(false, .rax, .rbx, @as(i32, m.rn) * 4);
    try a.movRM(false, .rcx, .rbx, @as(i32, m.rm) * 4);
    if (m.shift_imm != 0) {
        const ext: u3 = switch (m.shift_op) {
            .lsl => 4,
            .lsr => 5,
            .asr => 7,
            .ror => 1,
        };
        try a.shiftRImm8(false, ext, .rcx, m.shift_imm);
    }
    var invert_carry = false;
    switch (m.op) {
        .add => try a.aluRR(false, 0x01, .rax, .rcx),
        .sub => {
            try a.aluRR(false, 0x29, .rax, .rcx);
            invert_carry = true;
        },
        .adc => {
            try a.btRImm8(.r12, 29);
            try a.aluRR(false, 0x11, .rax, .rcx);
        },
        .sbc => {
            try a.btRImm8(.r12, 29);
            try a.cmc();
            try a.aluRR(false, 0x19, .rax, .rcx);
            invert_carry = true;
        },
        .rsb => {
            try a.aluRR(false, 0x29, .rcx, .rax);
            try a.movRR(false, .rax, .rcx);
            invert_carry = true;
        },
        .and_ => try a.aluRR(false, 0x21, .rax, .rcx),
        .orr => try a.aluRR(false, 0x09, .rax, .rcx),
        .eor => try a.aluRR(false, 0x31, .rax, .rcx),
        .bic => {
            try a.notR32(.rcx);
            try a.aluRR(false, 0x21, .rax, .rcx);
        },
        .orn => {
            try a.notR32(.rcx);
            try a.aluRR(false, 0x09, .rax, .rcx);
        },
        .mvn => {
            try a.movRR(false, .rax, .rcx);
            try a.notR32(.rax);
            if (m.flags != .none) try a.testRR(false, .rax, .rax);
        },
        .mul => {
            try a.imulRR32(.rax, .rcx);
            if (m.flags != .none) try a.testRR(false, .rax, .rax);
        },
    }
    try emitAluFlags(a, m.flags, invert_carry, null);
    try mem_emit.emitStoreReg(a, m.rd, .rax, op_idx, op_pc);
}

pub fn emitShiftImm(a: *Buf, m: ir.ShiftImm, op_idx: usize, op_pc: u32) x86.Error!void {
    try a.movRM(false, .rax, .rbx, @as(i32, m.rm) * 4);
    if (m.amount == 0) {
        if (m.flags != .none) {
            try a.testRR(false, .rax, .rax);
            try emitUpdateNz(a);
        }
        try mem_emit.emitStoreReg(a, m.rd, .rax, op_idx, op_pc);
        return;
    }
    if (m.amount == 32) {
        try a.movRR(false, .rdx, .rax);
        try a.shiftRImm8(false, 5, .rdx, 31);
        if (m.op == .asr) {
            try a.shiftRImm8(false, 7, .rax, 31);
        } else {
            try a.aluRR(false, 0x31, .rax, .rax);
        }
        if (m.flags != .none) {
            try a.testRR(false, .rax, .rax);
            try emitUpdateNz(a);
            if (m.flags == .nzc) try emitUpdateCarryFromReg(a, .rdx);
        }
        try mem_emit.emitStoreReg(a, m.rd, .rax, op_idx, op_pc);
        return;
    }
    const ext: u3 = switch (m.op) {
        .lsl => 4,
        .lsr => 5,
        .asr => 7,
        .ror => 1,
    };
    try a.shiftRImm8(false, ext, .rax, m.amount);
    if (m.flags == .nzc) {
        try a.setCc(.b, .r10);
        try a.testRR(false, .rax, .rax);
        try emitUpdateNz(a);
        try x86_ext.movzx8To32(a, .r10, .r10);
        try emitUpdateCarryFromReg(a, .r10);
    } else if (m.flags == .nz) {
        try a.testRR(false, .rax, .rax);
        try emitUpdateNz(a);
    }
    try mem_emit.emitStoreReg(a, m.rd, .rax, op_idx, op_pc);
}

pub fn emitShiftReg(a: *Buf, m: ir.ShiftReg, op_idx: usize, op_pc: u32) x86.Error!void {
    try a.movRM(false, .rax, .rbx, @as(i32, m.rn) * 4);
    try a.movRM(false, .rcx, .rbx, @as(i32, m.rm) * 4);
    try a.aluRImm32(false, 4, .rcx, 0xFF);
    try a.testRR(false, .rcx, .rcx);
    const is_zero = try a.jccForward(.e);

    if (m.op == .ror) {
        try a.shiftRCl(1, .rax);
        if (m.flags == .nzc) {
            try a.movRR(false, .rdx, .rax);
            try a.shiftRImm8(false, 5, .rdx, 31);
            try emitUpdateCarryFromReg(a, .rdx);
        }
    } else {
        try emitShiftRegNonZero(a, m.op, m.flags == .nzc);
    }
    a.patchHere(is_zero);
    if (m.flags != .none) {
        try a.testRR(false, .rax, .rax);
        try emitUpdateNz(a);
    }
    try mem_emit.emitStoreReg(a, m.rd, .rax, op_idx, op_pc);
}

fn emitShiftRegNonZero(a: *Buf, op: ir.ShiftOp, set_c: bool) x86.Error!void {
    try a.aluRImm32(false, 7, .rcx, 32);
    const ge32 = try a.jccForward(.ae);
    const ext: u3 = switch (op) {
        .lsl => 4,
        .lsr => 5,
        .asr => 7,
        .ror => 1,
    };
    try a.shiftRCl(ext, .rax);
    if (set_c) {
        try a.setCc(.b, .r10);
        try x86_ext.movzx8To32(a, .r10, .r10);
        try emitUpdateCarryFromReg(a, .r10);
    }
    const done = try a.jmpForward();

    a.patchHere(ge32);
    if (op == .asr) {
        try a.shiftRImm8(false, 7, .rax, 31);
        if (set_c) {
            try a.movRR(false, .rdx, .rax);
            try a.aluRImm32(false, 4, .rdx, 1);
            try emitUpdateCarryFromReg(a, .rdx);
        }
    } else {
        if (set_c) {
            const gt32 = try a.jccForward(.a);
            if (op == .lsr) try a.shiftRImm8(false, 5, .rax, 31);
            try a.aluRImm32(false, 4, .rax, 1);
            try emitUpdateCarryFromReg(a, .rax);
            const c_done = try a.jmpForward();
            a.patchHere(gt32);
            try emitSetConstCarry(a, false);
            a.patchHere(c_done);
        }
        try a.aluRR(false, 0x31, .rax, .rax);
    }
    a.patchHere(done);
}

pub fn emitCmpImm(a: *Buf, m: ir.CmpImm) x86.Error!void {
    try a.movRM(false, .rax, .rbx, @as(i32, m.rn) * 4);
    if (m.negate) {
        try a.aluRImm32(false, 0, .rax, @bitCast(m.imm));
        try emitUpdateNzcv(a, false);
    } else {
        try a.aluRImm32(false, 7, .rax, @bitCast(m.imm));
        try emitUpdateNzcv(a, true);
    }
}

pub fn emitCmpReg(a: *Buf, m: ir.CmpReg) x86.Error!void {
    try a.movRM(false, .rax, .rbx, @as(i32, m.rn) * 4);
    try a.movRM(false, .rcx, .rbx, @as(i32, m.rm) * 4);
    if (m.negate) {
        try a.aluRR(false, 0x01, .rax, .rcx);
        try emitUpdateNzcv(a, false);
    } else {
        try a.aluRR(false, 0x39, .rax, .rcx);
        try emitUpdateNzcv(a, true);
    }
}

pub fn emitTstReg(a: *Buf, m: ir.TstReg) x86.Error!void {
    try a.movRM(false, .rax, .rbx, @as(i32, m.rn) * 4);
    try a.movRM(false, .rcx, .rbx, @as(i32, m.rm) * 4);
    try a.testRR(false, .rax, .rcx);
    try emitUpdateNz(a);
}

pub fn emitTstImm(a: *Buf, m: ir.TstImm) x86.Error!void {
    try a.movRM(false, .rax, .rbx, @as(i32, m.rn) * 4);
    try a.testRImm32(.rax, m.imm);
    try emitUpdateNz(a);
    if (m.carry_out) |c| try emitSetConstCarry(a, c);
}

pub fn emitExtend(a: *Buf, m: ir.Extend) x86.Error!void {
    try a.movRM(false, .rax, .rbx, @as(i32, m.rm) * 4);
    switch (m.op) {
        .sxtb => try x86_ext.movsx8To32(a, .rax, .rax),
        .sxth => try x86_ext.movsx16To32(a, .rax, .rax),
        .uxtb => try x86_ext.movzx8To32(a, .rax, .rax),
        .uxth => try x86_ext.movzx16To32(a, .rax, .rax),
        .rev => try x86_ext.bswap32(a, .rax),
        .rev16 => {
            try x86_ext.bswap32(a, .rax);
            try a.shiftRImm8(false, 1, .rax, 16);
        },
        .clz => {},
    }
    try a.movMR(false, .rbx, @as(i32, m.rd) * 4, .rax);
}

fn emitAluFlags(a: *Buf, mode: ir.FlagMode, invert_carry: bool, const_carry: ?bool) x86.Error!void {
    switch (mode) {
        .none => {},
        .nz => try emitUpdateNz(a),
        .nzc => {
            try emitUpdateNz(a);
            if (const_carry) |c| try emitSetConstCarry(a, c);
        },
        .nzcv => try emitUpdateNzcv(a, invert_carry),
    }
}

fn emitUpdateNz(a: *Buf) x86.Error!void {
    try a.setCc(.s, .r8);
    try a.setCc(.e, .r9);
    try a.aluRImm32(false, 4, .r12, 0x3FFF_FFFF);
    try x86_ext.movzx8To32(a, .r8, .r8);
    try a.shiftRImm8(false, 4, .r8, 31);
    try x86_ext.movzx8To32(a, .r9, .r9);
    try a.shiftRImm8(false, 4, .r9, 30);
    try a.aluRR(false, 0x09, .r12, .r8);
    try a.aluRR(false, 0x09, .r12, .r9);
}

fn emitUpdateNzcv(a: *Buf, invert_carry: bool) x86.Error!void {
    try a.setCc(.s, .r8);
    try a.setCc(.e, .r9);
    try a.setCc(if (invert_carry) .ae else .b, .r10);
    try a.setCc(.o, .r11);
    try a.aluRImm32(false, 4, .r12, 0x0FFF_FFFF);
    try x86_ext.movzx8To32(a, .r8, .r8);
    try a.shiftRImm8(false, 4, .r8, 31);
    try x86_ext.movzx8To32(a, .r9, .r9);
    try a.shiftRImm8(false, 4, .r9, 30);
    try x86_ext.movzx8To32(a, .r10, .r10);
    try a.shiftRImm8(false, 4, .r10, 29);
    try x86_ext.movzx8To32(a, .r11, .r11);
    try a.shiftRImm8(false, 4, .r11, 28);
    try a.aluRR(false, 0x09, .r12, .r8);
    try a.aluRR(false, 0x09, .r12, .r9);
    try a.aluRR(false, 0x09, .r12, .r10);
    try a.aluRR(false, 0x09, .r12, .r11);
}

fn emitSetConstCarry(a: *Buf, carry: bool) x86.Error!void {
    if (carry) {
        try a.aluRImm32(false, 1, .r12, 0x2000_0000);
    } else {
        try a.aluRImm32(false, 4, .r12, @bitCast(@as(u32, 0xDFFF_FFFF)));
    }
}

fn emitUpdateCarryFromReg(a: *Buf, bit_reg: x86.Reg) x86.Error!void {
    try a.aluRImm32(false, 4, .r12, @bitCast(@as(u32, 0xDFFF_FFFF)));
    try a.shiftRImm8(false, 4, bit_reg, 29);
    try a.aluRR(false, 0x09, .r12, bit_reg);
}

test "emit_x86_64_alu emits NZCV update for SUBS" {
    var raw: [256]u8 = undefined;
    var a = Buf.init(&raw);
    try emitAluImm(&a, .{ .op = .sub, .rd = 3, .rn = 3, .imm = 1, .flags = .nzcv }, 0, 0x100);
    try std.testing.expect(a.pos() > 0);
}
