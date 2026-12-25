//! The source-line request (RA8EMU-1125): the file and line a core's pc
//! belongs to, looked up in the .debug_line of the image it last loaded,
//! the way `info line` reports it (session/source.zig). Without an image,
//! or when the line table does not cover the pc, `found` is 0 and the path
//! is empty; the leaf reads the file's rows itself.
const std = @import("std");

const api = @import("ra8_session").api;
const dwarf_line = @import("ra8_session").dwarf.line;
const handlers = @import("handlers.zig");
const proto = @import("rpc.zig");
const ra8_host = @import("ra8_host");
const ra8_session = @import("ra8_session");
const rpc = @import("ra8_rpc_wire");
const session_server = @import("server.zig");
const session_source = @import("ra8_session").source;
const symbols = @import("ra8_session").symbols;

const Image = symbols.Image;
const Outcome = rpc.Outcome(proto.SourceLine);

/// The answer when the pc has no source place to show.
const none: proto.SourceLine = .{ .found = 0, .pc = 0, .line = 0, .path = "" };

pub fn sourceLine(context: *handlers.Context, args: proto.CoreOnly) Outcome {
    const sess = context.session orelse return refuse(error.NoSession);
    const which: api.Core = @fromBackingInt(@intCast(@backingInt(args.core)));
    const view = sess.view(which) catch |err| return refuse(err);
    const pc = view.register(.pc) catch |err| return refuse(err);
    const loaded = imageOf(context, which) orelse return .{ .ok = none };
    const place = (dwarf_line.lookup(dwarf_line.ofImage(loaded), pc) catch null) orelse return .{ .ok = none };
    const room = @min(context.scratch.len, proto.SourceLine.max_len.path);
    var writer: std.Io.Writer = .fixed(context.scratch[0..room]);
    session_source.path(&writer, place.file) catch return refuse(error.NoRoom);
    return .{ .ok = .{ .found = 1, .pc = pc, .line = place.line, .path = writer.buffered() } };
}

/// The image the serving side holds for `core`, if any.
fn imageOf(context: *handlers.Context, core: api.Core) ?Image {
    const mapping = context.mapping orelse return null;
    const imageFn = mapping.imageFn orelse return null;
    return imageFn(mapping.context, @backingInt(core));
}

fn refuse(err: anyerror) Outcome {
    if (err == error.NoSession) return .{ .err = @fromBackingInt(proto.app_codes.no_session) };
    if (err == error.CoreNotAttached) return .{ .err = @fromBackingInt(@intCast(handlers.app_codes.no_core)) };
    return .{ .err = @fromBackingInt(@intCast(handlers.app_codes.refused)) };
}

const server = session_server;
const handler = @This();

const image_path = "tests/fixtures/uart/uart_irq_echo.elf";
/// ra8_sci_init's first instruction (its symbol is 0x02001975).
const sci_init: u32 = 0x0200_1974;

fn testImageOf(context: *anyopaque, core: usize) ?ra8_session.symbols.Image {
    const harness: *ra8_session.harness.Harness = @ptrCast(@alignCast(context));
    return harness.loadedImage(if (core == 0) .cpu0 else .cpu1);
}

fn noMap(_: *anyopaque, _: usize, _: bool, _: []u8) anyerror![]const u8 {
    return error.NoImage;
}

/// The fixture stopped on ra8_sci_init's first instruction.
fn stopped() !ra8_session.harness.Harness {
    var opened = try ra8_session.harness.open(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_path = image_path, .files = ra8_host.session_files.cwd(ra8_session.file_ops.Ops) },
    );
    errdefer opened.deinit();
    const session = opened.session();
    _ = try session.setBreakpoint(.cpu0, .{ .address = sci_init });
    session.live.budget = 200_000;
    _ = try session.run(.cpu0, .cont);
    try std.testing.expectEqual(sci_init, try session.register(.cpu0, .pc));
    return opened;
}

/// Ask for `core`'s source place; `named` hands the server the loaded image.
fn ask(opened: *ra8_session.harness.Harness, scratch: []u8, core: proto.Core, named: bool) !proto.SourceLine {
    var context: server.Context = .{ .session = opened.session(), .scratch = scratch };
    if (named) context.mapping = .{ .context = opened, .mapFn = noMap, .imageFn = testImageOf };
    return switch (handler.sourceLine(&context, .{ .core = core })) {
        .ok => |found| found,
        .err => error.Refused,
    };
}

test "a stop inside ra8_sci_init answers its file and line" {
    var opened = try stopped();
    defer opened.deinit();
    var scratch: [proto.source_path_cap]u8 = undefined;
    const place = try ask(&opened, &scratch, .cpu0, true);
    try std.testing.expectEqual(@as(u8, 1), place.found);
    try std.testing.expectEqual(sci_init, place.pc);
    try std.testing.expectEqual(@as(u32, 253), place.line);
    try std.testing.expect(std.mem.endsWith(u8, place.path, "ra8_sci.c"));
}

test "a server holding no image answers found=0" {
    var opened = try stopped();
    defer opened.deinit();
    var scratch: [proto.source_path_cap]u8 = undefined;
    const bare = try ask(&opened, &scratch, .cpu0, false);
    try std.testing.expectEqual(@as(u8, 0), bare.found);
    try std.testing.expectEqual(@as(u32, 0), bare.pc);
    try std.testing.expectEqual(@as(u32, 0), bare.line);
    try std.testing.expectEqual(@as(usize, 0), bare.path.len);
}

test "a core with no image loaded is refused" {
    var opened = try stopped();
    defer opened.deinit();
    var scratch: [proto.source_path_cap]u8 = undefined;
    try std.testing.expectError(error.Refused, ask(&opened, &scratch, .cpu1, true));
}

test "the report round-trips through the wire" {
    const value: proto.SourceLine = .{ .found = 1, .pc = 0x0200_1974, .line = 253, .path = "ra8_sci.c" };
    var bytes: [proto.max_payload]u8 = undefined;
    const encoded = try proto.encode(proto.SourceLine, value, &bytes);
    const decoded = try proto.decode(proto.SourceLine, encoded);
    try std.testing.expectEqualDeep(value, decoded);
}

test "sourceLine returns no_session instead of panicking when session is null" {
    var scratch: [64]u8 = undefined;
    var ctx: handlers.Context = .{ .session = null, .scratch = &scratch };
    const outcome = sourceLine(&ctx, .{ .core = .cpu0 });
    try std.testing.expectEqual(proto.app_codes.no_session, @backingInt(outcome.err));
}
