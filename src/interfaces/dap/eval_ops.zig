//! DAP `evaluate` and `setVariable` handlers.
const std = @import("std");

const inspection = @import("inspection.zig");
const memory_ops = @import("memory_ops.zig");
const p = @import("protocol.zig");
const session = @import("ra8_session");

pub fn evaluate(
    target: inspection.Target,
    inspect: *inspection.Inspection,
    args: p.Value,
    out: *std.Io.Writer,
) !void {
    const raw = std.mem.trim(u8, try p.text(p.get(args, "expression")), " \t\r\n");
    if (raw.len == 0) return error.InvalidArguments;
    const frame = try resolveFrame(target, inspect, args);
    const view = try target.session.view(frame.core);
    if (raw[0] == '*') return evalDeref(view, raw[1..], out);
    const reg_name = if (raw[0] == '$') raw[1..] else raw;
    if (findRegister(reg_name)) |reg| {
        const val = try readFrameRegister(target, inspect, frame, reg);
        var buf: [16]u8 = undefined;
        const shown = try std.fmt.bufPrint(&buf, "0x{X:0>8}", .{val});
        return writeEvalResult(out, shown, "uint32", null);
    }
    if (memory_ops.parseAddress(raw)) |num| {
        var buf: [16]u8 = undefined;
        const shown = try std.fmt.bufPrint(&buf, "0x{X:0>8}", .{num});
        return writeEvalResult(out, shown, "uint32", null);
    }
    if (target.images[@backingInt(frame.core)]) |image| {
        if (inspect.resolveLocal(target, frame.core, image, frame.index, raw)) |local| {
            var val_buf: [160]u8 = undefined;
            const shown = inspection.formatBytes(view, local, &val_buf);
            return writeEvalResult(out, shown, local.type_name, local.address);
        }
        if (try evalGlobal(view, image, raw, out)) return;
    }
    return error.UnknownExpression;
}

pub fn setVariable(
    target: inspection.Target,
    inspect: *inspection.Inspection,
    args: p.Value,
    out: *std.Io.Writer,
) !void {
    const ref = try p.number(p.get(args, "variablesReference"));
    const name = std.mem.trim(u8, try p.text(p.get(args, "name")), " \t");
    const value = std.mem.trim(u8, try p.text(p.get(args, "value")), " \t");
    const frame = try inspect.decode(target, ref / 2);
    if (ref % 2 == 0) {
        if (frame.index != 0) return error.ReadOnlyFrame;
        const reg = findRegister(name) orelse return error.UnknownRegister;
        const parsed = std.fmt.parseInt(u32, value, 0) catch return error.InvalidValue;
        try target.session.setRegister(frame.core, reg, parsed);
        var buf: [16]u8 = undefined;
        const shown = try std.fmt.bufPrint(&buf, "0x{X:0>8}", .{parsed});
        return p.quote(out, .{ .value = shown, .type = "uint32", .variablesReference = @as(u32, 0) });
    }
    const image = target.images[@backingInt(frame.core)] orelse return error.NoImage;
    const res = try session.var_write.set(target.session, frame.core, image, frame.index, name, value);
    if (res.status != .ok) return error.WriteFailed;
    const view = try target.session.view(frame.core);
    if (inspect.resolveLocal(target, frame.core, image, frame.index, name)) |local| {
        var val_buf: [160]u8 = undefined;
        const shown = inspection.formatBytes(view, local, &val_buf);
        return p.quote(out, .{ .value = shown, .type = local.type_name, .variablesReference = @as(u32, 0) });
    }
    return p.quote(out, .{ .value = value, .variablesReference = @as(u32, 0) });
}

fn evalDeref(view: session.core_view.View, expr: []const u8, out: *std.Io.Writer) !void {
    const trimmed = std.mem.trim(u8, expr, " \t");
    const addr = memory_ops.parseAddress(trimmed) orelse return error.InvalidArguments;
    const val = try view.readWord(addr);
    var buf: [16]u8 = undefined;
    const shown = try std.fmt.bufPrint(&buf, "0x{X:0>8}", .{val});
    return writeEvalResult(out, shown, "uint32", addr);
}

const GlobalInfo = struct { addr: u32, size: u32, type_name: []const u8 };

fn dwarfGlobalInfo(image: session.symbols.Image, name: []const u8) ?GlobalInfo {
    const sections = session.dwarf.locals.ofImage(image);
    if (!session.dwarf.vars.hasDebugInfo(sections)) return null;
    const g = (session.dwarf.vars.findGlobal(sections, name) catch null) orelse return null;
    if (g.location != .address) return null;
    return .{
        .addr = g.location.address,
        .size = if (g.type_info.size > 0) g.type_info.size else 4,
        .type_name = if (g.type_info.name.len > 0) g.type_info.name else "uint32",
    };
}

fn findGlobalInfo(image: session.symbols.Image, name: []const u8) ?GlobalInfo {
    if (dwarfGlobalInfo(image, name)) |info| return info;
    const sym = session.symbols.symbolOf(image, name) orelse return null;
    return .{ .addr = sym.value, .size = if (sym.size > 0) sym.size else 4, .type_name = "uint32" };
}

fn evalGlobal(
    view: session.core_view.View,
    image: session.symbols.Image,
    name: []const u8,
    out: *std.Io.Writer,
) !bool {
    const info = findGlobalInfo(image, name) orelse return false;
    var val_buf: [160]u8 = undefined;
    const shown = inspection.formatMemoryValue(view, info.addr, info.size, &val_buf);
    try writeEvalResult(out, shown, info.type_name, info.addr);
    return true;
}

fn resolveFrame(
    target: inspection.Target,
    inspect: *inspection.Inspection,
    args: p.Value,
) !inspection.Inspection.Frame {
    const fid = p.get(args, "frameId");
    if (fid == .null) return .{ .core = target.session.currentCore(), .index = 0 };
    return inspect.decode(target, try p.number(fid));
}

fn readFrameRegister(
    target: inspection.Target,
    inspect: *inspection.Inspection,
    frame: inspection.Inspection.Frame,
    reg: session.api.Register,
) !u32 {
    if (frame.index == 0) return target.session.register(frame.core, reg);
    const idx = dwarfRegIndex(reg) orelse return error.UnavailableRegister;
    const regs = try inspect.frameRegisters(target, frame);
    return regs[idx];
}

fn writeEvalResult(out: *std.Io.Writer, result: []const u8, type_name: []const u8, addr: ?u32) !void {
    if (addr) |at| {
        var mem_buf: [16]u8 = undefined;
        const mem_ref = try std.fmt.bufPrint(&mem_buf, "0x{X:0>8}", .{at});
        return p.quote(out, .{
            .result = result,
            .type = type_name,
            .variablesReference = @as(u32, 0),
            .memoryReference = mem_ref,
        });
    }
    return p.quote(out, .{ .result = result, .type = type_name, .variablesReference = @as(u32, 0) });
}

pub fn findRegister(name: []const u8) ?session.api.Register {
    inline for (@typeInfo(session.api.Register).@"enum".field_names) |field_name| {
        if (std.ascii.eqlIgnoreCase(name, field_name)) return @field(session.api.Register, field_name);
    }
    return null;
}

fn dwarfRegIndex(reg: session.api.Register) ?usize {
    return switch (reg) {
        .r0 => 0,
        .r1 => 1,
        .r2 => 2,
        .r3 => 3,
        .r4 => 4,
        .r5 => 5,
        .r6 => 6,
        .r7 => 7,
        .r8 => 8,
        .r9 => 9,
        .r10 => 10,
        .r11 => 11,
        .r12 => 12,
        .sp => 13,
        .lr => 14,
        .pc => 15,
        else => null,
    };
}

test "findRegister resolves core, system, FPU, and MVE register names case-insensitively" {
    try std.testing.expectEqual(@as(?session.api.Register, .r0), findRegister("r0"));
    try std.testing.expectEqual(@as(?session.api.Register, .pc), findRegister("PC"));
    try std.testing.expectEqual(@as(?session.api.Register, .msp), findRegister("msp"));
    try std.testing.expectEqual(@as(?session.api.Register, .s15), findRegister("s15"));
    try std.testing.expectEqual(@as(?session.api.Register, .vpr), findRegister("VPR"));
    try std.testing.expectEqual(@as(?session.api.Register, null), findRegister("not_a_reg"));
}
