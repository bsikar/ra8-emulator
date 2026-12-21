//! Per-machine memory mutation hooks for recording runs.
//!
//! - `Store.write` (H1): pre-image + initiator; OSPI defers to Flash hooks (H3).
//! - `DirectMemory.write` (H2): fast-path pre-image (or disable fast writes).
//! - Barriers (H5): `Store.wipe`, `Store.attachExternal`, `Store.map`, snapshot load.
//!
//! Addresses are canonicalized to backing-region base + offset so aliases fold
//! together. Pre-image slices are valid only for the duration of the callback.
const Initiator = @import("initiator.zig").Initiator;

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
pub const Component = struct {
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
