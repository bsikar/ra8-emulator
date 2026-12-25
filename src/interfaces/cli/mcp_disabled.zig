//! Stub `ra8_mcp` module used when built with `-Dmcp=false` so `zig-mcp` is never fetched.
const std = @import("std");

pub const cli = struct {
    pub fn run(
        _: std.mem.Allocator,
        io: std.Io,
        _: *const std.process.Environ.Map,
        _: []const []const u8,
    ) !u8 {
        var buf: [256]u8 = undefined;
        var ew = std.Io.File.stderr().writerStreaming(io, &buf);
        try ew.interface.writeAll("error: ra8_emulator was built with -Dmcp=false\n");
        try ew.interface.flush();
        return 2;
    }
};
