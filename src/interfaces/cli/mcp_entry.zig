//! CLI dispatch adapter for `ra8_emulator mcp` honoring `-Dmcp=true|false`.
const ra8_mcp = @import("ra8_mcp");
const std = @import("std");

pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    environ: *const std.process.Environ.Map,
    argv: []const []const u8,
) !u8 {
    return ra8_mcp.cli.run(allocator, io, environ, argv);
}
