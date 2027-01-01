//! Live control-value cache and generation-keyed PNG frame cache for
//! `WebSession` (`ra8.web.session_cache`, RA8EMU-1740, RA8EMU-1742).
const std = @import("std");

const cp = @import("ra8_board").custom_part;
const media = @import("session_media.zig");

const ControlCacheEntry = struct {
    cmd_buf: [64]u8 = @splat(0),
    cmd_len: usize = 0,
    val_buf: [64]u8 = @splat(0),
    val_len: usize = 0,
};

pub const ControlValueCache = struct {
    entries: [32]ControlCacheEntry = @splat(.{}),
    len: usize = 0,

    pub fn clear(self: *ControlValueCache) void {
        self.len = 0;
    }

    pub fn record(self: *ControlValueCache, cmd: []const u8, arg: []const u8) void {
        if (cmd.len == 0 or cmd.len > 64 or arg.len > 64) return;
        for (self.entries[0..self.len]) |*e| {
            if (std.mem.eql(u8, e.cmd_buf[0..e.cmd_len], cmd)) {
                @memcpy(e.val_buf[0..arg.len], arg);
                e.val_len = arg.len;
                return;
            }
        }
        if (self.len >= self.entries.len) return;
        var slot = &self.entries[self.len];
        @memcpy(slot.cmd_buf[0..cmd.len], cmd);
        slot.cmd_len = cmd.len;
        @memcpy(slot.val_buf[0..arg.len], arg);
        slot.val_len = arg.len;
        self.len += 1;
    }

    pub fn get(self: *const ControlValueCache, cmd: []const u8) ?[]const u8 {
        for (self.entries[0..self.len]) |*e| {
            if (std.mem.eql(u8, e.cmd_buf[0..e.cmd_len], cmd)) {
                return e.val_buf[0..e.val_len];
            }
        }
        return null;
    }
};

pub const PngCache = struct {
    bytes: ?[]u8 = null,
    boot_generation: u32 = 0,
    refresh_gen: u64 = 0,
    width: u16 = 0,
    height: u16 = 0,
    kind: cp.PanelKind = .rgba8888,

    pub fn invalidate(self: *PngCache, allocator: std.mem.Allocator) void {
        if (self.bytes) |b| allocator.free(b);
        self.bytes = null;
    }

    pub fn match(self: *const PngCache, boot_gen: u32, meta: media.DisplayMeta) ?[]const u8 {
        const bytes = self.bytes orelse return null;
        if (self.boot_generation != boot_gen) return null;
        if (self.refresh_gen != meta.refresh_gen) return null;
        if (self.width != meta.width or self.height != meta.height) return null;
        if (self.kind != meta.kind) return null;
        return bytes;
    }

    pub fn store(
        self: *PngCache,
        allocator: std.mem.Allocator,
        boot_gen: u32,
        meta: media.DisplayMeta,
        png_bytes: []const u8,
    ) void {
        const copy = allocator.dupe(u8, png_bytes) catch return;
        self.invalidate(allocator);
        self.* = .{
            .bytes = copy,
            .boot_generation = boot_gen,
            .refresh_gen = meta.refresh_gen,
            .width = meta.width,
            .height = meta.height,
            .kind = meta.kind,
        };
    }
};

test "ControlValueCache and PngCache store, match, and clear cleanly" {
    var cc: ControlValueCache = .{};
    cc.record("backlight.level", "75");
    try std.testing.expectEqualStrings("75", cc.get("backlight.level").?);
    cc.clear();
    try std.testing.expect(cc.get("backlight.level") == null);

    var pc: PngCache = .{};
    defer pc.invalidate(std.testing.allocator);
    const meta: media.DisplayMeta = .{ .width = 320, .height = 240, .refresh_gen = 3, .kind = .rgb565 };
    pc.store(std.testing.allocator, 1, meta, "PNG!");
    try std.testing.expectEqualStrings("PNG!", pc.match(1, meta).?);
    try std.testing.expect(pc.match(2, meta) == null);
}
