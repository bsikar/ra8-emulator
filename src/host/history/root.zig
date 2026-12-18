//! Host-only lifecycle and byte storage capabilities. Applications own
//! these resources and inject callbacks into the embedding API.
pub const app_dirs = @import("../app_dirs.zig");
pub const base = @import("base.zig");
pub const branches_file = @import("branches_file.zig");
pub const budget = @import("budget.zig");
pub const catalog = @import("catalog.zig");
pub const gates = @import("gates.zig");
pub const layout = @import("layout.zig");
pub const lease = @import("lease.zig");
pub const lock = @import("lock.zig");
pub const machine = @import("machine.zig");
pub const metadata = @import("metadata.zig");
pub const move = @import("move/root.zig");
pub const name = @import("name.zig");
pub const owner = @import("owner.zig");
pub const pack_file = @import("pack_file.zig");
pub const paths = @import("paths.zig");
pub const prune = @import("prune.zig");
pub const readback = @import("readback.zig");
pub const recover = @import("recover.zig");
pub const remove = @import("remove.zig");
pub const rename = @import("rename.zig");
pub const resources = @import("resources.zig");
pub const runtime = @import("runtime.zig");
pub const scratch = @import("scratch.zig");
pub const session = @import("session.zig");
pub const storage = @import("storage.zig");
pub const sweep = @import("sweep.zig");

test "host lifecycle root exposes only host libraries" {
    _ = session.Session;
    _ = storage.Store;
    _ = budget.Shares;
}

test {
    _ = base;
    _ = branches_file;
    _ = budget;
    _ = catalog;
    _ = gates;
    _ = layout;
    _ = lease;
    _ = lock;
    _ = machine;
    _ = metadata;
    _ = move;
    _ = name;
    _ = owner;
    _ = pack_file;
    _ = paths;
    _ = prune;
    _ = readback;
    _ = recover;
    _ = remove;
    _ = rename;
    _ = resources;
    _ = runtime;
    _ = scratch;
    _ = session;
    _ = storage;
    _ = sweep;
}
