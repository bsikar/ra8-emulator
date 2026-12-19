//! Thumb-16 (16-bit) instruction lowering into JIT micro-op IR (RA8EMU-1427).
//!
//! Lowers hot Armv8.1-M 16-bit integer, shift, load/store, push/pop, extend,
//! and branch encodings outside IT blocks. Unhandled or system encodings lower
//! to `.fallback` for exact interpreter execution.
const std = @import("std");

const ir = @import("ir.zig");

/// Lower one 16-bit Thumb instruction at `pc` (outside an IT block).
pub fn lower(pc: u32, hw: u16) ir.Op {
    const kind = decodeKind(pc, hw);
    return .{ .pc = pc, .size = 2, .kind = kind };
}

fn decodeKind(pc: u32, hw: u16) ir.Kind {
    return switch (hw >> 12) {
        0x0, 0x1 => shiftAddSub(hw),
        0x2, 0x3 => movCmpAddSubImm(hw),
        0x4 => dataOrLiteral(pc, hw),
        0x5 => loadStoreReg(hw),
        0x6, 0x7, 0x8 => loadStoreImm(hw),
        0x9 => loadStoreSp(hw),
        0xA => adrOrAddSp(pc, hw),
        0xB => misc16(pc, hw),
        0xD => condBranch(pc, hw),
        0xE => uncondBranch(pc, hw),
        else => .{ .fallback = {} },
    };
}

fn shiftAddSub(hw: u16) ir.Kind {
    const rd: u4 = @intCast(hw & 7);
    const rm: u4 = @intCast((hw >> 3) & 7);
    const top5 = hw >> 11;
    if (top5 <= 2) {
        const imm5: u6 = @intCast((hw >> 6) & 0x1F);
        return switch (top5) {
            0 => if (imm5 == 0)
                .{ .mov_reg = .{ .rd = rd, .rm = rm, .flags = .nz } }
            else
                .{ .shift_imm = .{ .op = .lsl, .rd = rd, .rm = rm, .amount = imm5, .flags = .nzc } },
            1 => .{ .shift_imm = .{
                .op = .lsr,
                .rd = rd,
                .rm = rm,
                .amount = if (imm5 == 0) 32 else imm5,
                .flags = .nzc,
            } },
            else => .{ .shift_imm = .{
                .op = .asr,
                .rd = rd,
                .rm = rm,
                .amount = if (imm5 == 0) 32 else imm5,
                .flags = .nzc,
            } },
        };
    }
    const op: ir.AluOp = if ((hw >> 9) & 1 == 0) .add else .sub;
    const imm_or_reg: u4 = @intCast((hw >> 6) & 7);
    if ((hw >> 10) & 1 == 0) {
        return .{ .alu_reg = .{ .op = op, .rd = rd, .rn = rm, .rm = imm_or_reg, .flags = .nzcv } };
    }
    return .{ .alu_imm = .{ .op = op, .rd = rd, .rn = rm, .imm = imm_or_reg, .flags = .nzcv } };
}

fn movCmpAddSubImm(hw: u16) ir.Kind {
    const rd: u4 = @intCast((hw >> 8) & 7);
    const imm: u32 = hw & 0xFF;
    return switch ((hw >> 11) & 3) {
        0 => .{ .mov_imm = .{ .rd = rd, .imm = imm, .flags = .nz } },
        1 => .{ .cmp_imm = .{ .rn = rd, .imm = imm } },
        2 => .{ .alu_imm = .{ .op = .add, .rd = rd, .rn = rd, .imm = imm, .flags = .nzcv } },
        else => .{ .alu_imm = .{ .op = .sub, .rd = rd, .rn = rd, .imm = imm, .flags = .nzcv } },
    };
}

fn dataOrLiteral(pc: u32, hw: u16) ir.Kind {
    if ((hw & 0xFC00) == 0x4000) return aluReg16(hw);
    if ((hw & 0xFC00) == 0x4400) return specialDataOrBx(pc, hw);
    if ((hw & 0xF800) == 0x4800) {
        const rt: u4 = @intCast((hw >> 8) & 7);
        const imm: u32 = @as(u32, hw & 0xFF) << 2;
        const base = (pc +% 4) & ~@as(u32, 3);
        return .{ .load_imm = .{ .rt = rt, .rn = 15, .offset = 0, .width = .u32, .abs_addr = base +% imm } };
    }
    return .{ .fallback = {} };
}

fn aluReg16(hw: u16) ir.Kind {
    const rd: u4 = @intCast(hw & 7);
    const rm: u4 = @intCast((hw >> 3) & 7);
    return switch ((hw >> 6) & 0xF) {
        0x0 => .{ .alu_reg = .{ .op = .and_, .rd = rd, .rn = rd, .rm = rm, .flags = .nz } },
        0x1 => .{ .alu_reg = .{ .op = .eor, .rd = rd, .rn = rd, .rm = rm, .flags = .nz } },
        0x2 => .{ .shift_reg = .{ .op = .lsl, .rd = rd, .rn = rd, .rm = rm, .flags = .nzc } },
        0x3 => .{ .shift_reg = .{ .op = .lsr, .rd = rd, .rn = rd, .rm = rm, .flags = .nzc } },
        0x4 => .{ .shift_reg = .{ .op = .asr, .rd = rd, .rn = rd, .rm = rm, .flags = .nzc } },
        0x5 => .{ .alu_reg = .{ .op = .adc, .rd = rd, .rn = rd, .rm = rm, .flags = .nzcv } },
        0x6 => .{ .alu_reg = .{ .op = .sbc, .rd = rd, .rn = rd, .rm = rm, .flags = .nzcv } },
        0x7 => .{ .shift_reg = .{ .op = .ror, .rd = rd, .rn = rd, .rm = rm, .flags = .nzc } },
        0x8 => .{ .tst_reg = .{ .rn = rd, .rm = rm } },
        0x9 => .{ .alu_imm = .{ .op = .rsb, .rd = rd, .rn = rm, .imm = 0, .flags = .nzcv } },
        0xA => .{ .cmp_reg = .{ .rn = rd, .rm = rm } },
        0xB => .{ .cmp_reg = .{ .rn = rd, .rm = rm, .negate = true } },
        0xC => .{ .alu_reg = .{ .op = .orr, .rd = rd, .rn = rd, .rm = rm, .flags = .nz } },
        0xD => .{ .alu_reg = .{ .op = .mul, .rd = rd, .rn = rm, .rm = rd, .flags = .nz } },
        0xE => .{ .alu_reg = .{ .op = .bic, .rd = rd, .rn = rd, .rm = rm, .flags = .nz } },
        else => .{ .alu_reg = .{ .op = .mvn, .rd = rd, .rn = rd, .rm = rm, .flags = .nz } },
    };
}

fn specialDataOrBx(pc: u32, hw: u16) ir.Kind {
    const op = (hw >> 8) & 3;
    const d_bit: u4 = @intCast((hw >> 7) & 1);
    const rd: u4 = (d_bit << 3) | @as(u4, @intCast(hw & 7));
    const rm: u4 = @intCast((hw >> 3) & 0xF);
    return switch (op) {
        3 => specialBx(hw, d_bit == 1, rm),
        1 => if (rd == 15 or rm == 15) .{ .fallback = {} } else .{ .cmp_reg = .{ .rn = rd, .rm = rm } },
        else => specialAddMov(pc, op == 0, rd, rm),
    };
}

fn specialBx(hw: u16, link: bool, rm: u4) ir.Kind {
    if ((hw & 7) != 0 or rm == 15) return .{ .fallback = {} };
    return .{ .bx = .{ .rm = rm, .link = link } };
}

fn specialAddMov(pc: u32, is_add: bool, rd: u4, rm: u4) ir.Kind {
    if (rd == 15) return .{ .fallback = {} };
    if (is_add) {
        if (rm == 15) return .{ .alu_imm = .{ .op = .add, .rd = rd, .rn = rd, .imm = pc +% 4 } };
        return .{ .alu_reg = .{ .op = .add, .rd = rd, .rn = rd, .rm = rm, .flags = .none } };
    }
    if (rm == 15) return .{ .mov_imm = .{ .rd = rd, .imm = pc +% 4 } };
    return .{ .mov_reg = .{ .rd = rd, .rm = rm, .flags = .none } };
}

fn loadStoreReg(hw: u16) ir.Kind {
    const rt: u4 = @intCast(hw & 7);
    const rn: u4 = @intCast((hw >> 3) & 7);
    const rm: u4 = @intCast((hw >> 6) & 7);
    return switch ((hw >> 9) & 7) {
        0 => .{ .store_reg = .{ .rt = rt, .rn = rn, .rm = rm, .width = .u32 } },
        1 => .{ .store_reg = .{ .rt = rt, .rn = rn, .rm = rm, .width = .u16 } },
        2 => .{ .store_reg = .{ .rt = rt, .rn = rn, .rm = rm, .width = .u8 } },
        3 => .{ .load_reg = .{ .rt = rt, .rn = rn, .rm = rm, .width = .s8 } },
        4 => .{ .load_reg = .{ .rt = rt, .rn = rn, .rm = rm, .width = .u32 } },
        5 => .{ .load_reg = .{ .rt = rt, .rn = rn, .rm = rm, .width = .u16 } },
        6 => .{ .load_reg = .{ .rt = rt, .rn = rn, .rm = rm, .width = .u8 } },
        else => .{ .load_reg = .{ .rt = rt, .rn = rn, .rm = rm, .width = .s16 } },
    };
}

fn loadStoreImm(hw: u16) ir.Kind {
    const rt: u4 = @intCast(hw & 7);
    const rn: u4 = @intCast((hw >> 3) & 7);
    const imm5: i32 = @intCast((hw >> 6) & 0x1F);
    return switch (hw >> 11) {
        0x0C => .{ .store_imm = .{ .rt = rt, .rn = rn, .offset = imm5 * 4, .width = .u32 } },
        0x0D => .{ .load_imm = .{ .rt = rt, .rn = rn, .offset = imm5 * 4, .width = .u32 } },
        0x0E => .{ .store_imm = .{ .rt = rt, .rn = rn, .offset = imm5, .width = .u8 } },
        0x0F => .{ .load_imm = .{ .rt = rt, .rn = rn, .offset = imm5, .width = .u8 } },
        0x10 => .{ .store_imm = .{ .rt = rt, .rn = rn, .offset = imm5 * 2, .width = .u16 } },
        else => .{ .load_imm = .{ .rt = rt, .rn = rn, .offset = imm5 * 2, .width = .u16 } },
    };
}

fn loadStoreSp(hw: u16) ir.Kind {
    const rt: u4 = @intCast((hw >> 8) & 7);
    const imm: i32 = @as(i32, hw & 0xFF) * 4;
    return if ((hw >> 11) & 1 == 0)
        .{ .store_imm = .{ .rt = rt, .rn = 13, .offset = imm, .width = .u32 } }
    else
        .{ .load_imm = .{ .rt = rt, .rn = 13, .offset = imm, .width = .u32 } };
}

fn adrOrAddSp(pc: u32, hw: u16) ir.Kind {
    const rd: u4 = @intCast((hw >> 8) & 7);
    const imm: u32 = @as(u32, hw & 0xFF) << 2;
    if ((hw >> 11) & 1 == 0) {
        const base = (pc +% 4) & ~@as(u32, 3);
        return .{ .mov_imm = .{ .rd = rd, .imm = base +% imm } };
    }
    return .{ .alu_imm = .{ .op = .add, .rd = rd, .rn = 13, .imm = imm } };
}

fn misc16(pc: u32, hw: u16) ir.Kind {
    if (hw == 0xBF00) return .{ .nop = {} };
    if ((hw & 0xFF00) == 0xBE00) return .{ .breakpoint = {} };
    if ((hw & 0xFF00) == 0xB000) return miscSpAdjust(hw);
    if ((hw & 0xF500) == 0xB100) return miscCbz(pc, hw);
    if ((hw & 0xFF00) == 0xB200 or (hw & 0xFF80) == 0xBA00) return miscExtendRev(hw);
    if ((hw & 0xFE00) == 0xB400 or (hw & 0xFE00) == 0xBC00) return miscPushPop(hw);
    return .{ .fallback = {} };
}

fn miscSpAdjust(hw: u16) ir.Kind {
    const imm: u32 = @as(u32, hw & 0x7F) << 2;
    const op: ir.AluOp = if ((hw & 0x80) == 0) .add else .sub;
    return .{ .alu_imm = .{ .op = op, .rd = 13, .rn = 13, .imm = imm } };
}

fn miscCbz(pc: u32, hw: u16) ir.Kind {
    const rn: u4 = @intCast(hw & 7);
    const i_bit: u32 = (hw >> 9) & 1;
    const imm5: u32 = (hw >> 3) & 0x1F;
    const off = (i_bit << 6) | (imm5 << 1);
    return .{ .cbz = .{
        .rn = rn,
        .non_zero = ((hw >> 11) & 1) == 1,
        .target = pc +% 4 +% off,
        .fallthrough = pc +% 2,
    } };
}

fn miscExtendRev(hw: u16) ir.Kind {
    const rd: u4 = @intCast(hw & 7);
    const rm: u4 = @intCast((hw >> 3) & 7);
    if ((hw & 0xFF00) == 0xB200) {
        const ext: ir.ExtendOp = switch ((hw >> 6) & 3) {
            0 => .sxth,
            1 => .sxtb,
            2 => .uxth,
            else => .uxtb,
        };
        return .{ .extend = .{ .op = ext, .rd = rd, .rm = rm } };
    }
    const ext: ir.ExtendOp = if ((hw & 0x40) == 0) .rev else .rev16;
    return .{ .extend = .{ .op = ext, .rd = rd, .rm = rm } };
}

fn miscPushPop(hw: u16) ir.Kind {
    const is_pop = (hw & 0xFE00) == 0xBC00;
    const extra: u16 = if ((hw & 0x100) != 0) (if (is_pop) @as(u16, 1 << 15) else @as(u16, 1 << 14)) else 0;
    const mask: u16 = (hw & 0xFF) | extra;
    if (mask == 0) return .{ .fallback = {} };
    return if (is_pop) .{ .pop = .{ .reg_mask = mask } } else .{ .push = .{ .reg_mask = mask } };
}

fn condBranch(pc: u32, hw: u16) ir.Kind {
    const cond_bits: u4 = @intCast((hw >> 8) & 0xF);
    if (cond_bits >= 0xE) return .{ .fallback = {} }; // UDF / SVC
    const imm8: i8 = @bitCast(@as(u8, @truncate(hw)));
    const delta: i32 = @as(i32, imm8) << 1;
    return .{ .branch_cond = .{
        .cond = @fromBackingInt(@intCast(cond_bits)),
        .target = pc +% 4 +% @as(u32, @bitCast(delta)),
        .fallthrough = pc +% 2,
    } };
}

fn uncondBranch(pc: u32, hw: u16) ir.Kind {
    if ((hw & 0xF800) != 0xE000) return .{ .fallback = {} };
    const imm11: i11 = @bitCast(@as(u11, @truncate(hw)));
    const delta: i32 = @as(i32, imm11) << 1;
    return .{ .branch = .{ .target = pc +% 4 +% @as(u32, @bitCast(delta)) } };
}

// --- tests ---

test "lower_t16 decodes ALU, branches, push/pop, and bkpt" {
    const adds = lower(0x100, 0x1840); // adds r0, r0, r1
    try std.testing.expectEqual(ir.AluOp.add, adds.kind.alu_reg.op);
    try std.testing.expectEqual(ir.FlagMode.nzcv, adds.kind.alu_reg.flags);

    const bne = lower(0x110, 0xD1F6); // bne 0x100
    try std.testing.expectEqual(ir.Cond.ne, bne.kind.branch_cond.cond);
    try std.testing.expectEqual(@as(u32, 0x100), bne.kind.branch_cond.target);

    const bkpt = lower(0x112, 0xBE00);
    try std.testing.expectEqual(std.meta.Tag(ir.Kind).breakpoint, std.meta.activeTag(bkpt.kind));

    const svc = lower(0x114, 0xDF01);
    try std.testing.expectEqual(std.meta.Tag(ir.Kind).fallback, std.meta.activeTag(svc.kind));
}
