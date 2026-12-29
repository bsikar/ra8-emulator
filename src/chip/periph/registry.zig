//! The peripheral window and the blocks that live in it.
//!
//! By default the RA8D2 puts every Renesas peripheral in `0x4000_0000` with a
//! Non-secure alias `0x1000_0000` above it; a machine description may instead
//! install its own `MmioWindow` list and `UnknownPolicy` on `Bus` so unmapped
//! gaps and unmodelled registers fault as the target specifies (RA8EMU-1343).
const registry_index = @import("registry_index.zig");
const snapshot = @import("ra8_snapshot");
const std = @import("std");

/// The default RA8 Secure peripheral window and Non-secure alias.
pub const base: u32 = 0x4000_0000;
pub const size: u32 = 0x1000_0000;
pub const ns_offset: u32 = 0x1000_0000;
pub const ns_base: u32 = base + ns_offset;

pub const Access = enum { read, write };
pub const Issuer = enum { cpu0, cpu1 };

pub const ResolvedMmio = struct {
    canonical: u32,
    nonsecure: bool,
};

/// Peripheral MMIO aperture, with an optional Non-secure alias window of the
/// same size that folds onto `base`.
pub const MmioWindow = struct {
    base: u32,
    size: u32,
    ns_alias: ?u32 = null,

    pub fn end(self: MmioWindow) u64 {
        return @as(u64, self.base) + self.size;
    }

    pub fn covers(self: MmioWindow, address: u32, len: usize) bool {
        const stop = @as(u64, address) + len;
        if (address >= self.base and stop <= self.end()) return true;
        const alias = self.ns_alias orelse return false;
        return address >= alias and stop <= @as(u64, alias) + self.size;
    }

    pub fn touches(self: MmioWindow, address: u32, len: usize) bool {
        if (len == 0) return false;
        const first: u64 = address;
        const stop = first + len;
        if (first < self.end() and stop > self.base) return true;
        const alias = self.ns_alias orelse return false;
        return first < @as(u64, alias) + self.size and stop > alias;
    }

    pub fn resolve(self: MmioWindow, address: u32) ?ResolvedMmio {
        if (address >= self.base and address < self.end()) {
            return .{ .canonical = address, .nonsecure = false };
        }
        const alias = self.ns_alias orelse return null;
        if (address >= alias and address < @as(u64, alias) + self.size) {
            return .{ .canonical = self.base + (address - alias), .nonsecure = true };
        }
        return null;
    }
};

pub const UnknownPolicy = enum {
    /// RA8 unmodelled-register shadow cell with alternating poll readback.
    shadow_alternating,
    /// Refuse unmodelled register accesses as unmapped (`BusFault`).
    fault,
};

const default_windows = [_]MmioWindow{
    .{ .base = base, .size = size, .ns_alias = ns_base },
};

pub const Port = struct {
    bus: *Bus,
    issuer: Issuer,

    pub fn read(self: *Port, address: u32, width: u3) u32 {
        self.bus.issuer = self.issuer;
        return self.bus.read(address, width);
    }

    pub fn write(self: *Port, address: u32, width: u3, value: u32) void {
        self.bus.issuer = self.issuer;
        self.bus.write(address, width, value);
    }
};

pub const Gate = struct {
    context: *anyopaque,
    stoppedFn: *const fn (context: *anyopaque, address: u32) bool,
    noteFn: *const fn (context: *anyopaque, address: u32, access: Access) void,

    fn drops(self: Gate, address: u32, access: Access) bool {
        if (!self.stoppedFn(self.context, address)) return false;
        self.noteFn(self.context, address, access);
        return true;
    }
};

pub const Block = struct {
    name: []const u8,
    base: u32,
    size: u32,
    context: *anyopaque,
    readFn: *const fn (context: *anyopaque, address: u32, width: u3) u32,
    writeFn: *const fn (context: *anyopaque, address: u32, width: u3, value: u32) void,
    repeatFn: ?*const fn (context: *anyopaque, address: u32, width: u3, times: u64) bool = null,
    peekFn: ?*const fn (context: *anyopaque, address: u32, width: u3) u32 = null,
    /// Optional policy hook checked after `readFn`/`writeFn` runs. Returning
    /// `true` causes `tryRead`/`tryWrite` to report the access as faulted
    /// (`null`/`false`) so callers raise a precise BusFault.
    faultFn: ?*const fn (context: *anyopaque) bool = null,
    /// True for reserved unmodelled apertures (e.g. RSIP-E50D) that capture
    /// telemetry instead of allocating shadow cells, excluded from `modelled`.
    unmodelled: bool = false,

    pub fn end(self: Block) u64 {
        return @as(u64, self.base) + self.size;
    }

    pub fn covers(self: Block, address: u32) bool {
        return address >= self.base and address < self.end();
    }
};

pub const Error = error{
    TooManyBlocks,
    OverlappingBlock,
    OutsideWindow,
};

const Cell = struct {
    value: u32 = 0,
    written: bool = false,
    reads: u32 = 0,
};

pub const Counters = struct {
    reads: u64 = 0,
    writes: u64 = 0,
    modelled: u64 = 0,
};

pub const max_blocks = 192;

pub const Bus = struct {
    blocks: [max_blocks]Block = undefined,
    count: usize = 0,
    index: registry_index.Index(Block, max_blocks) = .{},
    cells: std.AutoHashMap(u32, Cell),
    counters: Counters = .{},
    windows: []const MmioWindow = &default_windows,
    unknown: UnknownPolicy = .shadow_alternating,
    unmodelled_faults: u64 = 0,
    last_unmodelled_fault: ?u32 = null,
    gate: ?Gate = null,
    nonsecure: bool = false,
    issuer: Issuer = .cpu0,
    ports: [2]Port = undefined,
    cpu0_retired: ?*const u64 = null,
    retired_at_boundary: u64 = 0,

    pub fn init(allocator: std.mem.Allocator) Bus {
        return .{ .cells = std.AutoHashMap(u32, Cell).init(allocator) };
    }

    pub fn attachRetired(self: *Bus, retired: *const u64) void {
        self.cpu0_retired = retired;
        self.retired_at_boundary = retired.*;
    }

    pub fn detachRetired(self: *Bus) void {
        self.cpu0_retired = null;
    }

    pub fn syncBoundary(self: *Bus) void {
        if (self.cpu0_retired) |r| self.retired_at_boundary = r.*;
    }

    pub fn extraRetired(self: *const Bus) u64 {
        const r = self.cpu0_retired orelse return 0;
        return r.* -| self.retired_at_boundary;
    }

    pub fn port(self: *Bus, issuer: Issuer) *Port {
        const slot = &self.ports[@backingInt(issuer)];
        slot.* = .{ .bus = self, .issuer = issuer };
        return slot;
    }

    pub fn deinit(self: *Bus) void {
        self.cells.deinit();
    }

    pub fn inWindow(self: *const Bus, address: u32, len: usize) bool {
        for (self.windows) |window| {
            if (window.covers(address, len)) return true;
        }
        return false;
    }

    pub fn touchesWindow(self: *const Bus, address: u32, len: usize) bool {
        for (self.windows) |window| {
            if (window.touches(address, len)) return true;
        }
        return false;
    }

    pub fn resolve(self: *const Bus, address: u32) ?ResolvedMmio {
        for (self.windows) |window| {
            if (window.resolve(address)) |hit| return hit;
        }
        return null;
    }

    fn canonicalFitsWindow(self: *const Bus, start: u32, stop: u64) bool {
        for (self.windows) |window| {
            if (start >= window.base and stop <= window.end()) return true;
        }
        return false;
    }

    pub fn saveSnapshot(self: *const Bus, writer: *std.Io.Writer) !void {
        const fields = snapshot.fields;
        const keys = try self.cells.allocator.alloc(u32, self.cells.count());
        defer self.cells.allocator.free(keys);
        var iter = self.cells.keyIterator();
        var index: usize = 0;
        while (iter.next()) |key| : (index += 1) {
            keys[index] = key.*;
        }
        std.mem.sort(u32, keys, {}, std.sort.asc(u32));
        try fields.write(writer, self.counters);
        try fields.write(writer, self.nonsecure);
        try fields.write(writer, self.issuer);
        try fields.write(writer, @as(u32, @intCast(keys.len)));
        for (keys) |key| {
            try fields.write(writer, key);
            try fields.write(writer, self.cells.get(key).?);
        }
    }

    pub fn loadSnapshot(self: *Bus, payload: []const u8) !void {
        const fields = snapshot.fields;
        var cursor: fields.Cursor = .{ .bytes = payload };
        const counters = try fields.read(Counters, &cursor);
        const nonsecure = try fields.read(bool, &cursor);
        const issuer = try fields.read(Issuer, &cursor);
        const count = try fields.read(u32, &cursor);
        if (count > (payload.len - cursor.at) / 13) return error.Truncated;
        var cells = std.AutoHashMap(u32, Cell).init(self.cells.allocator);
        errdefer cells.deinit();
        var previous: ?u32 = null;
        for (0..count) |_| {
            const key = try fields.read(u32, &cursor);
            if (!self.canonicalFitsWindow(key, @as(u64, key) + 1)) return error.BadValue;
            if (previous) |last| if (key <= last) return error.BadValue;
            previous = key;
            try cells.put(key, try fields.read(Cell, &cursor));
        }
        if (!cursor.done()) return error.BadValue;
        self.cells.deinit();
        self.cells = cells;
        self.counters = counters;
        self.nonsecure = nonsecure;
        self.issuer = issuer;
    }

    pub fn add(self: *Bus, block: Block) Error!void {
        if (self.count == max_blocks) return Error.TooManyBlocks;
        if (!self.canonicalFitsWindow(block.base, block.end())) return Error.OutsideWindow;
        for (self.blocks[0..self.count]) |existing| {
            if (block.base < existing.end() and existing.base < block.end()) return Error.OverlappingBlock;
        }
        const idx: u8 = @intCast(self.count);
        self.blocks[self.count] = block;
        self.count += 1;
        if (block.size > 0) self.index.insert(block.base, idx);
    }

    pub fn blockFor(self: *Bus, address: u32) ?*Block {
        return self.index.lookup(&self.blocks, address);
    }

    pub fn tryRead(self: *Bus, address: u32, width: u3) ?u32 {
        const hit = self.resolve(address) orelse return null;
        self.counters.reads += 1;
        self.nonsecure = hit.nonsecure;
        const block = self.blockFor(hit.canonical);
        if (block == null and self.unknown == .fault) {
            self.noteUnmodelledFault(hit.canonical);
            return null;
        }
        if (self.gate) |gate| {
            if (gate.drops(hit.canonical, .read)) return 0;
        }
        if (block) |present| return self.readBlock(present, hit.canonical, width);
        const entry = self.cells.getOrPut(hit.canonical) catch return 0;
        if (!entry.found_existing) entry.value_ptr.* = .{};
        const cell = entry.value_ptr;
        if (cell.written) return mask(cell.value, width);
        cell.reads +%= 1;
        return if (cell.reads % 2 == 0) mask(0xFFFF_FFFF, width) else 0;
    }

    fn readBlock(self: *Bus, present: *const Block, canonical: u32, width: u3) ?u32 {
        if (!present.unmodelled) self.counters.modelled += 1;
        const value = present.readFn(present.context, canonical, width);
        if (present.faultFn) |fault| if (fault(present.context)) return null;
        return value;
    }

    pub fn read(self: *Bus, address: u32, width: u3) u32 {
        return self.tryRead(address, width) orelse 0;
    }

    pub fn repeat(self: *Bus, address: u32, width: u3, times: u64) bool {
        const hit = self.resolve(address) orelse return false;
        if (self.gate) |gate| if (gate.stoppedFn(gate.context, hit.canonical)) return false;
        const block = self.blockFor(hit.canonical) orelse return false;
        const answer = block.repeatFn orelse return false;
        self.nonsecure = hit.nonsecure;
        if (!answer(block.context, hit.canonical, width, times)) return false;
        self.counters.reads += times;
        self.counters.modelled += times;
        return true;
    }

    pub fn peek(self: *Bus, address: u32, width: u3) ?u32 {
        const hit = self.resolve(address) orelse return null;
        const block = self.blockFor(hit.canonical);
        if (block == null and self.unknown == .fault) return null;
        if (self.gate) |gate| if (gate.stoppedFn(gate.context, hit.canonical)) return 0;
        if (block) |present| {
            const look = present.peekFn orelse return null;
            return look(present.context, hit.canonical, width);
        }
        const cell = self.cells.get(hit.canonical) orelse return null;
        return if (cell.written) mask(cell.value, width) else null;
    }

    pub fn tryWrite(self: *Bus, address: u32, width: u3, value: u32) bool {
        const hit = self.resolve(address) orelse return false;
        self.counters.writes += 1;
        self.nonsecure = hit.nonsecure;
        const block = self.blockFor(hit.canonical);
        if (block == null and self.unknown == .fault) {
            self.noteUnmodelledFault(hit.canonical);
            return false;
        }
        if (self.gate) |gate| {
            if (gate.drops(hit.canonical, .write)) return true;
        }
        if (block) |present| {
            if (!present.unmodelled) self.counters.modelled += 1;
            present.writeFn(present.context, hit.canonical, width, value);
            if (present.faultFn) |fault| if (fault(present.context)) return false;
            return true;
        }
        const entry = self.cells.getOrPut(hit.canonical) catch return true;
        if (!entry.found_existing) entry.value_ptr.* = .{};
        entry.value_ptr.value = mask(value, width);
        entry.value_ptr.written = true;
        return true;
    }

    pub fn write(self: *Bus, address: u32, width: u3, value: u32) void {
        _ = self.tryWrite(address, width, value);
    }

    fn noteUnmodelledFault(self: *Bus, address: u32) void {
        self.unmodelled_faults +%= 1;
        self.last_unmodelled_fault = address;
    }

    pub fn unmodelledAddresses(self: *const Bus) usize {
        return self.cells.count();
    }
};

pub fn canonicalize(address: u32) u32 {
    if (address >= ns_base and address < ns_base +% size) return address - ns_offset;
    return address;
}

fn mask(value: u32, width: u3) u32 {
    return switch (width) {
        1 => value & 0xFF,
        2 => value & 0xFFFF,
        else => value,
    };
}

test "an unwritten register alternates so a ready-bit poll completes" {
    var bus = test_Bus.init(std.testing.allocator);
    defer bus.deinit();
    const status = test_base + 0x1234;
    try std.testing.expectEqual(@as(u32, 0), bus.read(status, 4));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), bus.read(status, 4));
    try std.testing.expectEqual(@as(u32, 0), bus.read(status, 4));
}

test "a written register reads back, masked to the access width" {
    var bus = test_Bus.init(std.testing.allocator);
    defer bus.deinit();
    const control = test_base + 0x2000;
    bus.write(control, 4, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), bus.read(control, 4));
    try std.testing.expectEqual(@as(u32, 0xEF), bus.read(control, 1));
    bus.write(control, 2, 0xFFFF_1234);
    try std.testing.expectEqual(@as(u32, 0x1234), bus.read(control, 4));
}

test "the Non-secure alias and the Secure window are one model" {
    var bus = test_Bus.init(std.testing.allocator);
    defer bus.deinit();
    bus.write(test_base + 0x40, 4, 0xA5A5_0001);
    try std.testing.expectEqual(@as(u32, 0xA5A5_0001), bus.read(test_ns_base + 0x40, 4));
    try std.testing.expectEqual(@as(u32, 1), bus.unmodelledAddresses());
}

test "a registered block answers for its own range and nothing else" {
    var bus = test_Bus.init(std.testing.allocator);
    defer bus.deinit();
    var model = TestBlock{};
    try bus.add(model.descriptor(test_base + 0x8000, 0x1000));

    try std.testing.expectEqual(test_base + 0x8010, bus.read(test_base + 0x8010, 4));
    try std.testing.expectEqual(@as(u32, 1), model.hits);
    bus.write(test_ns_base + 0x8010, 4, 0x55);
    try std.testing.expectEqual(@as(u32, 0x55), model.last);

    _ = bus.read(test_base + 0x9000, 4);
    try std.testing.expectEqual(@as(u32, 1), model.hits);
    try std.testing.expectEqual(@as(u32, 2), bus.counters.modelled);
}

test "blocks are disjoint and inside the window" {
    var bus = test_Bus.init(std.testing.allocator);
    defer bus.deinit();
    var first = TestBlock{};
    var second = TestBlock{};
    try bus.add(first.descriptor(test_base + 0x8000, 0x1000));
    try std.testing.expectError(test_Error.OverlappingBlock, bus.add(second.descriptor(test_base + 0x8800, 0x1000)));
    try std.testing.expectError(test_Error.OutsideWindow, bus.add(second.descriptor(0x2000_0000, 0x1000)));
}

/// A block that writes down whose access it was served, read off the bus.
const Witness = struct {
    bus: *test_Bus,
    seen: ?mod.Issuer = null,

    fn read(context: *anyopaque, address: u32, width: u3) u32 {
        _ = address;
        _ = width;
        const self: *Witness = @ptrCast(@alignCast(context));
        self.seen = self.bus.issuer;
        return 0;
    }

    fn write(context: *anyopaque, address: u32, width: u3, value: u32) void {
        _ = address;
        _ = width;
        _ = value;
        const self: *Witness = @ptrCast(@alignCast(context));
        self.seen = self.bus.issuer;
    }
};

test "each core's port stamps its own issuer on the access" {
    var bus = test_Bus.init(std.testing.allocator);
    defer bus.deinit();
    var witness = Witness{ .bus = &bus };
    try bus.add(.{
        .name = "witness",
        .base = test_base,
        .size = 0x10,
        .context = &witness,
        .readFn = Witness.read,
        .writeFn = Witness.write,
    });
    try std.testing.expectEqual(mod.Issuer.cpu0, bus.issuer);
    bus.port(.cpu1).write(test_base, 4, 1);
    try std.testing.expectEqual(mod.Issuer.cpu1, witness.seen.?);
    _ = bus.port(.cpu0).read(test_base, 4);
    try std.testing.expectEqual(mod.Issuer.cpu0, witness.seen.?);
    try std.testing.expect(bus.port(.cpu1).bus == &bus);
}

/// A block that keeps a peek: every peek answers `kept`, and reads count.
const PeekBlock = struct {
    inner: TestBlock = .{},
    kept: u32 = 0x0000_00FF,

    fn peek(context: *anyopaque, address: u32, width: u3) u32 {
        _ = address;
        _ = width;
        const self: *PeekBlock = @ptrCast(@alignCast(context));
        return self.kept;
    }
};

test "a block without a peek leaves the word unreadable and counts nothing" {
    var bus = test_Bus.init(std.testing.allocator);
    defer bus.deinit();
    var block = TestBlock{};
    try bus.add(block.descriptor(test_base, 0x100));
    try std.testing.expectEqual(@as(?u32, null), bus.peek(test_base + 4, 4));
    try std.testing.expectEqual(@as(u32, 0), block.hits);
    try std.testing.expectEqual(@as(u64, 0), bus.counters.reads);
}

test "a block's peek answers without a read reaching the block" {
    var bus = test_Bus.init(std.testing.allocator);
    defer bus.deinit();
    var block = PeekBlock{};
    var described = block.inner.descriptor(test_base, 0x100);
    described.context = &block;
    described.peekFn = PeekBlock.peek;
    try bus.add(described);
    try std.testing.expectEqual(@as(?u32, 0xFF), bus.peek(test_base + 4, 4));
    try std.testing.expectEqual(@as(u32, 0), block.inner.hits);
    try std.testing.expectEqual(@as(u64, 0), bus.counters.reads);
}

test "an unmodelled register peeks what was written and nothing before" {
    var bus = test_Bus.init(std.testing.allocator);
    defer bus.deinit();
    const at = test_base + 0x40;
    try std.testing.expectEqual(@as(?u32, null), bus.peek(at, 4));
    // The peek left the ready-bit alternation where it was: first read 0.
    try std.testing.expectEqual(@as(u32, 0), bus.read(at, 4));
    bus.write(at, 4, 0x1234_5678);
    try std.testing.expectEqual(@as(?u32, 0x1234_5678), bus.peek(at, 4));
    try std.testing.expectEqual(@as(?u32, 0x78), bus.peek(at, 1));
}

fn snapshotOf(bus: *const test_Bus) !std.Io.Writer.Allocating {
    var out = std.Io.Writer.Allocating.init(std.testing.allocator);
    errdefer out.deinit();
    try bus.saveSnapshot(&out.writer);
    return out;
}

test "a registry snapshot is ordered by address and a refused one changes nothing" {
    const addresses = [_]u32{ test_base + 0x9000, test_base + 0x2000, test_base + 0x5004 };
    var first = test_Bus.init(std.testing.allocator);
    defer first.deinit();
    var second = test_Bus.init(std.testing.allocator);
    defer second.deinit();
    for (addresses, 0..) |address, index| {
        first.write(address, 4, @intCast(index + 1));
    }
    for (0..addresses.len) |back| {
        second.write(addresses[addresses.len - 1 - back], 4, @intCast(addresses.len - back));
    }
    _ = first.read(test_base + 0x7000, 4);
    _ = second.read(test_base + 0x7000, 4);
    var saved = try snapshotOf(&first);
    defer saved.deinit();
    var other = try snapshotOf(&second);
    defer other.deinit();
    try std.testing.expectEqualSlices(u8, saved.written(), other.written());

    var target = test_Bus.init(std.testing.allocator);
    defer target.deinit();
    target.write(test_base + 0x100, 4, 9);
    var before = try snapshotOf(&target);
    defer before.deinit();
    const swapped = try std.testing.allocator.dupe(u8, saved.written());
    defer std.testing.allocator.free(swapped);
    std.mem.swap([13]u8, swapped[swapped.len - 26 ..][0..13], swapped[swapped.len - 13 ..][0..13]);
    try std.testing.expect(std.meta.isError(target.loadSnapshot(swapped)));
    try std.testing.expect(std.meta.isError(target.loadSnapshot(saved.written()[0 .. saved.written().len - 1])));
    var unchanged = try snapshotOf(&target);
    defer unchanged.deinit();
    try std.testing.expectEqualSlices(u8, before.written(), unchanged.written());

    try target.loadSnapshot(saved.written());
    var loaded = try snapshotOf(&target);
    defer loaded.deinit();
    try std.testing.expectEqualSlices(u8, saved.written(), loaded.written());
    try std.testing.expectEqual(@as(u32, 2), target.read(test_base + 0x2000, 4));
}

fn gateAllStopped(_: *anyopaque, _: u32) bool {
    return true;
}

fn gateNoop(_: *anyopaque, _: u32, _: mod.Access) void {}

test "fault unknown policy faults unmapped gated addresses before the module-stop gate" {
    var dummy: u8 = 0;
    var bus = test_Bus.init(std.testing.allocator);
    defer bus.deinit();
    bus.unknown = .fault;
    bus.gate = .{ .context = &dummy, .stoppedFn = gateAllStopped, .noteFn = gateNoop };
    var block = TestBlock{};
    try bus.add(block.descriptor(test_base + 0x1000, 0x100));

    try std.testing.expectEqual(@as(?u32, 0), bus.tryRead(test_base + 0x1004, 4));
    try std.testing.expect(bus.tryWrite(test_base + 0x1004, 4, 1));
    try std.testing.expectEqual(@as(?u32, null), bus.tryRead(test_base + 0x2000, 4));
    try std.testing.expectEqual(@as(?u32, null), bus.peek(test_base + 0x2000, 4));
    try std.testing.expect(!bus.tryWrite(test_base + 0x2000, 4, 1));
    try std.testing.expectEqual(@as(u64, 2), bus.unmodelled_faults);
    try std.testing.expectEqual(@as(?u32, test_base + 0x2000), bus.last_unmodelled_fault);
    try std.testing.expectEqual(@as(usize, 0), bus.unmodelledAddresses());
}

const mod = @This();

const test_Block = mod.Block;

const test_Bus = mod.Bus;

const test_Error = mod.Error;

const test_base = mod.base;

const test_ns_base = mod.ns_base;

const TestBlock = struct {
    hits: u32 = 0,
    last: u32 = 0,

    fn read(context: *anyopaque, address: u32, width: u3) u32 {
        _ = width;
        const self: *TestBlock = @ptrCast(@alignCast(context));
        self.hits += 1;
        return address;
    }

    fn write(context: *anyopaque, address: u32, width: u3, value: u32) void {
        _ = address;
        _ = width;
        const self: *TestBlock = @ptrCast(@alignCast(context));
        self.last = value;
    }

    fn descriptor(self: *TestBlock, at: u32, span: u32) test_Block {
        return .{
            .name = "test",
            .base = at,
            .size = span,
            .context = self,
            .readFn = read,
            .writeFn = write,
        };
    }
};

test "sorted block index and MRU lookup match out-of-order blocks and gaps" {
    var bus = test_Bus.init(std.testing.allocator);
    defer bus.deinit();
    var b_high = TestBlock{};
    var b_low = TestBlock{};
    var b_mid = TestBlock{};
    var b_empty = TestBlock{};

    try bus.add(b_high.descriptor(test_base + 0x8000, 0x100));
    try bus.add(b_low.descriptor(test_base + 0x1000, 0x200));
    try bus.add(b_mid.descriptor(test_base + 0x4000, 0x100));
    try bus.add(b_empty.descriptor(test_base + 0x6000, 0));

    // Insertion order in `blocks` stays intact for listing/metrics callers.
    try std.testing.expectEqual(test_base + 0x8000, bus.blocks[0].base);
    try std.testing.expectEqual(test_base + 0x1000, bus.blocks[1].base);
    try std.testing.expectEqual(test_base + 0x4000, bus.blocks[2].base);

    // Gap misses: below lowest, between blocks, on zero-size block, above highest.
    try std.testing.expect(bus.blockFor(test_base + 0x0FFC) == null);
    try std.testing.expect(bus.blockFor(test_base + 0x1200) == null);
    try std.testing.expect(bus.blockFor(test_base + 0x6000) == null);
    try std.testing.expect(bus.blockFor(test_base + 0x8100) == null);

    // Hits populate and switch MRU across start/end edges.
    try std.testing.expectEqual(test_base + 0x4000, bus.blockFor(test_base + 0x4000).?.base);
    try std.testing.expectEqual(test_base + 0x4000, bus.blockFor(test_base + 0x40FF).?.base);
    try std.testing.expectEqual(test_base + 0x1000, bus.blockFor(test_base + 0x11FF).?.base);
    try std.testing.expectEqual(test_base + 0x8000, bus.blockFor(test_base + 0x8004).?.base);
    try std.testing.expectEqual(test_base + 0x8000, bus.blockFor(test_base + 0x80FC).?.base);
}

test "unwritten register read counter wraps cleanly on u32 overflow while keeping alternation" {
    var bus = test_Bus.init(std.testing.allocator);
    defer bus.deinit();
    const status = test_base + 0x1238;
    try bus.cells.put(status, .{ .reads = std.math.maxInt(u32) });

    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), bus.read(status, 4));
    try std.testing.expectEqual(@as(u32, 0), bus.cells.get(status).?.reads);
    try std.testing.expectEqual(@as(u32, 0), bus.read(status, 4));
    try std.testing.expectEqual(@as(u32, 1), bus.cells.get(status).?.reads);
}

test {
    _ = registry_index;
}
