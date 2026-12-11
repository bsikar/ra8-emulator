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

pub const magic = "RA8MRAM\x01".*;
pub const header_bytes: usize = magic.len + 6 * @sizeOf(u64) + @sizeOf(u32);
pub const entry_bytes: usize = @sizeOf(u32) + 1;
pub const trailer_bytes: usize = @sizeOf(u32);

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
    return address >= otp.window.lo and address < otp.window.hi + otp.window.program_bytes;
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
