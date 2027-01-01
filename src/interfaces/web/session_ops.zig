//! ELF loading, reboot/snapshot persistence, time-travel history activation,
//! streaming FAT32 microSD upload, and status JSON operations for `WebSession`
//! (`ra8.web.session_ops`, RA8EMU-1607, RA8EMU-1731, RA8EMU-1737, RA8EMU-1751).
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const catalog = @import("ra8_chip").core.machine.catalog;
const disk_card = @import("ra8_components").sd_card.disk_card;
const fat_writer = @import("ra8_components").sd_card.fat_writer;
const http = @import("http.zig");
const Machine = @import("ra8_chip").core.machine.Machine;
const media = @import("session_media.zig");
const session_cp = @import("ra8_session").custom_part;
const session_json = @import("session_json.zig");
const session_mod = @import("session.zig");
const session_vtable = @import("session_vtable.zig");
const sparse_disk = @import("ra8_host").sparse_disk;
const switches = @import("ra8_board").switches;

pub const WebSession = session_mod.WebSession;

pub fn loadInitialInputs(self: *WebSession, opts: session_mod.Options) !void {
    if (opts.sd_image_path) |p| self.sd_image_path = try self.allocator.dupe(u8, p);
    try loadElfOpt(self, .cpu0, opts.cpu0_elf, opts.cpu0_name, opts.cpu0_elf_path);
    try loadElfOpt(self, .cpu1, opts.cpu1_elf, opts.cpu1_name, opts.cpu1_elf_path);
    if (self.sd_image_path) |p| {
        const backing = try sparse_disk.PositionalDisk.open(self.allocator, self.io, p, opts.sd_writable);
        const dc = disk_card.DiskCard.init(
            self.allocator,
            disk_card.backingFrom(sparse_disk.PositionalDisk, backing),
            opts.sd_writable,
        ) catch |err| {
            backing.close();
            return err;
        };
        errdefer dc.deinit();
        try fat_writer.ensureFormatted(dc, fat_writer.default_volume_label);
        self.disk_sd = dc;
    }
}

fn loadElfOpt(
    self: *WebSession,
    slot: http.ElfSlot,
    raw_opt: ?[]const u8,
    name: []const u8,
    path_opt: ?[]const u8,
) !void {
    const dest = if (slot == .cpu0) &self.cpu0_elf_bytes else &self.cpu1_elf_bytes;
    const target_machine = resolveTargetMachine(self);
    const map_opt = if (slot == .cpu0) target_machine.memory else null;
    if (raw_opt) |bytes| {
        try session_json.validateElfBytesFor(bytes, map_opt);
        dest.* = try self.allocator.dupe(u8, bytes);
        self.setNameBuf(slot, name);
    } else if (path_opt) |p| {
        const raw = try session_json.readBoundedFileAlloc(self.allocator, self.io, p, session_json.max_elf_bytes);
        errdefer self.allocator.free(raw);
        try session_json.validateElfBytesFor(raw, map_opt);
        dest.* = raw;
        self.setNameBuf(slot, std.fs.path.basename(p));
    }
}

pub fn loadElf(
    self: *WebSession,
    slot: http.ElfSlot,
    name: []const u8,
    bytes: []const u8,
    reboot_now: bool,
) !void {
    const target_machine = resolveTargetMachine(self);
    const map_opt = if (slot == .cpu0) target_machine.memory else null;
    // Validate full PT_LOAD bounds & vector table BEFORE touching existing ELF (RA8EMU-1751).
    try session_json.validateElfBytesFor(bytes, map_opt);
    var dup: ?[]u8 = try self.allocator.dupe(u8, bytes);
    errdefer if (dup) |b| self.allocator.free(b);

    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    const elf_slot = if (slot == .cpu0) &self.cpu0_elf_bytes else &self.cpu1_elf_bytes;
    const old_bytes = elf_slot.*;
    var old_name_buf: [session_json.max_elf_name_len]u8 = undefined;
    const old_name = if (slot == .cpu0) self.cpu0Name() else self.cpu1Name();
    @memcpy(old_name_buf[0..old_name.len], old_name);

    const default_name = if (slot == .cpu0) "cpu0.elf" else "cpu1.elf";
    elf_slot.* = dup.?;
    self.setNameBuf(slot, if (name.len > 0) name else default_name);

    if (reboot_now) {
        rebootLocked(self) catch |err| {
            rollbackElf(self, slot, elf_slot, old_bytes, old_name_buf[0..old_name.len]);
            return err;
        };
    }
    dup = null;
    if (old_bytes) |old| self.allocator.free(old);
}

fn rollbackElf(
    self: *WebSession,
    slot: http.ElfSlot,
    elf_slot: *?[]u8,
    old_bytes: ?[]u8,
    old_name: []const u8,
) void {
    elf_slot.* = old_bytes;
    self.setNameBuf(slot, old_name);
    if (self.opened != null) return;
    rebootLocked(self) catch |re| {
        std.log.warn("web session rollback reboot failed: {s}", .{@errorName(re)});
    };
}

pub fn rebootLocked(self: *WebSession) !void {
    var sd_snap: session_vtable.ImageSnapshot = .{};
    defer sd_snap.deinit(self.allocator);
    if (self.opened) |*old_op| {
        if (self.disk_sd == null) {
            sd_snap = try session_vtable.ImageSnapshot.capture(self.allocator, &old_op.board().host_card.img);
        }
    }
    self.closeLiveLocked();
    self.clearControlCache();
    self.invalidatePngCache();

    const target_machine = resolveTargetMachine(self);
    const fallback_elf = if (self.cpu0_elf_bytes == null)
        try media.buildIdleThumbElf(self.allocator, target_machine)
    else
        null;
    defer if (fallback_elf) |f| self.allocator.free(f);
    const elf0 = self.cpu0_elf_bytes orelse fallback_elf.?;
    self.cpu0_is_fallback = self.cpu0_elf_bytes == null;

    self.opened = try session_cp.openWithRegistry(
        self.allocator,
        self.io,
        .{ .elf_bytes = elf0, .history_frames = self.history_frames },
        self.registry,
        self.board_name,
    );
    errdefer self.closeLiveLocked();

    const op = &self.opened.?;
    const brd = op.board();
    self.audio_tap.attachBoard(&brd.audio);
    self.serial_tap.attachBoard(brd);
    self.gpio_tap.attachBoard(brd);
    if (self.cpu1_elf_bytes) |raw1| {
        try self.cpu1.openBytes(self.allocator, op, raw1);
        self.cpu1_loaded = true;
    }
    if (self.disk_sd) |dc| {
        dc.resetBusState();
        brd.card.card = dc.line();
    } else if (sd_snap.valid) {
        sd_snap.restore(&brd.host_card.img);
    }
    self.boot_generation +|= 1;
}

pub fn resolveTargetMachine(self: *const WebSession) *const Machine {
    const resolved = self.registry.resolve(self.board_name) orelse return &catalog.ra8d2;
    return switch (resolved) {
        .builtin => |m| m,
        .custom => |entry| entry.part.resolveBaseMachine() orelse &catalog.ra8p1,
    };
}

pub fn uploadSdStream(
    self: *WebSession,
    rel_path: []const u8,
    content_len: u64,
    reader_ctx: *anyopaque,
    read_fn: http.StreamReadFn,
) !void {
    try fat_writer.validateSdRelPath(rel_path);
    if (content_len > self.maxSdUploadBytes()) return error.SdFileTooLarge;
    self.sd_upload_mutex.lockUncancelable(self.io);
    defer self.sd_upload_mutex.unlock(self.io);
    if (self.disk_sd) |dc| {
        const hooks: fat_writer.LockHooks = .{ .ctx = self, .lock = lockThunk, .unlock = unlockThunk };
        try fat_writer.upsertFileStreaming(.{ .disk = dc }, rel_path, content_len, reader_ctx, read_fn, hooks);
        return;
    }
    const n_bytes: usize = @intCast(content_len);
    const buf = try self.allocator.alloc(u8, n_bytes);
    defer self.allocator.free(buf);
    try session_vtable.readStreamAll(reader_ctx, read_fn, buf);
    try uploadSdMem(self, rel_path, buf);
}

fn uploadSdMem(self: *WebSession, rel_path: []const u8, bytes: []const u8) !void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const op = &(self.opened orelse return error.NotReady);
    const brd = op.board();
    try fat_writer.upsertFileIntoImage(self.allocator, &brd.host_card.img, rel_path, bytes);
    brd.host_card.state = .idle;
    brd.host_card.past_end = 0;
}

pub fn listSdFilesJsonAlloc(self: *WebSession, allocator: std.mem.Allocator) ![]u8 {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const op = &(self.opened orelse return error.NotReady);
    const brd = op.board();
    const st = media.storageStatus(brd, self.disk_sd);
    const store: fat_writer.SectorStore = if (self.disk_sd) |dc|
        .{ .disk = dc }
    else
        .{ .mem_ro = &brd.host_card.img };
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try session_json.writeStoreFilesJson(allocator, store, st.present, st.mounted, st.capacity_bytes, &out.writer);
    return out.toOwnedSlice();
}

pub fn statusJsonAlloc(self: *WebSession, allocator: std.mem.Allocator) ![]u8 {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    const op = &(self.opened orelse return error.NotReady);
    const brd = op.board();
    const dm = media.inspectDisplay(brd);
    const st = media.storageStatus(brd, self.disk_sd);
    const store: fat_writer.SectorStore = if (self.disk_sd) |dc|
        .{ .disk = dc }
    else
        .{ .mem_ro = &brd.host_card.img };
    const tel = media.collectTelemetry(brd);
    const faults = media.collectFaults(brd);
    const label = if (brd.custom_part) |*cp_m| cp_m.spec.label else brd.desc().name;
    const hist = op.history();

    const lctx: LookupCtx = .{ .ws = self, .brd = brd };
    const lookup: session_json.ControlValueLookup = .{ .ctx = &lctx, .getFn = lookupControlValue };
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try session_json.writeStatusJson(.{
        .board_name = self.board_name,
        .board_label = label,
        .paused = self.paused,
        .boot_generation = self.boot_generation,
        .sim_time_ns = brd.time.base.now(),
        .refresh_count = dm.refresh_gen,
        .panel = dm.dims(),
        .frontlight_cool = dm.frontlight_cool,
        .frontlight_warm = dm.frontlight_warm,
        .frontlight_enabled = dm.frontlight_enabled,
        .audio_seq = self.audio_tap.total_frames,
        .audio_snap = media.audioSnapshot(brd),
        .serial_seq = self.serial_tap.total_bytes,
        .history_count = hist.len(),
        .history_capacity = hist.capacity,
        .history_cursor = hist.cursor,
        .cpu0_loaded = true,
        .cpu0_name = if (self.cpu0_elf_bytes != null) self.cpu0Name() else "idle-stub",
        .cpu0_size = if (self.cpu0_elf_bytes) |b| b.len else 0,
        .cpu0_is_fallback = self.cpu0_is_fallback,
        .cpu1_loaded = self.cpu1_loaded,
        .cpu1_name = if (self.cpu1_elf_bytes != null) self.cpu1Name() else "",
        .cpu1_size = if (self.cpu1_elf_bytes) |b| b.len else 0,
        .sd_present = st.present,
        .sd_mounted = st.mounted,
        .sd_capacity_bytes = st.capacity_bytes,
        .sd_summary = fat_writer.summarizeStore(allocator, store),
        .max_sd_upload_bytes = self.maxSdUploadBytes(),
        .sd_disk_backed = self.disk_sd != null,
        .controls = media.controlsFor(brd),
        .control_values = lookup,
        .board_for_leds = brd,
        .telemetry = &tel,
        .faults = &faults,
    }, &out.writer);
    return out.toOwnedSlice();
}

const LookupCtx = struct {
    ws: *const WebSession,
    brd: *const Board,
};

fn lookupControlValue(ctx: *const anyopaque, cmd: []const u8) ?[]const u8 {
    const lctx: *const LookupCtx = @ptrCast(@alignCast(ctx));
    if (media.builtinControlCurrentArg(lctx.brd, cmd)) |v| return v;
    return lctx.ws.getCachedControlValue(cmd);
}

fn lockThunk(ctx: *anyopaque) void {
    const self: *WebSession = @ptrCast(@alignCast(ctx));
    self.mutex.lockUncancelable(self.io);
}

fn unlockThunk(ctx: *anyopaque) void {
    const self: *WebSession = @ptrCast(@alignCast(ctx));
    self.mutex.unlock(self.io);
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
        .tap => try touchTapLocked(self, brd, req.x, req.y, req.ms),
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
    if (media.builtinTapSwitchIndex(brd, cmd, arg)) |sw_idx| {
        media.setBuiltinSwitch(brd, sw_idx, true);
        if (!self.paused) try self.stepMsUnlocked(50);
        media.setBuiltinSwitch(brd, sw_idx, false);
        return std.fmt.bufPrint(out_buf, "{s}=tapped", .{switches.user[sw_idx].name}) catch "ok";
    }
    const res = try media.dispatchControl(brd, cmd, arg, out_buf);
    self.control_cache.record(cmd, arg);
    if (self.disk_sd) |dc| brd.card.card = dc.line();
    return res;
}

test "session_ops exports WebSession operations" {
    try std.testing.expect(@sizeOf(WebSession) > 0);
}
