const builtin = @import("builtin");
const std = @import("std");

const cli = @import("cli_app");
const ra8 = @import("ra8");

test "workbench initializes build_runner and project dynamically when workspace.create opens a workspace" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var base_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &base_buf);
    const home_dir = try std.fs.path.join(gpa, &.{ base_buf[0..base_len], "home" });
    const proj_dir = try std.fs.path.join(gpa, &.{ base_buf[0..base_len], "proj" });
    try tmp.dir.createDir(io, "home", .default_dir);
    try tmp.dir.createDir(io, "proj", .default_dir);

    const compiler = if (builtin.os.tag == .windows) "C:/tools/zig.exe" else "/tools/zig";
    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    if (builtin.os.tag == .windows) {
        try env_map.put("USERPROFILE", home_dir);
        try env_map.put("LOCALAPPDATA", home_dir);
    } else {
        try env_map.put("HOME", home_dir);
        try env_map.put("XDG_DATA_HOME", home_dir);
    }

    var workbench: cli.serve.workbench.Workbench = .{};
    try workbench.openManaged(gpa, io, &env_map, null, compiler, null, true);
    defer workbench.close();

    var scratch: [ra8.rpc.session.rpc.max_payload]u8 = undefined;
    var context: ra8.rpc.session.handlers.Context = .{ .scratch = &scratch };
    workbench.bind(&context);
    defer workbench.unbind(&context);

    try std.testing.expect(context.workspace == null);
    try std.testing.expect(context.build_runner == null);
    try std.testing.expect(context.workspace_sync != null);
    try std.testing.expect(context.workspace_sync.?.can_build);

    const created = ra8.rpc.workspace.create(&context, .{
        .name = "Dynamic Build WS",
        .root = proj_dir,
        .preset = "ra8d2",
    });
    try std.testing.expect(created == .ok);
    try std.testing.expect(context.workspace != null);
    try std.testing.expect(context.build_runner != null);
    try std.testing.expect(context.project != null);
}
