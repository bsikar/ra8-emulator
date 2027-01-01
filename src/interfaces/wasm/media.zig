//! Shared-memory RGBA8888 framebuffer and SSIE0 PCM audio ring bridge
//! for the wasm32-freestanding emulator backend (RA8EMU-1446).
const std = @import("std");

const abi = @import("abi.zig");
const Board = @import("ra8_board").board.Board;
const Harness = @import("ra8_session").harness.Harness;
const ssie = @import("ra8_chip").periph.ssie;

pub const max_fb_pixels: usize = 4096 * 4096;

pub const Media = struct {
    allocator: std.mem.Allocator,
    fb_header: abi.FbHeader = .{},
    fb_pixels: []u8 = &.{},
    argb_scratch: []u32 = &.{},
    audio: abi.AudioRing = .{},
    board: ?*Board = null,

    pub fn init(allocator: std.mem.Allocator) Media {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Media) void {
        self.detachBoard();
        if (self.fb_pixels.len != 0) self.allocator.free(self.fb_pixels);
        if (self.argb_scratch.len != 0) self.allocator.free(self.argb_scratch);
        self.fb_pixels = &.{};
        self.argb_scratch = &.{};
        self.fb_header = .{};
        self.audio.reset();
    }

    pub fn resetState(self: *Media) void {
        self.detachBoard();
        self.fb_header = .{};
        if (self.fb_pixels.len != 0) @memset(self.fb_pixels, 0);
        self.audio.reset();
    }

    /// Attach the SSIE0 transmit tap so shifted-out I2S samples populate the PCM ring.
    pub fn attachBoard(self: *Media, board: *Board) void {
        self.detachBoard();
        self.board = board;
        board.audio.channels[0].addListener(.{ .context = self, .sample = onSsieSample }) catch |err| {
            std.log.warn("wasm ssie tap failed: {s}", .{@errorName(err)});
        };
    }

    pub fn detachBoard(self: *Media) void {
        if (self.board) |board| {
            _ = board.audio.channels[0].removeListener(.{ .context = self, .sample = onSsieSample });
        }
        self.board = null;
    }

    /// Refresh the RGBA8888 framebuffer from GLCDC (preferred) or Session display fallback.
    pub fn refreshFramebuffer(self: *Media, harness: *Harness) !u32 {
        const board = harness.board();
        const width = board.display.panelWidth();
        const height = board.display.panelHeight();
        if (width != 0 and height != 0) {
            if (board.display.compositeInputs()) |source| {
                const count = std.math.mul(usize, width, height) catch return error.BadFrameShape;
                try self.ensureBuffers(width, height, count);
                switch (board.display.composite(source, board.display.domain.powered(), self.argb_scratch)) {
                    .picture => {
                        argbToRgba(self.argb_scratch, self.fb_pixels);
                        self.commitFrame(width, height, 0, 0, clampU16(width), clampU16(height));
                        return self.fb_header.generation;
                    },
                    .refused => {},
                }
            }
        }
        var gray = harness.session().frame(self.allocator) catch return self.fb_header.generation;
        defer gray.deinit(self.allocator);
        if (gray.width == 0 or gray.height == 0) return self.fb_header.generation;
        const count = std.math.mul(usize, gray.width, gray.height) catch return error.BadFrameShape;
        if (gray.pixels.len != count) return self.fb_header.generation;
        try self.ensureBuffers(gray.width, gray.height, count);
        grayToRgba(gray.pixels, self.fb_pixels);
        self.commitFrame(gray.width, gray.height, 0, 0, clampU16(gray.width), clampU16(gray.height));
        return self.fb_header.generation;
    }

    /// Update shared framebuffer from a grayscale session frame + dirty rect.
    pub fn writeGrayscale(
        self: *Media,
        width: u32,
        height: u32,
        pixels: []const u8,
        x: u16,
        y: u16,
        w: u16,
        h: u16,
    ) !void {
        if (width == 0 or height == 0) return error.BadFrameShape;
        const count = std.math.mul(usize, width, height) catch return error.BadFrameShape;
        if (pixels.len != count) return error.BadFrameShape;
        try self.ensureBuffers(width, height, count);
        grayToRgba(pixels, self.fb_pixels);
        self.commitFrame(width, height, x, y, w, h);
    }

    fn ensureBuffers(self: *Media, width: u32, height: u32, count: usize) !void {
        if (width == 0 or height == 0 or count == 0 or count > max_fb_pixels) return error.BadFrameShape;
        const expected = std.math.mul(usize, width, height) catch return error.BadFrameShape;
        if (expected != count) return error.BadFrameShape;
        _ = std.math.mul(u32, width, 4) catch return error.BadFrameShape;
        const rgba_len = std.math.mul(usize, count, 4) catch return error.BadFrameShape;
        const next_fb: ?[]u8 = if (self.fb_pixels.len != rgba_len)
            try self.allocator.alloc(u8, rgba_len)
        else
            null;
        errdefer if (next_fb) |buf| self.allocator.free(buf);
        const next_argb: ?[]u32 = if (self.argb_scratch.len != count)
            try self.allocator.alloc(u32, count)
        else
            null;
        if (next_fb) |buf| {
            @memset(buf, 0);
            if (self.fb_pixels.len != 0) self.allocator.free(self.fb_pixels);
            self.fb_pixels = buf;
        }
        if (next_argb) |buf| {
            @memset(buf, 0);
            if (self.argb_scratch.len != 0) self.allocator.free(self.argb_scratch);
            self.argb_scratch = buf;
        }
    }

    fn commitFrame(self: *Media, width: u32, height: u32, x: u16, y: u16, w: u16, h: u16) void {
        self.fb_header.magic = abi.fb_magic;
        self.fb_header.width = width;
        self.fb_header.height = height;
        self.fb_header.stride_bytes = width * 4;
        self.fb_header.format = abi.fb_format_rgba8888;
        self.fb_header.generation +%= 1;
        self.fb_header.setDirty(x, y, w, h);
    }

    fn onSsieSample(context: *anyopaque, word: u32) void {
        const self: *Media = @ptrCast(@alignCast(context));
        const board = self.board orelse return;
        const shape = ssie.tap.shape(board.audio.channels[0].ssicr) orelse return;
        self.audio.header.channels = shape.channels;
        self.audio.push(shape.toI16(word));
    }
};

/// Convert ARGB8888 words (`0xAARRGGBB`) into RGBA8888 bytes (`[R, G, B, 0xFF]`).
pub fn argbToRgba(argb: []const u32, rgba: []u8) void {
    for (argb, 0..) |pixel, i| {
        const base = i * 4;
        rgba[base] = @truncate(pixel >> 16);
        rgba[base + 1] = @truncate(pixel >> 8);
        rgba[base + 2] = @truncate(pixel);
        rgba[base + 3] = 0xFF;
    }
}

/// Expand grayscale bytes (`[L]`) into RGBA8888 bytes (`[L, L, L, 0xFF]`).
pub fn grayToRgba(gray: []const u8, rgba: []u8) void {
    for (gray, 0..) |luma, i| {
        const base = i * 4;
        rgba[base] = luma;
        rgba[base + 1] = luma;
        rgba[base + 2] = luma;
        rgba[base + 3] = 0xFF;
    }
}

fn clampU16(val: u32) u16 {
    return @intCast(@min(val, std.math.maxInt(u16)));
}

test "argbToRgba and grayToRgba produce Canvas2D ImageData RGBA8888 byte order" {
    const argb = [_]u32{ 0x0011_2233, 0xFFAA_BBCC };
    var rgba: [8]u8 = undefined;
    argbToRgba(&argb, &rgba);
    try std.testing.expectEqualSlices(u8, &.{ 0x11, 0x22, 0x33, 0xFF, 0xAA, 0xBB, 0xCC, 0xFF }, &rgba);

    const gray = [_]u8{ 0x40, 0xF0 };
    grayToRgba(&gray, &rgba);
    try std.testing.expectEqualSlices(u8, &.{ 0x40, 0x40, 0x40, 0xFF, 0xF0, 0xF0, 0xF0, 0xFF }, &rgba);
}

test "Media attaches SSIE0 listener and streams samples into the PCM ring" {
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    var media = Media.init(std.testing.allocator);
    defer media.deinit();
    media.attachBoard(&board);

    const ch0 = ssie.channelAddress(0);
    // DWL=1 (16-bit), FRM=0 (2 channels), PDTA=1 (right-justified), TEN=1.
    const ssicr_val = (1 << ssie.tap.dwl_shift) | ssie.tap.pdta | ssie.field.ten;
    board.audio.write(ch0 + ssie.off_ssicr, 4, ssicr_val);
    board.audio.write(ch0 + ssie.off_ssiftdr, 4, 0x0000_1122);
    board.audio.write(ch0 + ssie.off_ssiftdr, 4, 0x0000_FF00);

    try std.testing.expectEqual(@as(u32, 2), media.audio.available());
    var out: [2]i16 = undefined;
    try std.testing.expectEqual(@as(usize, 2), media.audio.readInto(&out));
    try std.testing.expectEqualSlices(i16, &.{ 0x1122, -256 }, &out);
}

test "ensureBuffers rejects u32 stride overflow and keeps prior state on failure" {
    var media = Media.init(std.testing.allocator);
    defer media.deinit();
    try media.writeGrayscale(2, 2, &.{ 1, 2, 3, 4 }, 0, 0, 2, 2);
    try std.testing.expectEqual(@as(u32, 2), media.fb_header.width);
    try std.testing.expectError(error.BadFrameShape, media.ensureBuffers(0x4000_0001, 1, 1));
    try std.testing.expectError(error.BadFrameShape, media.ensureBuffers(8192, 8192, 8192 * 8192));
    try std.testing.expectError(error.BadFrameShape, media.writeGrayscale(0, 4, &.{}, 0, 0, 0, 0));
    try std.testing.expectEqual(@as(u32, 2), media.fb_header.width);
}
