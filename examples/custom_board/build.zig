const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const ra8 = b.dependency("ra8_emulator", .{ .target = target, .optimize = optimize });

    const board_mod = b.createModule(.{
        .root_source_file = b.path("src/board.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "ra8", .module = ra8.module("ra8") }},
    });
    board_mod.addAnonymousImport("parts_toml", .{ .root_source_file = b.path("parts.toml") });

    const exe = b.addExecutable(.{
        .name = "custom_board_demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "ra8", .module = ra8.module("ra8") },
                .{ .name = "demo_board", .module = board_mod },
            },
        }),
    });
    b.step("run", "Run the custom-board template demo").dependOn(&b.addRunArtifact(exe).step);

    const tests = b.addTest(.{ .root_module = board_mod });
    b.step("test", "Run custom-board SDK v2 unit tests").dependOn(&b.addRunArtifact(tests).step);
}
