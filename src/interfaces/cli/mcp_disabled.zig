//! Stub `ra8_mcp` module selected when built with `-Dmcp=false`.
const std = @import("std");

pub const cli = struct {
    pub fn run(
        allocator: std.mem.Allocator,
        io: std.Io,
        environ: *const std.process.Environ.Map,
        argv: []const []const u8,
    ) !u8 {
        _ = allocator;
        _ = environ;
        _ = argv;
        return writeDisabled(io);
    }
};

pub const http_cli = struct {
    pub fn isMcpHttpArgv(argv: []const []const u8) bool {
        for (argv) |arg| {
            if (std.mem.eql(u8, arg, "--mcp-http")) return true;
        }
        return false;
    }

    pub fn run(
        allocator: std.mem.Allocator,
        io: std.Io,
        env: *const std.process.Environ.Map,
        argv: []const []const u8,
    ) !u8 {
        _ = allocator;
        _ = env;
        _ = argv;
        return writeDisabled(io);
    }
};

fn writeDisabled(io: std.Io) !u8 {
    var ebuf: [256]u8 = undefined;
    var ew = std.Io.File.stderr().writerStreaming(io, &ebuf);
    try ew.interface.writeAll("ra8_emulator: built without MCP support (rebuild with -Dmcp=true)\n");
    try ew.interface.flush();
    return 2;
}
