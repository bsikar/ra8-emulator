//! Scope-checked DWARF names for simple storage operands, without reading memory.
const std = @import("std");

const Cursor = @import("dwarf/cursor.zig").Cursor;
const dwarf = @import("dwarf/dwarf.zig");
const elf = @import("ra8_board").image.elf;
const label_locals = @import("label_locals.zig");
const labels = @import("labels.zig");
const operands = @import("annotation_operands.zig");
const text = @import("ra8_chip").core.cpu.text.text;

pub fn append(image: elf.Image, pc: u32, into: *text.Text) void {
    appendWithLabels(image, pc, into, null);
}

pub fn appendWithLabels(image: elf.Image, pc: u32, into: *text.Text, names: ?labels.View) void {
    const name = nameAtWithLabels(image, pc, into.slice(), names) orelse return;
    // One unambiguous name keeps a crowded alias set from overflowing text.
    into.put(" ; local {s}", .{name});
}

/// Return the active-scope DWARF local variable name matching `line` at `pc`, if any.
pub fn nameAt(image: elf.Image, pc: u32, line: []const u8) ?[]const u8 {
    return nameAtWithLabels(image, pc, line, null);
}

pub fn nameAtWithLabels(image: elf.Image, pc: u32, line: []const u8, names: ?labels.View) ?[]const u8 {
    const sections = dwarf.locals.ofImage(image);
    var rows: [64]dwarf.locals.Local = undefined;
    const count = dwarf.locals.inFunction(sections, pc, &rows) catch return null;
    for (rows[0..count]) |row| {
        if (row.name.len == 0) continue;
        const local = (dwarf.vars.findLocal(sections, pc, row.name) catch null) orelse continue;
        if (!touches(image, pc, local, line)) continue;
        if (names) |view| {
            if (label_locals.nameOf(view, local)) |name| return name;
        }
        return local.name;
    }
    return null;
}

fn touches(image: elf.Image, pc: u32, local: dwarf.vars.Variable, line: []const u8) bool {
    return switch (local.location) {
        .in_register => |reg| operands.usesRegister(line, reg),
        .register_offset => |where| matches(line, .{ .reg = where.reg, .offset = where.offset }),
        .frame => |offset| blk: {
            var base = frameBase(image, pc, local.frame_base_expr) orelse break :blk false;
            base.offset = std.math.add(i64, base.offset, offset) catch break :blk false;
            break :blk matches(line, base);
        },
        else => false,
    };
}

fn matches(line: []const u8, wanted: operands.Memory) bool {
    const found = operands.memory(line) orelse return false;
    return found.reg == wanted.reg and found.offset == wanted.offset;
}

fn frameBase(image: elf.Image, pc: u32, expr: []const u8) ?operands.Memory {
    var cursor: Cursor = .{ .bytes = expr };
    const op = cursor.byte() catch return null;
    if (op == std.dwarf.OP.call_frame_cfa and cursor.done()) {
        const fde = (dwarf.frame.find(dwarf.vars.frameSection(image), pc) catch null) orelse return null;
        const row = dwarf.frame.rowAt(fde, pc) catch return null;
        return .{ .reg = row.cfa.register, .offset = row.cfa.offset };
    }
    if (op >= std.dwarf.OP.reg0 and op <= std.dwarf.OP.reg0 + 15 and cursor.done()) {
        return .{ .reg = op - std.dwarf.OP.reg0 };
    }
    if (op >= std.dwarf.OP.breg0 and op <= std.dwarf.OP.breg0 + 15) {
        const offset = cursor.sleb() catch return null;
        if (cursor.done()) return .{ .reg = op - std.dwarf.OP.breg0, .offset = offset };
    }
    return null;
}

test "annotation_locals frameBase decodes reg and breg expressions and rejects trailing bytes" {
    const empty_img: elf.Image = .{ .bytes = &.{} };
    const r7 = frameBase(empty_img, 0, &.{std.dwarf.OP.reg0 + 7}).?;
    try std.testing.expectEqual(@as(u8, 7), r7.reg);
    try std.testing.expectEqual(@as(i64, 0), r7.offset);
    const breg = frameBase(empty_img, 0, &.{ std.dwarf.OP.breg0 + 13, 0x78 }).?;
    try std.testing.expectEqual(@as(u8, 13), breg.reg);
    try std.testing.expectEqual(@as(i64, -8), breg.offset);
    try std.testing.expectEqual(@as(?operands.Memory, null), frameBase(empty_img, 0, &.{}));
    try std.testing.expectEqual(@as(?operands.Memory, null), frameBase(empty_img, 0, &.{ std.dwarf.OP.reg0, 0x00 }));
    try std.testing.expectEqual(@as(?operands.Memory, null), frameBase(empty_img, 0, &.{std.dwarf.OP.nop}));
}

test "annotation_locals matchesLocal checks register and register_offset operands" {
    const empty_img: elf.Image = .{ .bytes = &.{} };
    const reg_var: dwarf.vars.Variable = .{ .name = "idx", .scope = .local, .type_info = .{}, .die_offset = 1, .location = .{ .in_register = 3 } };
    try std.testing.expect(touches(empty_img, 0, reg_var, "add r3, #1"));
    try std.testing.expect(!touches(empty_img, 0, reg_var, "add r2, #1"));
    const off_var: dwarf.vars.Variable = .{
        .name = "slot",
        .scope = .local,
        .type_info = .{},
        .die_offset = 2,
        .location = .{ .register_offset = .{ .reg = 13, .offset = 8 } },
    };
    try std.testing.expect(touches(empty_img, 0, off_var, "ldr r0, [sp, #8]"));
    try std.testing.expect(!touches(empty_img, 0, off_var, "ldr r0, [sp, #12]"));
}
