//! Public harness part-tap tests against ra8-ui commit
//! b4950837dc42f8adb2fc4178d2a6afd8912757ef (firmware submodule
//! eee6fbcdca11e1b1630c47ba387bc77095a85f30). The fixture was built with
//! `zig build image` (`-Dwidget-names` enabled) and stripped with
//! `arm-none-eabi-strip --strip-debug` so `ra8_widget_debug_tree` survives.
const std = @import("std");
const builtin = @import("builtin");

const ra8 = @import("ra8");

const api = ra8.session.api;
const image_path = "tests/fixtures/display/ra8_ui_debug.elf";
const host_files = ra8.host.session_files.cwd(ra8.session.file_ops.Ops);
const settle_timeout_ns: u64 = 2_000_000_000;
const tap_delay_ns: u64 = 50_000_000;

fn findWidget(tree: []const api.Widget, name: []const u8) ?*const api.Widget {
    for (tree) |*widget| {
        if (std.mem.eql(u8, widget.nameSlice(), name)) return widget;
    }
    return null;
}

fn expectState(session: *api.Session, gpa: std.mem.Allocator, name: []const u8, want: []const u8) !void {
    const tree = try session.widgets(gpa, .cpu0);
    defer gpa.free(tree);
    const widget = findWidget(tree, name) orelse return error.WidgetNotFound;
    try std.testing.expectEqualStrings(want, widget.stateSlice());
}

fn expectPresent(session: *api.Session, gpa: std.mem.Allocator, name: []const u8) !void {
    const tree = try session.widgets(gpa, .cpu0);
    defer gpa.free(tree);
    if (findWidget(tree, name) == null) return error.WidgetNotFound;
}

fn tapPartAndSettle(
    session: *api.Session,
    gpa: std.mem.Allocator,
    name: []const u8,
    part: api.TapPart,
) !void {
    const now = try session.now();
    try session.tapWidgetPart(gpa, .cpu0, now + tap_delay_ns, name, part);
    try session.waitSettled(settle_timeout_ns);
}

test "public harness reads widget tree and taps cell, pager next, at point, and list row by name" {
    if (builtin.mode != .fast) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    var opened = try ra8.session.harness.open(gpa, std.testing.io, .{
        .elf_path = image_path,
        .files = host_files,
    });
    defer opened.deinit();

    const session = opened.session();
    try session.waitSettled(settle_timeout_ns);

    // Home screen publishes the five-tab bottom nav bar with cell 0 selected.
    try expectState(session, gpa, "shell.tabs", "n=5 sel=0");

    // Cell tap: switch from Home (0) to Library (1) via shell.tabs cell 1.
    try tapPartAndSettle(session, gpa, "shell.tabs", .{ .cell = 1 });
    try expectState(session, gpa, "shell.tabs", "n=5 sel=1");
    try expectState(session, gpa, "pager", "page=1 of=2");

    // Pager next tap: advance the Library pager from page 1 to page 2.
    try tapPartAndSettle(session, gpa, "pager", .next);
    try expectState(session, gpa, "pager", "page=2 of=2");

    // Point-inside tap: hit the rightmost cell of shell.tabs (Settings, cell 4).
    try tapPartAndSettle(session, gpa, "shell.tabs", .{ .at = .{ .x_pct = 90, .y_pct = 50 } });
    try expectState(session, gpa, "shell.tabs", "n=5 sel=4");
    try expectPresent(session, gpa, "settings.security");

    // Row tap: open Passcode via row 0 of the settings.security list.
    try tapPartAndSettle(session, gpa, "settings.security", .{ .row = 0 });
    try expectPresent(session, gpa, "passcode.lock");
}
