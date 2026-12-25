//! Thin dispatcher connecting `ra8_emulator serve --mcp-http` to `ra8_mcp.http_cli`.
const ra8_mcp = @import("ra8_mcp");
const std = @import("std");

pub fn isMcpHttpArgv(argv: []const []const u8) bool {
    return ra8_mcp.http_cli.isMcpHttpArgv(argv);
}

pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    argv: []const []const u8,
) !u8 {
    return try ra8_mcp.http_cli.run(allocator, io, env, argv);
}
