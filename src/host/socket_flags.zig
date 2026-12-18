//! The no-SIGPIPE send flag the host's network code needs.
//!
//! std.posix.MSG has no NOSIGNAL on Darwin or Windows. Darwin's
//! <sys/socket.h> gives MSG_NOSIGNAL 0x80000; Windows has no SIGPIPE, so the
//! flag is 0 there. Every other recv and send flag comes from std.posix.MSG.
const builtin = @import("builtin");
const std = @import("std");

/// Suppress SIGPIPE when sending to a closed peer.
pub const nosignal: u32 = if (builtin.os.tag.isDarwin())
    0x80000
else if (@hasDecl(std.posix.MSG, "NOSIGNAL"))
    std.posix.MSG.NOSIGNAL
else
    0;

const flags = @This();

test "off Darwin expected_nosignal is the std.posix value, or 0 without one" {
    if (builtin.os.tag.isDarwin()) return error.SkipZigTest;
    const expected_nosignal: u32 = if (@hasDecl(std.posix.MSG, "NOSIGNAL")) std.posix.MSG.NOSIGNAL else 0;
    try std.testing.expectEqual(expected_nosignal, flags.nosignal);
}
test "on Darwin expected_nosignal is the sys/socket.h value" {
    if (!builtin.os.tag.isDarwin()) return error.SkipZigTest;
    try std.testing.expectEqual(@as(u32, 0x80000), flags.nosignal);
}
