//! Breakpoint and data-watchpoint guard tables for JIT side-exits (RA8EMU-1430).
//!
//! Tracks guest PC breakpoints and read/write address watchpoints so the JIT
//! lowers breakpoints into exact side-exits and routes watched memory accesses
//! through guarded helper checks before architectural state mutates.
const std = @import("std");

pub const max_breakpoints: usize = 32;
pub const max_watchpoints: usize = 16;

pub const Watchpoint = struct {
    addr: u32,
    size: u32,
    on_read: bool = false,
    on_write: bool = true,

    pub inline fn matches(self: Watchpoint, access_addr: u32, len: u32, is_write: bool) bool {
        if (is_write and !self.on_write) return false;
        if (!is_write and !self.on_read) return false;
        if (self.size == 0 or len == 0) return false;
        const a_start: u64 = access_addr;
        const a_end: u64 = a_start + len;
        const w_start: u64 = self.addr;
        const w_end: u64 = w_start + self.size;
        return a_start < w_end and w_start < a_end;
    }
};

pub const Breakpoints = struct {
    addrs: [max_breakpoints]u32 = @splat(0),
    len: usize = 0,

    pub fn add(self: *Breakpoints, pc: u32) error{Full}!bool {
        const aligned = pc & ~@as(u32, 1);
        for (self.addrs[0..self.len]) |existing| {
            if (existing == aligned) return false;
        }
        if (self.len >= max_breakpoints) return error.Full;
        self.addrs[self.len] = aligned;
        self.len += 1;
        return true;
    }

    pub fn remove(self: *Breakpoints, pc: u32) bool {
        const aligned = pc & ~@as(u32, 1);
        for (self.addrs[0..self.len], 0..) |existing, i| {
            if (existing == aligned) {
                self.addrs[i] = self.addrs[self.len - 1];
                self.len -= 1;
                return true;
            }
        }
        return false;
    }

    pub fn clear(self: *Breakpoints) void {
        self.len = 0;
    }

    pub fn contains(self: *const Breakpoints, pc: u32) bool {
        const aligned = pc & ~@as(u32, 1);
        for (self.addrs[0..self.len]) |existing| {
            if (existing == aligned) return true;
        }
        return false;
    }

    pub fn slice(self: *const Breakpoints) []const u32 {
        return self.addrs[0..self.len];
    }
};

pub const Watchpoints = struct {
    items: [max_watchpoints]Watchpoint = undefined,
    len: usize = 0,
    read_count: u8 = 0,
    write_count: u8 = 0,

    pub fn add(self: *Watchpoints, wp: Watchpoint) error{Full}!void {
        if (self.len >= max_watchpoints) return error.Full;
        self.items[self.len] = wp;
        self.len += 1;
        if (wp.on_read) self.read_count += 1;
        if (wp.on_write) self.write_count += 1;
    }

    pub fn removeAt(self: *Watchpoints, idx: usize) bool {
        if (idx >= self.len) return false;
        const removed = self.items[idx];
        if (removed.on_read) self.read_count -= 1;
        if (removed.on_write) self.write_count -= 1;
        self.items[idx] = self.items[self.len - 1];
        self.len -= 1;
        return true;
    }

    pub fn clear(self: *Watchpoints) void {
        self.len = 0;
        self.read_count = 0;
        self.write_count = 0;
    }

    pub inline fn hasRead(self: *const Watchpoints) bool {
        return self.read_count != 0;
    }

    pub inline fn hasWrite(self: *const Watchpoints) bool {
        return self.write_count != 0;
    }

    pub inline fn matches(self: *const Watchpoints, addr: u32, len: u32, is_write: bool) bool {
        if (is_write and self.write_count == 0) return false;
        if (!is_write and self.read_count == 0) return false;
        for (self.items[0..self.len]) |wp| {
            if (wp.matches(addr, len, is_write)) return true;
        }
        return false;
    }
};

// --- tests ---

test "Breakpoints deduplicate and align Thumb PCs" {
    var bps: Breakpoints = .{};
    try std.testing.expect(try bps.add(0x0200_0101));
    try std.testing.expect(!try bps.add(0x0200_0100));
    try std.testing.expect(bps.contains(0x0200_0100));
    try std.testing.expect(bps.remove(0x0200_0100));
    try std.testing.expect(!bps.contains(0x0200_0100));
}

test "Watchpoints match overlapping read/write ranges accurately" {
    var wps: Watchpoints = .{};
    try wps.add(.{ .addr = 0x2200_0100, .size = 8, .on_read = false, .on_write = true });
    try std.testing.expect(wps.hasWrite());
    try std.testing.expect(!wps.hasRead());
    try std.testing.expect(wps.matches(0x2200_0104, 4, true));
    try std.testing.expect(!wps.matches(0x2200_0104, 4, false));
    try std.testing.expect(!wps.matches(0x2200_0108, 4, true));
    try std.testing.expect(wps.removeAt(0));
    try std.testing.expect(!wps.hasWrite());
}
