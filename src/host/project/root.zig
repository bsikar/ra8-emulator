//! Host project configuration, build lifecycle and verified debugger handoff.
pub const config = @import("config.zig");
pub const files = @import("files.zig");
const handoff = @import("handoff.zig");
pub const map = @import("map.zig");
const project = @import("project.zig");
pub const receipt = @import("receipt.zig");
const sources = @import("sources.zig");

pub const Project = project.Project;

test {
    _ = config;
    _ = files;
    _ = handoff;
    _ = map;
    _ = project;
    _ = receipt;
    _ = sources;
}
