//! Helium MVE vectorized SIMD helper kernels for the JIT (RA8EMU-1431).
//!
//! Provides `@Vector`-accelerated unpredicated implementations of `VADD.I32`,
//! `VMLADAV{A}{X}` / `VMLSDAV{A}{X}`, `VQRSHL`/`VQSHL`/`VRSHL`/`VSHL`,
//! gather-pack (`VLDRB`/`VLDRH`/`VLDRW [Rn, Qm]`), and contiguous `VLDRW`/
//! `VSTRW` fallbacks. Predicated, faulting, or lazy-FP cases bail out cleanly
//! to the interpreter for exact beat-wise Armv8.1-M semantics.
const std = @import("std");

const Cpu = @import("../cpu.zig").Cpu;
const fp_ops = @import("../ops/fp/fp.zig");
const Instr = @import("../instr.zig").Instr;
const ir = @import("ir.zig");
const mve = @import("../mve/all.zig");
const mve_gather = @import("../ops/mve/gather/gather.zig");
const mve_int = @import("../ops/mve/int/int.zig");
const mve_reduce = @import("../ops/mve/reduce.zig");
const mve_shift = @import("../ops/mve/int/shift.zig");
const mve_vldr = @import("../ops/mve/vldr/vldr.zig");
const op_mod = @import("../op.zig");
const trampoline = @import("trampoline.zig");

const Size = mve.qreg.Size;
const RuntimeContext = trampoline.RuntimeContext;

/// Execute a lowered MVE micro-op on `cpu`/`ctx`.
/// Returns 1 on success, 0 on fallback/fault (having set `ctx.exit_reason`).
pub fn exec(ctx: *RuntimeContext, cpu: *Cpu, hw1: u16, hw2: u16, kind: ir.MveKind) u32 {
    if (!trampoline.mveFastEligible(cpu)) {
        ctx.exit_reason = @backingInt(trampoline.ExitReason.fallback);
        return 0;
    }
    const instr: Instr = .{ .address = ctx.exit_pc, .hw1 = hw1, .hw2 = hw2, .size = 4 };
    const ok = switch (kind) {
        .vadd_i32 => execVaddI32(cpu, instr),
        .vmladav => execVmladav(ctx, cpu, instr),
        .vqrshl => execVqrshl(ctx, cpu, instr),
        .vldr_gather => execGatherPack(ctx, cpu, instr),
        .vldrw_contig => execContig(ctx, cpu, instr, false),
        .vstrw_contig => execContig(ctx, cpu, instr, true),
        .fp_pure => execFpPure(cpu, instr),
        .fp_core => execFpCore(ctx, cpu, instr),
    };
    if (!ok) {
        ctx.exit_reason = @backingInt(trampoline.ExitReason.fallback);
        return 0;
    }
    return 1;
}

fn readQWords(cpu: *const Cpu, q: u3) @Vector(4, u32) {
    const base: usize = @as(usize, q) * 4;
    return .{
        cpu.fp.bank.s[base + 0],
        cpu.fp.bank.s[base + 1],
        cpu.fp.bank.s[base + 2],
        cpu.fp.bank.s[base + 3],
    };
}

fn writeQWords(cpu: *Cpu, q: u3, vec: @Vector(4, u32)) void {
    const base: usize = @as(usize, q) * 4;
    const arr: [4]u32 = vec;
    cpu.fp.bank.s[base + 0] = arr[0];
    cpu.fp.bank.s[base + 1] = arr[1];
    cpu.fp.bank.s[base + 2] = arr[2];
    cpu.fp.bank.s[base + 3] = arr[3];
}

/// Vectorized 4x32-bit `VADD.I32 Qd, Qn, Qm`.
fn execVaddI32(cpu: *Cpu, instr: Instr) bool {
    const r = mve_int.regs(instr);
    const a = readQWords(cpu, r[1]);
    const b = readQWords(cpu, r[2]);
    writeQWords(cpu, r[0], a +% b);
    return true;
}

/// Vectorized SIMD dot-product kernel for `VMLADAV{A}{X}` and `VMLSDAV{A}{X}`.
fn execVmladav(ctx: *RuntimeContext, cpu: *Cpu, instr: Instr) bool {
    const f = mve_reduce.fieldsOf(instr) orelse return false;
    if (f.kind != .mladav) return false;
    const va: [4]u32 = readQWords(cpu, f.qn);
    const vb: [4]u32 = readQWords(cpu, f.qm);
    const acc: u32 = if (f.accumulate) ctx.regs[f.rda] else 0;
    const sum = mladavSimd(va, vb, f.size, f.unsigned, f.dual.exchange, f.dual.subtract);
    ctx.regs[f.rda] = acc +% sum;
    return true;
}

fn mladavSimd(
    va: [4]u32,
    vb: [4]u32,
    size: Size,
    unsigned: bool,
    exchange: bool,
    subtract: bool,
) u32 {
    return switch (size) {
        .byte => mladavBytes(va, vb, unsigned, exchange, subtract),
        .half => mladavHalves(va, vb, unsigned, exchange, subtract),
        .word => mladavWords(va, vb, unsigned, exchange, subtract),
    };
}

fn mladavBytes(va: [4]u32, vb: [4]u32, unsigned: bool, exchange: bool, subtract: bool) u32 {
    const a_bytes: [16]u8 = @bitCast(va);
    const b_bytes: [16]u8 = @bitCast(vb);
    var a_vec: @Vector(16, i32) = undefined;
    var b_vec: @Vector(16, i32) = undefined;
    inline for (0..16) |i| {
        const bi = if (exchange) i ^ 1 else i;
        a_vec[i] = if (unsigned) a_bytes[i] else @as(i8, @bitCast(a_bytes[i]));
        b_vec[i] = if (unsigned) b_bytes[bi] else @as(i8, @bitCast(b_bytes[bi]));
    }
    const signs: @Vector(16, i32) = if (subtract)
        .{ 1, -1, 1, -1, 1, -1, 1, -1, 1, -1, 1, -1, 1, -1, 1, -1 }
    else
        @splat(1);
    const total: i32 = @reduce(.Add, a_vec * b_vec * signs);
    return @bitCast(total);
}

fn mladavHalves(va: [4]u32, vb: [4]u32, unsigned: bool, exchange: bool, subtract: bool) u32 {
    const a_h: [8]u16 = @bitCast(va);
    const b_h: [8]u16 = @bitCast(vb);
    var a_vec: @Vector(8, i64) = undefined;
    var b_vec: @Vector(8, i64) = undefined;
    inline for (0..8) |i| {
        const bi = if (exchange) i ^ 1 else i;
        a_vec[i] = if (unsigned) a_h[i] else @as(i16, @bitCast(a_h[i]));
        b_vec[i] = if (unsigned) b_h[bi] else @as(i16, @bitCast(b_h[bi]));
    }
    const signs: @Vector(8, i64) = if (subtract)
        .{ 1, -1, 1, -1, 1, -1, 1, -1 }
    else
        @splat(1);
    const total: i64 = @reduce(.Add, a_vec * b_vec * signs);
    return @truncate(@as(u64, @bitCast(total)));
}

fn mladavWords(va: [4]u32, vb: [4]u32, unsigned: bool, exchange: bool, subtract: bool) u32 {
    // Low 32 bits of signed and unsigned products are identical, so wrapping
    // u32 arithmetic matches the 32-bit VMLADAV/VMLSDAV result without overflow.
    _ = unsigned;
    var a_vec: @Vector(4, u32) = undefined;
    var b_vec: @Vector(4, u32) = undefined;
    inline for (0..4) |i| {
        const bi = if (exchange) i ^ 1 else i;
        a_vec[i] = va[i];
        b_vec[i] = vb[bi];
    }
    var prod: @Vector(4, u32) = a_vec *% b_vec;
    if (subtract) {
        const signs: @Vector(4, u32) = .{ 1, ~@as(u32, 0), 1, ~@as(u32, 0) };
        prod *%= signs;
    }
    var total: u32 = 0;
    inline for (0..4) |i| {
        total +%= prod[i];
    }
    return total;
}

/// Vectorized saturating/rounding register shift kernel (`VQRSHL`/`VQSHL`/`VRSHL`/`VSHL`).
fn execVqrshl(ctx: *RuntimeContext, cpu: *Cpu, instr: Instr) bool {
    const is_scalar = mve_shift.isScalar(instr);
    const size_bits = if (is_scalar) (instr.hw1 >> 2) & 3 else (instr.hw1 >> 4) & 3;
    const size: Size = switch (size_bits) {
        0 => .byte,
        1 => .half,
        2 => .word,
        else => return false,
    };
    const mode: mve.int.shift.Mode = if (is_scalar) .{
        .unsigned = ((instr.hw1 >> 12) & 1) == 1,
        .round = (instr.hw1 & mve_shift.encodings.scalar_round_bit) != 0,
        .saturate = (instr.hw2 & mve_shift.encodings.scalar_saturate_bit) != 0,
    } else .{
        .unsigned = ((instr.hw1 >> 12) & 1) == 1,
        .round = (instr.hw2 & mve_shift.encodings.round_bit) != 0,
        .saturate = (instr.hw2 & mve_shift.encodings.saturate_bit) != 0,
    };

    const qd: u3 = @intCast(instr.hw2 >> 13);
    const res = if (is_scalar) blk: {
        const rm: u4 = @intCast(instr.hw2 & 0xF);
        const amt: i8 = @bitCast(@as(u8, @truncate(ctx.regs[rm])));
        break :blk mve.int.shift.byImmediate(mve.qreg.read(&cpu.fp.bank, qd), amt, size, mode);
    } else blk: {
        const qm: u3 = @intCast((instr.hw2 >> 1) & 7);
        const qn: u3 = @intCast((instr.hw1 >> 1) & 7);
        break :blk mve.int.shift.byRegister(
            mve.qreg.read(&cpu.fp.bank, qm),
            mve.qreg.read(&cpu.fp.bank, qn),
            size,
            mode,
        );
    };
    mve.qreg.write(&cpu.fp.bank, qd, res.value);
    if (res.saturated) cpu.fp.fpscr.qc = 1;
    return true;
}

/// Gather-pack kernel for `VLDRB`/`VLDRH`/`VLDRW [Rn, Qm{, uxtw #n}]`.
fn execGatherPack(ctx: *RuntimeContext, cpu: *Cpu, instr: Instr) bool {
    const f = mve_gather.formOf(instr) orelse return false;
    if (f.store) return false;
    const rn: u4 = @intCast(instr.hw1 & 0xF);
    const qd: u3 = @intCast((instr.hw2 >> 13) & 7);
    const qm: u3 = @intCast((instr.hw2 >> 1) & 7);
    const base = ctx.regs[rn];
    const offsets = mve.qreg.read(&cpu.fp.bank, qm);
    const mbytes: u32 = @as(u32, 1) << @backingInt(f.msize);
    const lane_count = mve.qreg.lanes(f.esize);

    var packed_val: u128 = 0;
    for (0..lane_count) |k| {
        const e: u8 = @intCast(k);
        const addr = mve.gather.address(.{
            .base = base,
            .offset = mve.qreg.elem(offsets, f.esize, e),
            .msize = f.msize,
            .os = f.os,
        });
        if ((addr & (mbytes - 1)) != 0) return false; // MemA alignment fault -> interpreter
        const raw = readLane(cpu, addr, f.msize) orelse return false;
        const elem_val = mve.contiguous.element(.{
            .value = raw,
            .msize = f.msize,
            .signed = f.signed,
            .store = false,
        });
        packed_val = mve.qreg.setElem(packed_val, f.esize, e, elem_val);
    }
    mve.qreg.write(&cpu.fp.bank, qd, packed_val);
    return true;
}

fn readLane(cpu: *Cpu, addr: u32, size: Size) ?u32 {
    return switch (size) {
        .byte => blk: {
            var b: [1]u8 = undefined;
            cpu.bus.read(addr, &b) catch break :blk null;
            break :blk b[0];
        },
        .half => cpu.bus.readHalf(addr) catch null,
        .word => cpu.bus.readWord(addr) catch null,
    };
}

/// Slow-path contiguous `VLDRW.32` / `VSTRW.32` through `cpu.bus`.
fn execContig(ctx: *RuntimeContext, cpu: *Cpu, instr: Instr, is_store: bool) bool {
    const rn: u4 = @intCast(instr.hw1 & 0xF);
    const f = mve_vldr.form(instr, ctx.regs[rn]) orelse return false;
    const p = mve.contiguous.plan(f);
    if ((p.start & 3) != 0) return false;
    const qd: u3 = @intCast(instr.hw2 >> 13);

    if (is_store) {
        const words: [4]u32 = readQWords(cpu, qd);
        for (0..4) |k| {
            cpu.bus.writeWord(p.start +% @as(u32, @intCast(k * 4)), words[k]) catch return false;
        }
    } else {
        var words: [4]u32 = undefined;
        for (0..4) |k| {
            words[k] = cpu.bus.readWord(p.start +% @as(u32, @intCast(k * 4))) catch return false;
        }
        writeQWords(cpu, qd, words);
    }
    if (p.wback) |wb| ctx.regs[rn] = wb;
    return true;
}

fn decodeFpPure(instr: Instr) ?op_mod.Exec {
    if (fp_ops.arith.group.decode(instr)) |ex| return ex;
    if (fp_ops.convert.group.decode(instr)) |ex| return ex;
    return fp_ops.unary.group.decode(instr);
}

fn decodeFpCore(instr: Instr) ?op_mod.Exec {
    if (fp_ops.mem.group.decode(instr)) |ex| return ex;
    return fp_ops.move.group.decode(instr);
}

/// Pure register-to-register scalar FP op (zero integer register or memory sync).
fn execFpPure(cpu: *Cpu, instr: Instr) bool {
    const fn_exec = decodeFpPure(instr) orelse return false;
    fn_exec(cpu, instr) catch return false;
    return true;
}

/// Core/memory scalar FP op (VLDR/VSTR/VPUSH/VPOP/VLDM/VSTM/VMOV core<->fp).
fn execFpCore(ctx: *RuntimeContext, cpu: *Cpu, instr: Instr) bool {
    const fn_exec = decodeFpCore(instr) orelse return false;
    @memcpy(&cpu.regs.low, ctx.regs[0..13]);
    const use_psp = cpu.regs.usesPsp();
    const prev_sp = if (use_psp) cpu.regs.psp else cpu.regs.msp;
    if (use_psp) {
        cpu.regs.psp = ctx.regs[13];
    } else {
        cpu.regs.msp = ctx.regs[13];
    }
    cpu.regs.lr = ctx.regs[14];
    cpu.regs.pc = instr.address;
    fn_exec(cpu, instr) catch {
        if (use_psp) cpu.regs.psp = prev_sp else cpu.regs.msp = prev_sp;
        return false;
    };
    @memcpy(ctx.regs[0..13], &cpu.regs.low);
    const new_sp = if (use_psp) cpu.regs.psp else cpu.regs.msp;
    ctx.regs[13] = new_sp;
    ctx.sp_low_water = @min(ctx.sp_low_water, new_sp);
    ctx.regs[14] = cpu.regs.lr;
    return true;
}

test "mladavSimd matches mve.reduce.mladav across byte, half, word, exchange, and subtract" {
    const va = [4]u32{ 0x0403_0201, 0xFFFE_8001, 0x1234_5678, 0xABCD_EF01 };
    const vb = [4]u32{ 0x0807_0605, 0x0002_0003, 0x7654_3210, 0x0011_2233 };
    const ua: u128 = @bitCast(va);
    const ub: u128 = @bitCast(vb);

    inline for (.{ Size.byte, Size.half, Size.word }) |sz| {
        inline for (.{ false, true }) |exch| {
            inline for (.{ false, true }) |sub| {
                const ref = mve.reduce.mladav(0x100, ua, ub, sz, .{ .exchange = exch, .subtract = sub });
                const got = 0x100 +% mladavSimd(va, vb, sz, false, exch, sub);
                try std.testing.expectEqual(ref, got);
            }
        }
    }
}

test "mladavWords handles unsigned and extreme 32-bit lanes without overflow" {
    const max_u = [4]u32{ 0xFFFF_FFFF, 0xFFFF_FFFF, 0xFFFF_FFFF, 0xFFFF_FFFF };
    try std.testing.expectEqual(@as(u32, 4), mladavWords(max_u, max_u, true, false, false));
    try std.testing.expectEqual(@as(u32, 0), mladavWords(max_u, max_u, true, false, true));
    const min_s = [4]u32{ 0x8000_0000, 0x8000_0000, 0x8000_0000, 0x8000_0000 };
    try std.testing.expectEqual(@as(u32, 0), mladavWords(min_s, min_s, false, false, false));
}
