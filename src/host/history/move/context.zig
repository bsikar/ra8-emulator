//! Borrowed authorities held by a lifecycle caller throughout relocation.
const builtin = @import("builtin");
const std = @import("std");

const Base = @import("../base.zig").Base;
const file = @import("file.zig");
const fixture = @import("../test_fixture.zig");
const layout = @import("../layout.zig");
const lease_api = @import("../lease.zig");
const lock = @import("../lock.zig");
const machine_api = @import("../machine.zig");
const metadata = @import("../metadata.zig");
const name = @import("../name.zig");
const owner_api = @import("../owner.zig");

pub const Context = struct {
    source: *const Base,
    target: *const Base,
    authorities: []const std.Io.File,

    pub fn validate(self: Context, from: []const u8) !void {
        try self.source.owns(from);
        try self.target.checkMarked();
        try self.authorized(from);
        try owned(self.source, from);
    }

    pub fn authorized(self: Context, from: []const u8) !void {
        if (self.authorities.len < 2 or self.authorities.len > 4) return error.MissingAuthority;
        for (self.authorities) |held| {
            try metadata.ordinary(try held.stat(self.source.io));
        }
        try self.named(self.source, layout.root.gate, false, from);
        try self.named(self.target, layout.root.gate, false, from);
        var buffer: name.Buffer = undefined;
        const lease = name.lease(&buffer, name.classify(from).id);
        try self.named(self.source, lease, true, from);
        if (!std.mem.eql(u8, self.source.path, self.target.path)) try self.named(self.target, lease, true, from);
    }

    fn named(self: Context, base: *const Base, leaf: []const u8, lease: bool, from: []const u8) !void {
        const opened = try metadata.open(base.io, base.dir, leaf, .read_only);
        defer opened.close(base.io);
        const expected = try file.opened(opened);
        for (self.authorities) |held| {
            if (!expected.same(try file.opened(held))) continue;
            if (!try held.tryLock(base.io, .exclusive)) return error.Locked;
            if (lease) try lease_api.validate(base.io, base.dir, held, name.classify(from).id);
            return;
        }
        return error.MissingAuthority;
    }

    pub fn owned(base: *const Base, entry: []const u8) !void {
        var dir = try base.dir.openDir(base.io, entry, .{ .follow_symlinks = false });
        defer dir.close(base.io);
        const machine = machine_api;
        const owner = owner_api;
        var bytes: [owner.max_bytes]u8 = undefined;
        const record = try owner.read(base.io, dir, &bytes);
        var host: [machine.limits.host]u8 = undefined;
        const local = machine.hostName(&host);
        if (std.mem.eql(u8, local, machine.unknown) or !std.mem.eql(u8, local, record.host)) return error.OtherHost;
    }

    pub fn recheck(
        self: Context,
        from: []const u8,
        source_id: file.State,
        source_root: file.State,
        target_root: file.State,
    ) !void {
        try self.authorized(from);
        const io = self.source.io;
        var source = try std.Io.Dir.cwd().openDir(io, self.source.path, .{ .follow_symlinks = false });
        defer source.close(io);
        var target = try std.Io.Dir.cwd().openDir(io, self.target.path, .{ .follow_symlinks = false });
        defer target.close(io);
        if (!source_root.same(try file.here(source)) or
            !target_root.same(try file.here(target)) or
            !source_id.same(try file.state(source, from))) return error.IdentityConflict;
    }

    pub fn marker(root: *const Base) ![]const u8 {
        return switch (root.role) {
            .cache => layout.root.marker_text,
            .kept => layout.root.kept_marker_text,
            .runtime => error.WrongRole,
        };
    }
};

const self_mod = @This();

test "native context requires the actual named gate and source lease" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var f = try fixture.Fixture.init();
    defer f.deinit();
    var session = try f.create('a');
    defer fixture.Fixture.abandon(&session);
    var gate = try f.cache.gate(.exclusive);
    defer gate.release();
    const ctx: self_mod.Context = .{
        .source = &f.cache,
        .target = &f.cache,
        .authorities = &.{ gate.file, session.lock },
    };
    try ctx.validate(&session.id);
    const wrong: self_mod.Context = .{
        .source = &f.cache,
        .target = &f.cache,
        .authorities = &.{ gate.file, gate.file },
    };
    try std.testing.expectError(error.MissingAuthority, wrong.validate(&session.id));
    const absent: self_mod.Context = .{ .source = &f.cache, .target = &f.cache, .authorities = &.{} };
    try std.testing.expectError(error.MissingAuthority, absent.validate(&session.id));
    var target_gate = try f.kept.gate(.exclusive);
    defer target_gate.release();
    const target_lease = try lock.create(fixture.io, f.kept.dir, &session.id);
    defer target_lease.close(fixture.io);
    const incomplete: self_mod.Context = .{
        .source = &f.cache,
        .target = &f.kept,
        .authorities = &.{
            gate.file,
            target_gate.file,
            session.lock,
        },
    };
    try std.testing.expectError(error.MissingAuthority, incomplete.validate(&session.id));
    const complete: self_mod.Context = .{
        .source = &f.cache,
        .target = &f.kept,
        .authorities = &.{
            gate.file,
            target_gate.file,
            session.lock,
            target_lease,
        },
    };
    try complete.validate(&session.id);
}
