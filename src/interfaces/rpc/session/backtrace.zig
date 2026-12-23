//! The backtrace request (RA8EMU-1125): a core's call chain walked with the
//! .debug_frame of the image it last loaded, the way `backtrace` walks it
//! (session/report.zig), each frame named from the symbol table and placed
//! from the line table. Without CFI for the stop the chain is the pc and,
//! when it holds a code address, lr; without an image the frames carry
//! only their pcs.
const std = @import("std");

const api = @import("ra8_session").api;
const backtrace_wire = @import("../backtrace_wire.zig");
const dwarf_line = @import("ra8_session").dwarf.line;
const handlers = @import("handlers.zig");
const proto = @import("rpc.zig");
const ra8_host = @import("ra8_host");
const ra8_session = @import("ra8_session");
const rpc = @import("ra8_rpc_wire");
const rtos_modules_debug = @import("ra8_session").rtos_modules.debug;
const session_server = @import("server.zig");
const symbols = @import("ra8_session").symbols;
const unwind = @import("ra8_session").unwind;

const Image = symbols.Image;
const Outcome = rpc.Outcome(proto.Backtrace);

comptime {
    std.debug.assert(proto.backtrace_frames == unwind.limits.frames);
}

pub fn backtrace(context: *handlers.Context, args: proto.CoreOnly) Outcome {
    const which: api.Core = @fromBackingInt(@intCast(@backingInt(args.core)));
    const view = context.session.?.view(which) catch |err| return refuse(err);
    if (context.scratch.len < proto.backtrace_bytes) return refuse(error.NoRoom);
    const image = imageOf(context, which);
    var walked: [unwind.limits.frames]unwind.Frame = undefined;
    const count = walk(view, image, &walked) catch |err| return refuse(err);
    var at: usize = 0;
    for (walked[0..count], 0..) |found, index| {
        const frame = describe(image, context.modules, found, index);
        backtrace_wire.put(context.scratch[0..proto.backtrace_bytes], &at, frame) catch |err| return refuse(err);
    }
    return .{ .ok = .{ .core = args.core, .count = @intCast(count), .frames = context.scratch[0..at] } };
}

/// The frame walk shared with the locals_at handler (RA8EMU-1187).
pub fn walk(view: anytype, image: ?Image, into: *[unwind.limits.frames]unwind.Frame) !usize {
    const cfi = if (image) |found| dwarf_line.section(found, ".debug_frame") else &.{};
    var count = unwind.walk(cfi, try unwind.registersOf(view), try view.register(.psp), view, into);
    const lr = try view.register(.lr);
    if (count < 2 and count < into.len and lr != 0 and lr < unwind.limits.exc_return) {
        into[count] = .{ .pc = lr & ~@as(u32, 1) };
        count += 1;
    }
    return count;
}

/// Frame `index` of the walk. A return address is the instruction after
/// the call, so a caller's frame is named and placed from the byte before.
fn describe(
    image: ?Image,
    modules: ?*const rtos_modules_debug.Table,
    found: unwind.Frame,
    index: usize,
) proto.StackFrame {
    var frame: proto.StackFrame = .{
        .pc = found.pc,
        .interrupted = @intFromBool(index > 0 and
            found.exact),
        .offset = 0,
        .line = 0,
        .name = "",
        .file = "",
    };
    const at = if (index == 0 or found.exact) found.pc else found.pc -% 1;
    if (modules) |table| if (table.inside(at)) |named| return withName(frame, named, found.pc -% at);
    const loaded = image orelse return frame;
    if (symbols.inside(loaded, at)) |named| frame = withName(frame, named, found.pc -% at);
    const placed = (dwarf_line.lookup(dwarf_line.ofImage(loaded), at) catch null) orelse return frame;
    const base = std.fs.path.basename(placed.file.name);
    frame.file = base[0..@min(base.len, proto.frame_file_cap)];
    frame.line = placed.line;
    return frame;
}

/// `frame` named for the function `named`; `back` is how far the frame's
/// pc is past the address that was looked up.
fn withName(frame: proto.StackFrame, named: symbols.Inside, back: u32) proto.StackFrame {
    var out = frame;
    out.name = named.name[0..@min(named.name.len, proto.frame_name_cap)];
    out.offset = named.offset +% back;
    return out;
}

/// The image the serving side holds for `core`, if any.
fn imageOf(context: *handlers.Context, core: api.Core) ?Image {
    const mapping = context.mapping orelse return null;
    const imageFn = mapping.imageFn orelse return null;
    return imageFn(mapping.context, @backingInt(core));
}

fn refuse(err: anyerror) Outcome {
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

const Walked = struct {
    count: usize = 0,
    frames: [proto.backtrace_frames]proto.StackFrame = undefined,
};

/// Ask for `core`'s chain; `named` hands the server the loaded image.
fn ask(opened: *ra8_session.harness.Harness, scratch: []u8, core: proto.Core, named: bool) !Walked {
    var context: server.Context = .{ .session = opened.session(), .scratch = scratch };
    if (named) context.mapping = .{ .context = opened, .mapFn = noMap, .imageFn = testImageOf };
    const chain = switch (handler.backtrace(&context, .{ .core = core })) {
        .ok => |found| found,
        .err => return error.Refused,
    };
    try std.testing.expectEqual(core, chain.core);
    var walked: Walked = .{};
    var reader: backtrace_wire.Reader = .{ .rest = chain.frames };
    while (try reader.next()) |frame| : (walked.count += 1) {
        walked.frames[walked.count] = frame;
    }
    try std.testing.expectEqual(@as(usize, chain.count), walked.count);
    return walked;
}

test "a stop inside ra8_sci_init walks out through its callers with lines" {
    var opened = try stopped();
    defer opened.deinit();
    var scratch: [proto.backtrace_bytes]u8 = undefined;
    const walked = try ask(&opened, &scratch, .cpu0, true);
    try std.testing.expectEqual(@as(usize, 4), walked.count);
    const top = walked.frames[0];
    try std.testing.expectEqual(sci_init, top.pc);
    try std.testing.expectEqualStrings("ra8_sci_init", top.name);
    try std.testing.expectEqual(@as(u32, 0), top.offset);
    try std.testing.expectEqualStrings("ra8_sci.c", top.file);
    try std.testing.expectEqual(@as(u32, 253), top.line);
    for (walked.frames[0..walked.count]) |frame| {
        try std.testing.expect(frame.name.len != 0);
        try std.testing.expectEqual(@as(u8, 0), frame.interrupted);
    }
    const callers = [_][]const u8{ "uart_irq_setup_or_halt", "main", "Reset_Handler" };
    const lines = [_]u32{ 275, 299, 529 };
    for (callers, lines, walked.frames[1..4]) |called, line, frame| {
        try std.testing.expectEqualStrings(called, frame.name);
        try std.testing.expectEqual(line, frame.line);
        try std.testing.expect(frame.offset != 0);
    }
}

test "a server holding no image still answers the pcs" {
    var opened = try stopped();
    defer opened.deinit();
    var named_scratch: [proto.backtrace_bytes]u8 = undefined;
    var bare_scratch: [proto.backtrace_bytes]u8 = undefined;
    const named = try ask(&opened, &named_scratch, .cpu0, true);
    const bare = try ask(&opened, &bare_scratch, .cpu0, false);
    try std.testing.expect(bare.count >= 1);
    try std.testing.expectEqual(named.frames[0].pc, bare.frames[0].pc);
    for (bare.frames[0..bare.count]) |frame| {
        try std.testing.expectEqual(@as(usize, 0), frame.name.len);
        try std.testing.expectEqual(@as(u32, 0), frame.line);
    }
}

test "a core with no image loaded is refused" {
    var opened = try stopped();
    defer opened.deinit();
    var scratch: [proto.backtrace_bytes]u8 = undefined;
    try std.testing.expectError(error.Refused, ask(&opened, &scratch, .cpu1, true));
}

test "a scratch too small for a full chain is refused" {
    var opened = try stopped();
    defer opened.deinit();
    var scratch: [64]u8 = undefined;
    try std.testing.expectError(error.Refused, ask(&opened, &scratch, .cpu0, true));
}
