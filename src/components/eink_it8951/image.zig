//! The IT8951's host image plane and refreshed glass plane.
const std = @import("std");

const eink = @import("panel.zig");
const observer = @import("ra8_chip").core.cpu.memory.observer;
const proto = @import("wire.zig");

/// A grayscale plane at one panel geometry. Empty until sized, and a write
/// outside it is dropped, so a load never runs past the reported panel.
pub const Buffer = struct {
    width: u16 = 0,
    height: u16 = 0,
    pixels: []u8 = &.{},
    /// The recording run's trail observer (H6), wired by the machine that
    /// owns the panel. Null when a plane is just a drawing surface.
    obs: ?observer.Observer = null,

    pub fn alloc(allocator: std.mem.Allocator, geometry: proto.Geometry) !Buffer {
        const pixels = try allocator.alloc(u8, geometry.pixels());
        @memset(pixels, 0);
        return .{ .width = geometry.width, .height = geometry.height, .pixels = pixels };
    }

    pub fn free(self: *Buffer, allocator: std.mem.Allocator) void {
        allocator.free(self.pixels);
        self.* = .{};
    }

    pub fn pixel(self: *const Buffer, x: u16, y: u16) u8 {
        if (x >= self.width or y >= self.height) return 0;
        return self.pixels[@as(usize, y) * self.width + x];
    }

    pub fn set(self: *Buffer, x: u32, y: u32, value: u8) void {
        if (x >= self.width or y >= self.height) return;
        const at = @as(usize, y) * self.width + x;
        const before = self.pixels[at];
        self.pixels[at] = value;
        if (self.obs) |o| {
            // A pixel left as it was invents no record; a write outside the
            // plane was dropped above.
            if (before != value) {
                var old: [1]u8 = .{before};
                o.bytes(.{ .base = 0, .offset = at, .initiator = .none, .pre = &old });
            }
        }
    }

    /// Apply the selected waveform to a rectangle copied from the image plane.
    pub fn refreshFrom(self: *Buffer, source: *const Buffer, x: u16, y: u16, width: u16, height: u16, mode: u16) void {
        if (x >= self.width or y >= self.height) return;
        const copy_width: usize = @min(width, self.width - x);
        const copy_height: usize = @min(height, self.height - y);
        const in_bounds = @as(usize, x) + copy_width <= source.width and
            @as(usize, y) + copy_height <= source.height;
        if (self.obs == null and in_bounds and self.pixels.ptr != source.pixels.ptr) {
            self.refreshFast(source, x, y, copy_width, copy_height, mode);
            return;
        }
        self.refreshSlow(source, x, y, copy_width, copy_height, mode);
    }

    fn refreshFast(self: *Buffer, source: *const Buffer, x: u16, y: u16, w: usize, h: usize, mode: u16) void {
        if (mode == proto.waveform.init) {
            self.refreshFastInit(x, y, w, h);
            return;
        }
        const dst_stride: usize = self.width;
        const src_stride: usize = source.width;
        const is_ghost = mode == proto.waveform.du or
            mode == proto.waveform.a2_m641 or mode == proto.waveform.a2_generic;
        for (0..h) |row| {
            const dst_row = self.pixels[(@as(usize, y) + row) * dst_stride + x ..][0..w];
            const src_row = source.pixels[(@as(usize, y) + row) * src_stride + x ..][0..w];
            refreshFastRow(src_row, dst_row, mode, is_ghost);
        }
    }

    fn refreshFastInit(self: *Buffer, x: u16, y: u16, w: usize, h: usize) void {
        const dst_stride: usize = self.width;
        if (x == 0 and w == dst_stride) {
            @memset(self.pixels[@as(usize, y) * dst_stride ..][0 .. h * dst_stride], 0xFF);
            return;
        }
        for (0..h) |row| {
            @memset(self.pixels[(@as(usize, y) + row) * dst_stride + x ..][0..w], 0xFF);
        }
    }

    fn refreshFastRow(src_row: []const u8, dst_row: []u8, mode: u16, is_ghost: bool) void {
        if (mode == proto.waveform.gc16) {
            for (src_row, dst_row) |sv, *dv| {
                dv.* = gc16_table[sv];
            }
            return;
        }
        if (is_ghost) {
            for (src_row, dst_row) |sv, *dv| {
                dv.* = if (sv >= 128) ghost_white_table[dv.*] else ghost_black_table[dv.*];
            }
            return;
        }
        @memcpy(dst_row, src_row);
    }

    fn refreshSlow(self: *Buffer, source: *const Buffer, x: u16, y: u16, w: usize, h: usize, mode: u16) void {
        for (0..h) |row| {
            const target_y: u32 = @intCast(@as(usize, y) + row);
            for (0..w) |column| {
                const target_x: u32 = @intCast(@as(usize, x) + column);
                const value = source.pixel(@intCast(target_x), @intCast(target_y));
                const previous = self.pixel(@intCast(target_x), @intCast(target_y));
                self.set(target_x, target_y, waveformPixel(value, previous, mode));
            }
        }
    }
};

/// The host image plane and the refreshed glass plane, at the panel's
/// geometry. Both are allocated on the first pixel or refresh, so a run that
/// never draws pays nothing for a 1072x1448 panel.
pub const Planes = struct {
    geometry: proto.Geometry = .{},
    allocator: std.mem.Allocator = std.heap.page_allocator,
    image: Buffer = .{},
    glass: Buffer = .{},
    /// The recording run's trail observer (H6): resize barriers fire here,
    /// and fresh planes inherit it for their byte records.
    obs: ?observer.Observer = null,
    /// Pixels or refreshes dropped because the planes could not be allocated.
    unplaced: u32 = 0,

    /// Allocate both planes if they are not yet; false when that failed.
    pub fn ready(self: *Planes) bool {
        if (self.image.pixels.len != 0) return true;
        self.image = Buffer.alloc(self.allocator, self.geometry) catch return self.refuse();
        self.glass = Buffer.alloc(self.allocator, self.geometry) catch {
            self.image.free(self.allocator);
            return self.refuse();
        };
        self.image.obs = self.obs;
        self.glass.obs = self.obs;
        return true;
    }

    fn refuse(self: *Planes) bool {
        self.unplaced +%= 1;
        return false;
    }

    /// Change the panel. Drawn planes are dropped and re-made at the new size.
    pub fn resize(self: *Planes, geometry: proto.Geometry) void {
        self.deinit();
        self.geometry = geometry;
        if (self.obs) |o| o.barrier(.{ .component = .{ .owner = self, .what = .resize } });
    }

    pub fn deinit(self: *Planes) void {
        if (self.image.pixels.len != 0) self.image.free(self.allocator);
        if (self.glass.pixels.len != 0) self.glass.free(self.allocator);
    }
};

/// Bit offset of the nth packed pixel in one SPI data word.
pub fn pixelBitOffset(index: u32, bits_per_pixel: u5, big_endian: bool) u5 {
    const offset: u32 = index * bits_per_pixel;
    return @intCast(if (big_endian) 16 - bits_per_pixel - offset else offset);
}

/// Map the row-major input pixel into its panel location.
pub fn rotate(rotation: u16, column: u32, row: u32, width: u16, height: u16) struct { x: u32, y: u32 } {
    return switch (rotation & proto.wire.rotation_mask) {
        1 => .{ .x = @as(u32, height) - 1 - row, .y = column },
        2 => .{ .x = @as(u32, width) - 1 - column, .y = @as(u32, height) - 1 - row },
        3 => .{ .x = row, .y = @as(u32, width) - 1 - column },
        else => .{ .x = column, .y = row },
    };
}

/// A host observer called after a requested glass refresh has copied.
pub const RefreshHook = struct {
    context: *anyopaque,
    refreshFn: *const fn (*anyopaque) void,
};

/// The glass level a waveform leaves, given the old glass level. DU and A2
/// only drive pixels whose state changes: one already within `ghost_reach`
/// of its target is left alone, and one that flips keeps 1/8 of its old
/// distance as residue. GC16 and INIT drive every pixel and leave none.
const gc16_table: [256]u8 = blk: {
    var table: [256]u8 = undefined;
    for (0..256) |i| {
        const level: u16 = (@as(u16, @intCast(i)) * 15 + 127) / 255;
        table[i] = @intCast(level * 17);
    }
    break :blk table;
};

const ghost_black_table: [256]u8 = blk: {
    var table: [256]u8 = undefined;
    for (0..256) |i| {
        table[i] = ghost(0, @intCast(i));
    }
    break :blk table;
};

const ghost_white_table: [256]u8 = blk: {
    var table: [256]u8 = undefined;
    for (0..256) |i| {
        table[i] = ghost(0xFF, @intCast(i));
    }
    break :blk table;
};

fn waveformPixel(value: u8, previous: u8, mode: u16) u8 {
    if (mode == proto.waveform.init) return 0xFF;
    if (mode == proto.waveform.du or mode == proto.waveform.a2_m641 or mode == proto.waveform.a2_generic) {
        return if (value >= 128) ghost_white_table[previous] else ghost_black_table[previous];
    }
    if (mode == proto.waveform.gc16) return gc16_table[value];
    return value;
}

/// Levels within which a fast waveform leaves a pixel undriven.
const ghost_reach: u8 = 31;

fn ghost(target: u8, previous: u8) u8 {
    const distance = @as(i16, previous) - target;
    if (@abs(distance) <= ghost_reach) return previous;
    return @intCast(@as(i16, target) + @divTrunc(distance, 8));
}

fn word(panel: *eink.Panel, value: u16) void {
    _ = panel.exchange(@intCast(value >> 8));
    _ = panel.exchange(@intCast(value & 0xFF));
}

fn command(panel: *eink.Panel, code: proto.Command) void {
    word(panel, proto.preamble.command);
    word(panel, @backingInt(code));
}

fn data(panel: *eink.Panel, value: u16) void {
    word(panel, proto.preamble.write);
    word(panel, value);
}

fn openLoad(panel: *eink.Panel, width: u16, height: u16) void {
    command(panel, .load_area);
    data(panel, 0x0030);
    data(panel, 0);
    data(panel, 0);
    data(panel, width);
    data(panel, height);
}

fn refresh(panel: *eink.Panel, width: u16, height: u16, mode: u16) void {
    command(panel, .display_area);
    data(panel, 0);
    data(panel, 0);
    data(panel, width);
    data(panel, height);
    data(panel, mode);
}

test "the image plane clips writes outside the default 1072x1448 panel" {
    var panel = eink.Panel.init();
    panel.planes.allocator = std.testing.allocator;
    defer panel.deinit();
    try std.testing.expect(panel.planes.ready());
    panel.planes.image.set(1071, 1447, 0x55);
    panel.planes.image.set(1072, 0, 0xAA);
    panel.planes.image.set(0, 1448, 0xAA);
    try std.testing.expectEqual(@as(u8, 0x55), panel.planes.image.pixel(1071, 1447));
    try std.testing.expectEqual(@as(u8, 0), panel.planes.image.pixel(1072, 0));
    try std.testing.expectEqual(@as(usize, 1072 * 1448), panel.planes.glass.pixels.len);
}

test "a resized panel allocates and clips at its own geometry" {
    var panel = eink.Panel.init();
    panel.planes.allocator = std.testing.allocator;
    defer panel.deinit();
    panel.planes.resize(try proto.Geometry.parse("16x8"));
    try std.testing.expect(panel.planes.ready());
    panel.planes.image.set(15, 7, 9);
    panel.planes.image.set(16, 0, 9);
    try std.testing.expectEqual(@as(u8, 9), panel.planes.image.pixel(15, 7));
    try std.testing.expectEqual(@as(usize, 128), panel.planes.image.pixels.len);
    panel.planes.resize(.{});
    try std.testing.expectEqual(@as(usize, 0), panel.planes.image.pixels.len);
}

test "DU and both A2 LUT modes quantize to black and white over the blank glass" {
    const modes = [_]u16{ proto.waveform.du, proto.waveform.a2_m641, proto.waveform.a2_generic };
    for (modes) |mode| {
        var panel = eink.Panel.init();
        defer panel.deinit();
        openLoad(&panel, 4, 1);
        data(&panel, 0x407F);
        data(&panel, 0x80FF);
        refresh(&panel, 4, 1, mode);
        // The glass starts black, so the white pair flips and keeps an
        // eighth of the old black as residue (RA8EMU-559).
        const expected = [_]u8{ 0, 0, 0xE0, 0xE0 };
        for (expected, 0..) |value, x| {
            try std.testing.expectEqual(value, panel.planes.glass.pixel(@intCast(x), 0));
        }
    }
}

test "GC16 refresh preserves sixteen distinct grey levels" {
    var panel = eink.Panel.init();
    defer panel.deinit();
    openLoad(&panel, 16, 1);
    for (0..8) |pair| {
        const low: u16 = @intCast(pair * 2 * 17);
        const high: u16 = @intCast((pair * 2 + 1) * 17);
        data(&panel, low | (high << 8));
    }
    refresh(&panel, 16, 1, proto.waveform.gc16);
    for (0..16) |index| {
        try std.testing.expectEqual(@as(u8, @intCast(index * 17)), panel.planes.glass.pixel(@intCast(index), 0));
    }
}

test "INIT refresh clears its rectangle to white" {
    var panel = eink.Panel.init();
    defer panel.deinit();
    openLoad(&panel, 2, 1);
    data(&panel, 0x2412);
    refresh(&panel, 1, 1, proto.waveform.init);
    try std.testing.expectEqual(@as(u8, 0xFF), panel.planes.glass.pixel(0, 0));
    try std.testing.expectEqual(@as(u8, 0), panel.planes.glass.pixel(1, 0));
}

test "planes that cannot be allocated drop the write and count it" {
    var panel = eink.Panel.init();
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    panel.planes.allocator = failing.allocator();
    defer panel.deinit();
    try std.testing.expect(!panel.planes.ready());
    try std.testing.expectEqual(@as(u32, 1), panel.planes.unplaced);
    try std.testing.expectEqual(@as(usize, 0), panel.planes.image.pixels.len);
}

/// A recording observer the tests attach to a plane or the planes (H6).
const Hook = struct {
    writes: [16]W = undefined,
    write_count: usize = 0,
    barriers: usize = 0,

    const W = struct { offset: u64 = 0, pre: u8 = 0 };

    const vtable = observer.Observer.VTable{ .bytes = bytes, .barrier = barrier };

    fn bytes(ctx: *anyopaque, write: observer.Write) void {
        const self: *Hook = @ptrCast(@alignCast(ctx));
        self.writes[self.write_count] = .{ .offset = write.offset, .pre = write.pre[0] };
        self.write_count += 1;
    }

    fn barrier(ctx: *anyopaque, event: observer.Barrier) void {
        const self: *Hook = @ptrCast(@alignCast(ctx));
        switch (event) {
            .component => |c| if (c.what == .resize) {
                self.barriers += 1;
            },
            else => unreachable,
        }
    }

    fn obs(self: *Hook) observer.Observer {
        return .{ .ctx = self, .vtable = &vtable };
    }
};

test "a set records the pixel it changes, and nothing else" {
    var px: [16]u8 = @splat(0);
    var buf = Buffer{ .width = 4, .height = 4, .pixels = &px };
    var hook = Hook{};
    buf.obs = hook.obs();

    buf.set(1, 2, 0x99);
    try std.testing.expectEqual(@as(usize, 1), hook.write_count);
    try std.testing.expectEqual(@as(u64, 2 * 4 + 1), hook.writes[0].offset);
    try std.testing.expectEqual(@as(u8, 0), hook.writes[0].pre);
    try std.testing.expectEqual(@as(u8, 0x99), buf.pixel(1, 2));

    // Same value again, and a write outside the plane: no records.
    buf.set(1, 2, 0x99);
    buf.set(9, 0, 0x11);
    try std.testing.expectEqual(@as(usize, 1), hook.write_count);
}

test "a refresh records the pixels the waveform leaves different" {
    var src_px: [16]u8 = @splat(0x00);
    var source = Buffer{ .width = 4, .height = 4, .pixels = &src_px };
    var glass_px: [16]u8 = @splat(0xEE);
    var glass = Buffer{ .width = 4, .height = 4, .pixels = &glass_px };
    var hook = Hook{};
    glass.obs = hook.obs();

    glass.refreshFrom(&source, 0, 0, 4, 4, proto.waveform.gc16);
    // Every driven pixel changed from 0xEE; each records its old level.
    try std.testing.expectEqual(@as(usize, 16), hook.write_count);
    try std.testing.expectEqual(@as(u64, 0), hook.writes[0].offset);
    try std.testing.expectEqual(@as(u8, 0xEE), hook.writes[0].pre);
    try std.testing.expectEqual(@as(u8, 0x00), glass.pixel(0, 0));
}

test "a resize raises a barrier and fresh planes inherit the observer" {
    var planes = eink.image.Planes{};
    defer planes.deinit();
    var hook = Hook{};
    planes.obs = hook.obs();

    planes.resize(.{ .width = 4, .height = 4 });
    try std.testing.expectEqual(@as(usize, 1), hook.barriers);
    try std.testing.expect(planes.ready());
    planes.image.set(0, 0, 0x42);
    try std.testing.expectEqual(@as(usize, 1), hook.write_count);
}

test "a DU flip keeps an eighth of the old level as residue" {
    try std.testing.expectEqual(@as(u8, 0x1F), waveformPixel(0x00, 0xFF, proto.waveform.du));
    try std.testing.expectEqual(@as(u8, 0xE0), waveformPixel(0xFF, 0x00, proto.waveform.du));
    try std.testing.expectEqual(@as(u8, 0x10), waveformPixel(0x00, 0x80, proto.waveform.a2_m641));
}

test "a pixel within reach of its fast target is left undriven" {
    try std.testing.expectEqual(@as(u8, 0x1F), waveformPixel(0x00, 0x1F, proto.waveform.du));
    try std.testing.expectEqual(@as(u8, 0xE0), waveformPixel(0xFF, 0xE0, proto.waveform.a2_generic));
    try std.testing.expectEqual(@as(u8, 0x00), waveformPixel(0x00, 0x00, proto.waveform.du));
}

test "GC16 and INIT leave no residue" {
    try std.testing.expectEqual(@as(u8, 0x00), waveformPixel(0x00, 0x1F, proto.waveform.gc16));
    try std.testing.expectEqual(@as(u8, 0xFF), waveformPixel(0xFF, 0xE0, proto.waveform.gc16));
    try std.testing.expectEqual(@as(u8, 0xFF), waveformPixel(0x00, 0x1F, proto.waveform.init));
}

fn plane(pixels: []u8) Buffer {
    return .{ .width = @intCast(pixels.len), .height = 1, .pixels = pixels };
}

test "residue survives repeated DU refreshes until a GC16 clears it" {
    var white = [_]u8{ 0xFF, 0xFF };
    var black = [_]u8{ 0x00, 0x00 };
    var glass_pixels = [_]u8{ 0xFF, 0x00 };
    const white_plane = plane(&white);
    const black_plane = plane(&black);
    var glass = plane(&glass_pixels);

    glass.refreshFrom(&black_plane, 0, 0, 2, 1, proto.waveform.du);
    try std.testing.expectEqualSlices(u8, &.{ 0x1F, 0x00 }, glass.pixels);
    glass.refreshFrom(&black_plane, 0, 0, 2, 1, proto.waveform.du);
    try std.testing.expectEqualSlices(u8, &.{ 0x1F, 0x00 }, glass.pixels);
    glass.refreshFrom(&black_plane, 0, 0, 2, 1, proto.waveform.gc16);
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x00 }, glass.pixels);
    glass.refreshFrom(&white_plane, 0, 0, 2, 1, proto.waveform.du);
    try std.testing.expectEqualSlices(u8, &.{ 0xE0, 0xE0 }, glass.pixels);
    glass.refreshFrom(&white_plane, 0, 0, 2, 1, proto.waveform.init);
    try std.testing.expectEqualSlices(u8, &.{ 0xFF, 0xFF }, glass.pixels);
}

test "fast row-slice refresh matches per-pixel slow path across all waveforms" {
    const gpa = std.testing.allocator;
    const geom = proto.Geometry{ .width = 32, .height = 16 };
    var src = try Buffer.alloc(gpa, geom);
    defer src.free(gpa);
    var fast_dst = try Buffer.alloc(gpa, geom);
    defer fast_dst.free(gpa);
    var slow_dst = try Buffer.alloc(gpa, geom);
    defer slow_dst.free(gpa);
    for (0..src.pixels.len) |i| {
        src.pixels[i] = @truncate(i *% 47 +% 13);
        const seed: u8 = @truncate(i *% 29 +% 7);
        fast_dst.pixels[i] = seed;
        slow_dst.pixels[i] = seed;
    }
    const modes = [_]u16{
        proto.waveform.init,
        proto.waveform.gc16,
        proto.waveform.du,
        proto.waveform.a2_m641,
        proto.waveform.a2_generic,
        0x00FF,
    };
    for (modes) |mode| {
        fast_dst.refreshFrom(&src, 3, 2, 25, 11, mode);
        slow_dst.refreshSlow(&src, 3, 2, 25, 11, mode);
        try std.testing.expectEqualSlices(u8, slow_dst.pixels, fast_dst.pixels);
    }
}
