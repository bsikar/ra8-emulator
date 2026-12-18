//! Static control-flow classification for decoded basic blocks (RA8EMU-1353).
//!
//! Pairs with `block.zig` and `end.zig`: interprets the terminating instruction
//! of a block into static successor addresses, call/return semantics, IT-block
//! slot counts, and unresolved computed-target reasons.
const std = @import("std");

const block_end = @import("end.zig");
const block_mod = @import("block.zig");
const branch_table = @import("../ops/branch/table.zig");
const branch_wide = @import("../ops/branch/wide.zig");
const cbz = @import("../ops/cbz.zig");
const Instr = @import("../instr.zig").Instr;
const lob = @import("../../lob.zig");
const mve_lob_tp = @import("../ops/mve/lob_tp.zig");

const chip_root = @import("../../../root.zig");

/// Why a block transfers control to a target that cannot be resolved statically.
pub const UnresolvedReason = enum {
    indirect_branch,
    indirect_call,
    table_branch,
    pc_memory_load,
};

/// Coarse static control-flow exit kind of a basic block.
pub const Kind = enum {
    fallthrough,
    it_block,
    branch,
    cond_branch,
    call,
    indirect_call,
    svc,
    ret,
    indirect_jump,
    halt,
};

/// Static successor summary for one basic block.
pub const EdgeSummary = struct {
    kind: Kind,
    target: ?u32 = null,
    fallthrough: ?u32 = null,
    unresolved: ?UnresolvedReason = null,
    /// Remaining IT-block instruction slots (1..4) opened when `kind == .it_block`.
    it_slots: u3 = 0,
    /// True when block formation stopped because fetch or decode failed.
    decode_stop: bool = false,
};

/// Classify the static control-flow exit of a formed `Block`.
/// When `in_it` is true, the block's terminating instruction executes conditionally
/// inside an enclosing IT block and retains a fallthrough edge.
pub fn fromBlock(blk: block_mod.Block, in_it: bool) EdgeSummary {
    if (blk.len == 0) return .{ .kind = .halt, .decode_stop = true };
    const last = blk.items()[blk.len - 1].instr;
    if (!block_end.endsBlock(last)) {
        return .{ .kind = .fallthrough, .fallthrough = last.address +% last.size };
    }
    return classify(last, in_it);
}

/// Classify a single instruction into static outgoing edges.
pub fn classify(instr: Instr, in_it: bool) EdgeSummary {
    if (!block_end.endsBlock(instr)) {
        return .{ .kind = .fallthrough, .fallthrough = instr.address +% instr.size };
    }
    if (instr.size == 2) return classifyNarrow(instr, in_it);
    return classifyWide(instr, in_it);
}

fn optFallthrough(after: u32, keep: bool) ?u32 {
    return if (keep) after else null;
}

fn classifyNarrow(instr: Instr, in_it: bool) EdgeSummary {
    const hw1 = instr.hw1;
    const after = instr.address +% 2;

    if ((hw1 & 0xFF00) == 0xBF00 and (hw1 & 0x000F) != 0) {
        const mask: u4 = @truncate(hw1 & 0x000F);
        const slots: u3 = @intCast(4 - @ctz(mask));
        return .{ .kind = .it_block, .fallthrough = after, .it_slots = slots };
    }
    if ((hw1 & 0xFF00) == 0xDF00) return .{ .kind = .svc, .fallthrough = after };
    if ((hw1 & 0xFF00) == 0xBE00 or (hw1 & 0xFF00) == 0xDE00) {
        return .{ .kind = .halt, .fallthrough = optFallthrough(after, in_it) };
    }
    if ((hw1 & 0xF000) == 0xD000) return narrowCondBranch(instr, after);
    if ((hw1 & 0xF800) == 0xE000) return narrowBranch(instr, after, in_it);
    if ((hw1 & cbz.encodings.mask) == cbz.encodings.cb) {
        return .{ .kind = .cond_branch, .target = instr.address +% 4 +% cbz.offset(hw1), .fallthrough = after };
    }
    if ((hw1 & 0xFF00) == 0xBD00) {
        return .{ .kind = .ret, .fallthrough = optFallthrough(after, in_it) };
    }
    if ((hw1 & 0xFC00) == 0x4400) return classifySpecialData(hw1, after, in_it);
    return .{ .kind = .fallthrough, .fallthrough = after };
}

fn narrowCondBranch(instr: Instr, after: u32) EdgeSummary {
    const imm8: i8 = @bitCast(@as(u8, @truncate(instr.hw1)));
    const delta: u32 = @bitCast(@as(i32, imm8) << 1);
    return .{ .kind = .cond_branch, .target = instr.address +% 4 +% delta, .fallthrough = after };
}

fn narrowBranch(instr: Instr, after: u32, in_it: bool) EdgeSummary {
    const imm11: i11 = @bitCast(@as(u11, @truncate(instr.hw1)));
    const delta: u32 = @bitCast(@as(i32, imm11) << 1);
    const target = instr.address +% 4 +% delta;
    return .{
        .kind = if (in_it) .cond_branch else .branch,
        .target = target,
        .fallthrough = optFallthrough(after, in_it),
    };
}

fn classifySpecialData(hw1: u16, after: u32, in_it: bool) EdgeSummary {
    if ((hw1 & 0xFF80) == 0x4780) {
        return .{ .kind = .indirect_call, .fallthrough = after, .unresolved = .indirect_call };
    }
    if ((hw1 & 0xFF80) == 0x4700) {
        const rm: u4 = @truncate((hw1 >> 3) & 0xF);
        if (rm == 14) return .{ .kind = .ret, .fallthrough = optFallthrough(after, in_it) };
        return .{ .kind = .indirect_jump, .fallthrough = optFallthrough(after, in_it), .unresolved = .indirect_branch };
    }
    // 0x45xx is CMP hi-reg: updates APSR flags without writing PC.
    if ((hw1 & 0xFF00) == 0x4500) return .{ .kind = .fallthrough, .fallthrough = after };
    if ((hw1 & 0xFF87) == 0x4687) {
        const rm: u4 = @truncate((hw1 >> 3) & 0xF);
        if (rm == 14) return .{ .kind = .ret, .fallthrough = optFallthrough(after, in_it) };
        if (rm == 15) {
            return .{
                .kind = if (in_it) .cond_branch else .branch,
                .target = after +% 2,
                .fallthrough = optFallthrough(after, in_it),
            };
        }
        return .{ .kind = .indirect_jump, .fallthrough = optFallthrough(after, in_it), .unresolved = .indirect_branch };
    }
    if ((hw1 & 0xFF87) == 0x4487) {
        return .{ .kind = .indirect_jump, .fallthrough = optFallthrough(after, in_it), .unresolved = .indirect_branch };
    }
    return .{ .kind = .fallthrough, .fallthrough = after };
}

fn classifyWide(instr: Instr, in_it: bool) EdgeSummary {
    const hw1 = instr.hw1;
    const hw2 = instr.hw2;
    const after = instr.address +% 4;

    if ((hw1 & 0xF800) == 0xF000 and (hw2 & 0x8000) != 0) {
        return classifyWideF000(instr, after, in_it);
    }
    if ((hw1 & 0xFE00) == 0xE800) {
        return classifyWideE800(hw1, hw2, after, in_it);
    }
    if ((hw1 & 0xFE00) == 0xF800) {
        // Single-register Thumb-2 POP.W {pc}: LDR.W PC, [SP], #4.
        if (hw1 == 0xF85D and hw2 == 0xFB04) {
            return .{ .kind = .ret, .fallthrough = optFallthrough(after, in_it) };
        }
        // Only word loads with Rt == 15 modify PC; PLD/PLI hints keep Rt == 15 with size != 0b10.
        if ((hw1 & 0x0070) == 0x0050 and (hw2 & 0xF000) == 0xF000) {
            return .{
                .kind = .indirect_jump,
                .fallthrough = optFallthrough(after, in_it),
                .unresolved = .pc_memory_load,
            };
        }
    }
    return .{ .kind = .fallthrough, .fallthrough = after };
}

fn classifyWideLoop(instr: Instr, after: u32) ?EdgeSummary {
    if (lob.decode(instr.hw1, instr.hw2)) |loop| {
        return switch (loop.kind) {
            .dls => .{ .kind = .fallthrough, .fallthrough = after },
            .wls => .{ .kind = .cond_branch, .target = after +% loop.offset, .fallthrough = after },
            .le => .{ .kind = .cond_branch, .target = after -% loop.offset, .fallthrough = after },
        };
    }
    if (mve_lob_tp.fields(instr)) |tp| {
        return switch (tp.kind) {
            .dlstp, .lctp => .{ .kind = .fallthrough, .fallthrough = after },
            .wlstp => .{ .kind = .cond_branch, .target = after +% tp.offset, .fallthrough = after },
            .letp => .{ .kind = .cond_branch, .target = after -% tp.offset, .fallthrough = after },
        };
    }
    return null;
}

fn classifyWideF000(instr: Instr, after: u32, in_it: bool) EdgeSummary {
    if (classifyWideLoop(instr, after)) |loop_summary| return loop_summary;
    const hw1 = instr.hw1;
    const hw2 = instr.hw2;
    if ((hw2 & 0xD000) == 0xD000) {
        const target = instr.address +% 4 +% @as(u32, @bitCast(branch_wide.offset24(instr)));
        return .{ .kind = .call, .target = target, .fallthrough = after };
    }
    if ((hw2 & 0xD000) == 0x9000) {
        const target = instr.address +% 4 +% @as(u32, @bitCast(branch_wide.offset24(instr)));
        return .{
            .kind = if (in_it) .cond_branch else .branch,
            .target = target,
            .fallthrough = optFallthrough(after, in_it),
        };
    }
    if ((hw2 & 0xD000) == 0x8000 and ((hw1 >> 6) & 0xE) != 0xE) {
        const target = instr.address +% 4 +% @as(u32, @bitCast(branch_wide.offset20(instr)));
        return .{ .kind = .cond_branch, .target = target, .fallthrough = after };
    }
    if ((hw1 & 0xFFF0) == 0xF7F0 and (hw2 & 0xF000) == 0xA000) {
        return .{ .kind = .halt, .fallthrough = optFallthrough(after, in_it) };
    }
    if ((hw1 & 0xFFF0) == 0xF3D0 and (hw2 & 0xFF00) == 0x8F00) {
        return .{ .kind = .ret, .fallthrough = optFallthrough(after, in_it) };
    }
    return .{ .kind = .fallthrough, .fallthrough = after };
}

fn classifyWideE800(hw1: u16, hw2: u16, after: u32, in_it: bool) EdgeSummary {
    const is_table = (hw1 & branch_table.encodings.hw1_mask) == branch_table.encodings.hw1 and
        (hw2 & branch_table.encodings.hw2_mask) == branch_table.encodings.hw2;
    if (is_table) {
        return .{
            .kind = .indirect_jump,
            .fallthrough = optFallthrough(after, in_it),
            .unresolved = .table_branch,
        };
    }
    if (hw1 == 0xE97F and hw2 == 0xE97F) {
        return .{ .kind = .fallthrough, .fallthrough = after };
    }
    if (hw1 == 0xE8BD and (hw2 & 0x8000) != 0) {
        return .{ .kind = .ret, .fallthrough = optFallthrough(after, in_it) };
    }
    const is_ldm = (hw1 & 0x01D0) == 0x0090 or (hw1 & 0x01D0) == 0x0110;
    if (is_ldm and (hw2 & 0x8000) != 0) {
        return .{
            .kind = .indirect_jump,
            .fallthrough = optFallthrough(after, in_it),
            .unresolved = .pc_memory_load,
        };
    }
    return .{ .kind = .fallthrough, .fallthrough = after };
}

const bus = chip_root.core.cpu.bus;

const test_decode = chip_root.core.cpu.decode;

const block = test_decode.block;

const flow = block.flow;

const DecodeCache = test_decode.cache.DecodeCache;

const Rom = struct {
    bytes: []const u8,

    fn view(self: *Rom) bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) bus.Error!void {
        const self: *Rom = @ptrCast(@alignCast(ctx));
        if (address + into.len > self.bytes.len) return bus.Error.Unmapped;
        @memcpy(into, self.bytes[address..][0..into.len]);
    }

    fn write(ctx: *anyopaque, address: u32, from: []const u8) bus.Error!void {
        _ = .{ ctx, address, from };
        return bus.Error.Unmapped;
    }
};

fn formFrom(halves: []const u16) block.Block {
    var bytes: [256]u8 = undefined;
    for (halves, 0..) |h, i| {
        std.mem.writeInt(u16, bytes[i * 2 ..][0..2], h, .little);
    }
    var rom: Rom = .{ .bytes = bytes[0 .. halves.len * 2] };
    var cache: DecodeCache = .{};
    return block.Block.form(rom.view(), &cache, test_decode.profile.Profile.m85, 0);
}

fn narrow(address: u32, hw1: u16, in_it: bool) flow.EdgeSummary {
    return flow.classify(.{ .address = address, .hw1 = hw1, .size = 2 }, in_it);
}

fn wide(address: u32, hw1: u16, hw2: u16, in_it: bool) flow.EdgeSummary {
    return flow.classify(.{ .address = address, .hw1 = hw1, .hw2 = hw2, .size = 4 }, in_it);
}

test "narrow branches, cbz, and loops compute exact taken and fallthrough addresses" {
    // beq 0x10 + 4 + (2 * 2) = 0x18
    const b_eq = narrow(0x10, 0xD002, false);
    try std.testing.expectEqual(flow.Kind.cond_branch, b_eq.kind);
    try std.testing.expectEqual(@as(?u32, 0x18), b_eq.target);
    try std.testing.expectEqual(@as(?u32, 0x12), b_eq.fallthrough);

    // beq -4 -> 0x20 + 4 + (-4 * 2) = 0x1C
    const b_back = narrow(0x20, 0xD0FC, false);
    try std.testing.expectEqual(@as(?u32, 0x1C), b_back.target);

    // b.n self (0xE7FE): offset -2 => 0x10 + 4 - 4 = 0x10, no fallthrough
    const b_self = narrow(0x10, 0xE7FE, false);
    try std.testing.expectEqual(flow.Kind.branch, b_self.kind);
    try std.testing.expectEqual(@as(?u32, 0x10), b_self.target);
    try std.testing.expectEqual(@as(?u32, null), b_self.fallthrough);

    // cbz r0, +8 (imm5=4 -> +8 -> 0x10 + 4 + 8 = 0x1C)
    const cbz_fwd = narrow(0x10, 0xB120, false);
    try std.testing.expectEqual(flow.Kind.cond_branch, cbz_fwd.kind);
    try std.testing.expectEqual(@as(?u32, 0x1C), cbz_fwd.target);
    try std.testing.expectEqual(@as(?u32, 0x12), cbz_fwd.fallthrough);
}

test "returns, calls, indirect edges, traps, and IT slots classify accurately" {
    const bx_lr = narrow(0x20, 0x4770, false);
    try std.testing.expectEqual(flow.Kind.ret, bx_lr.kind);
    try std.testing.expectEqual(@as(?u32, null), bx_lr.fallthrough);

    // Conditionalized inside IT retains fallthrough
    const bx_lr_it = narrow(0x20, 0x4770, true);
    try std.testing.expectEqual(flow.Kind.ret, bx_lr_it.kind);
    try std.testing.expectEqual(@as(?u32, 0x22), bx_lr_it.fallthrough);

    const bx_r3 = narrow(0x20, 0x4718, false);
    try std.testing.expectEqual(flow.Kind.indirect_jump, bx_r3.kind);
    try std.testing.expectEqual(@as(?flow.UnresolvedReason, .indirect_branch), bx_r3.unresolved);

    const blx_r3 = narrow(0x20, 0x4798, false);
    try std.testing.expectEqual(flow.Kind.indirect_call, blx_r3.kind);
    try std.testing.expectEqual(@as(?flow.UnresolvedReason, .indirect_call), blx_r3.unresolved);
    try std.testing.expectEqual(@as(?u32, 0x22), blx_r3.fallthrough);

    const mov_pc_lr = narrow(0x20, 0x46F7, false);
    try std.testing.expectEqual(flow.Kind.ret, mov_pc_lr.kind);
    const cmp_pc_r3 = narrow(0x20, 0x459F, false);
    try std.testing.expectEqual(flow.Kind.fallthrough, cmp_pc_r3.kind);
    const add_pc_r3 = narrow(0x20, 0x449F, false);
    try std.testing.expectEqual(@as(?flow.UnresolvedReason, .indirect_branch), add_pc_r3.unresolved);

    const pop_pc = narrow(0x20, 0xBD10, false);
    try std.testing.expectEqual(flow.Kind.ret, pop_pc.kind);

    try std.testing.expectEqual(@as(u3, 1), narrow(0x10, 0xBF08, false).it_slots);
    try std.testing.expectEqual(@as(u3, 2), narrow(0x10, 0xBF04, false).it_slots);
    try std.testing.expectEqual(@as(u3, 3), narrow(0x10, 0xBF02, false).it_slots);
    try std.testing.expectEqual(@as(u3, 4), narrow(0x10, 0xBF01, false).it_slots);

    try std.testing.expectEqual(flow.Kind.svc, narrow(0x10, 0xDF00, false).kind);
    try std.testing.expectEqual(flow.Kind.halt, narrow(0x10, 0xBE00, false).kind);
    try std.testing.expectEqual(flow.Kind.halt, narrow(0x10, 0xDE00, false).kind);
}

test "wide branches, table jumps, PC memory loads, POP.W, and LOB loops classify cleanly" {
    // bl +4 (0x100 + 4 + 4 = 0x108), fallthrough 0x104
    const bl = wide(0x100, 0xF000, 0xF802, false);
    try std.testing.expectEqual(flow.Kind.call, bl.kind);
    try std.testing.expectEqual(@as(?u32, 0x108), bl.target);
    try std.testing.expectEqual(@as(?u32, 0x104), bl.fallthrough);

    // b.w -4 (0x100 + 4 - 4 = 0x100)
    const bw = wide(0x100, 0xF7FF, 0xBFFE, false);
    try std.testing.expectEqual(flow.Kind.branch, bw.kind);
    try std.testing.expectEqual(@as(?u32, 0x100), bw.target);
    try std.testing.expectEqual(@as(?u32, null), bw.fallthrough);

    // beq.w +4 (0x100 + 4 + 4 = 0x108), fallthrough 0x104
    const beq_w = wide(0x100, 0xF000, 0x8002, false);
    try std.testing.expectEqual(flow.Kind.cond_branch, beq_w.kind);
    try std.testing.expectEqual(@as(?u32, 0x108), beq_w.target);
    try std.testing.expectEqual(@as(?u32, 0x104), beq_w.fallthrough);

    // wls lr, r2, +12 (0x104 + 12 = 0x110) and dls
    const wls = wide(0x100, 0xF042, 0xC007, false);
    try std.testing.expectEqual(flow.Kind.cond_branch, wls.kind);
    try std.testing.expectEqual(@as(?u32, 0x110), wls.target);
    try std.testing.expectEqual(@as(?u32, 0x104), wls.fallthrough);
    try std.testing.expectEqual(flow.Kind.fallthrough, wide(0x100, 0xF040, 0xE001, false).kind);

    // le lr, -6 (0x124 - 6 = 0x11E)
    const le = wide(0x120, 0xF00F, 0xC803, false);
    try std.testing.expectEqual(flow.Kind.cond_branch, le.kind);
    try std.testing.expectEqual(@as(?u32, 0x11E), le.target);
    try std.testing.expectEqual(@as(?u32, 0x124), le.fallthrough);

    // MVE wlstp / letp
    const wlstp = wide(0x100, 0xF003, 0xC011, false);
    try std.testing.expectEqual(flow.Kind.cond_branch, wlstp.kind);
    try std.testing.expect(wlstp.target.? > 0x104);
    const letp = wide(0x120, 0xF01F, 0xC007, false);
    try std.testing.expectEqual(flow.Kind.cond_branch, letp.kind);
    try std.testing.expectEqual(@as(?u32, 0x118), letp.target);

    const tbb = wide(0x100, 0xE8D0, 0xF000, false);
    try std.testing.expectEqual(@as(?flow.UnresolvedReason, .table_branch), tbb.unresolved);
    const tbh = wide(0x100, 0xE8D0, 0xF010, false);
    try std.testing.expectEqual(@as(?flow.UnresolvedReason, .table_branch), tbh.unresolved);

    const pop_w = wide(0x100, 0xE8BD, 0x8010, false);
    try std.testing.expectEqual(flow.Kind.ret, pop_w.kind);
    const pop_pc_w = wide(0x100, 0xF85D, 0xFB04, false);
    try std.testing.expectEqual(flow.Kind.ret, pop_pc_w.kind);
    const subs_pc_lr = wide(0x100, 0xF3DE, 0x8F00, false);
    try std.testing.expectEqual(flow.Kind.ret, subs_pc_lr.kind);

    const ldr_pc = wide(0x100, 0xF8DD, 0xF004, false);
    try std.testing.expectEqual(@as(?flow.UnresolvedReason, .pc_memory_load), ldr_pc.unresolved);
    const ldm_pc = wide(0x100, 0xE890, 0x8010, false);
    try std.testing.expectEqual(@as(?flow.UnresolvedReason, .pc_memory_load), ldm_pc.unresolved);

    // Hints/barriers/system controls keep linear flow
    try std.testing.expectEqual(flow.Kind.fallthrough, wide(0x100, 0xF380, 0x8814, false).kind);
    try std.testing.expectEqual(flow.Kind.fallthrough, wide(0x100, 0xE97F, 0xE97F, false).kind);
    try std.testing.expectEqual(flow.Kind.fallthrough, wide(0x100, 0xF890, 0xF000, false).kind);
    try std.testing.expectEqual(flow.Kind.halt, wide(0x100, 0xF7F0, 0xA000, false).kind);
}

test "fromBlock handles empty, capped, and terminator blocks" {
    const empty_blk: block.Block = .{};
    const empty_sum = flow.fromBlock(empty_blk, false);
    try std.testing.expectEqual(flow.Kind.halt, empty_sum.kind);
    try std.testing.expect(empty_sum.decode_stop);

    var nops: [block.cap + 4]u16 = undefined;
    @memset(&nops, 0xBF00);
    const capped = formFrom(&nops);
    const cap_sum = flow.fromBlock(capped, false);
    try std.testing.expectEqual(flow.Kind.fallthrough, cap_sum.kind);
    try std.testing.expectEqual(@as(?u32, block.cap * 2), cap_sum.fallthrough);

    const ret_blk = formFrom(&.{ 0x2001, 0xBD10 });
    try std.testing.expectEqual(flow.Kind.ret, flow.fromBlock(ret_blk, false).kind);
}
