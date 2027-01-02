//! The option MRAM's half of the `storage` snapshot section (RA8EMU-674,
//! RA8EMU-1104): the unit's plain state, then the OTP cells something
//! programmed as sparse entries (snapshot/sparse.zig), one byte each, by
//! ascending address.
//!
//! Not saved: `otp` (the cell map, rebuilt on load), `memory` (the guest
//! memory handle the board attaches), and `backing` (the host nonvolatile
//! persistence hook, kept strictly separate from host-controlled debugger
//! snapshots). A load is two steps, so the board's section can read every half
//! before it changes anything: `read` gives a `Staged` unit, and `install`
//! puts it in place once its cells are built.
const std = @import("std");

const fields = @import("ra8_snapshot").fields;
const Mram = @import("mram.zig").Mram;
const otp = @import("otp.zig");
const sparse = @import("ra8_snapshot").sparse;

const chip_root = @import("../../root.zig");
const ra8_snapshot = @import("ra8_snapshot");

const wiring = .{ "otp", "memory", "backing" };
const Cells = sparse.List(1);
pub const Map = std.AutoHashMap(u32, u8);

pub fn write(writer: anytype, unit: *const Mram) !void {
    try fields.writeExcept(writer, unit.*, wiring);
    const cells = &unit.otp.written;
    const keys = try sparse.sortedKeys(cells.allocator, cells);
    defer cells.allocator.free(keys);
    try sparse.writeCount(writer, keys);
    for (keys) |key| {
        try fields.write(writer, key);
        try writer.writeByte(cells.get(key).?);
    }
}

/// A unit read from a payload and not yet in place: the live unit with the
/// saved fields read over it, and the cells its OTP is to hold.
pub const Staged = struct {
    unit: Mram,
    cells: Cells,

    /// Whether the command stream's length lands inside its buffer.
    pub fn fits(self: *const Staged) bool {
        const stream = self.unit.stream;
        return stream.len <= stream.payload.len;
    }

    /// The cell map this unit will hold. On failure nothing is left
    /// allocated.
    pub fn build(self: *const Staged) error{OutOfMemory}!Map {
        var map = Map.init(self.unit.otp.written.allocator);
        errdefer map.deinit();
        try map.ensureTotalCapacity(self.cells.count);
        var i: u32 = 0;
        while (i < self.cells.count) : (i += 1) {
            map.putAssumeCapacity(self.cells.number(i), self.cells.value(i)[0]);
        }
        return map;
    }

    /// Put this unit in `live`'s place holding `map`, and free the cells
    /// `live` held.
    pub fn install(self: *Staged, live: *Mram, map: Map) void {
        live.otp.written.deinit();
        self.unit.otp.written = map;
        live.* = self.unit;
    }
};

pub fn read(cursor: *fields.Cursor, live: *const Mram) fields.Error!Staged {
    var unit = live.*;
    try fields.readOver(cursor, &unit, wiring);
    return .{ .unit = unit, .cells = try Cells.read(cursor, inWindow) };
}

/// Validate and advance `cursor` past an MRAM snapshot without a live `Mram`.
pub fn validate(cursor: *fields.Cursor) fields.Error!void {
    var no_alloc = std.heap.FixedBufferAllocator.init(&.{});
    var unit = Mram.init(no_alloc.allocator());
    try fields.readOver(cursor, &unit, wiring);
    _ = try Cells.read(cursor, inWindow);
    if (unit.stream.len > unit.stream.payload.len) return error.BadValue;
}

fn inWindow(address: u32) bool {
    return otp.window.holdsCanonicalByte(address);
}

const half = @This();

const test_fields = ra8_snapshot.fields;

const test_Mram = chip_root.periph.mram.Mram;

const test_allocator = std.testing.allocator;

const cell = 0x02E0_7610;

fn busy() !test_Mram {
    var unit = test_Mram.init(test_allocator);
    errdefer unit.deinit();
    try unit.otp.program(cell, &.{ 0x12, 0x34, 0x56, 0x78 });
    unit.counters.sec = 0b111;
    unit.shadow[2] = 0xCAFE;
    unit.stream.len = 4;
    unit.locked = true;
    unit.programs = 3;
    unit.code.mrcpc0 = true;
    unit.code.mrcpc1 = true;
    unit.code.mrcbprot0 = false;
    unit.code.mrcbprot1 = false;
    unit.code.mrcpaeint = 0x80;
    unit.code.mrcps_errors = 0x01;
    unit.code.buf_pending = true;
    unit.code.mrcpea = 0x0200_1234;
    unit.code.keyless = 2;
    unit.code.narrow_writes = 1;
    unit.code.flushes = 4;
    unit.code.blocked_writes = 5;
    return unit;
}

test "the unit reads back into a fresh one with its cells" {
    var unit = try busy();
    defer unit.deinit();
    var out = std.Io.Writer.Allocating.init(test_allocator);
    defer out.deinit();
    try half.write(&out.writer, &unit);

    var fresh = test_Mram.init(test_allocator);
    defer fresh.deinit();
    try fresh.otp.program(cell + 0x100, &.{0xEE});
    var cursor: test_fields.Cursor = .{ .bytes = out.written() };
    var staged = try half.read(&cursor, &fresh);
    try std.testing.expect(cursor.done());
    try std.testing.expect(staged.fits());
    try std.testing.expect(!fresh.locked);
    try std.testing.expectEqual(@as(u32, 1), fresh.otp.live());

    staged.install(&fresh, try staged.build());
    try std.testing.expect(fresh.locked);
    try std.testing.expectEqual(@as(u32, 0xCAFE), fresh.shadow[2]);
    try std.testing.expectEqual(@as(u32, 3), fresh.programs);
    try std.testing.expectEqual(@as(u64, 0b111), fresh.counters.sec);
    try std.testing.expectEqual(@as(u32, 4), fresh.otp.live());
    try std.testing.expectEqual(@as(u8, 0x34), fresh.otp.byte(cell + 1));
    try std.testing.expect(fresh.code.mrcpc0);
    try std.testing.expect(fresh.code.mrcpc1);
    try std.testing.expect(!fresh.code.mrcbprot0);
    try std.testing.expect(!fresh.code.mrcbprot1);
    try std.testing.expectEqual(@as(u8, 0x80), fresh.code.mrcpaeint);
    try std.testing.expectEqual(@as(u8, 0x01), fresh.code.mrcps_errors);
    try std.testing.expect(fresh.code.buf_pending);
    try std.testing.expectEqual(@as(u32, 0x0200_1234), fresh.code.mrcpea);
    try std.testing.expectEqual(@as(u32, 2), fresh.code.keyless);
    try std.testing.expectEqual(@as(u32, 1), fresh.code.narrow_writes);
    try std.testing.expectEqual(@as(u32, 4), fresh.code.flushes);
    try std.testing.expectEqual(@as(u32, 5), fresh.code.blocked_writes);
    var again = std.Io.Writer.Allocating.init(test_allocator);
    defer again.deinit();
    try half.write(&again.writer, &fresh);
    try std.testing.expectEqualSlices(u8, out.written(), again.written());
}

test "a cell outside the OTP window is refused" {
    var unit = try busy();
    defer unit.deinit();
    var out = std.Io.Writer.Allocating.init(test_allocator);
    defer out.deinit();
    try half.write(&out.writer, &unit);
    const bytes = out.written();
    // The first cell's entry: its address, then its byte.
    const first = std.mem.indexOf(u8, bytes, &[_]u8{ 0x10, 0x76, 0xE0, 0x02, 0x12 }).?;
    std.mem.writeInt(u32, bytes[first..][0..4], 0x0200_0000, .little);
    var fresh = test_Mram.init(test_allocator);
    defer fresh.deinit();
    var cursor: test_fields.Cursor = .{ .bytes = bytes };
    try std.testing.expectError(error.BadValue, half.read(&cursor, &fresh));
    try std.testing.expectEqual(@as(u32, 0), fresh.otp.live());

    // An address inside the unmapped Extra-MRAM gap is also refused.
    std.mem.writeInt(u32, bytes[first..][0..4], 0x02E0_7840, .little);
    var gap_cursor: test_fields.Cursor = .{ .bytes = bytes };
    try std.testing.expectError(error.BadValue, half.read(&gap_cursor, &fresh));
    try std.testing.expectEqual(@as(u32, 0), fresh.otp.live());

    // An uncanonicalized Non-Secure PBPS alias address is also refused.
    std.mem.writeInt(u32, bytes[first..][0..4], 0x12E1_7780, .little);
    var alias_cursor: test_fields.Cursor = .{ .bytes = bytes };
    try std.testing.expectError(error.BadValue, half.read(&alias_cursor, &fresh));
    try std.testing.expectEqual(@as(u32, 0), fresh.otp.live());
}

test "a command stream longer than its buffer does not fit" {
    var unit = try busy();
    defer unit.deinit();
    unit.stream.len = unit.stream.payload.len + 1;
    var out = std.Io.Writer.Allocating.init(test_allocator);
    defer out.deinit();
    try half.write(&out.writer, &unit);
    var fresh = test_Mram.init(test_allocator);
    defer fresh.deinit();
    var cursor: test_fields.Cursor = .{ .bytes = out.written() };
    const staged = try half.read(&cursor, &fresh);
    try std.testing.expect(!staged.fits());
}
