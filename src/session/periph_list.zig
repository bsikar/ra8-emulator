//! Peripheral layouts for the session (RA8EMU-818): the blocks a board
//! mapped on its peripheral bus, and the registers of a block, taken from
//! the model's own
//! `off` namespace at comptime so the names and offsets cannot drift from
//! the code that serves them. The pairing table below names models, never
//! registers. A width comes from the model's `off_width` (one width for the
//! block) or `off_widths` (per register); a model that declares neither
//! gives 0, which prints as "?", never a guess from the offset spacing.
const std = @import("std");

const chip = @import("ra8_chip").periph;
const test_ra8_chip = @import("ra8_chip");

const periph = chip.registry;
const rtc = chip.rtc;
const agt = chip.agt;
const iwdt = chip.iwdt;

pub const Register = struct { name: []const u8, offset: u32, width: u8 };

/// A block name and the registers its model declares.
pub const Layout = struct { block: []const u8, registers: []const Register };

const rtc_registers = registersOf(rtc);
const agt_registers = registersOf(agt);
const iwdt_registers = registersOf(iwdt);

/// Each paired block, under the name its model's block() reports.
pub const layouts = [_]Layout{
    .{ .block = "RTC", .registers = &rtc_registers },
    .{ .block = "AGT", .registers = &agt_registers },
    .{ .block = "IWDT", .registers = &iwdt_registers },
};

fn countOf(comptime model: type) usize {
    var count: usize = 0;
    for (@typeInfo(model.off).@"struct".decl_names) |name| {
        if (@TypeOf(@field(model.off, name)) == u32) count += 1;
    }
    return count;
}

fn widthOf(comptime model: type, comptime name: []const u8) u8 {
    if (@hasDecl(model, "off_widths") and @hasDecl(model.off_widths, name)) return @field(model.off_widths, name);
    if (@hasDecl(model, "off_width")) return model.off_width;
    return 0;
}

/// Every u32 in `model.off`, as a register, in offset order.
pub fn registersOf(comptime model: type) [countOf(model)]Register {
    @setEvalBranchQuota(20_000);
    comptime var out: [countOf(model)]Register = undefined;
    comptime var count: usize = 0;
    inline for (@typeInfo(model.off).@"struct".decl_names) |name| {
        const value = @field(model.off, name);
        if (@TypeOf(value) != u32) continue;
        out[count] = .{ .name = name, .offset = value, .width = widthOf(model, name) };
        count += 1;
    }
    comptime std.mem.sortUnstable(Register, &out, {}, byOffset);
    return out;
}

fn byOffset(_: void, a: Register, b: Register) bool {
    return a.offset < b.offset or (a.offset == b.offset and std.mem.lessThan(u8, a.name, b.name));
}

/// The blocks `bus` holds, in the order the board added them.
pub fn blocks(bus: *const periph.Bus) []const periph.Block {
    return bus.blocks[0..bus.count];
}

/// The registers of the block called `name`, or null when no model is paired.
pub fn registers(name: []const u8) ?[]const Register {
    for (layouts) |layout| {
        if (std.ascii.eqlIgnoreCase(layout.block, name)) return layout.registers;
    }
    return null;
}

/// One line per block: `NAME 0xBASE 0xSIZE`.
fn writeBlocks(bus: *const periph.Bus, out: []u8) error{NoSpaceLeft}![]const u8 {
    var writer: std.Io.Writer = .fixed(out);
    for (blocks(bus)) |block| {
        writer.print("{s} 0x{X:0>8} 0x{X}\n", .{ block.name, block.base, block.size }) catch return error.NoSpaceLeft;
    }
    return writer.buffered();
}

/// One line per register of `name`: `name 0xOFFSET WIDTH`, "?" for an
/// undeclared width.
fn writeRegisters(name: []const u8, out: []u8) error{ NoSpaceLeft, UnknownBlock }![]const u8 {
    const found = registers(name) orelse return error.UnknownBlock;
    var writer: std.Io.Writer = .fixed(out);
    for (found) |register| {
        writer.print("{s} 0x{X:0>2} ", .{ register.name, register.offset }) catch return error.NoSpaceLeft;
        if (register.width == 0) {
            writer.writeAll("?\n") catch return error.NoSpaceLeft;
        } else writer.print("{d}\n", .{register.width}) catch return error.NoSpaceLeft;
    }
    return writer.buffered();
}

/// The blocks on `bus` when `block` is empty, else that block's registers,
/// as text or JSON. Both cores share the bus, so either core lists the same.
pub fn list(bus: *const periph.Bus, core: usize, block: []const u8, json: bool, out: []u8) ![]const u8 {
    if (core > 1) return error.NoSuchCore;
    if (block.len == 0) return if (json) blocksJson(bus, out) else writeBlocks(bus, out);
    return if (json) registersJson(block, out) else writeRegisters(block, out);
}

/// `[{"name":"RTC","base":N,"size":N},...]`.
pub fn blocksJson(bus: *const periph.Bus, out: []u8) error{NoSpaceLeft}![]const u8 {
    var writer: std.Io.Writer = .fixed(out);
    writer.writeByte('[') catch return error.NoSpaceLeft;
    for (blocks(bus), 0..) |block, index| {
        if (index != 0) writer.writeByte(',') catch return error.NoSpaceLeft;
        writer.print(
            "{{\"name\":\"{s}\",\"base\":{d},\"size\":{d}}}",
            .{ block.name, block.base, block.size },
        ) catch return error.NoSpaceLeft;
    }
    writer.writeByte(']') catch return error.NoSpaceLeft;
    return writer.buffered();
}

/// `{"block":"RTC","registers":[{"name":..,"offset":N,"width":N|null},...]}`.
pub fn registersJson(name: []const u8, out: []u8) error{ NoSpaceLeft, UnknownBlock }![]const u8 {
    const found = registers(name) orelse return error.UnknownBlock;
    var writer: std.Io.Writer = .fixed(out);
    writeRegistersJson(&writer, name, found) catch return error.NoSpaceLeft;
    return writer.buffered();
}

fn writeRegistersJson(writer: *std.Io.Writer, name: []const u8, found: []const Register) std.Io.Writer.Error!void {
    try writer.writeAll("{\"block\":");
    try std.json.Stringify.encodeJsonString(name, .{}, writer);
    try writer.writeAll(",\"registers\":[");
    for (found, 0..) |register, index| {
        if (index != 0) try writer.writeByte(',');
        try writer.print("{{\"name\":\"{s}\",\"offset\":{d},\"width\":", .{ register.name, register.offset });
        if (register.width == 0) try writer.writeAll("null}") else try writer.print("{d}}}", .{register.width});
    }
    try writer.writeAll("]}");
}

const test_self = @This();

const test_chip = test_ra8_chip.periph;
const periph_list = test_self;

test "RTC's registers are rtc.off in offset order" {
    const found = periph_list.registers("rtc") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 19), found.len);
    try std.testing.expectEqualStrings("r64cnt", found[0].name);
    try std.testing.expectEqualStrings("seccnt", found[1].name);
    try std.testing.expectEqual(test_chip.rtc.off.seccnt, found[1].offset);
    try std.testing.expectEqualStrings("rcr4", found[found.len - 1].name);
    try std.testing.expectEqual(test_chip.rtc.off.rcr4, found[found.len - 1].offset);
    var index: usize = 1;
    while (index < found.len) : (index += 1) {
        try std.testing.expect(found[index - 1].offset < found[index].offset);
    }
}

test "an unpaired block is unknown and an undeclared width prints ?" {
    try std.testing.expect(periph_list.registers("NOPE") == null);
    var out: [64]u8 = undefined;
    try std.testing.expectError(error.UnknownBlock, periph_list.writeRegisters("NOPE", &out));
    var big: [2048]u8 = undefined;
    const text = try periph_list.writeRegisters("RTC", &big);
    try std.testing.expect(std.mem.startsWith(u8, text, "r64cnt 0x00 ?\nseccnt 0x02 ?\n"));
}

test "each paired block lists the registers its model declares" {
    for (periph_list.layouts) |layout| {
        try std.testing.expect(layout.registers.len > 0);
        try std.testing.expect(periph_list.registers(layout.block) != null);
    }
}

test "the block listing has one line per block on the bus" {
    var bus = test_chip.registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var rtc_dev = test_chip.rtc.Rtc{};
    try bus.add(rtc_dev.block());
    var out: [256]u8 = undefined;
    const text = try periph_list.writeBlocks(&bus, &out);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "\n"));
    try std.testing.expect(std.mem.startsWith(u8, text, "RTC 0x"));
    try std.testing.expectEqual(@as(usize, 1), periph_list.blocks(&bus).len);
}
