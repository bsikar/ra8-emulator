//! Which CPU runs the image. The Zig core is the only one, so any name but
//! `zig` is refused as unknown. `--cpu zig` stays accepted for scripts that pass it.
const std = @import("std");

pub const Choice = enum {
    zig,

    /// The value `--cpu` takes, spelled as the enum is.
    pub fn parse(text: []const u8) ?Choice {
        return std.meta.stringToEnum(Choice, text);
    }
};

test "--cpu takes zig and nothing else (RA8EMU-606)" {
    try std.testing.expectEqual(Choice.zig, Choice.parse("zig").?);
    try std.testing.expect(Choice.parse("other") == null);
    try std.testing.expect(Choice.parse("lockstep") == null);
    try std.testing.expect(Choice.parse("Zig") == null);
    try std.testing.expect(Choice.parse("") == null);
}
