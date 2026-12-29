//! The octal NOR part behind XSPI0: a configurable array stored inverted so fresh erased flash
//! is demand-zero host memory and mapped accesses allocate nothing.
const builtin = @import("builtin");
const std = @import("std");

const lines = @import("lines.zig");
const mapped = @import("ra8_chip").core.cpu.mapped;
const observer = @import("ra8_chip").core.cpu.memory.observer;
pub const snapshot = @import("snapshot.zig");
const xspi_nor = @import("ra8_chip").periph.xspi.nor;

pub const part = struct {
    pub const size: u32 = 0x400_0000;
    pub const sector_len: u32 = 0x1000;
    pub const block_len: u32 = 0x1_0000;
    pub const erased: u8 = 0xFF;
    pub const jedec = [3]u8{ 0x9D, 0x5A, 0x1A };
    pub const jedec_macronix = [3]u8{ 0xC2, 0x86, 0x1A };
    pub const page_len: u32 = 0x100;

    pub fn sectorOf(address: u32) u32 {
        return address / sector_len;
    }

    fn pageOf(address: u32) u32 {
        return address & ~(page_len - 1);
    }

    pub fn programStep(address: u32, index: u32) u32 {
        return pageOf(address) + ((address +% index) % page_len);
    }

    pub fn holds(address: u32, len: u32) bool {
        return @as(u64, address) + len <= size;
    }
    pub fn crossesPage(address: u32, len: u32) bool {
        if (len == 0) return false;
        return @as(u64, address % page_len) + len > page_len;
    }
};

pub const Flash = struct {
    allocator: std.mem.Allocator,
    capacity: u32 = part.size,
    jedec_prefix: [2]u8 = .{ part.jedec[0], part.jedec[1] },
    inverted: []u8 = &.{},
    dirty: []u8 = &.{},
    /// The recording run's trail observer (H3), wired by the machine that
    /// holds the part. Null records nothing.
    obs: ?observer.Observer = null,

    pub fn init(allocator: std.mem.Allocator) Flash {
        return .{ .allocator = allocator };
    }

    pub fn initWithJedec(allocator: std.mem.Allocator, manufacturer: u8, memory_type: u8) Flash {
        return .{ .allocator = allocator, .jedec_prefix = .{ manufacturer, memory_type } };
    }

    pub fn setJedecPrefix(self: *Flash, manufacturer: u8, memory_type: u8) void {
        self.jedec_prefix = .{ manufacturer, memory_type };
    }

    pub fn deinit(self: *Flash) void {
        if (self.inverted.len != 0) unmapPage(self.inverted);
        if (self.dirty.len != 0) self.allocator.free(self.dirty);
        self.inverted = &.{};
        self.dirty = &.{};
    }

    /// Select the profile capacity and establish all access storage before a
    /// CPU or bus initiator can touch the part.
    pub fn resize(self: *Flash, capacity: u32) !void {
        if (capacity == 0) {
            self.deinit();
            self.capacity = 0;
            if (self.obs) |o| o.barrier(.{ .component = .{ .owner = self, .what = .resize } });
            return;
        }
        if (self.capacity == capacity and self.inverted.len != 0) return;
        const bytes = mapPage(capacity) orelse return error.OutOfMemory;
        errdefer unmapPage(bytes);
        const sectors = capacity / part.sector_len;
        const bits = try self.allocator.alloc(u8, (sectors + 7) / 8);
        if (self.inverted.len != 0) unmapPage(self.inverted);
        if (self.dirty.len != 0) self.allocator.free(self.dirty);
        @memset(bits, 0);
        self.capacity = capacity;
        self.inverted = bytes;
        self.dirty = bits;
        if (self.obs) |o| o.barrier(.{ .component = .{ .owner = self, .what = .resize } });
    }

    pub fn holds(self: *const Flash, address: u32, len: u32) bool {
        return @as(u64, address) + len <= self.capacity;
    }

    pub fn live(self: *const Flash) u32 {
        var total: u32 = 0;
        for (self.dirty) |bits| {
            total += @popCount(bits);
        }
        return total;
    }

    pub fn byte(self: *const Flash, address: u32) u8 {
        if (address >= self.capacity or address >= self.inverted.len) return part.erased;
        return ~self.inverted[address];
    }

    /// JEDEC manufacturer/type plus the byte-capacity exponent for this
    /// profile's power-of-two part.
    pub fn jedecId(self: *const Flash) [3]u8 {
        const exp: u8 = if (self.capacity == 0) 0 else @intCast(std.math.log2_int(u32, self.capacity));
        return .{ self.jedec_prefix[0], self.jedec_prefix[1], exp };
    }

    pub fn jedecWord(self: *const Flash) u24 {
        const id = self.jedecId();
        return std.mem.readInt(u24, &id, .little);
    }

    pub fn program(self: *Flash, address: u32, value: u8) !void {
        if (address >= self.capacity) return;
        try self.ensure();
        const next = self.inverted[address] | ~value;
        if (next == self.inverted[address]) return;
        const before = [1]u8{~self.inverted[address]};
        self.inverted[address] = next;
        self.mark(part.sectorOf(address), true);
        self.record(address, &before);
    }

    pub fn erase(self: *Flash, address: u32) void {
        if (address >= self.capacity or self.inverted.len == 0) return;
        const first = part.sectorOf(address) * part.sector_len;
        if (first > self.inverted.len or part.sector_len > self.inverted.len - first) return;
        var before: [part.sector_len]u8 = undefined;
        for (&before, self.inverted[first..][0..part.sector_len]) |*out, held| {
            out.* = ~held;
        }
        @memset(self.inverted[first..][0..part.sector_len], 0);
        self.mark(part.sectorOf(address), false);
        self.record(first, &before);
    }

    /// Erase the 64 KiB block containing `address`.
    pub fn eraseBlock(self: *Flash, address: u32) void {
        if (address >= self.capacity or self.inverted.len == 0) return;
        const base = address & ~(part.block_len - 1);
        const end = @min(base + part.block_len, self.capacity);
        var at = base;
        while (at < end) : (at += part.sector_len) {
            if (self.sectorDirty(part.sectorOf(at))) self.erase(at);
        }
    }

    /// Erase every dirty sector across the entire chip.
    pub fn eraseChip(self: *Flash) void {
        if (self.inverted.len == 0) return;
        const sectors = self.capacity / part.sector_len;
        var idx: u32 = 0;
        while (idx < sectors) : (idx += 1) {
            if (self.sectorDirty(idx)) self.erase(idx * part.sector_len);
        }
    }

    pub fn reset(self: *Flash) void {
        if (self.obs) |o| o.barrier(.{ .component = .{ .owner = self, .what = .reset } });
        self.clearDirtySectors();
    }

    pub fn clearDirtySectors(self: *Flash) void {
        if (self.inverted.len == 0) return;
        for (self.dirty, 0..) |*bits, byte_index| {
            var mask = bits.*;
            if (mask == 0) continue;
            while (mask != 0) {
                const bit: u32 = @ctz(mask);
                const first = (@as(u32, @intCast(byte_index)) * 8 + bit) * part.sector_len;
                @memset(self.inverted[first..][0..part.sector_len], 0);
                mask &= mask - 1;
            }
            bits.* = 0;
        }
    }

    /// The undo trail's restore: bytes land past NOR program semantics and
    /// record nothing; the sectors they touch re-execute through the
    /// store's fanout.
    fn ensureDirtyBits(self: *Flash) bool {
        if (self.dirty.len != 0) return true;
        const sectors = self.capacity / part.sector_len;
        self.dirty = self.allocator.alloc(u8, (sectors + 7) / 8) catch return false;
        @memset(self.dirty, 0);
        return true;
    }

    fn ensureBackingForRaw(self: *Flash, bytes: []const u8) bool {
        if (self.inverted.len != 0) return self.ensureDirtyBits();
        for (bytes) |b| {
            if (b == part.erased) continue;
            const pages = mapPage(self.capacity) orelse return false;
            if (!self.ensureDirtyBits()) {
                unmapPage(pages);
                return false;
            }
            self.inverted = pages;
            return true;
        }
        return false;
    }

    pub fn rawWrite(self: *Flash, address: u32, bytes: []const u8) void {
        if (bytes.len == 0) return;
        const byte_len = std.math.cast(u32, bytes.len) orelse return;
        if (!self.holds(address, byte_len)) return;
        if (!self.ensureBackingForRaw(bytes)) return;
        // The array holds the read view's complement, so the restore lands
        // the bytes' inverse: a restored 0xFF reads back as 0xFF.
        for (bytes, 0..) |restored, i| {
            self.inverted[address + i] = ~restored;
        }
        const last = part.sectorOf(address + @as(u32, @intCast(bytes.len - 1)));
        var index = part.sectorOf(address);
        while (index <= last) : (index += 1) {
            self.mark(index, true);
        }
    }

    /// One byte record for the trail: the flash address space is its own
    /// storage, so the canonical base is 0. Component hooks carry `.none`
    /// for the initiator; the machine's trail join can attribute the
    /// access path itself (unit 09 contract).
    fn record(self: *Flash, offset: u32, before: []const u8) void {
        if (self.obs) |o| o.bytes(.{ .base = 0, .offset = offset, .initiator = .none, .pre = before });
    }

    pub fn readMapped(self: *const Flash, address: u32, into: []u8) bool {
        const len = std.math.cast(u32, into.len) orelse return false;
        if (!self.holds(address, len)) return false;
        for (into, 0..) |*value, index| {
            value.* = self.byte(address + @as(u32, @intCast(index)));
        }
        return true;
    }

    pub fn writeMapped(self: *Flash, address: u32, bytes: []const u8) !bool {
        const len = std.math.cast(u32, bytes.len) orelse return false;
        if (!self.holds(address, len)) return false;
        try self.ensure();
        for (bytes, 0..) |value, index| {
            try self.program(address + @as(u32, @intCast(index)), value);
        }
        return true;
    }

    pub fn sectorDirty(self: *const Flash, index: u32) bool {
        if (index / 8 >= self.dirty.len) return false;
        return self.dirty[index / 8] & (@as(u8, 1) << @intCast(index % 8)) != 0;
    }

    pub fn readSector(self: *const Flash, index: u32, out: *[part.sector_len]u8) void {
        if (index >= self.capacity / part.sector_len) {
            @memset(out, part.erased);
            return;
        }
        const first = index * part.sector_len;
        for (out, 0..) |*value, offset| {
            value.* = self.byte(first + @as(u32, @intCast(offset)));
        }
    }

    pub fn loadSector(self: *Flash, index: u32, bytes: *const [part.sector_len]u8) !void {
        if (index >= self.capacity / part.sector_len) return error.OutOfMemory;
        try self.ensure();
        const first = index * part.sector_len;
        for (bytes, 0..) |value, offset| {
            self.inverted[first + offset] = ~value;
        }
        self.mark(index, true);
    }

    /// The command-engine contract XSPI0 calls. The board plugs this in
    /// once the part is at its final address.
    pub fn nor(self: *Flash) xspi_nor.Nor {
        return lines.nor(self);
    }

    /// The mapped-window contract the memory store calls.
    pub fn window(self: *Flash) mapped.Mapped {
        return lines.window(self);
    }

    fn ensure(self: *Flash) !void {
        if (self.inverted.len == 0 or self.dirty.len == 0) try self.resize(self.capacity);
    }

    fn mark(self: *Flash, index: u32, set: bool) void {
        const bit = @as(u8, 1) << @intCast(index % 8);
        if (set) self.dirty[index / 8] |= bit else self.dirty[index / 8] &= ~bit;
    }
};

fn mapPage(size: u32) ?[]u8 {
    if (builtin.os.tag == .freestanding) {
        const bytes = std.heap.page_allocator.alloc(u8, size) catch return null;
        @memset(bytes, 0);
        return bytes;
    }
    const ptr = std.heap.PageAllocator.map(size, .fromByteUnits(std.heap.page_size_min)) orelse return null;
    return ptr[0..size];
}

fn unmapPage(bytes: []u8) void {
    if (builtin.os.tag == .freestanding) return std.heap.page_allocator.free(bytes);
    std.heap.PageAllocator.unmap(@alignCast(bytes));
}

test "an untouched dev reads erased everywhere and holds nothing" {
    var dev = Flash.init(std.testing.allocator);
    defer dev.deinit();

    try std.testing.expectEqual(@as(u8, 0xFF), dev.byte(0));
    try std.testing.expectEqual(@as(u8, 0xFF), dev.byte(part.size - 1));
    try std.testing.expectEqual(@as(u32, 0), dev.live());
}

test "a program only clears bits" {
    var dev = Flash.init(std.testing.allocator);
    defer dev.deinit();

    try dev.program(0x1000, 0x33);
    try std.testing.expectEqual(@as(u8, 0x33), dev.byte(0x1000));
    // 0x0F over 0x33 is 0x03: the high nibble stays gone.
    try dev.program(0x1000, 0x0F);
    try std.testing.expectEqual(@as(u8, 0x03), dev.byte(0x1000));
}

test "a program cannot put a one back" {
    var dev = Flash.init(std.testing.allocator);
    defer dev.deinit();

    try dev.program(0x2000, 0x00);
    try dev.program(0x2000, 0xFF);
    try std.testing.expectEqual(@as(u8, 0x00), dev.byte(0x2000));
}

test "only an erase restores the sector" {
    var dev = Flash.init(std.testing.allocator);
    defer dev.deinit();

    try dev.program(0x4010, 0x00);
    dev.erase(0x4FFF);
    try std.testing.expectEqual(@as(u8, 0xFF), dev.byte(0x4010));
    try std.testing.expectEqual(@as(u32, 0), dev.live());
}

test "an erase reaches its own sector only" {
    var dev = Flash.init(std.testing.allocator);
    defer dev.deinit();

    try dev.program(0x0FFF, 0x00);
    try dev.program(0x1000, 0x00);
    dev.erase(0x1234);
    try std.testing.expectEqual(@as(u8, 0x00), dev.byte(0x0FFF));
    try std.testing.expectEqual(@as(u8, 0xFF), dev.byte(0x1000));
}

test "the store is sparse: a sector is held only once something is in it" {
    var dev = Flash.init(std.testing.allocator);
    defer dev.deinit();

    // Programming 0xFF changes nothing, so nothing has to be held for it.
    try dev.program(0x8000, 0xFF);
    try std.testing.expectEqual(@as(u32, 0), dev.live());
    try dev.program(0x8000, 0xF0);
    try std.testing.expectEqual(@as(u32, 1), dev.live());
    try dev.program(0x8004, 0x0F);
    try std.testing.expectEqual(@as(u32, 1), dev.live());
    try dev.program(0x9000, 0x0F);
    try std.testing.expectEqual(@as(u32, 2), dev.live());
}

test "reads and writes past the dev are erased and ignored" {
    var dev = Flash.init(std.testing.allocator);
    defer dev.deinit();

    try dev.program(part.size, 0x00);
    dev.erase(part.size + 0x1000);
    try std.testing.expectEqual(@as(u8, 0xFF), dev.byte(part.size));
    try std.testing.expectEqual(@as(u32, 0), dev.live());
}

test "reset gives back a fresh dev" {
    var dev = Flash.init(std.testing.allocator);
    defer dev.deinit();

    try dev.program(0x100, 0x00);
    try dev.program(0x5_0000, 0x00);
    dev.reset();
    try std.testing.expectEqual(@as(u32, 0), dev.live());
    try std.testing.expectEqual(@as(u8, 0xFF), dev.byte(0x100));
    try std.testing.expectEqual(@as(u8, 0xFF), dev.byte(0x5_0000));
}

test "the sector of an address is its 4 KiB block" {
    try std.testing.expectEqual(@as(u32, 0), part.sectorOf(0x0FFF));
    try std.testing.expectEqual(@as(u32, 1), part.sectorOf(0x1000));
    try std.testing.expect(part.holds(part.size - 8, 8));
    try std.testing.expect(!part.holds(part.size - 7, 8));
}

test "configured capacity changes bounds and JEDEC density together" {
    var memory = Flash.init(std.testing.allocator);
    defer memory.deinit();
    try memory.resize(1024 * 1024);
    try std.testing.expect(memory.holds(1024 * 1024 - 1, 1));
    try std.testing.expect(!memory.holds(1024 * 1024, 1));
    try std.testing.expectEqual(@as(u8, 20), memory.jedecId()[2]);
}

test "the page of an address is its 256-byte block" {
    try std.testing.expectEqual(@as(u32, 0x1000), part.pageOf(0x1000));
    try std.testing.expectEqual(@as(u32, 0x1000), part.pageOf(0x10FF));
    try std.testing.expectEqual(@as(u32, 0x1100), part.pageOf(0x1100));
}

test "a program step wraps to the start of its own page" {
    // Four bytes from 0x10FE: two at the top of the page, two back at 0x1000.
    try std.testing.expectEqual(@as(u32, 0x10FE), part.programStep(0x10FE, 0));
    try std.testing.expectEqual(@as(u32, 0x10FF), part.programStep(0x10FE, 1));
    try std.testing.expectEqual(@as(u32, 0x1000), part.programStep(0x10FE, 2));
    try std.testing.expectEqual(@as(u32, 0x1001), part.programStep(0x10FE, 3));
    // One that fits walks straight up.
    try std.testing.expectEqual(@as(u32, 0x1003), part.programStep(0x1000, 3));
}

test "a program crosses its page only when it runs past the end" {
    try std.testing.expect(!part.crossesPage(0x1000, 8));
    try std.testing.expect(!part.crossesPage(0x10F8, 8));
    try std.testing.expect(part.crossesPage(0x10F9, 8));
    try std.testing.expect(!part.crossesPage(0x10FF, 0));
}

/// A recording observer the tests attach to the dev (H3).
const Hook = struct {
    writes: [8]W = undefined,
    write_count: usize = 0,
    barriers: [4]What = undefined,
    barrier_count: usize = 0,

    const W = struct { offset: u64 = 0, pre: [0x1000]u8 = undefined, len: usize = 0 };
    const What = enum { reset, install, resize };

    const vtable = observer.Observer.VTable{ .bytes = bytes, .barrier = barrier };

    fn bytes(ctx: *anyopaque, write: observer.Write) void {
        const self: *Hook = @ptrCast(@alignCast(ctx));
        const w = &self.writes[self.write_count];
        w.offset = write.offset;
        w.len = write.pre.len;
        @memcpy(w.pre[0..write.pre.len], write.pre);
        self.write_count += 1;
    }

    fn barrier(ctx: *anyopaque, event: observer.Barrier) void {
        const self: *Hook = @ptrCast(@alignCast(ctx));
        switch (event) {
            .component => |c| {
                self.barriers[self.barrier_count] = switch (c.what) {
                    .reset => .reset,
                    .install => .install,
                    .resize => .resize,
                    else => unreachable,
                };
                self.barrier_count += 1;
            },
            else => unreachable,
        }
    }

    fn obs(self: *Hook) observer.Observer {
        return .{ .ctx = self, .vtable = &vtable };
    }
};

test "the trail hears every byte a program clears" {
    var dev = Flash.init(std.testing.allocator);
    defer dev.deinit();
    try dev.resize(0x4000);
    var hook = Hook{};
    dev.obs = hook.obs();

    try dev.program(0x1000, 0x33);
    try std.testing.expectEqual(@as(usize, 1), hook.write_count);
    try std.testing.expectEqual(@as(u64, 0x1000), hook.writes[0].offset);
    try std.testing.expectEqual(@as(usize, 1), hook.writes[0].len);
    try std.testing.expectEqual(@as(u8, 0xFF), hook.writes[0].pre[0]);
    try std.testing.expectEqual(@as(u8, 0x33), dev.byte(0x1000));

    // A program that changes nothing invents no record.
    try dev.program(0x1000, 0x33);
    try std.testing.expectEqual(@as(usize, 1), hook.write_count);
}

test "an erase records the whole sector it wipes, erased bytes included" {
    var dev = Flash.init(std.testing.allocator);
    defer dev.deinit();
    try dev.resize(0x4000);
    var hook = Hook{};
    dev.obs = hook.obs();

    try dev.program(0x2001, 0x0F);
    try dev.program(0x2FFF, 0xF0);
    hook.write_count = 0;

    dev.erase(0x2000);
    try std.testing.expectEqual(@as(usize, 1), hook.write_count);
    try std.testing.expectEqual(@as(u64, 0x2000), hook.writes[0].offset);
    try std.testing.expectEqual(@as(usize, 0x1000), hook.writes[0].len);
    try std.testing.expectEqual(@as(u8, 0xFF), hook.writes[0].pre[0]);
    try std.testing.expectEqual(@as(u8, 0x0F), hook.writes[0].pre[1]);
    try std.testing.expectEqual(@as(u8, 0xF0), hook.writes[0].pre[0xFFF]);
    try std.testing.expectEqual(@as(u8, 0xFF), dev.byte(0x2001));
}

test "a reset, a resize and an install raise barriers and keep the observer" {
    var dev = Flash.init(std.testing.allocator);
    defer dev.deinit();
    try dev.resize(0x4000);
    var hook = Hook{};
    dev.obs = hook.obs();

    dev.reset();
    try std.testing.expectEqual(@as(usize, 1), hook.barrier_count);
    try std.testing.expectEqual(Hook.What.reset, hook.barriers[0]);

    try dev.resize(0x8000);
    try std.testing.expectEqual(@as(usize, 2), hook.barrier_count);
    try std.testing.expectEqual(Hook.What.resize, hook.barriers[1]);

    var staged = Flash.init(std.testing.allocator);
    try staged.resize(0x4000);
    snapshot.install(&dev, staged);
    try std.testing.expectEqual(@as(usize, 3), hook.barrier_count);
    try std.testing.expectEqual(Hook.What.install, hook.barriers[2]);
    try std.testing.expect(dev.obs != null);
}

test "a raw restore lands past NOR semantics and records nothing" {
    var dev = Flash.init(std.testing.allocator);
    defer dev.deinit();
    try dev.resize(0x4000);
    var hook = Hook{};
    dev.obs = hook.obs();

    try dev.program(0x0, 0x00);
    const count = hook.write_count;

    dev.rawWrite(0x0, &.{0xFF});
    try std.testing.expectEqual(count, hook.write_count);
    try std.testing.expectEqual(@as(u8, 0xFF), dev.byte(0x0));
    try std.testing.expectEqual(@as(u32, 1), dev.live());
}

test {
    _ = lines;
    _ = snapshot;
}

test "zero capacity jedecId, crossesPage overflow, and OOB readSector stay safe" {
    var flash = Flash.init(std.testing.allocator);
    defer flash.deinit();
    try flash.resize(0);
    try std.testing.expectEqual(@as(u8, 0), flash.jedecId()[2]);
    try std.testing.expect(part.crossesPage(part.page_len - 1, std.math.maxInt(u32)));
    var sector: [part.sector_len]u8 = @splat(0x11);
    flash.readSector(std.math.maxInt(u32), &sector);
    try std.testing.expect(std.mem.allEqual(u8, &sector, part.erased));
    flash.erase(0);
}

test "configurable Macronix JEDEC id and 64 KiB block / chip erase work cleanly" {
    var dev = Flash.initWithJedec(std.testing.allocator, part.jedec_macronix[0], part.jedec_macronix[1]);
    defer dev.deinit();
    try std.testing.expectEqualSlices(u8, &part.jedec_macronix, &dev.jedecId());

    try dev.program(0x1_0000, 0x11);
    try dev.program(0x1_F000, 0x22);
    try dev.program(0x2_0000, 0x33);
    dev.eraseBlock(0x1_5678);
    try std.testing.expectEqual(@as(u8, 0xFF), dev.byte(0x1_0000));
    try std.testing.expectEqual(@as(u8, 0xFF), dev.byte(0x1_F000));
    try std.testing.expectEqual(@as(u8, 0x33), dev.byte(0x2_0000));

    dev.eraseChip();
    try std.testing.expectEqual(@as(u8, 0xFF), dev.byte(0x2_0000));
    try std.testing.expectEqual(@as(u32, 0), dev.live());
}
