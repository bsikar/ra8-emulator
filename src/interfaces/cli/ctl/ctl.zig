//! ctl: the files of src/interfaces/cli/ctl/.

pub const args = @import("args.zig");
pub const branch = @import("branch.zig");
pub const cores = @import("cores.zig");
pub const diff = @import("diff.zig");
pub const disasm = @import("disasm.zig");
pub const discovery = @import("discovery.zig");
pub const events = @import("events.zig");
pub const nav = @import("nav.zig");
pub const write = @import("write.zig");

test {
    _ = args;
    _ = branch;
    _ = cores;
    _ = diff;
    _ = events;
    _ = nav;
}
