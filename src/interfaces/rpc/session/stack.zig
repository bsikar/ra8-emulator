//! The stack request (RA8EMU-816): a core's MSP and PSP, the lowest each
//! reached since reset, and how far the lowest MSP went past the main
//! stack reservation of the image the core last loaded.
const std = @import("std");

const api = @import("ra8_session").api;
const handlers = @import("handlers.zig");
const proto = @import("rpc.zig");
const ra8_host = @import("ra8_host");
const ra8_session = @import("ra8_session");
const region_map = @import("ra8_session").region.map;
const rpc = @import("ra8_rpc_wire");
const session_server = @import("server.zig");
const stack_low = @import("ra8_session").stack.low;

const Outcome = rpc.Outcome(proto.StackReport);

pub fn stack(context: *handlers.Context, args: proto.CoreOnly) Outcome {
    const which: api.Core = @fromBackingInt(@intCast(@backingInt(args.core)));
    const view = context.session.?.view(which) catch |err| return refuse(err);
    const report: stack_low.Report = .{ .marks = view.stack(), .stack = reservation(context, which) };
    const marks = report.marks;
    const found = report.stack orelse region_map.Stack{ .base = 0, .size = 0, .region = null };
    return .{ .ok = .{
        .core = args.core,
        .msp = marks.msp,
        .psp = marks.psp,
        .low_msp = marks.low_msp,
        .low_psp = marks.low_psp,
        .has_stack = @intFromBool(report.stack != null),
        .base = found.base,
        .size = found.size,
        .overflow = report.overflowBytes(),
    } };
}

/// The reservation the serving side found in the core's image, if any.
fn reservation(context: *handlers.Context, core: api.Core) ?region_map.Stack {
    const mapping = context.mapping orelse return null;
    const stackFn = mapping.stackFn orelse return null;
    return stackFn(mapping.context, @backingInt(core));
}

fn refuse(err: anyerror) Outcome {
    if (err == error.CoreNotAttached) return .{ .err = @fromBackingInt(@intCast(handlers.app_codes.no_core)) };
    return .{ .err = @fromBackingInt(@intCast(handlers.app_codes.refused)) };
}

const server = session_server;

const image = "tests/fixtures/sections/fault_crashlog_hil.elf";
const base: u32 = 0x220F_DF00;
const size: u32 = 0x2000;

fn stackOf(context: *anyopaque, core: usize) ?region_map.Stack {
    const harness: *ra8_session.harness.Harness = @ptrCast(@alignCast(context));
    const which: ra8_session.api.Core = if (core == 0) .cpu0 else .cpu1;
    const loaded = harness.loadedImage(which) orelse return null;
    return region_map.stackOf(loaded, &region_map.ek_ra8d2);
}

fn noMap(_: *anyopaque, _: usize, _: bool, _: []u8) anyerror![]const u8 {
    return error.NoImage;
}

fn ask(context: *server.Context) !proto.StackReport {
    return switch (stack(context, .{ .core = .cpu0 })) {
        .ok => |report| report,
        .err => error.Refused,
    };
}

test "a run keeps the low MSP inside the image's reservation" {
    var opened = try ra8_session.harness.open(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_path = image, .files = ra8_host.session_files.cwd(ra8_session.file_ops.Ops) },
    );
    defer opened.deinit();
    var scratch: [64]u8 = undefined;
    var context: server.Context = .{ .session = opened.session(), .scratch = &scratch };
    context.mapping = .{ .context = &opened, .mapFn = noMap, .stackFn = stackOf };
    opened.session().live.budget = 2_000;
    _ = try opened.session().run(.cpu0, .cont);
    const report = try ask(&context);
    try std.testing.expectEqual(@as(u8, 1), report.has_stack);
    try std.testing.expectEqual(base, report.base);
    try std.testing.expectEqual(size, report.size);
    try std.testing.expect(report.low_msp <= report.msp);
    try std.testing.expectEqual(@as(u32, 0), report.overflow);
}

test "an MSP set under the base reports the overflow in bytes" {
    var opened = try ra8_session.harness.open(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_path = image, .files = ra8_host.session_files.cwd(ra8_session.file_ops.Ops) },
    );
    defer opened.deinit();
    var scratch: [64]u8 = undefined;
    var context: server.Context = .{ .session = opened.session(), .scratch = &scratch };
    context.mapping = .{ .context = &opened, .mapFn = noMap, .stackFn = stackOf };
    try opened.session().setRegister(.cpu0, .msp, base - 0x40);
    try opened.session().setRegister(.cpu0, .msp, base + 0x100);
    const report = try ask(&context);
    try std.testing.expectEqual(base - 0x40, report.low_msp);
    try std.testing.expectEqual(@as(u32, 0x40), report.overflow);
}

test "with no stack hook the report carries no reservation" {
    var opened = try ra8_session.harness.open(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_path = image, .files = ra8_host.session_files.cwd(ra8_session.file_ops.Ops) },
    );
    defer opened.deinit();
    var scratch: [64]u8 = undefined;
    var context: server.Context = .{ .session = opened.session(), .scratch = &scratch };
    const report = try ask(&context);
    try std.testing.expectEqual(@as(u8, 0), report.has_stack);
    try std.testing.expectEqual(@as(u32, 0), report.overflow);
}
