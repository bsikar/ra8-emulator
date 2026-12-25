//! Basic-block fetcher and IR lowerer for the Armv8.1-M JIT (RA8EMU-1427).
//!
//! Fetches Thumb-16 and Thumb-32 instructions sequentially from `bus.Bus`,
//! respects debugger breakpoints, and stops at control-flow transfers,
//! unhandled fallback instructions, or `ir.max_ops`.
const std = @import("std");

const bus = @import("../bus.zig");
const Instr = @import("../instr.zig").Instr;
const ir = @import("ir.zig");
const lower_t16 = @import("lower_t16.zig");
const lower_t32 = @import("lower_t32.zig");

pub const Options = struct {
    allow_mve: bool = true,
    breakpoints: []const u32 = &.{},
    max_ops: usize = ir.max_ops,
};

/// Fetch and lower one basic block starting at `start_pc`.
pub fn lowerBlock(mem: bus.Bus, start_pc: u32, opts: Options) ir.BlockIr {
    var blk: ir.BlockIr = .{
        .start_pc = start_pc,
        .end_pc = start_pc,
    };
    const cap = @min(opts.max_ops, ir.max_ops);
    var pc = start_pc;

    while (blk.len < cap) {
        if (hasBreakpoint(opts.breakpoints, pc)) {
            _ = blk.push(.{ .pc = pc, .size = 2, .kind = .{ .breakpoint = {} } });
            break;
        }
        const instr = Instr.fetch(mem, pc) catch {
            if (blk.len == 0) {
                _ = blk.push(.{ .pc = pc, .size = 2, .kind = .{ .fallback = {} } });
            }
            break;
        };
        const op = if (instr.size == 2)
            lower_t16.lower(pc, instr.hw1)
        else
            lower_t32.lower(pc, instr.hw1, instr.hw2, opts.allow_mve);

        if (!blk.push(op)) break;
        pc = op.nextPc();
        if (op.isTerminator()) break;
    }
    return blk;
}

fn hasBreakpoint(breakpoints: []const u32, pc: u32) bool {
    const aligned_pc = pc & ~@as(u32, 1);
    for (breakpoints) |bp| {
        if ((bp & ~@as(u32, 1)) == aligned_pc) return true;
    }
    return false;
}

test "lowerBlock stops at branch and respects breakpoints" {
    var raw: [16]u8 = undefined;
    // adds r0, #1; eors r0, r1; bne -4
    const code = [_]u16{ 0x3001, 0x4048, 0xD1FC };
    for (code, 0..) |hw, i| {
        std.mem.writeInt(u16, raw[i * 2 ..][0..2], hw, .little);
    }
    var rom: SliceRom = .{ .base = 0x1000, .bytes = raw[0..6] };
    const blk = lowerBlock(rom.view(), 0x1000, .{});
    try std.testing.expectEqual(@as(usize, 3), blk.len);
    try std.testing.expectEqual(@as(u32, 0x1006), blk.end_pc);

    const bp_blk = lowerBlock(rom.view(), 0x1000, .{ .breakpoints = &.{0x1002} });
    try std.testing.expectEqual(@as(usize, 2), bp_blk.len);
    try std.testing.expect(bp_blk.ops[1].kind == .breakpoint);
    try std.testing.expectEqual(@as(usize, 1), bp_blk.executableCount());
}

const SliceRom = struct {
    base: u32,
    bytes: []const u8,

    fn view(self: *SliceRom) bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) bus.Error!void {
        const self: *SliceRom = @ptrCast(@alignCast(ctx));
        if (address < self.base) return error.Unmapped;
        const off = address - self.base;
        if (off + into.len > self.bytes.len) return error.Unmapped;
        @memcpy(into, self.bytes[off..][0..into.len]);
    }

    fn write(ctx: *anyopaque, address: u32, bytes: []const u8) bus.Error!void {
        _ = .{ ctx, address, bytes };
        return error.Unmapped;
    }
};

test "lowerBlock matches breakpoints with Thumb bit set and stops at breakpoint on first op" {
    var raw: [8]u8 = undefined;
    const code = [_]u16{ 0x3001, 0x3002 }; // adds r0, #1; adds r0, #2
    for (code, 0..) |hw, i| {
        std.mem.writeInt(u16, raw[i * 2 ..][0..2], hw, .little);
    }
    var rom: SliceRom = .{ .base = 0x2000, .bytes = raw[0..4] };

    // Breakpoint carrying Thumb bit 0 (0x2003) still matches pc 0x2002.
    const blk = lowerBlock(rom.view(), 0x2000, .{ .breakpoints = &.{0x2003} });
    try std.testing.expectEqual(@as(usize, 2), blk.len);
    try std.testing.expect(blk.ops[1].kind == .breakpoint);
    try std.testing.expectEqual(@as(u32, 0x2002), blk.ops[1].pc);

    // Breakpoint at start_pc yields a single breakpoint op without fetching.
    const at_start = lowerBlock(rom.view(), 0x2000, .{ .breakpoints = &.{0x2001} });
    try std.testing.expectEqual(@as(usize, 1), at_start.len);
    try std.testing.expect(at_start.ops[0].kind == .breakpoint);
}

test "lowerBlock handles fetch fault at start vs mid-block cleanly" {
    var raw: [4]u8 = undefined;
    std.mem.writeInt(u16, raw[0..2], 0x3001, .little); // adds r0, #1
    var rom: SliceRom = .{ .base = 0x3000, .bytes = raw[0..2] };

    // Unmapped start_pc produces a single fallback op so the interpreter raises BusFault.
    const fault_start = lowerBlock(rom.view(), 0x5000, .{});
    try std.testing.expectEqual(@as(usize, 1), fault_start.len);
    try std.testing.expect(fault_start.ops[0].kind == .fallback);

    // Mid-block fetch fault stops after the lowered prefix without appending a fallback.
    const fault_mid = lowerBlock(rom.view(), 0x3000, .{});
    try std.testing.expectEqual(@as(usize, 1), fault_mid.len);
    try std.testing.expectEqual(@as(u32, 0x3002), fault_mid.end_pc);
    try std.testing.expect(fault_mid.ops[0].kind != .fallback);
}

test "lowerBlock honors max_ops limit including zero" {
    var raw: [8]u8 = undefined;
    const code = [_]u16{ 0x3001, 0x3002, 0x3003, 0x3004 };
    for (code, 0..) |hw, i| {
        std.mem.writeInt(u16, raw[i * 2 ..][0..2], hw, .little);
    }
    var rom: SliceRom = .{ .base = 0x4000, .bytes = &raw };

    const zero_blk = lowerBlock(rom.view(), 0x4000, .{ .max_ops = 0 });
    try std.testing.expectEqual(@as(usize, 0), zero_blk.len);
    try std.testing.expectEqual(@as(u32, 0x4000), zero_blk.end_pc);

    const capped = lowerBlock(rom.view(), 0x4000, .{ .max_ops = 2 });
    try std.testing.expectEqual(@as(usize, 2), capped.len);
    try std.testing.expectEqual(@as(u32, 0x4004), capped.end_pc);
}

test "lowerBlock respects allow_mve flag on 32-bit MVE instructions" {
    var raw: [4]u8 = undefined;
    // VADD.I32 Q2, Q0, Q1: hw1=0xEF20, hw2=0x4842
    std.mem.writeInt(u16, raw[0..2], 0xEF20, .little);
    std.mem.writeInt(u16, raw[2..4], 0x4842, .little);
    var rom: SliceRom = .{ .base = 0x6000, .bytes = &raw };

    const with_mve = lowerBlock(rom.view(), 0x6000, .{ .allow_mve = true, .max_ops = 1 });
    try std.testing.expectEqual(@as(usize, 1), with_mve.len);
    try std.testing.expect(with_mve.ops[0].kind == .mve_op);

    const no_mve = lowerBlock(rom.view(), 0x6000, .{ .allow_mve = false, .max_ops = 1 });
    try std.testing.expectEqual(@as(usize, 1), no_mve.len);
    try std.testing.expect(no_mve.ops[0].kind == .fallback);
}
