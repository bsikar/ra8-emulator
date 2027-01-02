//! The guest-memory section of a snapshot (RA8EMU-659): every region a
//! memory.store.Store owns, and each window it mapped outside memmap.
//!
//! WHAT A STORE OWNS IS WHAT IT SAVES. A Non-secure view is the same bytes
//! as the region it views, and a second core borrows the shared SRAM and
//! SDRAM from the first, so neither is owned and neither is saved twice.
//!
//! ONLY NON-ZERO PAGES ARE WRITTEN. A fresh store is zeroed (store.zig), so
//! a page left out reads back as zero; SDRAM has the board profile's size.
//!
//! Layout: a region count, then per region its base, length, how many pages
//! follow, and each page as its offset and bytes.
const std = @import("std");

const external = @import("../external/memory.zig");
const external_backing = @import("../external/backing.zig");
const fields = @import("ra8_snapshot").fields;
const file = @import("ra8_snapshot").file;
const machine_memory = @import("ra8_chip").core.machine.memory;
const memmap = @import("ra8_chip").core.memmap;
const nor_flash = @import("ra8_components").nor_flash;
const store_mod = @import("ra8_chip").core.cpu.memory.store;

pub const Store = store_mod.Store;
pub const page: u32 = 0x1000;
pub const FabricState = ?external.State;

pub const Error = fields.Error || error{ Unbacked, SizeMismatch, LayoutMismatch, OutOfMemory };

/// Writes the memory section of `store`.
pub fn save(store: *const Store, writer: anytype) !void {
    return saveAs(store, .memory, writer);
}

pub fn saveAs(store: *const Store, kind: file.Kind, writer: anytype) !void {
    var live: LiveCounts = @splat(0);
    try file.writeSectionHeader(writer, kind, try payloadLen(store, &live));
    try writer.writeInt(u32, regionCount(store), .little);
    const fixed_count = @min(store.map_desc.regions.len, machine_memory.max_regions);
    for (store.map_desc.regions[0..fixed_count], 0..) |entry, index| {
        if (!store.owned[index]) continue;
        try saveRegion(entry.base, store.pages[index].?, live[index], writer);
    }
    if (store.owns_port) try saveSdramRegion(store, live[machine_memory.max_regions], writer);
    for (store.extra.windows, 0..) |held, index| {
        const window = held orelse continue;
        try saveRegion(window.base, window.bytes, live[machine_memory.max_regions + 1 + index], writer);
    }
    const state: ?external.State = if (external_backing.fabricOf(store)) |fabric| fabric.state() else null;
    try fields.write(writer, state);
}

/// The fabric section: the external memory fabric's timing state alone,
/// for a save that leaves the guest bytes out.
pub fn saveFabric(store: *const Store, writer: anytype) !void {
    const state: ?external.State = if (external_backing.fabricOf(store)) |fabric| fabric.state() else null;
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try fields.write(&counter.writer, state);
    try file.writeSectionHeader(writer, .fabric, counter.fullCount());
    try fields.write(writer, state);
}

/// Reads and checks a fabric section against `store`'s fabric.
pub fn prepareFabric(store: *const Store, bytes: []const u8) !?external.State {
    const section = try file.Reader.find(bytes, .fabric) orelse return error.Missing;
    var cursor: fields.Cursor = .{ .bytes = section.payload };
    const state = try fields.read(?external.State, &cursor);
    if (!cursor.done()) return Error.Truncated;
    const fabric = external_backing.fabricOf(store);
    if ((state != null) != (fabric != null)) return Error.LayoutMismatch;
    if (state) |saved| if (!std.meta.eql(saved.config, fabric.?.layout.config)) return Error.LayoutMismatch;
    return state;
}

/// Puts a prepared fabric state back.
pub fn commitFabric(store: *Store, state: ?external.State) void {
    if (state) |saved| external_backing.fabricOf(store).?.restore(saved);
}

/// Fills `store`, freshly made, from a memory section's payload.
pub fn load(store: *Store, payload: []const u8) Error!void {
    var staged = try prepare(store, payload);
    defer staged.deinit();
    staged.commit(store);
}

pub const Prepared = struct {
    payload: []const u8,
    extra: @TypeOf(@as(Store, .{}).extra) = .{},
    fabric_state: ?external.State = null,

    pub fn deinit(self: *Prepared) void {
        self.extra.deinit();
    }

    /// All parsing and window allocation completed before this point.
    pub fn commit(self: *Prepared, store: *Store) void {
        store.barrier(.snapshot_load);
        for (store.pages, store.owned) |held, mine| {
            if (mine) if (held) |bytes| @memset(bytes, 0);
        }
        if (store.owns_port) clearSdram(store);
        store.extra.deinit();
        store.extra = self.extra;
        self.extra = .{};
        apply(store, self.payload, self.fabric_state);
        store.notifyCodeRanges();
    }
};

fn clearSdram(store: *Store) void {
    const sdram = store.port.?.sdram;
    if (!store.sdram_demand_zero or sdram.len > 128 * 1024 * 1024) {
        @memset(sdram, 0);
        return;
    }
    var it = store.sdram_resident.iterator(.{});
    while (it.next()) |p| {
        const offset = p * page;
        if (offset >= sdram.len) break;
        @memset(sdram[offset..@min(offset + page, sdram.len)], 0);
    }
    store.sdram_resident = .empty;
}

/// Keep page bytes borrowed from the file; only new window allocations are
/// owned by the preparation. Fixed backing is never changed during parsing.
pub fn prepare(store: *const Store, payload: []const u8) Error!Prepared {
    try validate(store, payload);
    var staged: Prepared = .{ .payload = payload };
    errdefer staged.deinit();
    var scratch = store.*;
    scratch.extra = .{};
    var at: usize = 0;
    const count = try int(payload, &at);
    for (0..count) |_| {
        const base = try int(payload, &at);
        const len = try int(payload, &at);
        _ = try backing(&scratch, base, len);
        staged.extra = scratch.extra;
        const pages = try int(payload, &at);
        for (0..pages) |_| {
            const offset = try int(payload, &at);
            at += @min(page, len - offset);
        }
    }
    var cursor: fields.Cursor = .{ .bytes = payload, .at = at };
    staged.fabric_state = try fields.read(?external.State, &cursor);
    return staged;
}

fn apply(store: *Store, payload: []const u8, fabric_state: ?external.State) void {
    var at: usize = 0;
    const count = readValidatedInt(payload, &at);
    for (0..count) |_| {
        applyRegion(store, payload, &at);
    }
    if (fabric_state) |saved| external_backing.fabricOf(store).?.restore(saved);
}

fn applyRegion(store: *Store, payload: []const u8, at: *usize) void {
    const base = readValidatedInt(payload, at);
    const len = readValidatedInt(payload, at);
    const bytes = existingBacking(store, base, len);
    const pages = readValidatedInt(payload, at);
    const is_sdram = base == store.sdramBase();
    for (0..pages) |_| {
        const offset = readValidatedInt(payload, at);
        const size = @min(page, len - offset);
        @memcpy(bytes[offset..][0..size], payload[at.*..][0..size]);
        if (is_sdram) store.noteSdramResident(offset, size);
        at.* += size;
    }
}

fn readValidatedInt(payload: []const u8, at: *usize) u32 {
    std.debug.assert(payload.len - at.* >= 4);
    defer at.* += 4;
    return std.mem.readInt(u32, payload[at.*..][0..4], .little);
}

fn existingBacking(store: *Store, base: u32, len: u32) []u8 {
    if (fixedBacking(store, base)) |bytes| return bytes;
    return store.extra.locateRawMut(base, len).?.bytes;
}

pub fn validate(store: *const Store, payload: []const u8) Error!void {
    var at: usize = 0;
    const count = try int(payload, &at);
    if (count > store.pages.len + store.extra.windows.len + 1) return Error.BadValue;
    var bases: [machine_memory.max_regions + 33]u32 = undefined;
    var seen: SeenRegions = .{};
    for (0..count) |index| {
        try validateOne(store, payload, &at, bases[0 .. index + 1], &seen);
    }
    for (store.owned, seen.fixed) |mine, ok| if (mine and !ok) return Error.Unbacked;
    if (store.owns_port and !seen.sdram) return Error.Unbacked;
    try validateTail(store, payload, at);
}

const SeenRegions = struct { fixed: [machine_memory.max_regions]bool = @splat(false), sdram: bool = false };

fn validateOne(store: *const Store, payload: []const u8, at: *usize, bases: []u32, seen: *SeenRegions) Error!void {
    const base = try int(payload, at);
    const len = try int(payload, at);
    if (len == 0 or @as(u64, base) + len > 0x1_0000_0000) return Error.BadValue;
    for (bases[0 .. bases.len - 1]) |previous| {
        if (previous == base) return Error.BadValue;
    }
    bases[bases.len - 1] = base;
    try checkRegionSlot(store, base, len, seen);
    try validatePages(payload, at, len);
}

fn checkRegionSlot(store: *const Store, base: u32, len: u32, seen: *SeenRegions) Error!void {
    if (fixedBacking(store, base)) |bytes| {
        if (bytes.len != len) return Error.SizeMismatch;
        const slot = store.map_desc.indexOf(base).?;
        const port_sdram = base == store.sdramBase() and store.owns_port;
        if (!store.owned[slot] and !port_sdram) return Error.Unbacked;
        seen.fixed[slot] = true;
        if (base == store.sdramBase()) seen.sdram = true;
        return;
    }
    if (store.map_desc.overlapsFixed(base, len)) return Error.Unbacked;
}

fn validatePages(payload: []const u8, at: *usize, len: u32) Error!void {
    const pages = try int(payload, at);
    var previous: ?u32 = null;
    for (0..pages) |_| {
        const offset = try int(payload, at);
        if (offset >= len or offset % page != 0) return Error.BadValue;
        if (previous) |last| if (offset <= last) return Error.BadValue;
        previous = offset;
        const size = @min(page, len - offset);
        if (payload.len - at.* < size) return Error.Truncated;
        at.* += size;
    }
}

fn validateTail(store: *const Store, payload: []const u8, at: usize) Error!void {
    var cursor: fields.Cursor = .{ .bytes = payload, .at = at };
    const state = try fields.read(?external.State, &cursor);
    if ((state != null) != (external_backing.fabricOf(store) != null)) return Error.LayoutMismatch;
    if (state) |saved| {
        if (!std.meta.eql(saved.config, external_backing.fabricOf(store).?.layout.config)) return Error.LayoutMismatch;
    }
    if (!cursor.done()) return Error.Truncated;
}

fn fixedBacking(store: *const Store, base: u32) ?[]u8 {
    const index = store.map_desc.indexOf(base) orelse return null;
    return store.pages[index];
}

fn writeRegionHeader(writer: anytype, base: u32, len: usize, live: u32) !void {
    try writer.writeInt(u32, base, .little);
    try writer.writeInt(u32, @intCast(len), .little);
    try writer.writeInt(u32, live, .little);
}

fn saveRegion(base: u32, bytes: []const u8, live: u32, writer: anytype) !void {
    try writeRegionHeader(writer, base, bytes.len, live);
    var left: u32 = live;
    var offset: usize = 0;
    while (left > 0 and offset < bytes.len) : (offset += page) {
        const chunk = bytes[offset..@min(offset + page, bytes.len)];
        if (zero(chunk)) continue;
        try writer.writeInt(u32, @intCast(offset), .little);
        try writer.writeAll(chunk);
        left -= 1;
    }
}

/// The host bytes a saved region goes back into, mapping a window outside
/// memmap the way its peripheral did at attach.
fn backing(store: *Store, base: u32, len: u32) Error![]u8 {
    if (store.map_desc.indexOf(base)) |index| {
        const bytes = store.pages[index] orelse return Error.Unbacked;
        if (bytes.len != len) return Error.SizeMismatch;
        return bytes;
    }
    if (store.extra.locateRaw(base, len) == null) {
        store.map(base, len) catch |err| return switch (err) {
            error.OutOfMemory => Error.OutOfMemory,
            else => Error.Unbacked,
        };
    }
    return (store.extra.locateRawMut(base, len) orelse return Error.Unbacked).bytes;
}

const LiveCounts = [machine_memory.max_regions + 1 + @as(Store, .{}).extra.windows.len]u32;

fn payloadLen(store: *const Store, live: *LiveCounts) std.Io.Writer.Error!u64 {
    var len: u64 = 4;
    const fixed_count = @min(store.map_desc.regions.len, machine_memory.max_regions);
    for (0..fixed_count) |index| {
        if (store.owned[index]) len += regionLen(store.pages[index].?, &live[index]);
    }
    if (store.owns_port) len += sdramRegionLen(store, &live[machine_memory.max_regions]);
    for (store.extra.windows, 0..) |held, index| {
        if (held) |window| len += regionLen(window.bytes, &live[machine_memory.max_regions + 1 + index]);
    }
    len += try stateLen(store);
    return len;
}

fn sdramTrackedSet(store: *const Store, bytes_len: usize) ?*const @TypeOf(store.sdram_resident) {
    if (store.sdram_demand_zero and bytes_len <= 128 * 1024 * 1024) return store.sdramResident();
    const tracker = store.touches();
    return if (tracker.valid) &tracker.sdram else null;
}

fn sdramRegionLen(store: *const Store, live: *u32) u64 {
    const bytes = store.region(store.sdramBase()).?;
    const set = sdramTrackedSet(store, bytes.len) orelse return regionLen(bytes, live);
    var len: u64 = 12;
    live.* = 0;
    var it = set.iterator(.{});
    while (it.next()) |p| {
        const offset = p * page;
        if (offset >= bytes.len) break;
        const chunk = bytes[offset..@min(offset + page, bytes.len)];
        if (!zero(chunk)) {
            len += 4 + chunk.len;
            live.* += 1;
        }
    }
    return len;
}

fn saveSdramRegion(store: *const Store, live: u32, writer: anytype) !void {
    const sdram_base = store.sdramBase();
    const bytes = store.region(sdram_base).?;
    const set = sdramTrackedSet(store, bytes.len) orelse return saveRegion(sdram_base, bytes, live, writer);
    try writeRegionHeader(writer, sdram_base, bytes.len, live);
    if (live == 0) return;
    var left: u32 = live;
    var it = set.iterator(.{});
    while (left > 0) {
        const p = it.next() orelse break;
        const offset = p * page;
        if (offset >= bytes.len) break;
        const chunk = bytes[offset..@min(offset + page, bytes.len)];
        if (zero(chunk)) continue;
        try writer.writeInt(u32, @intCast(offset), .little);
        try writer.writeAll(chunk);
        left -= 1;
    }
}

fn stateLen(store: *const Store) std.Io.Writer.Error!u64 {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    const state: ?external.State = if (external_backing.fabricOf(store)) |fabric| fabric.state() else null;
    try fields.write(&counter.writer, state);
    return counter.fullCount();
}

fn regionLen(bytes: []const u8, live: *u32) u64 {
    var len: u64 = 12;
    live.* = 0;
    var offset: usize = 0;
    while (offset < bytes.len) : (offset += page) {
        const chunk = bytes[offset..@min(offset + page, bytes.len)];
        if (!zero(chunk)) {
            len += 4 + chunk.len;
            live.* += 1;
        }
    }
    return len;
}

fn regionCount(store: *const Store) u32 {
    var count: u32 = 0;
    for (store.owned) |mine| {
        count += @intFromBool(mine);
    }
    count += @intFromBool(store.owns_port);
    for (store.extra.windows) |held| {
        count += @intFromBool(held != null);
    }
    return count;
}

/// Tests every byte, including unaligned input and a partial final block.
fn zero(bytes: []const u8) bool {
    var at: usize = 0;
    while (bytes.len - at >= 32) : (at += 32) {
        const block: @Vector(32, u8) = bytes[at..][0..32].*;
        if (@reduce(.Or, block) != 0) return false;
    }
    return std.mem.allEqual(u8, bytes[at..], 0);
}

fn int(payload: []const u8, at: *usize) Error!u32 {
    if (payload.len - at.* < 4) return Error.Truncated;
    return readValidatedInt(payload, at);
}

test "zero page detection covers unaligned input, tails and every nonzero position" {
    var buf: [page + 33]u8 = @splat(0);
    for (0..32) |offset| {
        for (0..101) |which| {
            const len: usize = switch (which) {
                0...95 => which,
                96 => 127,
                97 => 128,
                98 => page - 1,
                99 => page,
                else => page + 1,
            };
            const bytes = buf[offset..][0..len];
            try std.testing.expect(zero(bytes));
            for (0..len) |at| {
                bytes[at] = @as(u8, 1) << @intCast(at % 8);
                try std.testing.expect(!zero(bytes));
                bytes[at] = 0;
            }
            @memset(bytes, 0xff);
            try std.testing.expectEqual(len == 0, zero(bytes));
            @memset(bytes, 0);
        }
    }
}

const test_window_base: u32 = 0x9000_0000;

fn testPut(store: *Store, address: u32, text: []const u8) void {
    store.write(.none, address, text) catch |err| @panic(@errorName(err));
}

fn testSnapshot(store: *const Store, list: *std.Io.Writer.Allocating) !void {
    try file.writeHeader(&list.writer);
    try save(store, &list.writer);
}

fn testRestore(bytes: []const u8) !Store {
    var store = try Store.init(null);
    errdefer store.deinit();
    const section = (try file.Reader.find(bytes, .memory)).?;
    try load(&store, section.payload);
    return store;
}

// Independent format oracle: builds page records before their region header,
// rather than sharing the production sizing/counting pass or zero helper.
fn testEncodeRegionOracle(base: u32, bytes: []const u8, writer: *std.Io.Writer) !void {
    var pages = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer pages.deinit();
    var count: u32 = 0;
    var offset: usize = 0;
    while (offset < bytes.len) : (offset += page) {
        const chunk = bytes[offset..@min(offset + page, bytes.len)];
        if (std.mem.allEqual(u8, chunk, 0)) continue;
        try pages.writer.writeInt(u32, @intCast(offset), .little);
        try pages.writer.writeAll(chunk);
        count += 1;
    }
    try writer.writeInt(u32, base, .little);
    try writer.writeInt(u32, @intCast(bytes.len), .little);
    try writer.writeInt(u32, count, .little);
    try writer.writeAll(pages.written());
}

fn testExpectWireEncoding(store: *const Store, kind: file.Kind) !void {
    var payload = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer payload.deinit();
    var count: u32 = @intFromBool(store.owns_port);
    for (store.owned) |owned| {
        count += @intFromBool(owned);
    }
    for (store.extra.windows) |held| {
        count += @intFromBool(held != null);
    }
    try payload.writer.writeInt(u32, count, .little);
    for (store.map_desc.regions, 0..) |entry, index| {
        if (store.owned[index]) try testEncodeRegionOracle(entry.base, store.pages[index].?, &payload.writer);
    }
    if (store.owns_port) try testEncodeRegionOracle(memmap.sdram_base, store.region(memmap.sdram_base).?, &payload.writer);
    for (store.extra.windows) |held| {
        if (held) |window| try testEncodeRegionOracle(window.base, window.bytes, &payload.writer);
    }
    const state: FabricState = if (external_backing.fabricOf(store)) |fabric| fabric.state() else null;
    try fields.write(&payload.writer, state);
    var expected = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer expected.deinit();
    try file.writeSectionHeader(&expected.writer, kind, payload.written().len);
    try expected.writer.writeAll(payload.written());
    var actual = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer actual.deinit();
    try saveAs(store, kind, &actual.writer);
    try std.testing.expectEqualSlices(u8, expected.written(), actual.written());
}

test "saved memory bytes match the wire format across sparse owned and borrowed regions" {
    var first = try Store.init(null);
    defer first.deinit();
    try first.map(test_window_base, page + 17);
    try first.map(test_window_base + 0x10000, 1);
    for (first.map_desc.regions, 0..) |entry, index| {
        if (!first.owned[index]) continue;
        testPut(&first, entry.base, "first");
        const bytes = first.pages[index].?;
        bytes[bytes.len - 1] = 0xa5;
    }
    testPut(&first, test_window_base + page + 16, "x");
    try testExpectWireEncoding(&first, .memory);
    // A later save recomputes counts, including a now-zero first page and
    // a newly nonzero, one-byte window; no count survives between calls.
    @memset(first.pages[0].?[0..page], 0);
    testPut(&first, test_window_base + 0x10000, "y");
    try testExpectWireEncoding(&first, .memory);
    var second = try Store.init(&first);
    defer second.deinit();
    testPut(&second, memmap.mram_base + page, "private");
    try testExpectWireEncoding(&second, .second_memory);
}

test "saved memory bytes match the wire format with external SDRAM and fabric state" {
    var config = external.Config{};
    config.ospi.size = 1024 * 1024;
    config.sdram.size = 1024 * 1024;
    var flash = nor_flash.Flash.init(std.testing.allocator);
    defer flash.deinit();
    var store = try Store.init(null);
    defer store.deinit();
    var ext: external_backing.Backing = undefined;
    const layout = try testFabricStore(config, &flash, &ext, &store);
    defer ext.deinit();
    testPut(&store, memmap.sdram_base + config.sdram.size - 1, "x");
    ext.fabric.note(.dmac, layout.locate(memmap.sdram_base + 64, 4).?, .write, 4);
    try testExpectWireEncoding(&store, .memory);
}

test "every region and a mapped window come back byte-identical" {
    var first = try Store.init(null);
    defer first.deinit();
    try first.map(test_window_base, 0x2000);
    testPut(&first, memmap.mram_base + 0x10, "flash");
    testPut(&first, memmap.sram_base + 0x1234, "sram");
    testPut(&first, memmap.sdram_end - 4, "end!");
    testPut(&first, test_window_base + 0x1ffc, "win!");
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try testSnapshot(&first, &list);
    var second = try testRestore(list.written());
    defer second.deinit();
    for (memmap.ram) |entry| {
        try std.testing.expectEqualSlices(u8, first.region(entry.base).?, second.region(entry.base).?);
    }
    try std.testing.expectEqualSlices(
        u8,
        first.span(test_window_base, 0x2000).?,
        second.span(test_window_base, 0x2000).?,
    );
    try std.testing.expectEqualStrings("sram", second.span(memmap.ns_sram_base + 0x1234, 4).?);
}

test "only non-zero pages are written" {
    var store = try Store.init(null);
    defer store.deinit();
    testPut(&store, memmap.sram_base, "x");
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try testSnapshot(&store, &list);
    try std.testing.expect(list.written().len < 2 * page);
}

test "external fabric counters and pending contention survive a snapshot" {
    var config = external.Config{};
    config.ospi.size = 1024 * 1024;
    config.sdram.size = 1024 * 1024;
    const layout = try external.Layout.init(config);
    var flash1 = nor_flash.Flash.init(std.testing.allocator);
    defer flash1.deinit();
    var first = try Store.init(null);
    defer first.deinit();
    var external1 = try external_backing.Backing.init(layout, flash1.window());
    defer external1.deinit();
    first.attachExternal(external1.port());
    external1.fabric.note(.cpu0, layout.locate(0x6800_0040, 4).?, .read, 4);
    external1.fabric.note(.dmac, layout.locate(0x6800_0060, 4).?, .write, 4);
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try testSnapshot(&first, &list);

    var flash2 = nor_flash.Flash.init(std.testing.allocator);
    defer flash2.deinit();
    var second = try Store.init(null);
    defer second.deinit();
    var external2 = try external_backing.Backing.init(layout, flash2.window());
    defer external2.deinit();
    second.attachExternal(external2.port());
    const section = (try file.Reader.find(list.written(), .memory)).?;
    try load(&second, section.payload);
    const counters = external2.fabric.counters(.sdram, 0);
    try std.testing.expectEqual(@as(u64, 4), counters.bytes_read);
    try std.testing.expect(external2.fabric.takePending(.cpu0) != 0);
    try std.testing.expect(external2.fabric.takePending(.dmac) != 0);

    var changed = config;
    changed.sdram.width = 16;
    var flash3 = nor_flash.Flash.init(std.testing.allocator);
    defer flash3.deinit();
    var mismatched = try Store.init(null);
    defer mismatched.deinit();
    var external3 = try external_backing.Backing.init(try external.Layout.init(changed), flash3.window());
    defer external3.deinit();
    mismatched.attachExternal(external3.port());
    try std.testing.expectError(error.LayoutMismatch, load(&mismatched, section.payload));
}

test "a second core saves its own regions, not the SRAM it borrows" {
    var first = try Store.init(null);
    defer first.deinit();
    var second = try Store.init(&first);
    defer second.deinit();
    testPut(&first, memmap.sram_base, "shared");
    testPut(&second, memmap.mram_base, "cpu1");
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try testSnapshot(&second, &list);
    var back = try Store.init(&first);
    defer back.deinit();
    try load(&back, (try file.Reader.find(list.written(), .memory)).?.payload);
    try std.testing.expectEqualStrings("cpu1", back.span(memmap.mram_base, 4).?);
    try std.testing.expectEqualStrings("shared", back.span(memmap.sram_base, 6).?);
}

test "a region whose size changed is refused" {
    var store = try Store.init(null);
    defer store.deinit();
    var payload: [16]u8 = undefined;
    for ([_]u32{ 1, memmap.sram_base, 4, 0 }, 0..) |value, index| {
        std.mem.writeInt(u32, payload[index * 4 ..][0..4], value, .little);
    }
    try std.testing.expectError(error.SizeMismatch, load(&store, &payload));
    try std.testing.expectError(error.Truncated, load(&store, payload[0..6]));
}

fn testFabricStore(
    config: external.Config,
    flash: *nor_flash.Flash,
    ext: *external_backing.Backing,
    store: *Store,
) !external.Layout {
    const layout = try external.Layout.init(config);
    ext.* = try external_backing.Backing.init(layout, flash.window());
    store.attachExternal(ext.port());
    return layout;
}

test "the fabric section alone carries the fabric state and refuses a mismatched store" {
    var config = external.Config{};
    config.ospi.size = 1024 * 1024;
    config.sdram.size = 1024 * 1024;
    var flash1 = nor_flash.Flash.init(std.testing.allocator);
    defer flash1.deinit();
    var first = try Store.init(null);
    defer first.deinit();
    var external1: external_backing.Backing = undefined;
    const layout = try testFabricStore(config, &flash1, &external1, &first);
    defer external1.deinit();
    external1.fabric.note(.cpu0, layout.locate(0x6800_0040, 4).?, .read, 4);
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try file.writeHeader(&list.writer);
    try saveFabric(&first, &list.writer);

    var flash2 = nor_flash.Flash.init(std.testing.allocator);
    defer flash2.deinit();
    var second = try Store.init(null);
    defer second.deinit();
    var external2: external_backing.Backing = undefined;
    _ = try testFabricStore(config, &flash2, &external2, &second);
    defer external2.deinit();
    const state = try prepareFabric(&second, list.written());
    commitFabric(&second, state);
    try std.testing.expectEqual(@as(u64, 4), external2.fabric.counters(.sdram, 0).bytes_read);

    // A different fabric shape, and a store with no fabric at all, refuse.
    var changed = config;
    changed.sdram.width = 16;
    var flash3 = nor_flash.Flash.init(std.testing.allocator);
    defer flash3.deinit();
    var third = try Store.init(null);
    defer third.deinit();
    var external3: external_backing.Backing = undefined;
    _ = try testFabricStore(changed, &flash3, &external3, &third);
    defer external3.deinit();
    try std.testing.expectError(error.LayoutMismatch, prepareFabric(&third, list.written()));
    var bare = try Store.init(null);
    defer bare.deinit();
    try std.testing.expectError(error.LayoutMismatch, prepareFabric(&bare, list.written()));

    // A stream with no fabric section is missing it.
    var empty = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer empty.deinit();
    try file.writeHeader(&empty.writer);
    try std.testing.expectError(error.Missing, prepareFabric(&second, empty.written()));
}
