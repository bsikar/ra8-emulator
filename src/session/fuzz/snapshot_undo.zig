//! Block-device undo journal, attachment teardown guard, and executable cache
//! invalidation helpers for `GuestSnapshot` (RA8EMU-1505).
const std = @import("std");

const attachment_snapshot = @import("../board/attachments.zig");
const blocks = @import("ra8_board").snapshot.blocks;
const Board = @import("ra8_board").board.Board;
const observer_mod = @import("ra8_chip").core.cpu.memory.observer;
const pool_mod = @import("snapshot_pool.zig");
const sd_snap = @import("ra8_board").snapshot.sd;
const session_faults = @import("../board/faults/faults.zig");
const session_plug = @import("../board/plug.zig");
const State = @import("../harness/state.zig").State;
const storage_snap = @import("ra8_board").snapshot.storage;

pub const page_size = pool_mod.page_size;
pub const Page = pool_mod.Page;
pub const PageReader = pool_mod.PageReader;
pub const PageWriter = pool_mod.PageWriter;
pub const Stats = pool_mod.Stats;
pub const LocalPool = pool_mod.LocalPool;

/// Block-device (SPI SD, SDHI SD, OSPI NOR, Option MRAM) CoW undo tracker.
pub const BlockUndo = struct {
    sd_journal: blocks.Journal,
    host_journal: blocks.Journal,
    nor_dirty: bool = false,
    options_programs: u32 = 0,
    options_cells: usize = 0,
    options_locked: bool = false,
    options_hash: u64 = 0,
    restoring: bool = false,

    const sd_vtable: observer_mod.Observer.VTable = .{
        .bytes = onSdBytes,
        .barrier = onSdBarrier,
    };
    const host_vtable: observer_mod.Observer.VTable = .{
        .bytes = onHostBytes,
        .barrier = onHostBarrier,
    };
    const nor_vtable: observer_mod.Observer.VTable = .{
        .bytes = onNorBytes,
        .barrier = onNorBarrier,
    };

    pub fn init(allocator: std.mem.Allocator) BlockUndo {
        return .{
            .sd_journal = blocks.Journal.init(allocator),
            .host_journal = blocks.Journal.init(allocator),
        };
    }

    pub fn deinit(self: *BlockUndo, board: *Board) void {
        self.detach(board);
        self.sd_journal.deinit();
        self.host_journal.deinit();
    }

    pub fn capture(self: *BlockUndo, board: *Board) error{OutOfMemory}!void {
        try self.sd_journal.capture(&board.sd.img.blocks);
        try self.host_journal.capture(&board.host_card.img.blocks);
        self.nor_dirty = false;
        self.options_programs = board.options.programs;
        self.options_cells = board.options.otp.written.count();
        self.options_locked = board.options.locked;
        self.options_hash = hashOptions(board);
        self.attach(board);
    }

    pub fn attach(self: *BlockUndo, board: *Board) void {
        board.sd.img.obs = .{ .ctx = self, .vtable = &sd_vtable };
        board.host_card.img.obs = .{ .ctx = self, .vtable = &host_vtable };
        board.nor.obs = .{ .ctx = self, .vtable = &nor_vtable };
    }

    pub fn detach(self: *BlockUndo, board: *Board) void {
        if (board.sd.img.obs) |o| if (o.ctx == @as(*anyopaque, self)) {
            board.sd.img.obs = null;
        };
        if (board.host_card.img.obs) |o| if (o.ctx == @as(*anyopaque, self)) {
            board.host_card.img.obs = null;
        };
        if (board.nor.obs) |o| if (o.ctx == @as(*anyopaque, self)) {
            board.nor.obs = null;
        };
    }

    /// Revert mutated SD/SDHI/NOR/MRAM storage in fast mode using `blocks.Journal`
    /// with full section fallback on barriers or NOR/MRAM writes.
    pub fn rollbackFast(self: *BlockUndo, board: *Board, non_mem_blob: []const u8) !void {
        self.restoring = true;
        defer {
            self.restoring = false;
            self.attach(board);
        }
        var need_sd_reload = false;
        _ = self.sd_journal.rollback(&board.sd.img.blocks) catch |err| switch (err) {
            error.NeedsFullRestore => need_sd_reload = true,
            else => return err,
        };
        _ = self.host_journal.rollback(&board.host_card.img.blocks) catch |err| switch (err) {
            error.NeedsFullRestore => need_sd_reload = true,
            else => return err,
        };
        if (need_sd_reload) {
            try sd_snap.load(board, non_mem_blob);
            try self.sd_journal.finishFullRestore(&board.sd.img.blocks);
            try self.host_journal.finishFullRestore(&board.host_card.img.blocks);
        }
        if (self.nor_dirty or self.optionsChanged(board)) {
            try storage_snap.load(board, non_mem_blob);
            self.nor_dirty = false;
        }
    }

    /// Re-sync journals after a full board/files restore.
    pub fn finishFullRestore(self: *BlockUndo, board: *Board) !void {
        self.nor_dirty = false;
        try self.sd_journal.finishFullRestore(&board.sd.img.blocks);
        try self.host_journal.finishFullRestore(&board.host_card.img.blocks);
        self.attach(board);
    }

    fn optionsChanged(self: *const BlockUndo, board: *const Board) bool {
        return board.options.programs != self.options_programs or
            board.options.otp.written.count() != self.options_cells or
            board.options.locked != self.options_locked or
            hashOptions(board) != self.options_hash;
    }

    fn hashOptions(board: *const Board) u64 {
        var acc: u64 = 0;
        var it = board.options.otp.written.iterator();
        while (it.next()) |kv| {
            const mixed = (@as(u64, kv.key_ptr.*) *% 0x9E37_79B9_7F4A_7C15) ^ @as(u64, kv.value_ptr.*);
            acc +%= mixed;
        }
        return acc;
    }

    fn onSdBytes(ctx: *anyopaque, write: observer_mod.Write) void {
        const self: *BlockUndo = @ptrCast(@alignCast(ctx));
        if (self.restoring or write.pre.len != blocks.block_bytes) return;
        const idx: u32 = @intCast(write.offset / blocks.block_bytes);
        self.sd_journal.record(idx, write.pre[0..blocks.block_bytes]) catch self.sd_journal.markBarrier();
    }

    fn onSdBarrier(ctx: *anyopaque, _: observer_mod.Barrier) void {
        const self: *BlockUndo = @ptrCast(@alignCast(ctx));
        if (!self.restoring) self.sd_journal.markBarrier();
    }

    fn onHostBytes(ctx: *anyopaque, write: observer_mod.Write) void {
        const self: *BlockUndo = @ptrCast(@alignCast(ctx));
        if (self.restoring or write.pre.len != blocks.block_bytes) return;
        const idx: u32 = @intCast(write.offset / blocks.block_bytes);
        self.host_journal.record(idx, write.pre[0..blocks.block_bytes]) catch self.host_journal.markBarrier();
    }

    fn onHostBarrier(ctx: *anyopaque, _: observer_mod.Barrier) void {
        const self: *BlockUndo = @ptrCast(@alignCast(ctx));
        if (!self.restoring) self.host_journal.markBarrier();
    }

    fn onNorBytes(ctx: *anyopaque, _: observer_mod.Write) void {
        const self: *BlockUndo = @ptrCast(@alignCast(ctx));
        if (!self.restoring) self.nor_dirty = true;
    }

    fn onNorBarrier(ctx: *anyopaque, _: observer_mod.Barrier) void {
        const self: *BlockUndo = @ptrCast(@alignCast(ctx));
        if (!self.restoring) self.nor_dirty = true;
    }
};

/// Fingerprint guard ensuring `Faults` and `Plugs` attachments revert cleanly
/// even when running in fast (`full_periph_restore = false`) mode.
pub const AttachmentGuard = struct {
    fingerprint: u64 = 0,
    riic_held_low: bool = false,
    touch_held_low: bool = false,

    pub fn capture(
        self: *AttachmentGuard,
        board: *const Board,
        plugs: *const session_plug.Plugs,
        faults: *const session_faults.Faults,
    ) void {
        self.fingerprint = computeFingerprint(board, plugs, faults);
        self.riic_held_low = board.wire.controller.devices.held_low;
        self.touch_held_low = board.wire.touchline.devices.held_low;
    }

    pub fn restoreIfChanged(self: *const AttachmentGuard, state: *State, non_mem_blob: []const u8) !void {
        const board = &state.board;
        board.wire.controller.devices.held_low = self.riic_held_low;
        board.wire.touchline.devices.held_low = self.touch_held_low;
        if (computeFingerprint(board, &state.plugs, &state.faults) == self.fingerprint) return;
        var prepared = try attachment_snapshot.prepare(board, state.files.attachments, non_mem_blob);
        defer prepared.deinit();
        prepared.commit(board, state.files.attachments);
        board.wire.controller.devices.held_low = self.riic_held_low;
        board.wire.touchline.devices.held_low = self.touch_held_low;
    }

    fn hashWrappers(h: *std.hash.Wyhash, list: anytype) void {
        for (list) |entry| {
            const present: u8 = if (entry != null) 1 else 0;
            h.update(&.{present});
            if (entry) |w| h.update(std.mem.asBytes(&w.mode));
        }
    }

    fn computeFingerprint(
        board: *const Board,
        plugs: *const session_plug.Plugs,
        faults: *const session_faults.Faults,
    ) u64 {
        var h = std.hash.Wyhash.init(0x51A7_FA01);
        h.update(std.mem.asBytes(&plugs.instance_count));
        h.update(std.mem.asBytes(&plugs.snapshot_owned_count));
        h.update(std.mem.asBytes(&plugs.fitted_count));
        for (plugs.fitted[0..plugs.fitted_count]) |item| {
            h.update(std.mem.asBytes(&item.at));
            h.update(item.name);
        }
        h.update(std.mem.asBytes(&board.wire.controller.devices.held_low));
        h.update(std.mem.asBytes(&board.wire.touchline.devices.held_low));
        hashWrappers(&h, faults.wrapped);
        hashWrappers(&h, faults.spi_parts.held);
        hashWrappers(&h, faults.uart_parts.held);
        return h.final();
    }
};

/// Invalidate decode and formed-block caches across CPU0 and CPU1 for a restored
/// page range `[address, address + len)`.
pub fn invalidateExecRange(state: *State, address: u32, len: usize) void {
    state.decoded.invalidateRange(address, len);
    state.formed.invalidateRange(address, len);
    if (state.files.pair) |pair| {
        if (pair.core.cpu.decoded) |d| d.invalidateRange(address, len);
        if (pair.core.cpu.blocks) |b| b.invalidateRange(address, len);
    }
}

/// Reset per-core execution accelerators after a fast CPU restore.
pub fn resetCoreAccelerators(state: *State) void {
    state.cpu.metrics_epoch +%= 1;
    state.cpu.trip = .{};
    state.quiet.stirAll();
    if (state.files.pair) |pair| {
        pair.core.cpu.metrics_epoch +%= 1;
        pair.core.cpu.trip = .{};
        if (pair.core.cpu.quiet) |q| q.stirAll();
    }
}
