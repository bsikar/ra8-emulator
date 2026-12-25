//! Bridges `ra8_snapshot.cow.CowSnapshot` into `ra8_session.fuzz.snapshot.CowBackend`
//! for `ShadowPool` CoW dirty-page tracking under `BudgetAllocator` (RA8EMU-1505).
const std = @import("std");

const cow = @import("ra8_snapshot").cow;
const fuzz_snap = @import("ra8_session").fuzz.snapshot;

pub const CowBridge = struct {
    cow_snap: cow.CowSnapshot,

    pub fn init(allocator: std.mem.Allocator) CowBridge {
        return .{ .cow_snap = cow.CowSnapshot.init(allocator) };
    }

    pub fn deinit(self: *CowBridge) void {
        self.cow_snap.deinit();
    }

    pub fn backend(self: *CowBridge) fuzz_snap.CowBackend {
        return .{
            .context = self,
            .onWriteFn = onWrite,
            .markBarrierFn = markBarrier,
            .restoreDirtyFn = restoreDirty,
            .finishFullRestoreFn = finishFullRestore,
            .clearCacheFn = clearCache,
            .statsFn = stats,
        };
    }

    fn onWrite(
        ctx: *anyopaque,
        base: u32,
        offset: u64,
        len: usize,
        reader: fuzz_snap.PageReader,
    ) anyerror!void {
        const self: *CowBridge = @ptrCast(@alignCast(ctx));
        const adapted: cow.PageReader = .{
            .context = reader.context,
            .readFn = reader.readFn,
        };
        try self.cow_snap.onWrite(base, offset, len, adapted);
    }

    fn markBarrier(ctx: *anyopaque) void {
        const self: *CowBridge = @ptrCast(@alignCast(ctx));
        self.cow_snap.markBarrier();
    }

    fn restoreDirty(ctx: *anyopaque, writer: fuzz_snap.PageWriter) anyerror!usize {
        const self: *CowBridge = @ptrCast(@alignCast(ctx));
        const adapted: cow.PageWriter = .{
            .context = writer.context,
            .writeFn = writer.writeFn,
        };
        return self.cow_snap.restoreDirty(adapted);
    }

    fn finishFullRestore(ctx: *anyopaque) void {
        const self: *CowBridge = @ptrCast(@alignCast(ctx));
        self.cow_snap.finishFullRestore();
    }

    fn clearCache(ctx: *anyopaque) void {
        const self: *CowBridge = @ptrCast(@alignCast(ctx));
        self.cow_snap.clearCache();
    }

    fn stats(ctx: *anyopaque) fuzz_snap.Stats {
        const self: *CowBridge = @ptrCast(@alignCast(ctx));
        const s = self.cow_snap.stats();
        return .{
            .cached_pages = s.cached_pages,
            .dirty_pages = s.dirty_pages,
            .restores = s.restores,
            .pages_restored = s.pages_restored,
            .full_fallbacks = s.full_fallbacks,
        };
    }
};
