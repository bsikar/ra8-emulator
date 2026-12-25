//! Durable nonvolatile persistence codec and backing hook for extra MRAM
//! (OTP option cells and hardware anti-rollback counters).
//!
//! Host filesystem operations live outside `ra8_chip`; this file owns only the
//! deterministic, CRC32-checked binary format and the injected commit callback.
//! Nonvolatile persistence models power-cycle durability across restarts and is
//! kept distinct from host-controlled debugger snapshots.
const std = @import("std");

const arc = @import("arc.zig");
const otp = @import("otp.zig");
const sparse = @import("ra8_snapshot").sparse;

const chip_root = @import("../../root.zig");
const ra8_snapshot = @import("ra8_snapshot");
const store_memory = @import("../test_store_memory.zig");

pub const magic = "RA8MRAM\x01".*;
const header_bytes: usize = magic.len + 6 * @sizeOf(u64) + @sizeOf(u32);
const entry_bytes: usize = @sizeOf(u32) + 1;
const trailer_bytes: usize = @sizeOf(u32);

pub const Error = error{
    Truncated,
    BadMagic,
    BadChecksum,
    BadAddress,
    OutOfOrder,
    OutOfMemory,
};

/// Injected nonvolatile commit hook. A commit error must abort the hardware
/// mutation and latch `MSTATR.PRGERR` rather than silently advancing state.
pub const Backing = struct {
    context: *anyopaque,
    commitFn: *const fn (context: *anyopaque, bytes: []const u8) anyerror!void,

    pub fn commit(self: Backing, bytes: []const u8) anyerror!void {
        return self.commitFn(self.context, bytes);
    }
};

pub const Decoded = struct {
    otp: otp.Cells,
    arc: arc.Counters,

    pub fn deinit(self: *Decoded) void {
        self.otp.deinit();
    }
};

/// Encode the full nonvolatile extra-MRAM state into a self-checking image.
pub fn encode(
    allocator: std.mem.Allocator,
    cells: *const otp.Cells,
    counters: arc.Counters,
) error{OutOfMemory}![]u8 {
    const keys = try sparse.sortedKeys(allocator, &cells.written);
    defer allocator.free(keys);

    const total = header_bytes + keys.len * entry_bytes + trailer_bytes;
    const out = try allocator.alloc(u8, total);
    @memcpy(out[0..magic.len], &magic);
    var pos: usize = magic.len;

    writeU64(out, &pos, counters.sec);
    for (counters.nsec) |word| {
        writeU64(out, &pos, word);
    }
    writeU64(out, &pos, counters.oembl);
    writeU32(out, &pos, @intCast(keys.len));

    for (keys) |address| {
        writeU32(out, &pos, address);
        out[pos] = cells.written.get(address).?;
        pos += 1;
    }

    const crc = std.hash.Crc32.hash(out[0..pos]);
    writeU32(out, &pos, crc);
    return out;
}

/// Decode and validate a persisted nonvolatile extra-MRAM image.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) Error!Decoded {
    if (bytes.len < header_bytes + trailer_bytes) return Error.Truncated;
    if (!std.mem.eql(u8, bytes[0..magic.len], &magic)) return Error.BadMagic;

    var pos: usize = magic.len;
    var counters: arc.Counters = .{};
    counters.sec = readU64(bytes, &pos);
    for (&counters.nsec) |*word| {
        word.* = readU64(bytes, &pos);
    }
    counters.oembl = readU64(bytes, &pos);
    const count = readU32(bytes, &pos);

    const expected = header_bytes + @as(u64, count) * entry_bytes + trailer_bytes;
    if (expected != bytes.len) return Error.Truncated;

    const body_len = bytes.len - trailer_bytes;
    const stored_crc = std.mem.readInt(u32, bytes[body_len..][0..4], .little);
    if (stored_crc != std.hash.Crc32.hash(bytes[0..body_len])) return Error.BadChecksum;

    var cells = otp.Cells.init(allocator);
    errdefer cells.deinit();
    try cells.written.ensureTotalCapacity(count);
    try decodeEntries(&cells, bytes, &pos, count);
    return .{ .otp = cells, .arc = counters };
}

fn decodeEntries(cells: *otp.Cells, bytes: []const u8, pos: *usize, count: u32) Error!void {
    var prev: ?u32 = null;
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        const address = readU32(bytes, pos);
        const value = bytes[pos.*];
        pos.* += 1;
        if (!inOtpWindow(address)) return Error.BadAddress;
        if (prev) |last| {
            if (address <= last) return Error.OutOfOrder;
        }
        prev = address;
        if (value == otp.window.erased) continue;
        cells.written.putAssumeCapacity(address, value);
    }
}

fn inOtpWindow(address: u32) bool {
    return otp.window.holdsCanonicalByte(address);
}

fn writeU32(buf: []u8, pos: *usize, value: u32) void {
    std.mem.writeInt(u32, buf[pos.*..][0..4], value, .little);
    pos.* += 4;
}

fn writeU64(buf: []u8, pos: *usize, value: u64) void {
    std.mem.writeInt(u64, buf[pos.*..][0..8], value, .little);
    pos.* += 8;
}

fn readU32(buf: []const u8, pos: *usize) u32 {
    defer pos.* += 4;
    return std.mem.readInt(u32, buf[pos.*..][0..4], .little);
}

fn readU64(buf: []const u8, pos: *usize) u64 {
    defer pos.* += 8;
    return std.mem.readInt(u64, buf[pos.*..][0..8], .little);
}

const test_arc = chip_root.periph.mram.arc;

const maci = chip_root.periph.maci;

const mram = chip_root.periph.mram;

const test_otp = chip_root.periph.mram.otp;

const persist = @This();

const snap = chip_root.periph.mram.snapshot;

const enter_pe: u32 = mram.field.key | mram.field.mentry;

fn reg(offset: u32) u32 {
    return mram.regs.base + offset;
}

const MemoryBacking = struct {
    allocator: std.mem.Allocator,
    bytes: ?[]u8 = null,
    commits: u32 = 0,
    fail_next: bool = false,

    fn deinit(self: *MemoryBacking) void {
        if (self.bytes) |buf| {
            self.allocator.free(buf);
        }
        self.bytes = null;
    }

    fn hook(self: *MemoryBacking) persist.Backing {
        return .{ .context = self, .commitFn = commit };
    }

    fn commit(context: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *MemoryBacking = @ptrCast(@alignCast(context));
        if (self.fail_next) return error.SimulatedWriteFailure;
        const copy = try self.allocator.dupe(u8, bytes);
        if (self.bytes) |old| {
            self.allocator.free(old);
        }
        self.bytes = copy;
        self.commits += 1;
    }
};

fn programWord(unit: *mram.Mram, target: u32, word: u32) void {
    unit.write(reg(mram.regs.off_mentryr), 4, enter_pe);
    unit.write(reg(mram.regs.off_msaddr), 4, target);
    unit.commandWrite(1, maci.opcode.program);
    unit.commandWrite(1, 8);
    unit.commandWrite(2, @truncate(word));
    unit.commandWrite(2, @truncate(word >> 16));
    var idx: usize = 2;
    while (idx < 8) : (idx += 1) {
        unit.commandWrite(2, 0xFFFF);
    }
    unit.commandWrite(1, maci.opcode.final);
}

fn incrementSec(unit: *mram.Mram) void {
    unit.write(reg(mram.regs.off_mentryr), 4, enter_pe);
    unit.write(reg(mram.regs.off_mcntselr), 1, test_arc.sel_sec);
    unit.commandWrite(1, maci.opcode.increment_counter);
    unit.commandWrite(1, maci.opcode.final);
}

test "nonvolatile persistence round-trips OTP cells and ARC counters into a fresh instance" {
    var store: MemoryBacking = .{ .allocator = std.testing.allocator };
    defer store.deinit();

    {
        const core = try store_memory.open();
        defer store_memory.close(core);
        var bus = chip_root.periph.registry.Bus.init(std.testing.allocator);
        defer bus.deinit();
        var unit = mram.Mram.init(std.testing.allocator);
        defer unit.deinit();
        unit.backing = store.hook();
        try unit.attach(&bus, core);

        programWord(&unit, test_otp.window.lo, 2);
        incrementSec(&unit);
        incrementSec(&unit);
        try std.testing.expectEqual(@as(u32, 3), store.commits);
    }

    // Reopen into a completely fresh controller and guest memory store.
    const core2 = try store_memory.open();
    defer store_memory.close(core2);
    var bus2 = chip_root.periph.registry.Bus.init(std.testing.allocator);
    defer bus2.deinit();
    var fresh = mram.Mram.init(std.testing.allocator);
    defer fresh.deinit();
    try fresh.attach(&bus2, core2);
    try fresh.loadPersisted(store.bytes.?);

    try std.testing.expectEqual(@as(u32, 2), try core2.readWord(test_otp.window.lo));
    try std.testing.expectEqual(@as(u64, 0b11), fresh.counters.sec);
    try std.testing.expectEqual(@as(u32, 0b11), try core2.readWord(test_arc.window.sec_addr));
}

test "corrupted or truncated persistence bytes are rejected without mutating live MRAM" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();
    programWord(&unit, test_otp.window.lo, 7);
    incrementSec(&unit);

    const encoded = try unit.savePersisted(std.testing.allocator);
    defer std.testing.allocator.free(encoded);

    var target = mram.Mram.init(std.testing.allocator);
    defer target.deinit();
    try std.testing.expectError(persist.Error.Truncated, target.loadPersisted(encoded[0 .. encoded.len - 1]));

    const bad_crc = try std.testing.allocator.dupe(u8, encoded);
    defer std.testing.allocator.free(bad_crc);
    bad_crc[bad_crc.len - 1] ^= 0x01;
    try std.testing.expectError(persist.Error.BadChecksum, target.loadPersisted(bad_crc));

    const bad_magic = try std.testing.allocator.dupe(u8, encoded);
    defer std.testing.allocator.free(bad_magic);
    bad_magic[0] ^= 0xFF;
    try std.testing.expectError(persist.Error.BadMagic, target.loadPersisted(bad_magic));

    try std.testing.expectEqual(@as(u32, 0), target.otp.live());
    try std.testing.expectEqual(@as(u64, 0), target.counters.sec);
}

test "commit failure rolls back OTP and ARC mutations and latches PRGERR" {
    var store: MemoryBacking = .{ .allocator = std.testing.allocator };
    defer store.deinit();
    const core = try store_memory.open();
    defer store_memory.close(core);
    var bus = chip_root.periph.registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();
    unit.backing = store.hook();
    try unit.attach(&bus, core);

    // Seed ARC_SEC to 1 cleanly first.
    incrementSec(&unit);
    try std.testing.expectEqual(@as(u32, 1), unit.counters.secCount());

    // Fail the next backing commit: OTP program must roll back and latch PRGERR.
    store.fail_next = true;
    programWord(&unit, test_otp.window.lo, 1);
    try std.testing.expect(unit.locked);
    try std.testing.expect(unit.read(reg(mram.regs.off_mstatr), 4) & mram.field.prgerr != 0);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), try core.readWord(test_otp.window.lo));
    try std.testing.expectEqual(@as(u32, 0), unit.otp.live());

    // Release command lock and fail an ARC increment commit: ARC must stay at 1.
    unit.commandWrite(1, maci.opcode.status_clear);
    incrementSec(&unit);
    try std.testing.expect(unit.locked);
    try std.testing.expect(unit.read(reg(mram.regs.off_mstatr), 4) & mram.field.prgerr != 0);
    try std.testing.expectEqual(@as(u32, 1), unit.counters.secCount());
    try std.testing.expectEqual(@as(u32, 1), try core.readWord(test_arc.window.sec_addr));
}

test "debugger snapshot restore stays distinct from nonvolatile backing persistence" {
    var store: MemoryBacking = .{ .allocator = std.testing.allocator };
    defer store.deinit();
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();
    unit.backing = store.hook();

    // Advance ARC to 1 and take a debugger snapshot.
    incrementSec(&unit);
    var snap_buf = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer snap_buf.deinit();
    try snap.write(&snap_buf.writer, &unit);

    // Advance ARC to 2 (persisted to backing store).
    incrementSec(&unit);
    try std.testing.expectEqual(@as(u32, 2), unit.counters.secCount());
    const commits_before_restore = store.commits;

    // Debugger snapshot restore rolls back the in-memory emulator state to 1
    // without touching the host nonvolatile backing file.
    var cursor: ra8_snapshot.fields.Cursor = .{ .bytes = snap_buf.written() };
    var staged = try snap.read(&cursor, &unit);
    staged.install(&unit, try staged.build());
    try std.testing.expectEqual(@as(u32, 1), unit.counters.secCount());
    try std.testing.expectEqual(commits_before_restore, store.commits);
    try std.testing.expect(unit.backing != null);

    // Reopening the nonvolatile backing still reflects the persisted counter (2).
    var reopened = mram.Mram.init(std.testing.allocator);
    defer reopened.deinit();
    try reopened.loadPersisted(store.bytes.?);
    try std.testing.expectEqual(@as(u32, 2), reopened.counters.secCount());
}

test "persistence rejects uncanonicalized Non-Secure PBPS alias addresses" {
    var cells = test_otp.Cells.init(std.testing.allocator);
    defer cells.deinit();
    try cells.program(0x02E1_7780, &.{0x5A});

    const raw = try persist.encode(std.testing.allocator, &cells, .{});
    defer std.testing.allocator.free(raw);

    // Rewrite the canonical PBPS entry address to its Non-Secure alias and recompute CRC.
    const entry_off = persist.header_bytes;
    std.mem.writeInt(u32, raw[entry_off..][0..4], 0x12E1_7780, .little);
    const body_len = raw.len - persist.trailer_bytes;
    const crc = std.hash.Crc32.hash(raw[0..body_len]);
    std.mem.writeInt(u32, raw[body_len..][0..4], crc, .little);

    try std.testing.expectError(persist.Error.BadAddress, persist.decode(std.testing.allocator, raw));
}
