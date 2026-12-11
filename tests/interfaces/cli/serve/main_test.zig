const std = @import("std");
const cli = @import("cli_app").serve.main;

test "backend builds require an explicit absolute compiler and compose without initial workspace" {
    const compiler = if (@import("builtin").os.tag == .windows) "C:/tools/zig.exe" else "/tools/zig";
    const without_ws = cli.parse(&.{ "ra8", "serve", "--build-zig", compiler, "--stdio", "fw.elf" }).?;
    try std.testing.expectEqualStrings(compiler, without_ws.build_zig.?);
    try std.testing.expectEqual(@as(?[]const u8, null), without_ws.workspace);
    try std.testing.expect(cli.parse(&.{ "ra8", "serve", "--workspace", ".", "--build-zig", "zig", "--stdio", "fw.elf" }) == null);
    const enabled = cli.parse(&.{ "ra8", "serve", "--build-zig", compiler, "--workspace", ".", "--stdio", "fw.elf" }).?;
    try std.testing.expectEqualStrings(compiler, enabled.build_zig.?);
    if (@import("builtin").os.tag == .windows) {
        try std.testing.expect(cli.parse(&.{ "ra8", "serve", "--workspace", ".", "--build-zig", "\\tools\\zig.exe", "--stdio", "fw.elf" }) == null);
    }
}

test "serve workspace access requires one explicit nonempty root" {
    const plain = cli.parse(&.{ "ra8", "serve", "--stdio", "firmware.elf" }).?;
    try std.testing.expectEqual(@as(?[]const u8, null), plain.workspace);
    const enabled = cli.parse(&.{ "ra8", "serve", "--workspace", "project with spaces", "--stdio", "firmware.elf" }).?;
    try std.testing.expectEqualStrings("project with spaces", enabled.workspace.?);
    try std.testing.expectEqualStrings("firmware.elf", enabled.elf.?);
    try std.testing.expect(cli.parse(&.{ "ra8", "serve", "--workspace", "", "--stdio", "fw.elf" }) == null);
    try std.testing.expect(cli.parse(&.{ "ra8", "serve", "--workspace", "one", "--workspace", "two", "--stdio", "fw.elf" }) == null);
    try std.testing.expect(cli.parse(&.{ "ra8", "serve", "--workspace" }) == null);
}

test "artifact serving requires one explicit nonempty spool root" {
    const plain = cli.parse(&.{ "ra8", "serve", "--stdio", "fw.elf" }).?;
    try std.testing.expect(plain.artifacts_root == null);
    const enabled = cli.parse(&.{ "ra8", "serve", "--artifacts-root", "bundle cache", "--stdio", "fw.elf" }).?;
    try std.testing.expectEqualStrings("bundle cache", enabled.artifacts_root.?);
    try std.testing.expect(cli.parse(&.{ "ra8", "serve", "--artifacts-root", "", "--stdio", "fw.elf" }) == null);
    try std.testing.expect(cli.parse(&.{ "ra8", "serve", "--artifacts-root" }) == null);
    const duplicate = &.{ "ra8", "serve", "--artifacts-root", "one", "--artifacts-root", "two", "--stdio", "fw.elf" };
    try std.testing.expect(cli.parse(duplicate) == null);
}

test "serve takes a machine from the catalog and refuses --cpu1 on a single-core one" {
    const machine_mod = @import("ra8").chip.core.machine;
    const single: machine_mod.Machine = .{
        .name = "single-m33",
        .label = "SINGLE-M33",
        .cores = .{ .primary = machine_mod.core.cortexM33(.{ .security = false, .fpu = .single, .systicks = 1 }) },
        .part = .ra8d2,
    };
    const list = [_]*const machine_mod.Machine{ &machine_mod.catalog.ra8d2, &single };
    const picked = cli.parseWithCatalog(&.{ "ra8", "serve", "--part", "single-m33", "--stdio", "fw.elf" }, &list).?;
    try std.testing.expectEqual(&single, picked.machine.?);
    const absent = &.{ "ra8", "serve", "--part", "single-m33", "--cpu1", "c.elf", "--stdio", "fw.elf" };
    try std.testing.expect(cli.parseWithCatalog(absent, &list) == null);
    const dual_line = &.{ "ra8", "serve", "--device", "ra8d2", "--cpu1", "c.elf", "--stdio", "fw.elf" };
    const dual = cli.parseWithCatalog(dual_line, &list).?;
    try std.testing.expectEqualStrings("c.elf", dual.cpu1.?);
    const shipped_only = &.{ "ra8", "serve", "--part", "ra8p1", "--stdio", "fw.elf" };
    try std.testing.expect(cli.parseWithCatalog(shipped_only, &list) == null);
    const shipped = cli.parse(&.{ "ra8", "serve", "--part", "ra8p1", "--stdio", "fw.elf" }).?;
    try std.testing.expectEqual(&machine_mod.catalog.ra8p1, shipped.machine.?);
}

test "serve accepts an idle listener without startup firmware" {
    try std.testing.expect(cli.parse(&.{ "ra8", "serve", "--listen", "tcp:127.0.0.1:4567" }) != null);
    try std.testing.expect(cli.parse(&.{ "ra8", "serve", "--stdio" }) != null);
    try std.testing.expect(cli.parse(&.{ "ra8", "serve", "--discover", "--stdio" }) == null);
    try std.testing.expect(cli.parse(&.{ "ra8", "serve", "--artifacts-root", ".", "--stdio" }) != null);
}

test "serve composes unified IDE daemon flags together and without a startup ELF" {
    const builtin = @import("builtin");
    const compiler = if (builtin.os.tag == .windows) "C:/tools/zig.exe" else "/tools/zig";
    const parsed = cli.parse(&.{
        "ra8",              "serve",  "--listen",  "tcp:127.0.0.1:4567",
        "--build-zig",      compiler, "--targets", "bindings.json",
        "--artifacts-root", "spool",  "--history", "hist",
        "--profile-folded",
    }).?;
    try std.testing.expectEqual(@as(?[]const u8, null), parsed.elf);
    try std.testing.expectEqualStrings(compiler, parsed.build_zig.?);
    try std.testing.expectEqualStrings("bindings.json", parsed.targets.?);
    try std.testing.expectEqualStrings("spool", parsed.artifacts_root.?);
    try std.testing.expectEqualStrings("hist", parsed.history.?);
    try std.testing.expect(parsed.folded);

    const with_shell = cli.parse(&.{
        "ra8", "serve", "--listen", "tcp:127.0.0.1:4567", "--allow-shell", "--auth-token", "tok123",
    }).?;
    try std.testing.expect(with_shell.allow_shell);
    try std.testing.expectEqualStrings("tok123", with_shell.auth_token.?);
}

test "serve accepts --workspace and --listen and other options in any order" {
    const listen_first = cli.parse(&.{
        "ra8", "serve", "--listen", "tcp:127.0.0.1:4567", "--workspace", "/tmp/ws",
    }).?;
    try std.testing.expectEqualStrings("/tmp/ws", listen_first.workspace.?);
    try std.testing.expect(listen_first.where == .listen);
    try std.testing.expect(listen_first.elf == null);

    const workspace_first = cli.parse(&.{
        "ra8", "serve", "--workspace", "/tmp/ws", "--listen", "tcp:127.0.0.1:4567",
    }).?;
    try std.testing.expectEqualStrings("/tmp/ws", workspace_first.workspace.?);
    try std.testing.expect(workspace_first.where == .listen);

    const interleaved = cli.parse(&.{
        "ra8",     "serve",     "--listen", "unix:/tmp/sock", "fw.elf", "--workspace",
        "/tmp/ws", "--history", "off",      "--part",         "ra8d2",
    }).?;
    try std.testing.expectEqualStrings("/tmp/ws", interleaved.workspace.?);
    try std.testing.expectEqualStrings("fw.elf", interleaved.elf.?);
    try std.testing.expect(interleaved.history_off);
    try std.testing.expect(interleaved.where == .listen);

    const stdio_first = cli.parse(&.{
        "ra8", "serve", "--stdio", "--workspace", "/tmp/ws", "fw.elf",
    }).?;
    try std.testing.expectEqualStrings("/tmp/ws", stdio_first.workspace.?);
    try std.testing.expectEqualStrings("fw.elf", stdio_first.elf.?);
    try std.testing.expect(stdio_first.where == .stdio);

    try std.testing.expect(cli.parse(&.{ "ra8", "serve", "--stdio", "--listen", "tcp:127.0.0.1:4567" }) == null);
    try std.testing.expect(cli.parse(&.{
        "ra8", "serve", "--listen", "tcp:127.0.0.1:4567", "--listen", "unix:/tmp/s",
    }) == null);
    try std.testing.expect(cli.parse(&.{ "ra8", "serve", "--listen" }) == null);
    try std.testing.expect(cli.parse(&.{
        "ra8", "serve", "--listen", "tcp:127.0.0.1:4567", "--unknown-flag",
    }) == null);
}
