//! Admit frozen startup images before a kept history can recover or write.
const served_card = @import("served_card.zig");
const served_media = @import("served_media.zig");
const served_setup = @import("served_setup.zig");
const session = @import("ra8_session");

const std = @import("std");

const history = @import("ra8_host").history;
const Image = @import("served_second.zig").Image;
const root = @import("ra8_session").history_root;

/// A kept root is immutable; recovery must not move it under another name.
pub fn checkRootRename(io: std.Io, dir: std.Io.Dir) !void {
    var pending = (try history.rename.pending(io, dir)) orelse return;
    defer pending.deinit();
    const note = pending.parsed.value;
    if (note.space == .top and
        (std.mem.eql(u8, note.from, history.layout.files.root) or
            std.mem.eql(u8, note.to, history.layout.files.root))) return error.RootRenamePending;
}

pub const Images = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    first: Image,
    second: ?Image,
    owned_first: ?[]u8 = null,
    owned_second: ?[]u8 = null,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, path: []const u8, bytes: ?[]const u8, second: ?Image) Images {
        return .{
            .gpa = gpa,
            .io = io,
            .first = if (bytes) |b| .{ .bytes = b } else .{ .path = path },
            .second = second,
        };
    }

    pub fn deinit(self: *Images) void {
        if (self.owned_first) |bytes| self.gpa.free(bytes);
        if (self.owned_second) |bytes| self.gpa.free(bytes);
    }

    pub fn firstBytes(self: *const Images) ?[]const u8 {
        return switch (self.first) {
            .path => null,
            .bytes => |bytes| bytes,
        };
    }

    pub fn check(self: *Images, recorded: root.Root) !void {
        if ((recorded.elf1 == null) != (self.second == null)) return error.ImageMismatch;
        const first = try self.read(self.first, &self.owned_first);
        if (!std.mem.eql(u8, &root.identity(first), &recorded.elf0.identity)) return error.ImageMismatch;
        self.first = .{ .bytes = first };
        if (self.second) |image| {
            const second = try self.read(image, &self.owned_second);
            if (!std.mem.eql(u8, &root.identity(second), &recorded.elf1.?.identity)) return error.ImageMismatch;
            self.second = .{ .bytes = second };
        }
    }

    fn read(self: *Images, image: Image, owned: *?[]u8) ![]const u8 {
        switch (image) {
            .bytes => |bytes| return bytes,
            .path => |path| {
                if (owned.*) |bytes| return bytes;
                const bytes = try std.Io.Dir.cwd().readFileAlloc(
                    self.io,
                    path,
                    self.gpa,
                    .limited(session.harness.limits.max_elf_bytes),
                );
                owned.* = bytes;
                return bytes;
            },
        }
    }
};

/// Reopen uses only the frozen root; host paths are never consulted again.
pub fn media(self: anytype, startup: served_setup.Startup) !void {
    const codec = served_media;
    if (self.history) |bind| if (bind.reopened) {
        if (bind.media_bytes) |bytes| try codec.load(self.owner.board(), bytes);
        if (self.owner.session().persistent_recorder) |recorder| recorder.root_bytes = bind.media_bytes.?.len;
        self.media = bind.root.?.media;
        return;
    };
    if (startup.media) |bytes| {
        try codec.load(self.owner.board(), bytes);
    } else try served_card.stage(self, startup.card);
    const recorder = self.owner.session().persistent_recorder orelse return;
    self.media = try codec.save(self.gpa, self.owner.board(), recorder);
}

const test_gpa = std.testing.allocator;
const test_io = std.testing.io;

fn testRecorded() root.Root {
    return .{
        .snapshot_version = 1,
        .elf0 = .{ .identity = root.identity("first"), .bytes = "first" },
        .elf1 = .{ .identity = root.identity("second"), .bytes = "second" },
    };
}

test "admitted file bytes stay frozen when both source paths change" {
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(test_io, .{ .sub_path = "first", .data = "first" });
    try temp.dir.writeFile(test_io, .{ .sub_path = "second", .data = "second" });
    const first = try temp.dir.realPathFileAlloc(test_io, "first", test_gpa);
    defer test_gpa.free(first);
    const second = try temp.dir.realPathFileAlloc(test_io, "second", test_gpa);
    defer test_gpa.free(second);
    var images = Images.init(test_gpa, test_io, first, null, .{ .path = second });
    defer images.deinit();
    try images.check(testRecorded());
    try temp.dir.writeFile(test_io, .{ .sub_path = "first", .data = "changed" });
    try temp.dir.writeFile(test_io, .{ .sub_path = "second", .data = "changed" });
    try images.check(testRecorded());
    try std.testing.expectEqualStrings("first", images.firstBytes().?);
    try std.testing.expectEqualStrings("second", images.second.?.bytes);
}

test "image presence and both identities refuse incompatible startup" {
    var absent = Images.init(test_gpa, test_io, "missing", null, null);
    defer absent.deinit();
    try std.testing.expectError(error.ImageMismatch, absent.check(testRecorded()));
    var first = Images.init(test_gpa, test_io, "missing", "wrong", .{ .bytes = "second" });
    defer first.deinit();
    try std.testing.expectError(error.ImageMismatch, first.check(testRecorded()));
    var second = Images.init(test_gpa, test_io, "missing", "first", .{ .bytes = "wrong" });
    defer second.deinit();
    try std.testing.expectError(error.ImageMismatch, second.check(testRecorded()));
    var missing = Images.init(test_gpa, test_io, "missing", null, .{ .bytes = "second" });
    defer missing.deinit();
    try std.testing.expectError(error.FileNotFound, missing.check(testRecorded()));
}
