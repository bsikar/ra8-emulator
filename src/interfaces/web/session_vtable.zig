//! `SessionHandle` vtable bridge and RAM SD snapshot helper for `WebSession`
//! (`ra8.web.session_vtable`, RA8EMU-1607).
const std = @import("std");

const fat_writer = @import("ra8_components").sd_card.fat_writer;
const http = @import("http.zig");
const sd_image = @import("ra8_components").sd_card.image;
const server = @import("server.zig");
const session_mod = @import("session.zig");

pub const SavedBlock = struct {
    lba: u32,
    data: sd_image.Block,
};

pub const ImageSnapshot = struct {
    blocks: std.ArrayList(SavedBlock) = .empty,
    capacity_blocks: u32 = 0,
    valid: bool = false,

    pub fn deinit(self: *ImageSnapshot, allocator: std.mem.Allocator) void {
        self.blocks.deinit(allocator);
    }

    pub fn capture(allocator: std.mem.Allocator, img: *const sd_image.Image) !ImageSnapshot {
        var snap: ImageSnapshot = .{ .capacity_blocks = img.capacity_blocks, .valid = true };
        errdefer snap.deinit(allocator);
        var it = img.blocks.iterator();
        while (it.next()) |kv| {
            try snap.blocks.append(allocator, .{ .lba = kv.key_ptr.*, .data = kv.value_ptr.*.* });
        }
        return snap;
    }

    pub fn restore(self: *const ImageSnapshot, img: *sd_image.Image) void {
        img.release();
        if (self.capacity_blocks > 0) _ = img.resize(self.capacity_blocks);
        for (self.blocks.items) |sb| {
            _ = img.write(sb.lba, &sb.data);
        }
    }
};

pub fn handleFor(ws: *session_mod.WebSession) server.SessionHandle {
    return .{ .ctx = ws, .vtable = &vtable };
}

pub fn readStreamAll(reader_ctx: *anyopaque, read_fn: http.StreamReadFn, dst: []u8) http.StreamReadError!void {
    var filled: usize = 0;
    while (filled < dst.len) {
        const take = @min(fat_writer.stream_chunk_bytes, dst.len - filled);
        const got = try read_fn(reader_ctx, dst[filled .. filled + take]);
        if (got == 0) return error.TruncatedBody;
        filled += got;
    }
}

fn mapErr(err: anyerror) http.SessionError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidArgument, error.UnsupportedControl => error.InvalidArgument,
        error.ElfTooLarge, error.SdFileTooLarge => error.TooLarge,
        error.InvalidElfMagic, error.InvalidElfImage => error.InvalidElf,
        error.InvalidSdPath => error.InvalidPath,
        error.NotReady => error.NotReady,
        else => error.InternalError,
    };
}

const SliceReader = struct {
    data: []const u8,
    off: usize = 0,

    fn read(ctx: *anyopaque, dst: []u8) http.StreamReadError!usize {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (self.off >= self.data.len) return 0;
        const n = @min(dst.len, self.data.len - self.off);
        @memcpy(dst[0..n], self.data[self.off .. self.off + n]);
        self.off += n;
        return n;
    }
};

fn wsOf(ctx: *anyopaque) *session_mod.WebSession {
    return @ptrCast(@alignCast(ctx));
}

fn wsOfConst(ctx: *const anyopaque) *const session_mod.WebSession {
    return @ptrCast(@alignCast(ctx));
}

fn vStatusJson(ctx: *anyopaque, gpa: std.mem.Allocator) http.SessionError![]u8 {
    return wsOf(ctx).statusJsonAlloc(gpa) catch |e| return mapErr(e);
}

fn vFramePng(ctx: *anyopaque, gpa: std.mem.Allocator, after_gen: ?u64) http.SessionError!http.FrameResult {
    return wsOf(ctx).encodeFramePng(gpa, after_gen) catch |e| return mapErr(e);
}

fn vTouch(ctx: *anyopaque, req: http.TouchRequest) http.SessionError!void {
    return wsOf(ctx).touch(req) catch |e| return mapErr(e);
}

fn vControl(ctx: *anyopaque, cmd: []const u8, arg: []const u8, out_buf: []u8) http.SessionError![]const u8 {
    return wsOf(ctx).control(cmd, arg, out_buf) catch |e| return mapErr(e);
}

fn vLoadElf(
    ctx: *anyopaque,
    slot: http.ElfSlot,
    name: []const u8,
    bytes: []const u8,
    reboot_now: bool,
) http.SessionError!void {
    return wsOf(ctx).loadElf(slot, name, bytes, reboot_now) catch |e| return mapErr(e);
}

fn vUploadSd(ctx: *anyopaque, rel_path: []const u8, bytes: []const u8) http.SessionError!void {
    var sr: SliceReader = .{ .data = bytes };
    return wsOf(ctx).uploadSdStream(rel_path, bytes.len, &sr, SliceReader.read) catch |e| return mapErr(e);
}

fn vUploadSdStream(
    ctx: *anyopaque,
    rel_path: []const u8,
    len: u64,
    rctx: *anyopaque,
    rfn: http.StreamReadFn,
) http.SessionError!void {
    return wsOf(ctx).uploadSdStream(rel_path, len, rctx, rfn) catch |e| return mapErr(e);
}

fn vMaxSdBytes(ctx: *anyopaque) u64 {
    return wsOfConst(ctx).maxSdUploadBytes();
}

fn vPanelDims(ctx: *anyopaque) http.PanelDims {
    return wsOf(ctx).panelDims();
}

fn vListSdJson(ctx: *anyopaque, gpa: std.mem.Allocator) http.SessionError![]u8 {
    return wsOf(ctx).listSdFilesJsonAlloc(gpa) catch |e| return mapErr(e);
}

fn vReboot(ctx: *anyopaque) http.SessionError!void {
    return wsOf(ctx).reboot() catch |e| return mapErr(e);
}

fn vSetPaused(ctx: *anyopaque, paused: bool) http.SessionError!void {
    wsOf(ctx).setPaused(paused);
}

fn vReadAudio(ctx: *anyopaque, since_seq: u64, out_pcm: []i16) http.SessionError!http.AudioChunk {
    return wsOf(ctx).readAudioSince(since_seq, out_pcm);
}

fn vEventState(ctx: *anyopaque) http.EventState {
    return wsOf(ctx).eventState();
}

const vtable: server.SessionVTable = .{
    .statusJson = vStatusJson,
    .framePng = vFramePng,
    .touch = vTouch,
    .control = vControl,
    .loadElf = vLoadElf,
    .uploadSd = vUploadSd,
    .uploadSdStream = vUploadSdStream,
    .maxSdBytes = vMaxSdBytes,
    .panelDims = vPanelDims,
    .listSdJson = vListSdJson,
    .reboot = vReboot,
    .setPaused = vSetPaused,
    .readAudio = vReadAudio,
    .eventState = vEventState,
};

test "ImageSnapshot captures and restores RAM SD blocks cleanly" {
    const gpa = std.testing.allocator;
    var img = sd_image.Image.init(gpa);
    defer img.deinit();
    const blk: sd_image.Block = @splat(0x42);
    try std.testing.expect(img.write(3, &blk));

    var snap = try ImageSnapshot.capture(gpa, &img);
    defer snap.deinit(gpa);

    img.release();
    snap.restore(&img);
    var out: sd_image.Block = @splat(0);
    try std.testing.expect(img.read(3, &out));
    try std.testing.expectEqualSlices(u8, &blk, &out);
}
