//! The locals request (RA8EMU-805): a stopped core's function's locals,
//! walked from the .debug_info of the image it last loaded the way
//! `info locals` answers (session/dwarf/locals.zig); each row names the
//! local, its type's name and byte size, and where its bytes live.
//! Without an image the answer carries no rows.

const std = @import("std");

const api = @import("ra8_session").api;
const backtrace_mod = @import("backtrace.zig");
const dwarf_locals = @import("ra8_session").dwarf.locals;
const dwarf_vars = @import("ra8_session").dwarf.vars;
const handlers = @import("handlers.zig");
const label_locals = @import("ra8_session").label_locals;
const labels = @import("ra8_session").labels;
const locals_wire = @import("../locals_wire.zig");
const proto = @import("rpc.zig");
const ra8_host = @import("ra8_host");
const ra8_session = @import("ra8_session");
const rpc = @import("ra8_rpc_wire");
const session_server = @import("server.zig");
const symbols = @import("ra8_session").symbols;
const unwind = @import("ra8_session").unwind;

const Image = symbols.Image;
const Outcome = rpc.Outcome(proto.Locals);

pub fn locals(context: *handlers.Context, args: proto.CoreOnly) Outcome {
    const which: api.Core = @fromBackingInt(@intCast(@backingInt(args.core)));
    const view = context.session.?.view(which) catch |err| return refuse(err);
    if (context.scratch.len < proto.locals_bytes) return refuse(error.NoRoom);
    const pc = view.register(.pc) catch |err| return refuse(err);
    return rowsAt(context, which, args.core, pc);
}

/// Locals at a chosen frame (RA8EMU-1187): frame 0 is the stopped pc, the
/// same answer the locals op gives; frame n walks the .debug_frame chain
/// and reads the function containing that frame's call site.
pub fn localsAt(context: *handlers.Context, args: proto.CoreFrame) Outcome {
    const which: api.Core = @fromBackingInt(@intCast(@backingInt(args.core)));
    const view = context.session.?.view(which) catch |err| return refuse(err);
    if (context.scratch.len < proto.locals_bytes) return refuse(error.NoRoom);
    const pc = pcAtFrame(context, view, which, args.frame) catch |err| return refuse(err);
    return rowsAt(context, which, args.core, pc);
}

/// The pc a frame's locals read at: the stopped pc, or the call site the
/// frame sits in (a return address is the instruction after the call).
pub fn pcAtFrame(context: *handlers.Context, view: anytype, which: api.Core, frame: u32) !u32 {
    if (frame == 0) return view.register(.pc);
    const image = imageOf(context, which);
    var walked: [unwind.limits.frames]unwind.Frame = undefined;
    const count = try backtrace_mod.walk(view, image, &walked);
    if (frame >= count) return error.BadFrame;
    const found = walked[frame];
    return if (found.exact) found.pc else found.pc -% 1;
}

fn rowsAt(context: *handlers.Context, which: api.Core, shown: proto.Core, pc: u32) Outcome {
    const loaded = imageOf(context, which) orelse return .{ .ok = .{ .core = shown, .count = 0, .rows = "" } };
    var into: [proto.locals_rows]dwarf_locals.Local = undefined;
    const sections = dwarf_locals.ofImage(loaded);
    const count = dwarf_locals.inFunction(sections, pc, &into) catch |err| return refuse(err);
    var at: usize = 0;
    const names: labels.View = .{ .map = &context.session.?.labels, .core = which };
    for (into[0..count]) |found| {
        var row = describe(found);
        if (localLabel(names, sections, pc, found.name)) |name| row.name = name;
        locals_wire.put(context.scratch[0..proto.locals_bytes], &at, row) catch |err| return refuse(err);
    }
    return .{ .ok = .{ .core = shown, .count = @intCast(count), .rows = context.scratch[0..at] } };
}

fn localLabel(names: labels.View, sections: dwarf_locals.Sections, pc: u32, name: []const u8) ?[]const u8 {
    if (!label_locals.hasLocals(names)) return null;
    const variable = (dwarf_vars.findLocal(sections, pc, name) catch null) orelse return null;
    return label_locals.nameOf(names, variable);
}

fn describe(found: dwarf_locals.Local) proto.LocalRow {
    var row: proto.LocalRow = .{
        .name = "",
        .type_name = "",
        .size = 0,
        .where_kind = proto.where_kinds.none,
        .where_a = 0,
        .where_b = 0,
    };
    row.name = found.name[0..@min(found.name.len, proto.local_name_cap)];
    row.type_name = found.type_name[0..@min(found.type_name.len, proto.local_type_cap)];
    row.size = found.size;
    if (found.where) |place| switch (place) {
        .frame => |offset| {
            row.where_kind = proto.where_kinds.frame;
            row.where_a = @bitCast(offset);
        },
        .register => |indirect| {
            row.where_kind = proto.where_kinds.register;
            row.where_a = indirect.reg;
            row.where_b = @bitCast(indirect.offset);
        },
        .in_register => |reg| {
            row.where_kind = proto.where_kinds.in_register;
            row.where_a = reg;
        },
        .address => |at| {
            row.where_kind = proto.where_kinds.address;
            row.where_a = at;
        },
    };
    return row;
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

/// Ask frame `n`'s locals over the real handler; the server hands it the
/// loaded image, the way serve does.
fn ask(opened: *ra8_session.harness.Harness, scratch: []u8, n: u32) !proto.Locals {
    var context: server.Context = .{
        .session = opened.session(),
        .scratch = scratch,
        .mapping = .{ .context = opened, .mapFn = noMap, .imageFn = testImageOf },
    };
    return switch (handler.localsAt(&context, .{ .core = .cpu0, .frame = n })) {
        .ok => |found| found,
        .err => |code| {
            std.debug.print("REFUSED code={d}\n", .{code});
            return error.Refused;
        },
    };
}

const Named = struct { name: []const u8 };

/// The local names a packed answer carries.
fn testNames(answer: proto.Locals) ![proto.locals_rows]Named {
    var found: [proto.locals_rows]Named = undefined;
    var reader: locals_wire.Reader = .{ .rest = answer.rows };
    var count: usize = 0;
    while (try reader.next()) |row| : (count += 1) {
        found[count] = .{ .name = row.name };
    }
    try std.testing.expectEqual(@as(usize, answer.count), count);
    return found;
}

test "a stop inside ra8_sci_init answers each frame's own locals" {
    var opened = try stopped();
    defer opened.deinit();
    {
        const session = opened.session();
        var view = session.view(.cpu0) catch |err| {
            std.debug.print("VIEW ERR {any}\n", .{err});
            return err;
        };
        const pc = view.register(.pc) catch |err| {
            std.debug.print("REG ERR {any}\n", .{err});
            return err;
        };
        std.debug.print("pc=0x{x}\n", .{pc});
        const image = opened.loadedImage(.cpu0) orelse return error.NoImage;
        const sections = ra8_session.dwarf.locals.ofImage(image);
        std.debug.print(
            "info.len={d} abbrev.len={d} str.len={d}\n",
            .{ sections.info.len, sections.abbrev.len, sections.str.len },
        );
        var into: [32]ra8_session.dwarf.locals.Local = undefined;
        const n = ra8_session.dwarf.locals.inFunction(sections, sci_init, &into) catch |err| {
            std.debug.print("INFUNC ERR {any}\n", .{err});
            return err;
        };
        std.debug.print("locals={d}\n", .{n});
    }
    var top_scratch: [proto.locals_bytes]u8 = undefined;
    var deep_scratch: [proto.locals_bytes]u8 = undefined;
    const top = try ask(&opened, &top_scratch, 0);
    try std.testing.expectEqual(proto.Core.cpu0, top.core);
    try std.testing.expect(top.count > 0);
    // Frame 1's call site sits in uart_irq_setup_or_halt, so its locals are
    // that frame's own, not the top frame's.
    var mid_scratch: [proto.locals_bytes]u8 = undefined;
    const mid = try ask(&opened, &mid_scratch, 1);
    try std.testing.expect(mid.count > 0);
    // Frame 2's call site sits in main, and this image's DWARF gives main
    // no block-scoped locals: main's DIE is childless because the function
    // works through statics and constants, so the answer is an empty set.
    // (Before the childless-DWARF fix the scan answered main's frame with
    // whatever variables followed it in the DIE stream.)
    const bare = try ask(&opened, &deep_scratch, 2);
    try std.testing.expectEqual(@as(usize, 0), bare.count);
    const top_names = try testNames(top);
    const mid_names = try testNames(mid);
    var sci_cfg = false;
    for (mid_names[0..mid.count]) |b| {
        if (std.mem.eql(u8, b.name, "sci_cfg")) sci_cfg = true;
    }
    try std.testing.expect(sci_cfg);
    var shared: usize = 0;
    outer: for (top_names[0..top.count]) |a| {
        for (mid_names[0..mid.count]) |b| {
            if (std.mem.eql(u8, a.name, b.name)) {
                shared += 1;
                continue :outer;
            }
        }
    }
    try std.testing.expect(shared < top.count);
}

test "a frame past the chain is refused" {
    var opened = try stopped();
    defer opened.deinit();
    var scratch: [proto.locals_bytes]u8 = undefined;
    try std.testing.expectError(error.Refused, ask(&opened, &scratch, 99));
}
