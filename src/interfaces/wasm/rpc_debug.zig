//! Debug inspection RPC handlers (`disasm`, `disassemble`, `backtrace`,
//! `locals`, `locals_at`) for `ra8_emulator.wasm` (RA8EMU-1611).
const std = @import("std");

const api = @import("ra8_session").api;
const core_view = @import("ra8_session").core_view;
const decomp = @import("ra8_session").decomp;
const dwarf_line = @import("ra8_session").dwarf.line;
const dwarf_locals = @import("ra8_session").dwarf.locals;
const dwarf_vars = @import("ra8_session").dwarf.vars;
const ext = @import("proto_ext.zig");
const label_locals = @import("ra8_session").label_locals;
const labels = @import("ra8_session").labels;
const proto = @import("proto.zig");
const Runtime = @import("runtime.zig").Runtime;
const session_disasm = @import("ra8_session").disasm;
const session_view = @import("ra8_session").view;
const symbols = @import("ra8_session").symbols;
const unwind = @import("ra8_session").unwind;

const rpc = proto.rpc;

fn coreOf(c: proto.Core) api.Core {
    return @fromBackingInt(@intCast(@backingInt(c)));
}

fn refuse(comptime Reply: type, err: anyerror) rpc.Outcome(Reply) {
    if (err == error.NoSession) return .{ .err = proto.appCode(proto.app_codes.no_session) };
    if (err == error.CoreNotAttached) return .{ .err = proto.appCode(proto.app_codes.no_core) };
    if (err == error.Oversize or err == error.NoRoom) return .{ .err = proto.appCode(proto.app_codes.too_long) };
    return .{ .err = proto.appCode(proto.app_codes.refused) };
}

pub fn disassemble(rt: *Runtime, args: ext.Disassemble) rpc.Outcome(ext.Disassembly) {
    const sess = rt.session() orelse return refuse(ext.Disassembly, error.NoSession);
    const which = coreOf(args.core);
    const view = sess.view(which) catch |err| return refuse(ext.Disassembly, err);
    if (args.count == 0 or args.count > session_disasm.max_rows) return refuse(ext.Disassembly, error.BadArgs);
    var rows: [session_disasm.max_rows]session_disasm.Row = undefined;
    const next = session_disasm.captureWithLabels(
        view,
        rt.loadedImage(which),
        args.address,
        rows[0..args.count],
        .{ .map = &sess.labels, .core = which },
    ) catch |err| return refuse(ext.Disassembly, err);
    const room = @min(rt.scratch.len, ext.Disassembly.max_len.text);
    var writer: std.Io.Writer = .fixed(rt.scratch[0..room]);
    for (rows[0..args.count]) |row| {
        session_disasm.write(row, &writer) catch return refuse(ext.Disassembly, error.Oversize);
    }
    return .{ .ok = .{ .core = args.core, .count = args.count, .next = next, .text = writer.buffered() } };
}

pub fn disasm(rt: *Runtime, args: ext.DisasmAsk) rpc.Outcome(ext.DisasmReply) {
    const sess = rt.session() orelse return refuse(ext.DisasmReply, error.NoSession);
    const which = coreOf(args.core);
    const pc = (sess.register(which, .pc) catch |err| return refuse(ext.DisasmReply, err)) & ~@as(u32, 1);
    if (rt.scratch.len < ext.disasm_bytes) return refuse(ext.DisasmReply, error.NoRoom);

    const requested: usize = if (args.count == 0) 24 else args.count;
    const count = @min(requested, ext.disasm_max_rows);
    var address: u32 = if (args.use_pc != 0) pc else (args.address & ~@as(u32, 1));
    const image = rt.loadedImage(which);
    const core_v: ?core_view.View = sess.view(which) catch null;
    var cache: ?decomp.cache.CfgCache = decomp.cache.CfgCache.init(rt.allocator, image, .{
        .live = core_v,
        .max_blocks = 128,
        .labels_for_core = .{ .map = &sess.labels, .core = which },
    }) catch null;
    defer if (cache) |*c| c.deinit();

    var last_emit: ?*const decomp.emit.FunctionEmit = null;
    var at: usize = 0;
    var emitted: u8 = 0;
    for (0..count) |_| {
        var text_buf: [ext.disasm_text_cap]u8 = undefined;
        var pseudo_buf: [ext.disasm_pseudo_cap]u8 = undefined;
        var row = decodeOne(sess, which, core_v, address, image, &text_buf) catch |err| {
            return refuse(ext.DisasmReply, err);
        };
        row.pseudo = lookupPseudo(&cache, &last_emit, row.decoded, address, &pseudo_buf);
        ext.putDisasm(rt.scratch[0..ext.disasm_bytes], &at, row) catch |err| return refuse(ext.DisasmReply, err);
        emitted += 1;
        address +%= if (row.size == 0) session_view.encoding.narrow else row.size;
    }
    return .{ .ok = .{ .core = args.core, .pc = pc, .count = emitted, .rows = rt.scratch[0..at] } };
}

fn decodeOne(
    sess: *api.Session,
    core: api.Core,
    core_v: ?core_view.View,
    address: u32,
    image: ?symbols.Image,
    text_buf: *[ext.disasm_text_cap]u8,
) !ext.DisasmRow {
    const names: labels.View = .{ .map = &sess.labels, .core = core };
    var row: ext.DisasmRow = .{
        .address = address,
        .size = 0,
        .decoded = 0,
        .symbol = names.nameAt(address) orelse symbolAt(address, image),
    };
    sess.read(core, address, row.raw[0..2]) catch |err| {
        if (err == error.Unmapped or err == error.SecurityViolation) return row;
        return err;
    };
    const first = std.mem.readInt(u16, row.raw[0..2], .little);
    const wide = first >= session_view.encoding.wide_first;
    if (wide) {
        sess.read(core, address +% 2, row.raw[2..4]) catch |err| {
            if (err == error.Unmapped or err == error.SecurityViolation) return row;
            return err;
        };
    }
    row.size = if (wide) 4 else 2;
    var formatted = session_disasm.one(address, row.raw[0..row.size]) catch return row;
    session_disasm.annotateWithLabels(core_v, image, address, row.raw[0..row.size], &formatted, names);
    const slice = formatted.slice();
    const len = @min(slice.len, text_buf.len);
    @memcpy(text_buf[0..len], slice[0..len]);
    row.text = text_buf[0..len];
    row.decoded = 1;
    return row;
}

fn symbolAt(address: u32, image: ?symbols.Image) []const u8 {
    const loaded = image orelse return "";
    const named = symbols.inside(loaded, address) orelse return "";
    if (named.offset != 0) return "";
    return named.name[0..@min(named.name.len, ext.disasm_sym_cap)];
}

fn lookupPseudo(
    maybe_cache: *?decomp.cache.CfgCache,
    last_emit: *?*const decomp.emit.FunctionEmit,
    decoded: u8,
    address: u32,
    pseudo_buf: *[ext.disasm_pseudo_cap]u8,
) []const u8 {
    if (decoded == 0) return "";
    const cache = if (maybe_cache.*) |*c| c else return "";
    const ext_entry = cache.extentEntry(address);
    if (ext_entry == null and cache.extents.len > 0) return "";
    const reuse = if (last_emit.*) |le|
        if (ext_entry) |ee| le.entry == ee else le.pseudoAt(address) != null
    else
        false;
    if (!reuse) last_emit.* = cache.getEmit(address) catch null;
    const em = last_emit.* orelse return "";
    const pseudo = em.pseudoAt(address) orelse return "";
    const len = @min(pseudo.len, pseudo_buf.len);
    @memcpy(pseudo_buf[0..len], pseudo[0..len]);
    return pseudo_buf[0..len];
}

pub fn backtrace(rt: *Runtime, args: proto.CoreOnly) rpc.Outcome(ext.Backtrace) {
    const sess = rt.session() orelse return refuse(ext.Backtrace, error.NoSession);
    const which = coreOf(args.core);
    const view = sess.view(which) catch |err| return refuse(ext.Backtrace, err);
    if (rt.scratch.len < ext.backtrace_bytes) return refuse(ext.Backtrace, error.NoRoom);
    const image = rt.loadedImage(which);
    var walked: [unwind.limits.frames]unwind.Frame = undefined;
    const count = walkFrames(view, image, &walked) catch |err| return refuse(ext.Backtrace, err);
    var at: usize = 0;
    for (walked[0..count], 0..) |found, index| {
        const frame = describeFrame(image, found, index);
        ext.putFrame(rt.scratch[0..ext.backtrace_bytes], &at, frame) catch |err| return refuse(ext.Backtrace, err);
    }
    return .{ .ok = .{ .core = args.core, .count = @intCast(count), .frames = rt.scratch[0..at] } };
}

fn walkFrames(view: anytype, image: ?symbols.Image, into: *[unwind.limits.frames]unwind.Frame) !usize {
    const cfi = if (image) |found| dwarf_line.section(found, ".debug_frame") else &.{};
    var count = unwind.walk(cfi, try unwind.registersOf(view), try view.register(.psp), view, into);
    const lr = try view.register(.lr);
    if (count < 2 and count < into.len and lr != 0 and lr < unwind.limits.exc_return) {
        into[count] = .{ .pc = lr & ~@as(u32, 1) };
        count += 1;
    }
    return count;
}

fn describeFrame(image: ?symbols.Image, found: unwind.Frame, index: usize) ext.StackFrame {
    var frame: ext.StackFrame = .{
        .pc = found.pc,
        .interrupted = @intFromBool(index > 0 and found.exact),
        .offset = 0,
        .line = 0,
        .name = "",
        .file = "",
    };
    const loaded = image orelse return frame;
    const at = if (index == 0 or found.exact) found.pc else found.pc -% 1;
    if (symbols.inside(loaded, at)) |named| {
        frame.name = named.name[0..@min(named.name.len, ext.frame_name_cap)];
        frame.offset = named.offset +% (found.pc -% at);
    }
    const placed = (dwarf_line.lookup(dwarf_line.ofImage(loaded), at) catch null) orelse return frame;
    const base = std.fs.path.basename(placed.file.name);
    frame.file = base[0..@min(base.len, ext.frame_file_cap)];
    frame.line = placed.line;
    return frame;
}

pub fn locals(rt: *Runtime, args: proto.CoreOnly) rpc.Outcome(ext.Locals) {
    const sess = rt.session() orelse return refuse(ext.Locals, error.NoSession);
    const which = coreOf(args.core);
    const view = sess.view(which) catch |err| return refuse(ext.Locals, err);
    if (rt.scratch.len < ext.locals_bytes) return refuse(ext.Locals, error.NoRoom);
    const pc = view.register(.pc) catch |err| return refuse(ext.Locals, err);
    return localsRowsAt(rt, sess, which, args.core, pc);
}

pub fn localsAt(rt: *Runtime, args: ext.CoreFrame) rpc.Outcome(ext.Locals) {
    const sess = rt.session() orelse return refuse(ext.Locals, error.NoSession);
    const which = coreOf(args.core);
    const view = sess.view(which) catch |err| return refuse(ext.Locals, err);
    if (rt.scratch.len < ext.locals_bytes) return refuse(ext.Locals, error.NoRoom);
    const pc = pcAtFrame(rt, view, which, args.frame) catch |err| return refuse(ext.Locals, err);
    return localsRowsAt(rt, sess, which, args.core, pc);
}

fn pcAtFrame(rt: *Runtime, view: anytype, which: api.Core, frame: u32) !u32 {
    if (frame == 0) return view.register(.pc);
    var walked: [unwind.limits.frames]unwind.Frame = undefined;
    const count = try walkFrames(view, rt.loadedImage(which), &walked);
    if (frame >= count) return error.BadFrame;
    const found = walked[frame];
    return if (found.exact) found.pc else found.pc -% 1;
}

fn localsRowsAt(
    rt: *Runtime,
    sess: *api.Session,
    which: api.Core,
    shown: proto.Core,
    pc: u32,
) rpc.Outcome(ext.Locals) {
    const loaded = rt.loadedImage(which) orelse return .{ .ok = .{ .core = shown, .count = 0, .rows = "" } };
    var into: [ext.locals_rows]dwarf_locals.Local = undefined;
    const sections = dwarf_locals.ofImage(loaded);
    const count = dwarf_locals.inFunction(sections, pc, &into) catch |err| return refuse(ext.Locals, err);
    var at: usize = 0;
    const names: labels.View = .{ .map = &sess.labels, .core = which };
    for (into[0..count]) |found| {
        var row = describeLocal(found);
        if (localLabel(names, sections, pc, found.name)) |renamed| row.name = renamed;
        ext.putLocal(rt.scratch[0..ext.locals_bytes], &at, row) catch |err| return refuse(ext.Locals, err);
    }
    return .{ .ok = .{ .core = shown, .count = @intCast(count), .rows = rt.scratch[0..at] } };
}

fn localLabel(names: labels.View, sections: dwarf_locals.Sections, pc: u32, name: []const u8) ?[]const u8 {
    if (!label_locals.hasLocals(names)) return null;
    const variable = (dwarf_vars.findLocal(sections, pc, name) catch null) orelse return null;
    return label_locals.nameOf(names, variable);
}

fn describeLocal(found: dwarf_locals.Local) ext.LocalRow {
    var row: ext.LocalRow = .{
        .name = found.name[0..@min(found.name.len, ext.local_name_cap)],
        .type_name = found.type_name[0..@min(found.type_name.len, ext.local_type_cap)],
        .size = found.size,
        .where_kind = ext.where_kinds.none,
        .where_a = 0,
        .where_b = 0,
    };
    if (found.where) |place| switch (place) {
        .frame => |offset| {
            row.where_kind = ext.where_kinds.frame;
            row.where_a = @bitCast(offset);
        },
        .register => |indirect| {
            row.where_kind = ext.where_kinds.register;
            row.where_a = indirect.reg;
            row.where_b = @bitCast(indirect.offset);
        },
        .in_register => |reg| {
            row.where_kind = ext.where_kinds.in_register;
            row.where_a = reg;
        },
        .address => |at| {
            row.where_kind = ext.where_kinds.address;
            row.where_a = at;
        },
    };
    return row;
}
