//! The loaded-modules section of the text report (RA8EMU-1139).
//!
//! Printed only when the image names the Module Manager's list head and the
//! list holds at least one module, so every run without ThreadX modules
//! reports exactly what it did before. Layout and walk live in
//! src/session/rtos_modules/modules.zig; `--report json` writes the same `Listed`.
const std = @import("std");

const txm = @import("modules.zig");

/// Modules the report lists; a longer list is cut short.
pub const most = 16;

/// The loaded modules as the run ends, each with the name it gave.
pub const Listed = struct {
    count: usize = 0,
    modules: [most]txm.Module = undefined,
    names: [most][txm.longest]u8 = undefined,
    name_lens: [most]?usize = undefined,

    pub fn rows(self: *const Listed) []const txm.Module {
        return self.modules[0..self.count];
    }

    /// Module `index`'s name, or null when it could not be read.
    pub fn name(self: *const Listed, index: usize) ?[]const u8 {
        const len = self.name_lens[index] orelse return null;
        return self.names[index][0..len];
    }
};

/// The modules on the list whose head pointer lives at `head_at`, read
/// through `memory`. Empty when `head_at` is null.
pub fn list(head_at: ?u32, memory: anytype) Listed {
    var listed: Listed = .{};
    const head = head_at orelse return listed;
    listed.count = txm.loaded(memory, head, &listed.modules);
    for (listed.modules[0..listed.count], 0..) |entry, index| {
        const found = txm.name(memory, entry, &listed.names[index]);
        listed.name_lens[index] = if (found) |text| text.len else null;
    }
    return listed;
}

/// The section for the list at `head_at`. Nothing when it is empty.
pub fn print(out: anytype, head_at: ?u32, memory: anytype) !void {
    const listed = list(head_at, memory);
    try write(out, &listed);
}

/// `listed` as text: a header, then one line per module.
pub fn write(out: anytype, listed: *const Listed) !void {
    if (listed.count == 0) return;
    try out.print("modules: {d} loaded\n", .{listed.count});
    for (listed.rows(), 0..) |entry, index| {
        try out.print("  {s} {s} code 0x{x:0>8} size {d} data 0x{x:0>8} size {d}\n", .{
            listed.name(index) orelse "?", entry.state.text(),
            entry.code_start,              entry.code_size,
            entry.data_start,              entry.data_size,
        });
    }
}

const test_self = @This();

const test_report = test_self;

const base: u32 = 0x2000_0000;
const test_head_at: u32 = base;
const first: u32 = base + 0x100;
const name_at: u32 = first + 1180;
const test_size = name_at - base + 16;

const Window = struct {
    bytes: []const u8,

    pub fn read(self: Window, address: u32, into: []u8) bool {
        if (address < base) return false;
        const at = address - base;
        if (at + into.len > self.bytes.len) return false;
        @memcpy(into, self.bytes[at .. at + into.len]);
        return true;
    }
};

fn put(bytes: *[test_size]u8, at: u32, value: u32) void {
    std.mem.writeInt(u32, bytes[at - base ..][0..4], value, .little);
}

fn oneModule() [test_size]u8 {
    var bytes = @as([test_size]u8, @splat(0));
    put(&bytes, test_head_at, first);
    put(&bytes, first + txm.offset.id, txm.instance_id);
    put(&bytes, first + txm.offset.name, name_at);
    put(&bytes, first + txm.offset.state, 2);
    put(&bytes, first + txm.offset.code_start, 0x6001_0000);
    put(&bytes, first + txm.offset.code_size, 2048);
    put(&bytes, first + txm.offset.data_start, 0x2004_0000);
    put(&bytes, first + txm.offset.data_size, 1024);
    put(&bytes, first + txm.offset.loaded_next, first);
    @memcpy(bytes[name_at - base ..][0..5], "hello");
    return bytes;
}

test "a loaded module prints a header and one line" {
    const bytes = oneModule();
    var buffer: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    try test_report.print(&out, test_head_at, Window{ .bytes = &bytes });
    try std.testing.expectEqualStrings(
        "modules: 1 loaded\n  hello started code 0x60010000 size 2048 data 0x20040000 size 1024\n",
        out.buffered(),
    );
}

test "no list head symbol prints nothing" {
    const bytes = oneModule();
    var buffer: [64]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    try test_report.print(&out, null, Window{ .bytes = &bytes });
    try std.testing.expectEqual(@as(usize, 0), out.buffered().len);
}

test "an empty list prints nothing" {
    var bytes = oneModule();
    put(&bytes, test_head_at, 0);
    var buffer: [64]u8 = undefined;
    var out = std.Io.Writer.fixed(&buffer);
    try test_report.print(&out, test_head_at, Window{ .bytes = &bytes });
    try std.testing.expectEqual(@as(usize, 0), out.buffered().len);
}
