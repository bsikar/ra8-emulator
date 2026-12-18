//! RPC handler for `Method.set_var` (0x013D): delegates symbol/DWARF variable
//! resolution and write mutation to `ra8_session.var_write`.
const std = @import("std");

const ra8_board = @import("ra8_board");
const ra8_host = @import("ra8_host");
const ra8_session = @import("ra8_session");
const rpc = @import("ra8_rpc_wire");
const session_rpc = @import("rpc.zig");
const session_server = @import("server.zig");

const api = ra8_session.api;
const var_write = ra8_session.var_write;
const Context = @import("server.zig").Context;
const handlers = @import("handlers.zig");
const wire = @import("set_var_wire.zig");

pub const SetVarOutcome = rpc.Outcome(wire.SetVarReply);

pub fn setVar(context: *Context, request: wire.SetVarArgs) SetVarOutcome {
    const which: api.Core = if (request.core == .cpu0) .cpu0 else .cpu1;
    if (!context.session.?.hasCore(which)) {
        return .{ .err = @fromBackingInt(@intCast(handlers.app_codes.no_core)) };
    }
    const image = handlers.imageOf(context, which) orelse return .{ .ok = .{
        .status = .frame_unavailable,
        .scope = .none,
        .address = 0,
        .in_register = 0xff,
        .size = 0,
        .message = "no firmware image loaded on core",
    } };

    const result = var_write.set(context.session.?, which, image, request.frame, request.name, request.value) catch {
        return .{ .err = @fromBackingInt(@intCast(handlers.app_codes.refused)) };
    };
    return .{ .ok = .{
        .status = mapStatus(result.status),
        .scope = mapScope(result.scope),
        .address = result.address,
        .in_register = result.in_register,
        .size = result.size,
        .message = result.message,
    } };
}

fn mapStatus(s: var_write.Status) wire.SetVarStatus {
    return switch (s) {
        .ok => .ok,
        .unknown_variable => .unknown_variable,
        .no_dwarf => .no_dwarf,
        .read_only => .read_only,
        .invalid_value => .invalid_value,
        .overflow => .overflow,
        .unsupported_type => .unsupported_type,
        .frame_unavailable => .frame_unavailable,
        .write_failed => .write_failed,
    };
}

fn mapScope(s: var_write.Scope) wire.SetVarScope {
    return switch (s) {
        .none => .none,
        .global => .global,
        .local => .local,
    };
}

const server = session_server;
const proto = session_rpc;
const handler = @This();
const elf = ra8_board.image.elf;

const image_path = "tests/fixtures/uart/uart_irq_echo.elf";
const sci_init: u32 = 0x0200_1974;

fn imageOf(context: *anyopaque, core: usize) ?ra8_session.symbols.Image {
    const harness: *ra8_session.harness.Harness = @ptrCast(@alignCast(context));
    return harness.loadedImage(if (core == 0) .cpu0 else .cpu1);
}

fn noMap(_: *anyopaque, _: usize, _: bool, _: []u8) anyerror![]const u8 {
    return error.NoImage;
}

fn stripDebugSections(bytes: []u8) !void {
    const image = try elf.Image.init(bytes);
    const hdr = image.header();
    if (hdr.e_shoff == 0 or hdr.e_shstrndx >= hdr.e_shnum) return error.MissingSections;
    const sh = ra8_session.symbols.SectionHeader;
    const shstr_off = hdr.e_shoff + @as(u32, hdr.e_shstrndx) * @sizeOf(sh);
    const shstr = std.mem.bytesAsValue(sh, bytes[shstr_off..][0..@sizeOf(sh)]).*;
    const slice = bytes[shstr.sh_offset..][0..shstr.sh_size];
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, slice, i, ".debug_")) |pos| {
        @memcpy(slice[pos..][0..7], ".strip_");
        i = pos + 7;
    }
}

fn invoke(
    opened: *ra8_session.harness.Harness,
    scratch: []u8,
    frame: u32,
    name: []const u8,
    value: []const u8,
) !wire.SetVarReply {
    var context: server.Context = .{
        .session = opened.session(),
        .scratch = scratch,
        .mapping = .{ .context = opened, .mapFn = noMap, .imageFn = imageOf },
    };
    return switch (handler.setVar(&context, .{ .core = .cpu0, .frame = frame, .name = name, .value = value })) {
        .ok => |reply| reply,
        .err => error.Refused,
    };
}

test "setVar updates globals and locals on uart_irq_echo.elf and rejects invalid targets" {
    var opened = try ra8_session.harness.open(std.testing.allocator, std.testing.io, .{
        .elf_path = image_path,
        .files = ra8_host.session_files.cwd(ra8_session.file_ops.Ops),
    });
    defer opened.deinit();
    const session = opened.session();
    _ = try session.setBreakpoint(.cpu0, .{ .address = sci_init });
    session.live.budget = 200_000;
    _ = try session.run(.cpu0, .cont);
    for (0..6) |_| {
        _ = try session.run(.cpu0, .step);
    }

    var scratch: [proto.max_payload]u8 = undefined;

    const g4 = try invoke(&opened, &scratch, 0, "g_uart_irq_echoes", "0x1234");
    try std.testing.expectEqual(wire.SetVarStatus.ok, g4.status);
    try std.testing.expectEqual(wire.SetVarScope.global, g4.scope);
    var rb4: [4]u8 = undefined;
    try session.read(.cpu0, 0x2200_0034, &rb4);
    try std.testing.expectEqual(@as(u32, 0x1234), std.mem.readInt(u32, &rb4, .little));

    const l1 = try invoke(&opened, &scratch, 0, "channel", "7");
    try std.testing.expectEqual(wire.SetVarStatus.ok, l1.status);
    try std.testing.expectEqual(wire.SetVarScope.local, l1.scope);
    var rb1: [1]u8 = undefined;
    try session.read(.cpu0, l1.address, &rb1);
    try std.testing.expectEqual(@as(u8, 7), rb1[0]);

    const ovf = try invoke(&opened, &scratch, 0, "channel", "300");
    try std.testing.expectEqual(wire.SetVarStatus.overflow, ovf.status);

    const unk = try invoke(&opened, &scratch, 0, "no_such_var", "1");
    try std.testing.expectEqual(wire.SetVarStatus.unknown_variable, unk.status);

    const agg = try invoke(&opened, &scratch, 0, "k_uart_irq_banner", "1");
    try std.testing.expectEqual(wire.SetVarStatus.unsupported_type, agg.status);
}

test "setVar works for globals in a stripped No-DWARF ELF and reports locals unavailable" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const orig = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, image_path, gpa, .limited(4 << 20));
    defer gpa.free(orig);
    try stripDebugSections(orig);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "stripped.elf", .data = orig });
    const stripped_path = try tmp.dir.realPathFileAlloc(std.testing.io, "stripped.elf", gpa);
    defer gpa.free(stripped_path);

    var opened = try ra8_session.harness.open(gpa, std.testing.io, .{
        .elf_path = stripped_path,
        .files = ra8_host.session_files.cwd(ra8_session.file_ops.Ops),
    });
    defer opened.deinit();
    const session = opened.session();
    _ = try session.setBreakpoint(.cpu0, .{ .address = sci_init });
    session.live.budget = 200_000;
    _ = try session.run(.cpu0, .cont);

    var scratch: [proto.max_payload]u8 = undefined;
    const g = try invoke(&opened, &scratch, 0, "g_uart_irq_echoes", "77");
    try std.testing.expectEqual(wire.SetVarStatus.ok, g.status);
    var rb: [4]u8 = undefined;
    try session.read(.cpu0, 0x2200_0034, &rb);
    try std.testing.expectEqual(@as(u32, 77), std.mem.readInt(u32, &rb, .little));

    const l = try invoke(&opened, &scratch, 0, "channel", "2");
    try std.testing.expectEqual(wire.SetVarStatus.no_dwarf, l.status);
    try std.testing.expect(std.mem.indexOf(u8, l.message, "DWARF") != null);
}
