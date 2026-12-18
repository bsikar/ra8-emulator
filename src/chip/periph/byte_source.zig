//! A host byte stream a model polls at board boundaries (ADR 0004).
//!
//! Models below the applications never open host handles. A model that
//! takes host input holds a ByteSource, and the application fills it from
//! the host library: `context` is one word the read function owns (a host
//! handle, say), and `readFn` hands back what is waiting without blocking.
const std = @import("std");

pub const ByteSource = struct {
    context: usize,
    readFn: *const fn (context: usize, into: []u8) ?usize,

    /// Move what is waiting into `into`. Null means nothing is waiting and
    /// the caller asks again next boundary; 0 means end of input.
    pub fn read(self: ByteSource, into: []u8) ?usize {
        return self.readFn(self.context, into);
    }
};

/// Hands back `context` bytes of 'a', or null for nothing waiting at 0.
fn fill(context: usize, into: []u8) ?usize {
    if (context == 0) return null;
    const count = @min(context, into.len);
    @memset(into[0..count], 'a');
    return count;
}

test "a byte source reads through its function with its own context" {
    var bytes: [8]u8 = undefined;
    const three: ByteSource = .{ .context = 3, .readFn = fill };
    try std.testing.expectEqual(@as(?usize, 3), three.read(&bytes));
    try std.testing.expectEqualStrings("aaa", bytes[0..3]);
    const idle: ByteSource = .{ .context = 0, .readFn = fill };
    try std.testing.expectEqual(@as(?usize, null), idle.read(&bytes));
}
