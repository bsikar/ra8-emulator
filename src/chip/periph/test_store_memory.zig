//! Memory for inline peripheral tests: the Zig core's store, held on the heap
//! so a fixture can be returned by value without its handle dangling.
const std = @import("std");

pub const Guest = @import("../core/cpu/memory/guest/guest.zig").Guest;
const Store = @import("../core/cpu/memory/store.zig").Store;

pub fn open() !Guest {
    const store = try std.testing.allocator.create(Store);
    errdefer std.testing.allocator.destroy(store);
    store.* = try Store.init(null);
    return .{ .store = store };
}

pub fn close(memory: Guest) void {
    memory.store.deinit();
    std.testing.allocator.destroy(memory.store);
}
