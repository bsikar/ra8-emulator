//! Chunked bulk copy helper for contiguous incrementing DMAC/DTC block
//! transfers (RA8EMU-1516). Falls back cleanly to unit-by-unit copying on
//! forward overlap, 32-bit address wrap, or mid-chunk bus fault so faulting
//! addresses and overlap pattern repeats remain bit-exact.
const std = @import("std");

/// Copy `units` items of `width` bytes from `src_ptr.*` to `dst_ptr.*` with
/// both addresses incrementing, advancing both pointers by every moved unit
/// and returning the exact number of units moved before completion or fault.
pub fn copyIncrementing(memory: anytype, src_ptr: *u32, dst_ptr: *u32, width: u32, units: u32) u32 {
    if (width == 0 or width > 4 or units == 0) return 0;
    var buf: [256]u8 = undefined;
    const chunk_cap: u32 = @intCast(buf.len / width);
    var src = src_ptr.*;
    var dst = dst_ptr.*;
    var moved: u32 = 0;

    while (moved < units) {
        const batch = @min(units - moved, chunk_cap);
        const bytes = batch * width;
        if (!canChunkForward(src, dst, bytes)) break;
        memory.read(src, buf[0..bytes]) catch break;
        memory.write(dst, buf[0..bytes]) catch break;
        src +%= bytes;
        dst +%= bytes;
        moved += batch;
    }

    if (moved < units) {
        moved += copyTailUnits(memory, &src, &dst, width, units - moved);
    }
    src_ptr.* = src;
    dst_ptr.* = dst;
    return moved;
}

fn copyTailUnits(memory: anytype, src_ptr: *u32, dst_ptr: *u32, width: u32, remaining: u32) u32 {
    var cell: [4]u8 = undefined;
    var src = src_ptr.*;
    var dst = dst_ptr.*;
    var done: u32 = 0;
    while (done < remaining) : (done += 1) {
        const slice = cell[0..width];
        memory.read(src, slice) catch break;
        memory.write(dst, slice) catch break;
        src +%= width;
        dst +%= width;
    }
    src_ptr.* = src;
    dst_ptr.* = dst;
    return done;
}

fn canChunkForward(src: u32, dst: u32, bytes: u32) bool {
    if (bytes == 0) return false;
    const span = bytes - 1;
    if (src > std.math.maxInt(u32) - span or dst > std.math.maxInt(u32) - span) return false;
    return !(dst > src and dst < src + bytes);
}

const TestMem = struct {
    ram: [1024]u8 = @splat(0),
    fault_read_at: ?u32 = null,
    fault_write_at: ?u32 = null,
    wrap_window: bool = false,

    pub fn read(self: *TestMem, addr: u32, out: []u8) error{BusFault}!void {
        for (out, 0..) |*slot, idx| {
            const cur = addr +% @as(u32, @intCast(idx));
            if (self.fault_read_at) |bad| {
                if (cur == bad) return error.BusFault;
            }
            const pos: usize = if (self.wrap_window) cur & (self.ram.len - 1) else blk: {
                if (cur >= self.ram.len) return error.BusFault;
                break :blk cur;
            };
            slot.* = self.ram[pos];
        }
    }

    pub fn write(self: *TestMem, addr: u32, data: []const u8) error{BusFault}!void {
        for (data, 0..) |byte, idx| {
            const cur = addr +% @as(u32, @intCast(idx));
            if (self.fault_write_at) |bad| {
                if (cur == bad) return error.BusFault;
            }
            const pos: usize = if (self.wrap_window) cur & (self.ram.len - 1) else blk: {
                if (cur >= self.ram.len) return error.BusFault;
                break :blk cur;
            };
            self.ram[pos] = byte;
        }
    }
};

test "dma_copy multi-chunk 1, 2, and 4 byte contiguous copies advance pointers" {
    var mem: TestMem = .{};
    for (0..320) |i| {
        mem.ram[i] = @truncate(i *% 7 +% 3);
    }
    var src: u32 = 0;
    var dst: u32 = 512;
    try std.testing.expectEqual(@as(u32, 320), copyIncrementing(&mem, &src, &dst, 1, 320));
    try std.testing.expectEqual(@as(u32, 320), src);
    try std.testing.expectEqual(@as(u32, 832), dst);
    try std.testing.expectEqualSlices(u8, mem.ram[0..320], mem.ram[512..832]);

    src = 0;
    dst = 400;
    try std.testing.expectEqual(@as(u32, 70), copyIncrementing(&mem, &src, &dst, 4, 70));
    try std.testing.expectEqual(@as(u32, 280), src);
    try std.testing.expectEqual(@as(u32, 680), dst);
    try std.testing.expectEqualSlices(u8, mem.ram[0..280], mem.ram[400..680]);
}

test "dma_copy forward overlap repeats unit pattern bit-exact while backward overlap chunks" {
    var mem: TestMem = .{};
    mem.ram[16] = 0xDE;
    mem.ram[17] = 0xAD;
    var src: u32 = 16;
    var dst: u32 = 18;
    try std.testing.expectEqual(@as(u32, 4), copyIncrementing(&mem, &src, &dst, 2, 4));
    try std.testing.expectEqualSlices(u8, &.{ 0xDE, 0xAD, 0xDE, 0xAD, 0xDE, 0xAD, 0xDE, 0xAD }, mem.ram[18..26]);

    for (0..32) |i| {
        mem.ram[100 + i] = @truncate(i + 1);
    }
    src = 100;
    dst = 92;
    try std.testing.expectEqual(@as(u32, 8), copyIncrementing(&mem, &src, &dst, 4, 8));
    for (0..32) |i| {
        try std.testing.expectEqual(@as(u8, @truncate(i + 1)), mem.ram[92 + i]);
    }
}

test "dma_copy handles 32-bit address wraparound via unit fallback" {
    var mem: TestMem = .{ .wrap_window = true };
    mem.ram[1020] = 0x11;
    mem.ram[1021] = 0x22;
    mem.ram[1022] = 0x33;
    mem.ram[1023] = 0x44;
    mem.ram[0] = 0x55;
    mem.ram[1] = 0x66;
    mem.ram[2] = 0x77;
    mem.ram[3] = 0x88;

    var src: u32 = 0xFFFF_FFFC;
    var dst: u32 = 64;
    try std.testing.expectEqual(@as(u32, 2), copyIncrementing(&mem, &src, &dst, 4, 2));
    try std.testing.expectEqual(@as(u32, 4), src);
    try std.testing.expectEqual(@as(u32, 72), dst);
    try std.testing.expectEqualSlices(u8, &.{ 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88 }, mem.ram[64..72]);
}

test "dma_copy mid-chunk read and write faults stop at exact faulting unit" {
    var mem: TestMem = .{};
    for (0..64) |i| {
        mem.ram[i] = @truncate(0xA0 + i);
    }
    mem.fault_read_at = 20;
    var src: u32 = 0;
    var dst: u32 = 256;
    try std.testing.expectEqual(@as(u32, 5), copyIncrementing(&mem, &src, &dst, 4, 16));
    try std.testing.expectEqual(@as(u32, 20), src);
    try std.testing.expectEqual(@as(u32, 276), dst);
    try std.testing.expectEqualSlices(u8, mem.ram[0..20], mem.ram[256..276]);
    try std.testing.expectEqual(@as(u8, 0), mem.ram[276]);

    mem.fault_read_at = null;
    mem.fault_write_at = 312;
    src = 0;
    dst = 300;
    try std.testing.expectEqual(@as(u32, 3), copyIncrementing(&mem, &src, &dst, 4, 10));
    try std.testing.expectEqual(@as(u32, 12), src);
    try std.testing.expectEqual(@as(u32, 312), dst);
    try std.testing.expectEqualSlices(u8, mem.ram[0..12], mem.ram[300..312]);
}

test "dma_copy rejects zero, oversize widths, and zero units without panicking" {
    var mem: TestMem = .{};
    var src: u32 = 8;
    var dst: u32 = 16;
    try std.testing.expectEqual(@as(u32, 0), copyIncrementing(&mem, &src, &dst, 0, 4));
    try std.testing.expectEqual(@as(u32, 0), copyIncrementing(&mem, &src, &dst, 5, 4));
    try std.testing.expectEqual(@as(u32, 0), copyIncrementing(&mem, &src, &dst, 8, 4));
    try std.testing.expectEqual(@as(u32, 0), copyIncrementing(&mem, &src, &dst, 4, 0));
    try std.testing.expectEqual(@as(u32, 8), src);
    try std.testing.expectEqual(@as(u32, 16), dst);
}
