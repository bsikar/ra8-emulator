//! Micro-op IR for hot Armv8.1-M basic blocks (RA8EMU-1427).
//!
//! Represents decoded Thumb-16, Thumb-32, and Helium MVE instructions in a
//! compact register-level form suitable for lowering to both x86_64 and
//! AArch64 machine code while preserving exact guest PCs for side-exits.
const std = @import("std");

pub const max_ops: usize = 64;

pub const FlagMode = enum(u2) {
    none,
    nz,
    nzc,
    nzcv,
};

pub const AluOp = enum(u4) {
    add,
    sub,
    adc,
    sbc,
    rsb,
    and_,
    orr,
    eor,
    bic,
    orn,
    mvn,
    mul,
};

pub const ShiftOp = enum(u2) {
    lsl,
    lsr,
    asr,
    ror,
};

pub const ExtendOp = enum(u3) {
    sxtb,
    sxth,
    uxtb,
    uxth,
    rev,
    rev16,
    clz,
};

pub const MemWidth = enum(u3) {
    u8,
    s8,
    u16,
    s16,
    u32,

    pub fn byteSize(self: MemWidth) u8 {
        return switch (self) {
            .u8, .s8 => 1,
            .u16, .s16 => 2,
            .u32 => 4,
        };
    }

    pub fn signed(self: MemWidth) bool {
        return switch (self) {
            .s8, .s16 => true,
            .u8, .u16, .u32 => false,
        };
    }
};

/// Architectural ARM condition codes (matching Thumb B<cc> bits [3:0]).
pub const Cond = enum(u4) {
    eq = 0x0,
    ne = 0x1,
    cs = 0x2,
    cc = 0x3,
    mi = 0x4,
    pl = 0x5,
    vs = 0x6,
    vc = 0x7,
    hi = 0x8,
    ls = 0x9,
    ge = 0xA,
    lt = 0xB,
    gt = 0xC,
    le = 0xD,
    al = 0xE,
    nv = 0xF,
};

pub const MveKind = enum(u3) {
    vldrw_contig,
    vstrw_contig,
    vadd_i32,
    vmladav,
    vqrshl,
    vldr_gather,
};

pub const MovImm = struct {
    rd: u4,
    imm: u32,
    flags: FlagMode = .none,
    carry_out: ?bool = null,
};

pub const MovReg = struct {
    rd: u4,
    rm: u4,
    flags: FlagMode = .none,
};

pub const Movt = struct {
    rd: u4,
    imm16: u16,
};

pub const AluImm = struct {
    op: AluOp,
    rd: u4,
    rn: u4,
    imm: u32,
    flags: FlagMode = .none,
    carry_out: ?bool = null,
};

pub const AluReg = struct {
    op: AluOp,
    rd: u4,
    rn: u4,
    rm: u4,
    shift_op: ShiftOp = .lsl,
    shift_imm: u5 = 0,
    flags: FlagMode = .none,
};

pub const ShiftImm = struct {
    op: ShiftOp,
    rd: u4,
    rm: u4,
    amount: u6,
    flags: FlagMode = .none,
};

pub const ShiftReg = struct {
    op: ShiftOp,
    rd: u4,
    rn: u4,
    rm: u4,
    flags: FlagMode = .none,
};

pub const CmpImm = struct {
    rn: u4,
    imm: u32,
    negate: bool = false,
};

pub const CmpReg = struct {
    rn: u4,
    rm: u4,
    negate: bool = false,
};

pub const TstReg = struct {
    rn: u4,
    rm: u4,
};

pub const TstImm = struct {
    rn: u4,
    imm: u32,
    carry_out: ?bool = null,
};

pub const Extend = struct {
    op: ExtendOp,
    rd: u4,
    rm: u4,
};

pub const MemImm = struct {
    rt: u4,
    rn: u4,
    offset: i32,
    width: MemWidth,
    writeback: bool = false,
    pre_index: bool = true,
    /// When non-null, overrides Rn + offset with a resolved literal address.
    abs_addr: ?u32 = null,
};

pub const MemReg = struct {
    rt: u4,
    rn: u4,
    rm: u4,
    shift: u2 = 0,
    width: MemWidth,
};

pub const PushPop = struct {
    reg_mask: u16,
};

pub const Branch = struct {
    target: u32,
    link: bool = false,
};

pub const BranchCond = struct {
    cond: Cond,
    target: u32,
    fallthrough: u32,
};

pub const Cbz = struct {
    rn: u4,
    non_zero: bool,
    target: u32,
    fallthrough: u32,
};

pub const Bx = struct {
    rm: u4,
    link: bool = false,
};

pub const MveOp = struct {
    kind: MveKind,
    raw_hw1: u16,
    raw_hw2: u16,
    qd: u3 = 0,
    qn: u3 = 0,
    qm: u3 = 0,
    rn: u4 = 0,
    imm: i32 = 0,
    aux: u8 = 0,
};

pub const Kind = union(enum) {
    nop: void,
    mov_imm: MovImm,
    mov_reg: MovReg,
    movt: Movt,
    alu_imm: AluImm,
    alu_reg: AluReg,
    shift_imm: ShiftImm,
    shift_reg: ShiftReg,
    cmp_imm: CmpImm,
    cmp_reg: CmpReg,
    tst_reg: TstReg,
    tst_imm: TstImm,
    extend: Extend,
    load_imm: MemImm,
    load_reg: MemReg,
    store_imm: MemImm,
    store_reg: MemReg,
    push: PushPop,
    pop: PushPop,
    branch: Branch,
    branch_cond: BranchCond,
    cbz: Cbz,
    bx: Bx,
    mve_op: MveOp,
    breakpoint: void,
    fallback: void,
};

pub const Op = struct {
    pc: u32,
    size: u8,
    kind: Kind,

    pub fn nextPc(self: Op) u32 {
        return self.pc +% self.size;
    }

    pub fn isTerminator(self: Op) bool {
        return switch (self.kind) {
            .branch, .branch_cond, .cbz, .bx, .breakpoint, .fallback => true,
            .pop => |p| (p.reg_mask & (1 << 15)) != 0,
            else => false,
        };
    }

    /// True if this op retires cleanly without exiting to the interpreter first.
    pub fn isSideExitOnly(self: Op) bool {
        return switch (self.kind) {
            .breakpoint, .fallback => true,
            else => false,
        };
    }
};

pub const BlockIr = struct {
    start_pc: u32 = 0,
    end_pc: u32 = 0,
    len: usize = 0,
    has_mve: bool = false,
    has_mem: bool = false,
    writes_sp: bool = false,
    ends_with_fallback: bool = false,
    ops: [max_ops]Op = undefined,

    pub fn items(self: *const BlockIr) []const Op {
        return self.ops[0..self.len];
    }

    pub fn push(self: *BlockIr, op: Op) bool {
        if (self.len >= max_ops) return false;
        self.ops[self.len] = op;
        self.len += 1;
        self.end_pc = op.nextPc();
        switch (op.kind) {
            .mve_op => self.has_mve = true,
            .load_imm, .load_reg, .store_imm, .store_reg, .push, .pop => self.has_mem = true,
            .fallback, .breakpoint => self.ends_with_fallback = true,
            else => {},
        }
        if (writesSp(op.kind)) self.writes_sp = true;
        return true;
    }

    /// Number of instructions that retire before an unconditional side-exit.
    pub fn executableCount(self: *const BlockIr) usize {
        if (self.len == 0) return 0;
        const last = self.ops[self.len - 1];
        return if (last.isSideExitOnly()) self.len - 1 else self.len;
    }
};

fn writesSp(kind: Kind) bool {
    return switch (kind) {
        .mov_imm => |o| o.rd == 13,
        .mov_reg => |o| o.rd == 13,
        .movt => |o| o.rd == 13,
        .alu_imm => |o| o.rd == 13,
        .alu_reg => |o| o.rd == 13,
        .shift_imm => |o| o.rd == 13,
        .shift_reg => |o| o.rd == 13,
        .extend => |o| o.rd == 13,
        .load_imm => |o| o.rt == 13 or (o.writeback and o.rn == 13),
        .load_reg => |o| o.rt == 13,
        .store_imm => |o| o.writeback and o.rn == 13,
        .push, .pop => true,
        .mve_op => |o| o.rn == 13 and (o.kind == .vldrw_contig or o.kind == .vstrw_contig),
        else => false,
    };
}

// --- tests ---

test "BlockIr tracks op metadata and executableCount" {
    var blk: BlockIr = .{ .start_pc = 0x0200_0100, .end_pc = 0x0200_0100 };
    try std.testing.expect(blk.push(.{
        .pc = 0x0200_0100,
        .size = 2,
        .kind = .{ .mov_imm = .{ .rd = 0, .imm = 7, .flags = .nz } },
    }));
    try std.testing.expect(blk.push(.{
        .pc = 0x0200_0102,
        .size = 2,
        .kind = .{ .fallback = {} },
    }));
    try std.testing.expectEqual(@as(usize, 2), blk.len);
    try std.testing.expectEqual(@as(usize, 1), blk.executableCount());
    try std.testing.expect(blk.ends_with_fallback);
    try std.testing.expect(!blk.writes_sp);
}
