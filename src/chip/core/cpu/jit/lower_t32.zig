//! Thumb-32 and Helium MVE instruction lowering into JIT micro-op IR
//! (RA8EMU-1427, RA8EMU-1431).
//!
//! Lowers hot 32-bit branches (`BL`, `B.W`, `B<cc>.W`), `MOVW`/`MOVT`,
//! modified-immediate ALU, imm12 loads/stores, and Helium MVE kernels
//! (`VLDRW`/`VSTRW`, `VADD.I32`, `VMLADAV`, `VQRSHL`, gather loads).
const std = @import("std");

const fp_ops = @import("../ops/fp/fp.zig");
const Instr = @import("../instr.zig").Instr;
const ir = @import("ir.zig");
const mve_gather = @import("../ops/mve/gather/gather.zig");
const mve_int = @import("../ops/mve/int/int.zig");
const mve_reduce = @import("../ops/mve/reduce.zig");
const mve_shift = @import("../ops/mve/int/shift.zig");
const mve_vldr = @import("../ops/mve/vldr/vldr.zig");
const thumb_imm = @import("../thumb_imm.zig");

pub fn lower(pc: u32, hw1: u16, hw2: u16, allow_mve: bool) ir.Op {
    const kind = decodeKind(pc, hw1, hw2, allow_mve);
    return .{ .pc = pc, .size = 4, .kind = kind };
}

fn decodeKind(pc: u32, hw1: u16, hw2: u16, allow_mve: bool) ir.Kind {
    if (lowerCoreInt32(pc, hw1, hw2)) |k| return k;
    if (lowerMemOrMul32(hw1, hw2)) |k| return k;
    if (allow_mve) {
        if (lowerMve(pc, hw1, hw2)) |mve_kind| return mve_kind;
    }
    if (lowerScalarFp(pc, hw1, hw2)) |fp_kind| return fp_kind;
    return .{ .fallback = {} };
}

fn lowerCoreInt32(pc: u32, hw1: u16, hw2: u16) ?ir.Kind {
    if ((hw1 & 0xF800) == 0xF000 and (hw2 & 0x8000) != 0) return lowerBranch32(pc, hw1, hw2);
    if ((hw1 & 0xFB70) == 0xF240 and (hw2 & 0x8000) == 0) return lowerMovwMovt(hw1, hw2);
    if ((hw1 & 0xFA00) == 0xF000 and (hw2 & 0x8000) == 0) return lowerModImm(pc, hw1, hw2);
    if ((hw1 & 0xFE00) == 0xEA00 and (hw2 & 0x8000) == 0) return lowerShiftedReg(hw1, hw2);
    return null;
}

fn lowerMemOrMul32(hw1: u16, hw2: u16) ?ir.Kind {
    if ((hw1 & 0xFE80) == 0xF880) return lowerLdStImm12(hw1, hw2);
    if ((hw1 & 0xFE80) == 0xF800 and (hw2 & 0x0F00) == 0x0C00) return lowerLdStNegImm8(hw1, hw2);
    if ((hw1 & 0xFFF0) == 0xFB00 and (hw2 & 0xF0F0) == 0xF000) return lowerMul32(hw1, hw2);
    return null;
}

fn lowerBranch32(pc: u32, hw1: u16, hw2: u16) ir.Kind {
    const op2 = hw2 & 0xD000;
    if (op2 == 0xD000 or op2 == 0x9000) {
        const s: u32 = (hw1 >> 10) & 1;
        const j1: u32 = (hw2 >> 13) & 1;
        const j2: u32 = (hw2 >> 11) & 1;
        const bit1: u32 = (~(j1 ^ s)) & 1;
        const bit2: u32 = (~(j2 ^ s)) & 1;
        const raw: u32 = (s << 24) | (bit1 << 23) | (bit2 << 22) |
            (@as(u32, hw1 & 0x3FF) << 12) | (@as(u32, hw2 & 0x7FF) << 1);
        const delta: i32 = @as(i32, @bitCast(raw << 7)) >> 7;
        return .{ .branch = .{
            .target = pc +% 4 +% @as(u32, @bitCast(delta)),
            .link = op2 == 0xD000,
        } };
    }
    if (op2 == 0x8000) {
        const cond_bits: u4 = @intCast((hw1 >> 6) & 0xF);
        if (cond_bits >= 0xE) return .{ .fallback = {} };
        const s: u32 = (hw1 >> 10) & 1;
        const j1: u32 = (hw2 >> 13) & 1;
        const j2: u32 = (hw2 >> 11) & 1;
        const raw: u32 = (s << 20) | (j2 << 19) | (j1 << 18) |
            (@as(u32, hw1 & 0x3F) << 12) | (@as(u32, hw2 & 0x7FF) << 1);
        const delta: i32 = @as(i32, @bitCast(raw << 11)) >> 11;
        return .{ .branch_cond = .{
            .cond = @fromBackingInt(@intCast(cond_bits)),
            .target = pc +% 4 +% @as(u32, @bitCast(delta)),
            .fallthrough = pc +% 4,
        } };
    }
    return .{ .fallback = {} };
}

fn lowerMovwMovt(hw1: u16, hw2: u16) ir.Kind {
    const rd: u4 = @intCast((hw2 >> 8) & 0xF);
    if (rd == 13 or rd == 15) return .{ .fallback = {} };
    const i_bit: u16 = (hw1 >> 10) & 1;
    const imm4: u16 = hw1 & 0xF;
    const imm3: u16 = (hw2 >> 12) & 7;
    const imm8: u16 = hw2 & 0xFF;
    const imm16: u16 = (imm4 << 12) | (i_bit << 11) | (imm3 << 8) | imm8;
    if ((hw1 & 0x0080) == 0) {
        return .{ .mov_imm = .{ .rd = rd, .imm = imm16, .flags = .none } };
    }
    return .{ .movt = .{ .rd = rd, .imm16 = imm16 } };
}

fn lowerModImm(pc: u32, hw1: u16, hw2: u16) ir.Kind {
    const instr: Instr = .{ .address = pc, .hw1 = hw1, .hw2 = hw2, .size = 4 };
    const raw12 = thumb_imm.imm12(instr);
    const exp = thumb_imm.expandC(raw12, false) orelse return .{ .fallback = {} };
    const carry_out: ?bool = if ((raw12 >> 10) != 0) exp.carry else null;
    const op_bits: u4 = @intCast((hw1 >> 5) & 0xF);
    const set_flags = ((hw1 >> 4) & 1) == 1;
    const rn: u4 = @intCast(hw1 & 0xF);
    const rd: u4 = @intCast((hw2 >> 8) & 0xF);
    if (rd == 13) return .{ .fallback = {} };
    return lowerModImmOp(op_bits, rd, rn, exp.result, set_flags, carry_out);
}

fn lowerModImmOp(op_bits: u4, rd: u4, rn: u4, imm: u32, set_flags: bool, carry_out: ?bool) ir.Kind {
    if (op_bits == 0x2 and rn == 15) {
        if (rd == 15) return .{ .fallback = {} };
        const fl: ir.FlagMode = if (set_flags) .nzc else .none;
        return .{ .mov_imm = .{ .rd = rd, .imm = imm, .flags = fl, .carry_out = carry_out } };
    }
    if (rn == 15) return .{ .fallback = {} };
    return switch (op_bits) {
        0x0, 0x1, 0x2, 0x4 => lowerModImmLogic(op_bits, rd, rn, imm, set_flags, carry_out),
        0x8, 0xD => lowerModImmArith(op_bits == 0x8, rd, rn, imm, set_flags),
        else => .{ .fallback = {} },
    };
}

fn lowerModImmLogic(op_bits: u4, rd: u4, rn: u4, imm: u32, set_flags: bool, carry_out: ?bool) ir.Kind {
    if (rd == 15) {
        if (op_bits == 0x0 and set_flags) return .{ .tst_imm = .{ .rn = rn, .imm = imm, .carry_out = carry_out } };
        return .{ .fallback = {} };
    }
    const op: ir.AluOp = switch (op_bits) {
        0x0 => .and_,
        0x1 => .bic,
        0x2 => .orr,
        else => .eor,
    };
    return .{ .alu_imm = .{
        .op = op,
        .rd = rd,
        .rn = rn,
        .imm = imm,
        .flags = if (set_flags) .nzc else .none,
        .carry_out = carry_out,
    } };
}

fn lowerModImmArith(is_add: bool, rd: u4, rn: u4, imm: u32, set_flags: bool) ir.Kind {
    if (rd == 15) {
        if (!set_flags) return .{ .fallback = {} };
        return .{ .cmp_imm = .{ .rn = rn, .imm = imm, .negate = is_add } };
    }
    return .{ .alu_imm = .{
        .op = if (is_add) .add else .sub,
        .rd = rd,
        .rn = rn,
        .imm = imm,
        .flags = if (set_flags) .nzcv else .none,
    } };
}

fn lowerLdStImm12(hw1: u16, hw2: u16) ir.Kind {
    const rn: u4 = @intCast(hw1 & 0xF);
    const rt: u4 = @intCast((hw2 >> 12) & 0xF);
    if (rn == 15 or rt == 15 or rt == 13) return .{ .fallback = {} };
    const signed = ((hw1 >> 8) & 1) == 1;
    const size = (hw1 >> 5) & 3;
    const is_load = ((hw1 >> 4) & 1) == 1;
    if (size > 2) return .{ .fallback = {} };
    if (signed and (!is_load or size == 2)) return .{ .fallback = {} };
    const width: ir.MemWidth = switch (size) {
        0 => if (signed) .s8 else .u8,
        1 => if (signed) .s16 else .u16,
        else => .u32,
    };
    const off: i32 = @intCast(hw2 & 0xFFF);
    return if (is_load)
        .{ .load_imm = .{ .rt = rt, .rn = rn, .offset = off, .width = width } }
    else
        .{ .store_imm = .{ .rt = rt, .rn = rn, .offset = off, .width = width } };
}

fn lowerMve(pc: u32, hw1: u16, hw2: u16) ?ir.Kind {
    const instr: Instr = .{ .address = pc, .hw1 = hw1, .hw2 = hw2, .size = 4 };
    if (lowerMveContig(instr)) |k| return k;
    if (lowerMveAlu(instr)) |k| return k;
    return lowerMveGather(instr);
}

fn lowerMveContig(instr: Instr) ?ir.Kind {
    if ((instr.hw1 & mve_vldr.encodings.hw1_mask) != mve_vldr.encodings.hw1) return null;
    if ((instr.hw2 & mve_vldr.encodings.hw2_mask) != mve_vldr.encodings.hw2) return null;
    const f = mve_vldr.form(instr, 0) orelse return null;
    const rn: u4 = @intCast(instr.hw1 & 0xF);
    if (f.size != .word or (!f.pre and !f.wback) or rn == 15 or (rn == 13 and f.wback)) return null;
    const is_load = ((instr.hw1 >> 4) & 1) == 1;
    const off_mag: i32 = @as(i32, f.imm7) * 4;
    const off: i32 = if (f.add) off_mag else -off_mag;
    const aux: u8 = (@as(u8, @intFromBool(f.pre)) << 1) | @as(u8, @intFromBool(f.wback));
    return .{ .mve_op = .{
        .kind = if (is_load) .vldrw_contig else .vstrw_contig,
        .raw_hw1 = instr.hw1,
        .raw_hw2 = instr.hw2,
        .qd = @intCast(instr.hw2 >> 13),
        .rn = rn,
        .imm = off,
        .aux = aux,
    } };
}

fn lowerMveAlu(instr: Instr) ?ir.Kind {
    if ((instr.hw1 & mve_int.encodings.hw1_mask) == mve_int.encodings.hw1 and
        ((instr.hw1 >> 4) & 3) == 2 and ((instr.hw1 >> 12) & 1) == 0 and
        (instr.hw2 & mve_int.encodings.hw2_mask) == mve_int.encodings.add_sub_hw2)
    {
        const r = mve_int.regs(instr);
        return .{ .mve_op = .{
            .kind = .vadd_i32,
            .raw_hw1 = instr.hw1,
            .raw_hw2 = instr.hw2,
            .qd = r[0],
            .qn = r[1],
            .qm = r[2],
        } };
    }
    if (mve_reduce.fieldsOf(instr)) |f| {
        if (f.kind == .mladav) {
            return .{ .mve_op = .{
                .kind = .vmladav,
                .raw_hw1 = instr.hw1,
                .raw_hw2 = instr.hw2,
                .qn = f.qn,
                .qm = f.qm,
                .rn = f.rda,
            } };
        }
    }
    if (isMveShift(instr)) {
        return .{ .mve_op = .{
            .kind = .vqrshl,
            .raw_hw1 = instr.hw1,
            .raw_hw2 = instr.hw2,
            .qd = @intCast(instr.hw2 >> 13),
            .qn = @intCast((instr.hw1 >> 1) & 7),
            .qm = @intCast((instr.hw2 >> 1) & 7),
            .rn = @intCast(instr.hw2 & 0xF),
        } };
    }
    return null;
}

fn lowerMveGather(instr: Instr) ?ir.Kind {
    if ((instr.hw1 & mve_gather.encodings.hw1_mask) != mve_gather.encodings.hw1) return null;
    if ((instr.hw2 & mve_gather.encodings.hw2_mask) != mve_gather.encodings.hw2) return null;
    if (((instr.hw1 >> 6) & 1) != 0 or ((instr.hw2 >> 5) & 1) != 0 or (instr.hw1 & 0xF) == 15) return null;
    const f = mve_gather.formOf(instr) orelse return null;
    const qd: u3 = @intCast((instr.hw2 >> 13) & 7);
    const qm: u3 = @intCast((instr.hw2 >> 1) & 7);
    if (f.store or qd == qm) return null;
    return .{ .mve_op = .{
        .kind = .vldr_gather,
        .raw_hw1 = instr.hw1,
        .raw_hw2 = instr.hw2,
        .qd = qd,
        .qm = qm,
        .rn = @intCast(instr.hw1 & 0xF),
    } };
}

fn isMveShift(instr: Instr) bool {
    if (mve_shift.isScalar(instr)) {
        const size = (instr.hw1 >> 2) & 3;
        const rm = instr.hw2 & 0xF;
        return size != 3 and rm != 13 and rm != 15;
    }
    if ((instr.hw1 & mve_int.encodings.hw1_mask) != mve_int.encodings.hw1) return false;
    if (((instr.hw1 >> 4) & 3) == 3) return false;
    const tail = instr.hw2 & mve_int.encodings.hw2_mask;
    const mask = ~(mve_shift.encodings.round_bit | mve_shift.encodings.saturate_bit);
    return (tail & mask) == mve_shift.encodings.vshl;
}

fn lowerScalarFp(pc: u32, hw1: u16, hw2: u16) ?ir.Kind {
    // Scalar VFP/FP16 instructions live in coproc 10/11 (hw1 in 0xEC00..0xEFFF).
    if ((hw1 & 0xFC00) != 0xEC00) return null;
    if ((hw2 & 0x0E00) != 0x0A00 and (hw2 & 0x0E00) != 0x0800) return null;
    const instr: Instr = .{ .address = pc, .hw1 = hw1, .hw2 = hw2, .size = 4 };
    if (fp_ops.arith.group.decode(instr) != null or
        fp_ops.convert.group.decode(instr) != null or
        fp_ops.unary.group.decode(instr) != null)
    {
        return .{ .mve_op = .{ .kind = .fp_pure, .raw_hw1 = hw1, .raw_hw2 = hw2 } };
    }
    if (fp_ops.move.group.decode(instr) != null or
        fp_ops.mem.group.decode(instr) != null)
    {
        return .{ .mve_op = .{ .kind = .fp_core, .raw_hw1 = hw1, .raw_hw2 = hw2 } };
    }
    return null;
}

fn isGeneralReg(r: u4) bool {
    return r != 13 and r != 15;
}

fn shiftedOpOf(op_bits: u4) ?struct { op: ir.AluOp, arith: bool } {
    return switch (op_bits) {
        0x0 => .{ .op = .and_, .arith = false },
        0x1 => .{ .op = .bic, .arith = false },
        0x2 => .{ .op = .orr, .arith = false },
        0x3 => .{ .op = .orn, .arith = false },
        0x4 => .{ .op = .eor, .arith = false },
        0x8 => .{ .op = .add, .arith = true },
        0xD => .{ .op = .sub, .arith = true },
        0xE => .{ .op = .rsb, .arith = true },
        else => null,
    };
}

fn lowerShiftedReg(hw1: u16, hw2: u16) ir.Kind {
    const info = shiftedOpOf(@intCast((hw1 >> 5) & 0xF)) orelse return .{ .fallback = {} };
    const set_flags = ((hw1 >> 4) & 1) == 1;
    const rn: u4 = @intCast(hw1 & 0xF);
    const rd: u4 = @intCast((hw2 >> 8) & 0xF);
    const rm: u4 = @intCast(hw2 & 0xF);
    const shift_imm: u5 = @intCast(((hw2 >> 10) & 0x1C) | ((hw2 >> 6) & 0x3));
    const shift_type: u2 = @intCast((hw2 >> 4) & 0x3);
    if (shift_imm == 0 and shift_type != 0) return .{ .fallback = {} };
    if (!isGeneralReg(rd) or !isGeneralReg(rn) or !isGeneralReg(rm)) return .{ .fallback = {} };
    if (!info.arith and set_flags and shift_imm != 0) return .{ .fallback = {} };
    const flags: ir.FlagMode = if (!set_flags) .none else if (info.arith) .nzcv else .nz;
    return .{ .alu_reg = .{
        .op = info.op,
        .rd = rd,
        .rn = rn,
        .rm = rm,
        .shift_op = @fromBackingInt(@intCast(shift_type)),
        .shift_imm = shift_imm,
        .flags = flags,
    } };
}

fn lowerLdStNegImm8(hw1: u16, hw2: u16) ir.Kind {
    const rn: u4 = @intCast(hw1 & 0xF);
    const rt: u4 = @intCast((hw2 >> 12) & 0xF);
    if (rn == 15 or rt == 15 or rt == 13) return .{ .fallback = {} };
    const signed = ((hw1 >> 8) & 1) == 1;
    const size = (hw1 >> 5) & 3;
    const is_load = ((hw1 >> 4) & 1) == 1;
    if (size > 2) return .{ .fallback = {} };
    if (signed and (!is_load or size == 2)) return .{ .fallback = {} };
    const width: ir.MemWidth = switch (size) {
        0 => if (signed) .s8 else .u8,
        1 => if (signed) .s16 else .u16,
        else => .u32,
    };
    const off: i32 = -@as(i32, hw2 & 0xFF);
    return if (is_load)
        .{ .load_imm = .{ .rt = rt, .rn = rn, .offset = off, .width = width } }
    else
        .{ .store_imm = .{ .rt = rt, .rn = rn, .offset = off, .width = width } };
}

fn lowerMul32(hw1: u16, hw2: u16) ir.Kind {
    const rn: u4 = @intCast(hw1 & 0xF);
    const rd: u4 = @intCast((hw2 >> 8) & 0xF);
    const rm: u4 = @intCast(hw2 & 0xF);
    if (rd == 13 or rd == 15 or rn == 13 or rn == 15 or rm == 13 or rm == 15) {
        return .{ .fallback = {} };
    }
    return .{ .alu_reg = .{ .op = .mul, .rd = rd, .rn = rn, .rm = rm, .flags = .none } };
}

test "lower_t32 decodes BL, MOVW, VLDRW, VADD.I32" {
    // BL +0x100 from 0x1000 -> target 0x1104
    const bl = lower(0x1000, 0xF000, 0xF880, true);
    try std.testing.expect(bl.kind == .branch);
    try std.testing.expect(bl.kind.branch.link);
    try std.testing.expectEqual(@as(u32, 0x1104), bl.kind.branch.target);

    // vldrw.32 q0, [r0], #16
    const vld = lower(0x2000, 0xECB0, 0x1F04, true);
    try std.testing.expectEqual(ir.MveKind.vldrw_contig, vld.kind.mve_op.kind);
    try std.testing.expectEqual(@as(u3, 0), vld.kind.mve_op.qd);
    try std.testing.expectEqual(@as(u4, 0), vld.kind.mve_op.rn);
    try std.testing.expectEqual(@as(i32, 16), vld.kind.mve_op.imm);

    // vadd.i32 q2, q0, q1
    const vadd = lower(0x2004, 0xEF20, 0x4842, true);
    try std.testing.expectEqual(ir.MveKind.vadd_i32, vadd.kind.mve_op.kind);
    try std.testing.expectEqual(@as(u3, 2), vadd.kind.mve_op.qd);
    try std.testing.expectEqual(@as(u3, 0), vadd.kind.mve_op.qn);
    try std.testing.expectEqual(@as(u3, 1), vadd.kind.mve_op.qm);
}

test "lower_t32 lowers shifted-reg ALU, neg-imm8 load/store, MUL.W, and scalar FP" {
    // ADD.W r4, r5, r6, LSL #2 (0xeb05 0x0486)
    const add_sh = lower(0x1000, 0xEB05, 0x0486, true);
    try std.testing.expectEqual(ir.AluOp.add, add_sh.kind.alu_reg.op);
    try std.testing.expectEqual(@as(u4, 4), add_sh.kind.alu_reg.rd);
    try std.testing.expectEqual(@as(u4, 5), add_sh.kind.alu_reg.rn);
    try std.testing.expectEqual(@as(u4, 6), add_sh.kind.alu_reg.rm);
    try std.testing.expectEqual(ir.ShiftOp.lsl, add_sh.kind.alu_reg.shift_op);
    try std.testing.expectEqual(@as(u5, 2), add_sh.kind.alu_reg.shift_imm);

    // Reject RRX (shift_type=3, shift_imm=0)
    const rrx = lower(0x1004, 0xEB05, 0x0436, true);
    try std.testing.expect(rrx.kind == .fallback);

    // STRB r10, [r1, #-1] (0xf801 0xac01)
    const neg_st = lower(0x1008, 0xF801, 0xAC01, true);
    try std.testing.expectEqual(@as(i32, -1), neg_st.kind.store_imm.offset);
    try std.testing.expectEqual(ir.MemWidth.u8, neg_st.kind.store_imm.width);

    // MUL r9, r0, r10 (0xfb00 0xf90a)
    const mul = lower(0x100C, 0xFB00, 0xF90A, true);
    try std.testing.expectEqual(ir.AluOp.mul, mul.kind.alu_reg.op);
    try std.testing.expectEqual(@as(u4, 9), mul.kind.alu_reg.rd);

    // VMUL.F32 s2, s2, s0 (0xee21 0x1a00) -> fp_pure; VSTR s12, [r12, #8] (0xed8c 0x6a02) -> fp_core
    const vmul = lower(0x1010, 0xEE21, 0x1A00, true);
    try std.testing.expectEqual(ir.MveKind.fp_pure, vmul.kind.mve_op.kind);
    const vstr = lower(0x1014, 0xED8C, 0x6A02, true);
    try std.testing.expectEqual(ir.MveKind.fp_core, vstr.kind.mve_op.kind);
}
