//! Per-machine memory mutation hooks for recording runs.
//!
//! - `Store.write` (H1): pre-image + initiator; OSPI defers to Flash hooks (H3).
//! - `DirectMemory.write` (H2): fast-path pre-image (or disable fast writes).
//! - Barriers (H5): `Store.wipe`, `Store.attachExternal`, `Store.map`, snapshot load.
//!
//! Addresses are canonicalized to backing-region base + offset so aliases fold
//! together. Pre-image slices are valid only for the duration of the callback.
const Initiator = @import("initiator.zig").Initiator;
const std = @import("std");

/// A byte write about to happen: the storage it lands on, where inside it,
/// who wrote, and the bytes there before.
pub const Write = struct {
    base: u32,
    offset: u64,
    initiator: Initiator,
    /// The bytes the storage holds before the write. Valid only during the
    /// observer call.
    pre: []const u8,
    /// The bytes being written.
    new: []const u8 = &.{},
};

/// A structural change around byte writes.
pub const Barrier = union(enum) {
    /// `Store.wipe`: owned regions zeroed, mapped windows dropped.
    wipe,
    /// A snapshot load's commit: regions zeroed, windows replaced, bytes
    /// applied.
    snapshot_load,
    /// `Store.attachExternal`: the SDRAM aperture now reaches the board's
    /// backing.
    attach_external,
    /// `Store.map`: a fresh zeroed window opened.
    mapped: struct { base: u32, size: u32 },
    /// A component's structural change (H3/H6): the whole part was reset,
    /// installed from a snapshot, resized, released or replaced wholesale,
    /// so byte records taken before it no longer describe it. `owner` is
    /// the component instance; the trail needs no more.
    component: Component,
};

/// Which structural change a component barrier names.
const Component = struct {
    owner: *const anyopaque,
    what: enum { reset, install, resize, release, reformat, owner_replaced },
};

pub const Observer = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        bytes: *const fn (ctx: *anyopaque, write: Write) void,
        barrier: *const fn (ctx: *anyopaque, event: Barrier) void,
    };

    pub fn bytes(self: Observer, write: Write) void {
        self.vtable.bytes(self.ctx, write);
    }

    pub fn barrier(self: Observer, event: Barrier) void {
        self.vtable.barrier(self.ctx, event);
    }
};

test "memory observer forwards Write records and all Barrier events to vtable" {
    const Sink = struct {
        writes: u32 = 0,
        last_base: u32 = 0,
        last_offset: u64 = 0,
        last_init: Initiator = .none,
        last_pre_len: usize = 0,
        last_new_len: usize = 0,
        barriers: u32 = 0,
        last_mapped_size: u32 = 0,

        fn onBytes(ctx: *anyopaque, w: Write) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.writes += 1;
            self.last_base = w.base;
            self.last_offset = w.offset;
            self.last_init = w.initiator;
            self.last_pre_len = w.pre.len;
            self.last_new_len = w.new.len;
        }

        fn onBarrier(ctx: *anyopaque, event: Barrier) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.barriers += 1;
            switch (event) {
                .mapped => |m| self.last_mapped_size = m.size,
                else => {},
            }
        }
    };
    var sink: Sink = .{};
    const obs: Observer = .{
        .ctx = &sink,
        .vtable = &.{ .bytes = Sink.onBytes, .barrier = Sink.onBarrier },
    };

    obs.bytes(.{
        .base = 0x2200_0000,
        .offset = 0x40,
        .initiator = .cpu0,
        .pre = &.{ 1, 2 },
        .new = &.{ 3, 4 },
    });
    try std.testing.expectEqual(@as(u32, 1), sink.writes);
    try std.testing.expectEqual(@as(u32, 0x2200_0000), sink.last_base);
    try std.testing.expectEqual(@as(u64, 0x40), sink.last_offset);
    try std.testing.expectEqual(Initiator.cpu0, sink.last_init);
    try std.testing.expectEqual(@as(usize, 2), sink.last_pre_len);
    try std.testing.expectEqual(@as(usize, 2), sink.last_new_len);

    var owner: u8 = 0;
    obs.barrier(.wipe);
    obs.barrier(.snapshot_load);
    obs.barrier(.attach_external);
    obs.barrier(.{ .mapped = .{ .base = 0x9000_0000, .size = 4096 } });
    obs.barrier(.{ .component = .{ .owner = &owner, .what = .reset } });
    try std.testing.expectEqual(@as(u32, 5), sink.barriers);
    try std.testing.expectEqual(@as(u32, 4096), sink.last_mapped_size);
}
