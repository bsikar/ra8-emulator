//! Acquire cooperating roots in one resolved-path order.
const std = @import("std");

const base = @import("base.zig");
const f = @import("test_fixture.zig");
const layout = @import("layout.zig");
const metadata = @import("metadata.zig");

pub const Pair = struct {
    first: base.Gate,
    second: ?base.Gate = null,
    pub fn acquire(a: *const base.Base, b: ?*const base.Base) !Pair {
        const target = b orelse return .{ .first = try a.gate(.exclusive) };
        if (std.mem.eql(u8, a.path, target.path)) {
            if (a.role != target.role or
                (try a.dir.stat(a.io)).inode != (try target.dir.stat(target.io)).inode) return error.OutsideRoot;
            return .{ .first = try a.gate(.exclusive) };
        }
        const ordered = std.mem.order(u8, a.path, target.path) == .lt;
        var first = try (if (ordered) a else target).gate(.exclusive);
        errdefer first.release();
        return .{ .first = first, .second = try (if (ordered) target else a).gate(.exclusive) };
    }
    pub fn release(self: *Pair) void {
        if (self.second) |*held| held.release();
        self.first.release();
    }
};

const gates = @This();

test "host gates serialize both roots and deduplicate identical resolved handles" {
    var fixture = try f.Fixture.init();
    defer fixture.deinit();
    var duplicate = try base.Base.existing(f.allocator, f.io, fixture.cache.path, .cache);
    defer duplicate.close();
    var shared = try gates.Pair.acquire(&fixture.cache, &duplicate);
    try std.testing.expect(shared.second == null);
    shared.release();
    var both = try gates.Pair.acquire(&fixture.kept, &fixture.cache);
    defer both.release();
    try std.testing.expect(both.second != null);
    for ([_]*const base.Base{ &fixture.cache, &fixture.kept }) |root| {
        const file = try metadata.open(f.io, root.dir, layout.root.gate, .read_write);
        defer file.close(f.io);
        try std.testing.expect(!try file.tryLock(f.io, .exclusive));
    }
}
