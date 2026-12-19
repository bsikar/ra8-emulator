//! Bridges `ra8_snapshot.cow.CowSnapshot` into `ra8_session.fuzz.snapshot.CowBackend`
//! so every CLI fuzz worker uses `src/snapshot/cow.zig` for dirty-page resets.
const std = @import("std");

const cow = @import("ra8_snapshot").cow;
const fuzz_snap = @import("ra8_session").fuzz.snapshot;

pub const Adapter = struct {
    cow_snap: cow.CowSnapshot,

    pub fn init(allocator: std.mem.Allocator) Adapter {
        return .{ .cow_snap = cow.CowSnapshot.init(allocator) };
    }

    pub fn deinit(self: *Adapter) void {
        self.cow_snap.deinit();
    }

    pub fn backend(self: *Adapter) fuzz_snap.CowBackend {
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
        const self: *Adapter = @ptrCast(@alignCast(ctx));
        const adapted: cow.PageReader = .{
            .context = reader.context,
            .readFn = reader.readFn,
        };
        try self.cow_snap.onWrite(base, offset, len, adapted);
    }

    fn markBarrier(ctx: *anyopaque) void {
        const self: *Adapter = @ptrCast(@alignCast(ctx));
        self.cow_snap.markBarrier();
    }

    fn restoreDirty(ctx: *anyopaque, writer: fuzz_snap.PageWriter) anyerror!usize {
        const self: *Adapter = @ptrCast(@alignCast(ctx));
        const adapted: cow.PageWriter = .{
            .context = writer.context,
            .writeFn = writer.writeFn,
        };
        return self.cow_snap.restoreDirty(adapted);
    }

    fn finishFullRestore(ctx: *anyopaque) void {
        const self: *Adapter = @ptrCast(@alignCast(ctx));
        self.cow_snap.finishFullRestore();
    }

    fn clearCache(ctx: *anyopaque) void {
        const self: *Adapter = @ptrCast(@alignCast(ctx));
        self.cow_snap.clearCache();
    }

    fn stats(ctx: *anyopaque) fuzz_snap.Stats {
        const self: *Adapter = @ptrCast(@alignCast(ctx));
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

// --- tests ---

test "Adapter bridges CowSnapshot stats and clearCache through CowBackend" {
    var adapter = Adapter.init(std.testing.allocator);
    defer adapter.deinit();
    const b = adapter.backend();
    b.clearCacheFn(b.context);
    try std.testing.expectEqual(@as(u64, 0), b.statsFn(b.context).restores);
}
