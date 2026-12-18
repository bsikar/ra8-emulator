//! Owned runtime namespace and stale-listener reclamation. Applications
//! supply a connect probe, so OS files remain below this host boundary.
const std = @import("std");

const base = @import("base.zig");
const fixture = @import("test_fixture.zig");
const layout = @import("layout.zig");
const metadata = @import("metadata.zig");
const name = @import("name.zig");

pub const State = enum { live, stale };
pub const Probe = struct {
    context: *anyopaque,
    connect: *const fn (*anyopaque, []const u8) anyerror!State,
};

pub const Directory = struct {
    root: base.Base,

    pub fn open(allocator: std.mem.Allocator, io: std.Io, runtime_path: []const u8) !Directory {
        return .{ .root = try base.Base.open(allocator, io, runtime_path, .runtime) };
    }

    pub fn close(self: *Directory) void {
        self.root.close();
    }

    pub fn path(self: *const Directory, allocator: std.mem.Allocator, leaf: []const u8) ![]u8 {
        return self.root.pathOf(allocator, try safeLeaf(leaf));
    }

    /// Returns a gate the caller holds until binding/announcing completes.
    /// A successful connect or any probe failure leaves both names intact.
    /// Applications must use this gate for listener publication too.
    pub fn prepare(self: *const Directory, socket: []const u8, discovery: []const u8, probe: Probe) !base.Gate {
        _ = try safeLeaf(socket);
        _ = try safeLeaf(discovery);
        if (std.mem.eql(u8, socket, discovery)) return error.BadName;
        var gate = try self.root.gate(.exclusive);
        errdefer gate.release();
        const absolute = try self.path(self.root.allocator, socket);
        defer self.root.allocator.free(absolute);
        if (try probe.connect(probe.context, absolute) == .live) return error.AlreadyServing;
        if (try kind(self, socket)) |socket_kind| {
            if (socket_kind != .unix_domain_socket) return error.OutsideRoot;
        }
        if (try kind(self, discovery)) |discovery_kind| {
            if (discovery_kind != .file) return error.OutsideRoot;
        }
        try erase(self, socket);
        try erase(self, discovery);
        return gate;
    }
};

fn safeLeaf(leaf: []const u8) ![]const u8 {
    _ = try name.component(leaf);
    if (name.classify(leaf).kind == .reserved) return error.BadName;
    return leaf;
}

fn kind(directory: *const Directory, leaf: []const u8) !?std.Io.File.Kind {
    const stat = directory.root.dir.statFile(
        directory.root.io,
        leaf,
        .{
            .follow_symlinks = false,
        },
    ) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    return stat.kind;
}

fn erase(directory: *const Directory, leaf: []const u8) !void {
    directory.root.dir.deleteFile(directory.root.io, leaf) catch |err| if (err != error.FileNotFound) return err;
}

const runtime = @This();

test "host lifecycle runtime probe preserves live discovery and reclaims only stale entries" {
    var f = try fixture.Fixture.init();
    defer f.deinit();
    const parent = try f.tmp.dir.realPathFileAlloc(fixture.io, ".", fixture.allocator);
    defer fixture.allocator.free(parent);
    const path = try std.fs.path.join(fixture.allocator, &.{ parent, "runtime" });
    defer fixture.allocator.free(path);
    var directory = try runtime.Directory.open(fixture.allocator, fixture.io, path);
    defer directory.close();
    try std.testing.expectError(error.FileNotFound, directory.root.dir.access(fixture.io, layout.root.tag, .{}));
    try directory.root.dir.writeFile(fixture.io, .{ .sub_path = "discovery", .data = "existing listener" });
    var state: runtime.State = .live;
    const callback = struct {
        fn connect(context: *anyopaque, absolute: []const u8) !runtime.State {
            try std.testing.expect(std.fs.path.isAbsolute(absolute));
            const value: *runtime.State = @ptrCast(@alignCast(context));
            return value.*;
        }
    };
    const probe: runtime.Probe = .{ .context = &state, .connect = callback.connect };
    try std.testing.expectError(error.AlreadyServing, directory.prepare("rpc.sock", "discovery", probe));
    try directory.root.dir.access(fixture.io, "discovery", .{});
    state = .stale;
    var gate = try directory.prepare("rpc.sock", "discovery", probe);
    gate.release();
    try std.testing.expectError(error.FileNotFound, directory.root.dir.access(fixture.io, "discovery", .{}));
    try std.testing.expectError(error.BadName, directory.path(fixture.allocator, "../outside"));
    try std.testing.expectError(error.BadName, directory.path(fixture.allocator, layout.root.marker));
}

test "host lifecycle runtime probe errors and unexpected kinds preserve discovery" {
    var f = try fixture.Fixture.init();
    defer f.deinit();
    const parent = try f.tmp.dir.realPathFileAlloc(fixture.io, ".", fixture.allocator);
    defer fixture.allocator.free(parent);
    const path = try std.fs.path.join(fixture.allocator, &.{ parent, "runtime-errors" });
    defer fixture.allocator.free(path);
    var directory = try runtime.Directory.open(fixture.allocator, fixture.io, path);
    defer directory.close();
    try metadata.ensure(fixture.io, directory.root.dir, "discovery", "preserve");
    var fail = true;
    const callback = struct {
        fn connect(context: *anyopaque, _: []const u8) !runtime.State {
            const value: *bool = @ptrCast(@alignCast(context));
            if (value.*) return error.OwnedProbeFailure;
            return .stale;
        }
    };
    const probe: runtime.Probe = .{ .context = &fail, .connect = callback.connect };
    try std.testing.expectError(error.OwnedProbeFailure, directory.prepare("rpc.sock", "discovery", probe));
    try metadata.expect(fixture.io, directory.root.dir, "discovery", "preserve");
    fail = false;
    try directory.root.dir.createDir(fixture.io, "rpc.sock", layout.directory_permissions);
    try std.testing.expectError(error.OutsideRoot, directory.prepare("rpc.sock", "discovery", probe));
    try metadata.expect(fixture.io, directory.root.dir, "discovery", "preserve");
}
