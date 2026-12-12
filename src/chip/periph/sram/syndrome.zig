//! 8-bit SEC-DED ECC syndrome computation and bypass-mode tracker for SRAM0..3
//! (HUM Ch 58.2.7 p 3532-3533, Ch 58.3.4 Figure 58.2 p 3539).
const std = @import("std");

/// Maximum concurrently overridden 64-bit line syndromes tracked in bypass mode.
pub const capacity: usize = 16;

pub const Entry = struct {
    valid: bool = false,
    offset: u32 = 0,
    syndrome: u8 = 0,
};

pub const CheckResult = enum { clean, corrected, uncorrectable };

/// Compute an 8-bit Hamming(72,64) SEC-DED check byte for an 8-byte SRAM line.
pub fn compute(line: *const [8]u8) u8 {
    const word = std.mem.readInt(u64, line, .little);
    var p: u8 = 0;
    var overall: u8 = 0;
    var bit_idx: u7 = 0;
    var pos: u7 = 1;
    while (bit_idx < 64) : (pos += 1) {
        if ((pos & (pos - 1)) == 0) continue;
        if ((word >> @intCast(bit_idx)) & 1 != 0) {
            p ^= @as(u8, pos) & 0x7F;
            overall ^= 1;
        }
        bit_idx += 1;
    }
    overall ^= @as(u8, @popCount(p & 0x7F) & 1);
    return (p & 0x7F) | (overall << 7);
}

/// Fixed-size tracker for 64-bit SRAM lines whose stored 8-bit ECC syndrome
/// was overwritten in bypass mode (SRAMCRn.TSTBYP = 1). Any line absent from
/// the table has a valid syndrome matching its current 64-bit data.
pub const Table = struct {
    entries: [capacity]Entry = @splat(.{}),
    count: u8 = 0,

    pub fn find(self: *const Table, line_offset: u32) ?u8 {
        if (self.count == 0) return null;
        for (self.entries) |entry| {
            if (entry.valid and entry.offset == line_offset) return entry.syndrome;
        }
        return null;
    }

    pub fn set(self: *Table, line_offset: u32, syndrome: u8) void {
        var free_slot: ?usize = null;
        for (&self.entries, 0..) |*entry, i| {
            if (entry.valid and entry.offset == line_offset) {
                entry.syndrome = syndrome;
                return;
            }
            if (!entry.valid and free_slot == null) free_slot = i;
        }
        if (free_slot) |idx| {
            self.entries[idx] = .{ .valid = true, .offset = line_offset, .syndrome = syndrome };
            self.count += 1;
        } else {
            self.entries[0] = .{ .valid = true, .offset = line_offset, .syndrome = syndrome };
        }
    }

    pub fn clear(self: *Table, line_offset: u32) void {
        if (self.count == 0) return;
        for (&self.entries) |*entry| {
            if (entry.valid and entry.offset == line_offset) {
                entry.* = .{};
                self.count -= 1;
                return;
            }
        }
    }

    pub fn check(self: *const Table, line_offset: u32, line: *const [8]u8) CheckResult {
        const stored = self.find(line_offset) orelse return .clean;
        const diff = stored ^ compute(line);
        return switch (@popCount(diff)) {
            0 => .clean,
            1 => .corrected,
            else => .uncorrectable,
        };
    }

    /// Read the 8-bit ECC code in bits [7:0] while SRAMCRn.TSTBYP = 1
    /// (HUM Ch 58.2.7 p 3533: lower 8 bits hold the ECC code, upper bits 0).
    pub fn readBypass(self: *const Table, line_offset: u32, line: *const [8]u8, byte_in_line: u32, into: []u8) void {
        const syn = self.find(line_offset) orelse compute(line);
        for (into, 0..) |*dst, i| {
            const pos = byte_in_line + @as(u32, @intCast(i));
            dst.* = if (pos == 0) syn else 0;
        }
    }

    /// Write bits [7:0] to the 8-bit ECC code slot while SRAMCRn.TSTBYP = 1.
    /// A 32-bit write at offset+0 updates the syndrome; a second 32-bit beat
    /// at offset+4 (as emitted by 64-bit STRD) targets the same 64-bit line's
    /// ECC slot and overwrites bits [7:0] with its lower byte.
    pub fn writeBypass(self: *Table, line_offset: u32, line: *const [8]u8, byte_in_line: u32, bytes: []const u8) void {
        if (bytes.len == 0) return;
        if (byte_in_line != 0 and byte_in_line != 4) return;
        const new_syn = bytes[0];
        if (new_syn == compute(line)) {
            self.clear(line_offset);
        } else {
            self.set(line_offset, new_syn);
        }
    }
};
