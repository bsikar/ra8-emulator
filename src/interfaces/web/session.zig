//! Thread-safe reusable live web workbench session (`ra8.web.session`,
//! RA8EMU-1607).
const std = @import("std");

const audio_mod = @import("audio.zig");
const Board = @import("ra8_board").board.Board;
const BoardRegistry = @import("ra8_board").BoardRegistry;
const cpu1_mod = @import("ra8_session").cpu1.bringup;
const disk_card = @import("ra8_components").sd_card.disk_card;
const fat_writer = @import("ra8_components").sd_card.fat_writer;
const harness = @import("ra8_session").harness;
const http = @import("http.zig");
const media = @import("session_media.zig");
const ops = @import("session_ops.zig");
const png = @import("png.zig");
const server = @import("server.zig");
const session_json = @import("session_json.zig");
const session_vtable = @import("session_vtable.zig");

pub const Options = struct {
    io: std.Io,
    board_name: []const u8 = "ra8d2",
    registry: ?*const BoardRegistry = null,
    cpu0_elf: ?[]const u8 = null,
    cpu0_name: []const u8 = "cpu0.elf",
    cpu1_elf: ?[]const u8 = null,
    cpu1_name: []const u8 = "cpu1.elf",
    cpu0_elf_path: ?[]const u8 = null,
    cpu1_elf_path: ?[]const u8 = null,
    sd_image_path: ?[]const u8 = null,
    sd_writable: bool = false,
    paused: bool = false,
    cpu0_insns_per_ms: u64 = 250_000,
    cpu1_insns_per_ms: u64 = 20_000,
    tick_ms: u32 = 10,
    png_compression: png.Compression = .fast,
};

pub const WebSession = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    sd_upload_mutex: std.Io.Mutex = .init,

    board_name: []u8,
    owned_registry: ?*BoardRegistry = null,
    registry: *const BoardRegistry,
    opened: ?harness.Harness = null,
    cpu1: *cpu1_mod.Cpu1,
    audio_tap: *audio_mod.AudioTapRing,

    cpu1_loaded: bool = false,
    cpu0_started: bool = false,
    cpu0_is_fallback: bool = true,
    paused: bool = false,
    boot_generation: u32 = 0,

    cpu0_elf_bytes: ?[]u8 = null,
    cpu0_name_buf: [session_json.max_elf_name_len]u8 = @splat(0),
    cpu0_name_len: usize = 0,

    cpu1_elf_bytes: ?[]u8 = null,
    cpu1_name_buf: [session_json.max_elf_name_len]u8 = @splat(0),
    cpu1_name_len: usize = 0,

    sd_image_path: ?[]u8 = null,
    sd_writable: bool = false,
    disk_sd: ?*disk_card.DiskCard = null,

    cpu0_insns_per_ms: u64 = 250_000,
    cpu1_insns_per_ms: u64 = 20_000,
    tick_ms: u32 = 10,
    png_compression: png.Compression = .fast,

    pub fn init(allocator: std.mem.Allocator, opts: Options) !*WebSession {
        var owned_reg: ?*BoardRegistry = null;
        if (opts.registry == null) {
            owned_reg = try allocator.create(BoardRegistry);
            owned_reg.?.* = BoardRegistry.init();
        }
        errdefer if (owned_reg) |r| allocator.destroy(r);

        var cpu1: ?*cpu1_mod.Cpu1 = try allocator.create(cpu1_mod.Cpu1);
        errdefer if (cpu1) |c| allocator.destroy(c);
        cpu1.?.* = .{};

        var tap: ?*audio_mod.AudioTapRing = try allocator.create(audio_mod.AudioTapRing);
        errdefer if (tap) |t| allocator.destroy(t);
        tap.?.* = .{};

        const name_copy = try allocator.dupe(u8, opts.board_name);
        errdefer allocator.free(name_copy);

        const self = try allocator.create(WebSession);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = opts.io,
            .board_name = name_copy,
            .owned_registry = owned_reg,
            .registry = opts.registry orelse owned_reg.?,
            .cpu1 = cpu1.?,
            .audio_tap = tap.?,
            .paused = opts.paused,
            .cpu0_insns_per_ms = @max(opts.cpu0_insns_per_ms, 1),
            .cpu1_insns_per_ms = opts.cpu1_insns_per_ms,
            .tick_ms = @max(opts.tick_ms, 1),
            .png_compression = opts.png_compression,
            .sd_writable = opts.sd_writable,
        };
        owned_reg = null;
        cpu1 = null;
        tap = null;
        errdefer self.deinitInner();

        try ops.loadInitialInputs(self, opts);
        try ops.rebootLocked(self);
        return self;
    }

    pub fn deinit(self: *WebSession) void {
        const allocator = self.allocator;
        self.deinitInner();
        allocator.destroy(self);
    }

    fn deinitInner(self: *WebSession) void {
        self.closeLiveLocked();
        if (self.disk_sd) |dc| {
            dc.deinit();
            self.disk_sd = null;
        }
        if (self.cpu0_elf_bytes) |b| self.allocator.free(b);
        if (self.cpu1_elf_bytes) |b| self.allocator.free(b);
        if (self.sd_image_path) |p| self.allocator.free(p);
        self.allocator.free(self.board_name);
        self.allocator.destroy(self.audio_tap);
        self.allocator.destroy(self.cpu1);
        if (self.owned_registry) |r| self.allocator.destroy(r);
    }

    pub fn handle(self: *WebSession) server.SessionHandle {
        return session_vtable.handleFor(self);
    }

    pub fn loadElf(self: *WebSession, slot: http.ElfSlot, name: []const u8, bytes: []const u8, reboot_now: bool) !void {
        return ops.loadElf(self, slot, name, bytes, reboot_now);
    }

    pub fn reboot(self: *WebSession) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        try ops.rebootLocked(self);
    }

    pub fn setPaused(self: *WebSession, paused: bool) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.paused = paused;
    }

    pub fn stepMs(self: *WebSession, ms: u32) !bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.paused or ms == 0) return false;
        try self.stepMsUnlocked(ms);
        return true;
    }

    pub fn tick(self: *WebSession) !bool {
        return self.stepMs(self.tick_ms);
    }

    pub fn panelDims(self: *WebSession) http.PanelDims {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const op = &(self.opened orelse return .{});
        return media.inspectDisplay(op.board()).dims();
    }

    pub fn touch(self: *WebSession, req: http.TouchRequest) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const op = &(self.opened orelse return error.NotReady);
        const brd = op.board();
        const dims = media.inspectDisplay(brd).dims();
        if (req.x >= dims.width or req.y >= dims.height) return error.InvalidArgument;
        switch (req.action) {
            .down => if (!media.injectTouch(brd, .down, req.x, req.y, 200)) return error.InternalError,
            .move => if (!media.injectTouch(brd, .move, req.x, req.y, 200)) return error.InternalError,
            .up => if (!media.injectTouch(brd, .up, req.x, req.y, 0)) return error.InternalError,
            .tap => try self.touchTapLocked(brd, req.x, req.y, req.ms),
        }
    }

    fn touchTapLocked(self: *WebSession, brd: *Board, x: u16, y: u16, hold_ms: u32) !void {
        if (!media.injectTouch(brd, .down, x, y, 200)) return error.InternalError;
        if (!self.paused) {
            const target_ms = @min(@max(hold_ms, self.tick_ms), 500);
            var elapsed: u32 = 0;
            while (elapsed < target_ms) : (elapsed += self.tick_ms) {
                try self.stepMsUnlocked(self.tick_ms);
                if (!media.touchPending(brd) and elapsed >= hold_ms) break;
            }
        }
        if (!media.injectTouch(brd, .up, x, y, 0)) return error.InternalError;
        if (!self.paused) {
            var drain: usize = 0;
            while (media.touchPending(brd) and drain < 6) : (drain += 1) {
                try self.stepMsUnlocked(self.tick_ms);
            }
        }
    }

    pub fn control(self: *WebSession, cmd: []const u8, arg: []const u8, out_buf: []u8) ![]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const op = &(self.opened orelse return error.NotReady);
        const brd = op.board();
        const res = try media.dispatchControl(brd, cmd, arg, out_buf);
        if (self.disk_sd) |dc| brd.card[0].card = dc.line();
        return res;
    }

    pub fn encodeFramePng(self: *WebSession, allocator: std.mem.Allocator, after_gen: ?u64) !http.FrameResult {
        var captured: media.CapturedFrame = undefined;
        var compression: png.Compression = .fast;
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const op = &(self.opened orelse return error.NotReady);
            const brd = op.board();
            const meta = media.inspectDisplay(brd);
            compression = self.png_compression;
            if (after_gen) |gen| {
                if (gen == meta.refresh_gen) {
                    return .{
                        .png = null,
                        .refresh_count = meta.refresh_gen,
                        .width = meta.width,
                        .height = meta.height,
                        .format = meta.formatName(),
                        .frontlight_cool = meta.frontlight_cool,
                        .frontlight_warm = meta.frontlight_warm,
                    };
                }
            }
            captured = try media.captureRawFrame(allocator, brd);
        }
        defer captured.deinit(allocator);
        const png_bytes = try media.encodeCapturedFrame(allocator, &captured, compression);
        return .{
            .png = png_bytes,
            .refresh_count = captured.meta.refresh_gen,
            .width = captured.meta.width,
            .height = captured.meta.height,
            .format = captured.meta.formatName(),
            .frontlight_cool = captured.meta.frontlight_cool,
            .frontlight_warm = captured.meta.frontlight_warm,
        };
    }

    pub fn readAudioSince(self: *WebSession, seq: u64, out_pcm: []i16) http.AudioChunk {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const rate_hz: u32 = if (self.opened) |*op| blk: {
            const snap = media.audioSnapshot(op.board());
            break :blk if (snap.sample_rate_hz > 0) snap.sample_rate_hz else 48_000;
        } else 48_000;
        const c = self.audio_tap.readSince(seq, out_pcm, rate_hz);
        return .{ .sample_count = c.samples_copied, .sample_rate_hz = c.sample_rate_hz, .next_seq = c.seq };
    }

    pub fn eventState(self: *WebSession) http.EventState {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var out: http.EventState = .{
            .audio_seq = self.audio_tap.total_frames,
            .paused = self.paused,
            .boot_generation = self.boot_generation,
        };
        const op = &(self.opened orelse return out);
        const brd = op.board();
        const dm = media.inspectDisplay(brd);
        const faults = media.collectFaults(brd);
        out.refresh_count = dm.refresh_gen;
        out.frontlight_cool = dm.frontlight_cool;
        out.frontlight_warm = dm.frontlight_warm;
        out.fault_count = @intCast(faults.count);
        out.has_critical_fault = faults.hasCritical();
        out.sim_time_ns = brd.time.base.now();
        return out;
    }

    pub fn maxSdUploadBytes(self: *const WebSession) u64 {
        return if (self.disk_sd) |dc| dc.maxUploadBytes() else fat_writer.max_sd_file_bytes;
    }

    pub fn uploadSdStream(
        self: *WebSession,
        rel_path: []const u8,
        content_len: u64,
        reader_ctx: *anyopaque,
        read_fn: http.StreamReadFn,
    ) !void {
        return ops.uploadSdStream(self, rel_path, content_len, reader_ctx, read_fn);
    }

    pub fn listSdFilesJsonAlloc(self: *WebSession, allocator: std.mem.Allocator) ![]u8 {
        return ops.listSdFilesJsonAlloc(self, allocator);
    }

    pub fn statusJsonAlloc(self: *WebSession, allocator: std.mem.Allocator) ![]u8 {
        return ops.statusJsonAlloc(self, allocator);
    }

    pub fn closeLiveLocked(self: *WebSession) void {
        if (self.cpu1_loaded) {
            self.cpu1.close(self.allocator);
            self.cpu1_loaded = false;
        }
        self.audio_tap.resetStream();
        if (self.opened) |*op| {
            op.deinit();
            self.opened = null;
        }
        self.cpu0_started = false;
    }

    fn stepMsUnlocked(self: *WebSession, ms: u32) !void {
        const op = &(self.opened orelse return error.NotReady);
        const sess = op.session();
        var rem: u32 = @min(ms, 1000);
        while (rem > 0) {
            const slice_ms: u32 = @min(rem, 20);
            rem -= slice_ms;
            try sess.setRunBudget(.cpu0, @max(self.cpu0_insns_per_ms * slice_ms, 1));
            _ = try sess.run(.cpu0, if (self.cpu0_started) .cont else .run);
            self.cpu0_started = true;
            if (self.cpu1_loaded and self.cpu1_insns_per_ms > 0) {
                try sess.setRunBudget(.cpu1, self.cpu1_insns_per_ms * slice_ms);
                _ = try sess.run(.cpu1, .cont);
            }
        }
    }

    pub fn setNameBuf(self: *WebSession, slot: http.ElfSlot, name: []const u8) void {
        const buf = if (slot == .cpu0) &self.cpu0_name_buf else &self.cpu1_name_buf;
        const len_ptr = if (slot == .cpu0) &self.cpu0_name_len else &self.cpu1_name_len;
        const n = @min(name.len, buf.len);
        @memcpy(buf[0..n], name[0..n]);
        len_ptr.* = n;
    }

    pub fn cpu0Name(self: *const WebSession) []const u8 {
        return self.cpu0_name_buf[0..self.cpu0_name_len];
    }

    pub fn cpu1Name(self: *const WebSession) []const u8 {
        return self.cpu1_name_buf[0..self.cpu1_name_len];
    }
};

test "WebSession boots built-in ra8d2 and dispatches controls and PNG frames" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    const ws = try WebSession.init(gpa, .{
        .io = io,
        .board_name = "ra8d2",
        .cpu0_insns_per_ms = 200,
        .tick_ms = 5,
    });
    defer ws.deinit();

    _ = try ws.tick();
    var cbuf: [64]u8 = undefined;
    const sw_res = try ws.control("sw1", "press", &cbuf);
    try std.testing.expectEqualStrings("sw1=pressed", sw_res);

    const frame = try ws.encodeFramePng(gpa, null);
    defer if (frame.png) |p| gpa.free(p);
    try std.testing.expect(frame.png != null);
    try std.testing.expectEqualSlices(u8, &png.png_signature, frame.png.?[0..8]);
}
