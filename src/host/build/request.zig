//! A bounded Zig recipe. The backend chooses the compiler and output directories.
const std = @import("std");

const path = @import("../workspace/path.zig");

pub const Admission = struct { context: *anyopaque, check: *const fn (*anyopaque) anyerror!void };

pub const Request = struct {
    step: []const u8,
    options: []const u8,
    artifact: []const u8,
    timeout_ms: u32,
    pin_build_file: bool = false,
};
pub const Recipe = struct {
    step: []const u8,
    options: []const []const u8,
    artifact: []const u8,
    timeout_ms: u32,
    pin_build_file: bool = false,
};

pub fn parse(allocator: std.mem.Allocator, request: Request) !Recipe {
    if (request.step.len > 64 or
        request.options.len > 4096 or
        request.artifact.len > 512 or
        request.timeout_ms < 100 or
        request.timeout_ms > 600_000) return error.InvalidRecipe;
    for (request.step) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return error.InvalidRecipe;
    // A leading dash would be a compiler option rather than a build step.
    if (std.mem.startsWith(u8, request.step, "-")) return error.InvalidRecipe;
    const parsed = std.json.parseFromSlice(
        []const []const u8,
        allocator,
        request.options,
        .{ .allocate = .alloc_always },
    ) catch return error.InvalidRecipe;
    defer parsed.deinit();
    if (parsed.value.len > 16) return error.InvalidRecipe;
    const options = try allocator.alloc([]const u8, parsed.value.len);
    var filled: usize = 0;
    errdefer {
        for (options[0..filled]) |item| {
            allocator.free(item);
        }
        allocator.free(options);
    }
    for (parsed.value, options) |value, *out| {
        if (value.len < 3 or
            value.len > 256 or
            !std.mem.startsWith(u8, value, "-D") or
            std.mem.indexOfScalar(u8, value, 0) != null) return error.InvalidRecipe;
        out.* = try allocator.dupe(u8, value);
        filled += 1;
    }
    var buffer: [512]u8 = undefined;
    const artifact = try path.normalize(request.artifact, &buffer);
    const step = try allocator.dupe(u8, request.step);
    errdefer allocator.free(step);
    return .{
        .step = step,
        .options = options,
        .artifact = try allocator.dupe(u8, artifact),
        .timeout_ms = request.timeout_ms,
        .pin_build_file = request.pin_build_file,
    };
}

pub const Budget = struct {
    io: std.Io,
    cancel: *const std.atomic.Value(bool),
    deadline: i96,
    pub fn check(self: Budget) !void {
        if (self.cancel.load(.acquire)) return error.BuildCanceled;
        if (std.Io.Clock.awake.now(self.io).nanoseconds >= self.deadline) return error.BuildTimeout;
    }
};

const self_mod = @This();

test "build recipes cannot override backend paths or inject shell commands" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const good = try self_mod.parse(
        allocator,
        .{
            .step = "install",
            .options = "[\"-Dtarget=thumb-freestanding-eabi\",\"-Dname=with spaces\"]",
            .artifact = "bin/fw.elf",
            .timeout_ms = 1000,
        },
    );
    try std.testing.expectEqual(@as(usize, 2), good.options.len);
    for ([_][]const u8{ "[\"--prefix=/elsewhere\"]", "[\"-j99\"]", "{}", "[1]" }) |options| {
        try std.testing.expectError(
            error.InvalidRecipe,
            self_mod.parse(
                allocator,
                .{
                    .step = "",
                    .options = options,
                    .artifact = "",
                    .timeout_ms = 1000,
                },
            ),
        );
    }
    for ([_][]const u8{ "-h", "build;echo", "x/y" }) |step| {
        try std.testing.expectError(
            error.InvalidRecipe,
            self_mod.parse(
                allocator,
                .{
                    .step = step,
                    .options = "[]",
                    .artifact = "",
                    .timeout_ms = 1000,
                },
            ),
        );
    }
    try std.testing.expectError(
        error.InvalidPath,
        self_mod.parse(
            allocator,
            .{
                .step = "",
                .options = "[]",
                .artifact = "../old.elf",
                .timeout_ms = 1000,
            },
        ),
    );
}

test "build recipe parse does not leak options on late validation failure" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.InvalidRecipe, self_mod.parse(gpa, .{
        .step = "install",
        .options = "[\"-Dgood=1\",\"--prefix=/bad\"]",
        .artifact = "bin/fw.elf",
        .timeout_ms = 1000,
    }));
    try std.testing.expectError(error.InvalidPath, self_mod.parse(gpa, .{
        .step = "install",
        .options = "[\"-Dgood=1\"]",
        .artifact = "../escape.elf",
        .timeout_ms = 1000,
    }));
}
