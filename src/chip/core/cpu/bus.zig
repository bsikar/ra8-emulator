//! The memory the Zig core fetches, loads and stores through.
//!
//! The core owns no memory. It reaches whatever the run hands it through this
//! one interface: the board's RAM and peripheral bus in a real run, a flat
//! array in a test.
const touched_api = @import("memory/touched.zig");

const std = @import("std");

const bus_fault = @import("../../periph/bus_fault.zig");
const code_lines = @import("code_lines.zig");
const Gate = @import("data_gate.zig").Gate;
const Initiator = @import("memory/initiator.zig").Initiator;
const memmap = @import("../memmap.zig");
const observer = @import("memory/observer.zig");
const Peer = @import("exclusive_peer.zig").Peer;

const chip_root = @import("../../root.zig");

/// SecurityViolation: a Non-secure access the data gate refused (RA8EMU-274).
pub const Error = error{ Unmapped, SecurityViolation };

/// Fixed host-backed flash and SRAM ranges derived from the machine's
/// `MemoryMap` (RA8EMU-319, RA8EMU-1343).
pub const DirectMemory = struct {
    touched: ?*touched_api.Tracker = null,
    flash: ?[]u8 = null,
    flash_base: u32 = memmap.mram_base,
    flash_size: u32 = memmap.mram_end - memmap.mram_base,
    ns_flash_base: ?u32 = memmap.ns_mram_base,
    flash_writable: bool = true,
    sram: ?[]u8 = null,
    sram_base: u32 = memmap.sram_base,
    sram_size: u32 = memmap.sram_end - memmap.sram_base,
    ns_sram_base: ?u32 = memmap.ns_sram_base,
    sram_writable: bool = true,
    dtcm: ?[]u8 = null,
    dtcm_base: u32 = memmap.dtcm_base,
    dtcm_size: u32 = memmap.dtcm_end - memmap.dtcm_base,
    ns_dtcm_base: ?u32 = null,
    dtcm_writable: bool = true,
    enabled: bool = false,
    /// The MPU check's armed flag. While it is set every access goes through
    /// the vtable, so the board bus can ask the MPU (RA8EMU-710).
    checking: ?*const bool = null,
    /// Active when any SRAM bank is in ECC bypass mode or tracks a corrupted syndrome.
    sram_ecc_active: ?*const bool = null,
    /// The trail hook the core's fast writes feed (H2); null records nothing.
    observer: ?*const observer.Observer = null,
    /// The initiator the core's own stores carry into the trail.
    initiator: Initiator = .none,
    /// The machine's block fanout, which a fast write invalidates.
    lines: ?*const code_lines.Fanout = null,

    const Located = struct { base: u32, offset: usize, data: []u8, writable: bool };

    inline fn locate(self: *const DirectMemory, address: u32, len: usize) ?Located {
        if (self.checking) |armed| if (armed.*) return null;
        if (locatePair(
            self.dtcm,
            self.dtcm_base,
            self.dtcm_size,
            self.ns_dtcm_base,
            self.dtcm_writable,
            address,
            len,
        )) |hit| return hit;
        if (locatePair(
            self.flash,
            self.flash_base,
            self.flash_size,
            self.ns_flash_base,
            self.flash_writable,
            address,
            len,
        )) |hit| return hit;
        if (self.sram_ecc_active) |active| if (active.*) return null;
        return locatePair(
            self.sram,
            self.sram_base,
            self.sram_size,
            self.ns_sram_base,
            self.sram_writable,
            address,
            len,
        );
    }

    inline fn span(self: *const DirectMemory, address: u32, len: usize) ?[]u8 {
        const hit = self.locate(address, len) orelse return null;
        return hit.data;
    }

    inline fn read(self: *const DirectMemory, address: u32, into: []u8) bool {
        const data = self.span(address, into.len) orelse return false;
        @memcpy(into, data);
        return true;
    }

    /// A fast-path write (H2); a read-only region falls back to the vtable so
    /// the refused store raises its BusFault with BFAR.
    inline fn write(self: *const DirectMemory, address: u32, bytes: []const u8) bool {
        const hit = self.locate(address, bytes.len) orelse return false;
        if (!hit.writable) return false;
        if (self.touched) |tracker| tracker.note(hit.base, hit.offset, bytes.len);
        if (self.observer) |o| o.bytes(
            .{
                .base = hit.base,
                .offset = hit.offset,
                .initiator = self.initiator,
                .pre = hit.data,
                .new = bytes,
            },
        );
        @memcpy(hit.data, bytes);
        if (self.lines) |fan| fan.notify(address, bytes.len);
        return true;
    }

    inline fn locatePair(
        backing: ?[]u8,
        base: u32,
        size: u32,
        alias_base: ?u32,
        writable: bool,
        address: u32,
        len: usize,
    ) ?Located {
        const bytes = backing orelse return null;
        if (inSpan(base, size, address, len)) |offset| {
            if (offset <= bytes.len and len <= bytes.len - offset) {
                return .{ .base = base, .offset = offset, .data = bytes[offset..][0..len], .writable = writable };
            }
        }
        const view = alias_base orelse return null;
        if (inSpan(view, size, address, len)) |offset| {
            if (offset <= bytes.len and len <= bytes.len - offset) {
                return .{ .base = base, .offset = offset, .data = bytes[offset..][0..len], .writable = writable };
            }
        }
        return null;
    }

    inline fn inSpan(base: u32, size: u32, address: u32, len: usize) ?usize {
        if (address < base) return null;
        const offset = address - base;
        if (offset > size or len > size - offset) return null;
        return offset;
    }
};

pub const Bus = struct {
    ctx: *anyopaque,
    vtable: *const VTable,
    direct: ?*const DirectMemory = null,
    gate: ?*Gate = null,
    miss: ?*u32 = null,
    tally: ?*bus_fault.Tally = null,
    peer: ?Peer = null,
    lines: ?*code_lines.Fanout = null,
    register_state: ?RegisterState = null,

    const RegisterState = struct { ctx: *anyopaque, vtable: *const VTable };

    pub fn registers(self: Bus) Bus {
        const state = self.register_state orelse return self;
        return .{ .ctx = state.ctx, .vtable = state.vtable };
    }

    pub const VTable = struct {
        read: *const fn (ctx: *anyopaque, address: u32, into: []u8) Error!void,
        write: *const fn (ctx: *anyopaque, address: u32, bytes: []const u8) Error!void,
        latch: ?*const fn (ctx: *anyopaque, address: u32, bits: u32) Error!void = null,
        repeat: ?*const fn (ctx: *anyopaque, address: u32, len: usize, times: u64) bool = null,
        peek: ?*const fn (ctx: *anyopaque, address: u32, into: []u8) bool = null,
        allowsExec: ?*const fn (ctx: *anyopaque, address: u32, len: usize) bool = null,
        touchesPeriph: ?*const fn (ctx: *anyopaque, address: u32, len: usize) ?bool = null,
    };

    pub fn allowsExec(self: Bus, address: u32, len: usize) bool {
        const check = self.vtable.allowsExec orelse return true;
        return check(self.ctx, address, len);
    }

    pub fn touchesPeriph(self: Bus, address: u32, len: usize) ?bool {
        const check = self.vtable.touchesPeriph orelse return null;
        return check(self.ctx, address, len);
    }

    pub fn peek(self: Bus, address: u32, into: []u8) bool {
        if (self.gate) |gate| if (gate.refuses(address, into.len)) return false;
        const look = self.vtable.peek orelse return false;
        return look(self.ctx, address, into);
    }

    pub fn repeat(self: Bus, address: u32, len: usize, times: u64) bool {
        const answer = self.vtable.repeat orelse return false;
        return answer(self.ctx, address, len, times);
    }

    pub inline fn read(self: Bus, address: u32, into: []u8) Error!void {
        if (self.gate) |gate| if (gate.refuses(address, into.len)) return error.SecurityViolation;
        if (into.len != 0) if (self.direct) |memory| {
            if (memory.enabled and memory.read(address, into)) return;
        };
        return self.vtable.read(self.ctx, address, into) catch |err| self.missed(err, address);
    }

    pub inline fn write(self: Bus, address: u32, bytes: []const u8) Error!void {
        if (self.gate) |gate| if (gate.refuses(address, bytes.len)) return error.SecurityViolation;
        if (self.peer) |other| other.stored(address, bytes.len);
        if (bytes.len != 0) {
            if (self.direct) |memory| {
                if (memory.enabled and memory.write(address, bytes)) return;
            }
            if (self.lines) |fan| fan.notify(address, bytes.len);
        }
        return self.vtable.write(self.ctx, address, bytes) catch |err| self.missed(err, address);
    }

    fn missed(self: Bus, err: Error, address: u32) Error {
        if (self.miss) |at| at.* = address;
        return err;
    }

    pub fn latch(self: Bus, address: u32, bits: u32) Error!void {
        if (self.vtable.latch) |set| return set(self.ctx, address, bits);
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, try self.readWord(address) | bits, .little);
        return self.write(address, &bytes);
    }

    pub fn readHalf(self: Bus, address: u32) Error!u16 {
        var bytes: [2]u8 = undefined;
        try self.read(address, &bytes);
        return std.mem.readInt(u16, &bytes, .little);
    }

    pub fn fetchHalf(self: Bus, address: u32) Error!u16 {
        if (!self.allowsExec(address, 2)) return Error.Unmapped;
        return self.readHalf(address);
    }

    pub fn readWord(self: Bus, address: u32) Error!u32 {
        var bytes: [4]u8 = undefined;
        try self.read(address, &bytes);
        return std.mem.readInt(u32, &bytes, .little);
    }

    pub fn writeWord(self: Bus, address: u32, value: u32) Error!void {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, value, .little);
        return self.write(address, &bytes);
    }
};

const bus = @This();

const test_memmap = chip_root.core.memmap;

/// A Bus over one slice of bytes at a base address; anything outside it is
/// unmapped.
const Flat = struct {
    base: u32,
    bytes: []u8,
    reads: usize = 0,
    writes: usize = 0,

    fn view(self: *Flat) bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn span(self: *Flat, address: u32, len: usize) bus.Error![]u8 {
        if (address < self.base) return bus.Error.Unmapped;
        const at = address - self.base;
        if (at + len > self.bytes.len) return bus.Error.Unmapped;
        return self.bytes[at..][0..len];
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) bus.Error!void {
        const self: *Flat = @ptrCast(@alignCast(ctx));
        self.reads += 1;
        @memcpy(into, try self.span(address, into.len));
    }

    fn write(ctx: *anyopaque, address: u32, from: []const u8) bus.Error!void {
        const self: *Flat = @ptrCast(@alignCast(ctx));
        self.writes += 1;
        @memcpy(try self.span(address, from.len), from);
    }
};

test "halfwords and words read little-endian" {
    var bytes = [_]u8{ 0x00, 0xBF, 0xAF, 0xF3, 0x00, 0x80 };
    var flat: Flat = .{ .base = 0x0800_0000, .bytes = &bytes };
    const b = flat.view();
    try std.testing.expectEqual(@as(u16, 0xBF00), try b.readHalf(0x0800_0000));
    try std.testing.expectEqual(@as(u32, 0xF3AF_BF00), try b.readWord(0x0800_0000));
}

test "a write lands and an access outside the map fails" {
    var bytes = @as([4]u8, @splat(0));
    var flat: Flat = .{ .base = 0x2000_0000, .bytes = &bytes };
    const b = flat.view();
    try b.write(0x2000_0002, &.{ 0x34, 0x12 });
    try std.testing.expectEqual(@as(u16, 0x1234), try b.readHalf(0x2000_0002));
    try std.testing.expectError(bus.Error.Unmapped, b.readWord(0x2000_0002));
}

test "direct memory bypasses the vtable only while enabled" {
    var backing = [_]u8{ 0x11, 0x22, 0x33, 0x44 };
    var slow = [_]u8{ 0xAA, 0xBB, 0xCC, 0xDD };
    var flat: Flat = .{ .base = test_memmap.mram_base, .bytes = &slow };
    var direct: bus.DirectMemory = .{
        .flash = &backing,
        .enabled = true,
    };
    var view = flat.view();
    view.direct = &direct;

    try std.testing.expectEqual(@as(u32, 0x4433_2211), try view.readWord(flat.base));
    try std.testing.expectEqual(@as(usize, 0), flat.reads);
    try view.write(flat.base + 1, &.{ 0xFE, 0xCA });
    try std.testing.expectEqualSlices(u8, &.{ 0x11, 0xFE, 0xCA, 0x44 }, &backing);
    try std.testing.expectEqual(@as(usize, 0), flat.writes);

    try std.testing.expectError(bus.Error.Unmapped, view.readWord(test_memmap.sram_base));
    try std.testing.expectEqual(@as(usize, 1), flat.reads);

    direct.enabled = false;
    try std.testing.expectEqual(@as(u32, 0xDDCC_BBAA), try view.readWord(flat.base));
    try std.testing.expectEqual(@as(usize, 2), flat.reads);
}

test "an armed MPU check turns the direct path aside" {
    var backing = [_]u8{ 0x11, 0x22, 0x33, 0x44 };
    var slow = [_]u8{ 0xAA, 0xBB, 0xCC, 0xDD };
    var flat: Flat = .{ .base = test_memmap.mram_base, .bytes = &slow };
    var armed = true;
    var direct: bus.DirectMemory = .{ .flash = &backing, .enabled = true, .checking = &armed };
    var view = flat.view();
    view.direct = &direct;

    try view.write(flat.base, &.{0x5A});
    try std.testing.expectEqual(@as(usize, 1), flat.writes);
    try std.testing.expectEqual(@as(u8, 0x11), backing[0]);
    try std.testing.expectEqual(@as(u8, 0x5A), slow[0]);

    armed = false;
    try view.write(flat.base, &.{0x66});
    try std.testing.expectEqual(@as(usize, 1), flat.writes);
    try std.testing.expectEqual(@as(u8, 0x66), backing[0]);
}

test "a refused read or write records where it went" {
    var bytes = @as([4]u8, @splat(0));
    var flat: Flat = .{ .base = 0x2000_0000, .bytes = &bytes };
    var at: u32 = 0;
    var b = flat.view();
    b.miss = &at;
    try std.testing.expectError(bus.Error.Unmapped, b.readWord(0x3000_0000));
    try std.testing.expectEqual(@as(u32, 0x3000_0000), at);
    try std.testing.expectError(bus.Error.Unmapped, b.write(0x1000_0004, &.{0x55}));
    try std.testing.expectEqual(@as(u32, 0x1000_0004), at);
}

test "an access that lands leaves the recorded miss alone" {
    var bytes = @as([4]u8, @splat(0));
    var flat: Flat = .{ .base = 0x2000_0000, .bytes = &bytes };
    var at: u32 = 0xDEAD_BEEF;
    var b = flat.view();
    b.miss = &at;
    try b.write(0x2000_0000, &.{0x55});
    _ = try b.readWord(0x2000_0000);
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), at);
}

test "DirectMemory.inSpan rejects overflowing lengths without u64 overflow" {
    try std.testing.expectEqual(@as(?usize, null), bus.DirectMemory.inSpan(0x2200_0000, 0x1000, 0x2200_0010, std.math.maxInt(usize)));
    try std.testing.expectEqual(@as(?usize, 0x10), bus.DirectMemory.inSpan(0x2200_0000, 0x1000, 0x2200_0010, 4));
}

test {
    _ = observer;
    _ = touched_api;
}

test "direct memory accelerates DTCM reads and writes and respects MPU armed" {
    var dtcm = [_]u8{ 0x10, 0x20, 0x30, 0x40 };
    var slow = [_]u8{ 0xAA, 0xBB, 0xCC, 0xDD };
    var flat: Flat = .{ .base = test_memmap.dtcm_base, .bytes = &slow };
    var armed = false;
    var direct: bus.DirectMemory = .{
        .dtcm = &dtcm,
        .dtcm_size = dtcm.len,
        .enabled = true,
        .checking = &armed,
    };
    var view = flat.view();
    view.direct = &direct;

    try std.testing.expectEqual(@as(u32, 0x4030_2010), try view.readWord(test_memmap.dtcm_base));
    try view.writeWord(test_memmap.dtcm_base, 0x1234_5678);
    try std.testing.expectEqual(@as(usize, 0), flat.reads);
    try std.testing.expectEqual(@as(usize, 0), flat.writes);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), try view.readWord(test_memmap.dtcm_base));

    armed = true;
    try std.testing.expectEqual(@as(u32, 0xDDCC_BBAA), try view.readWord(test_memmap.dtcm_base));
    try std.testing.expectEqual(@as(usize, 1), flat.reads);
}
