//! Disassembly annotation: the names a firmware image puts on its addresses.
//!
//! The core's spellers print what the instruction encoding says: "b #0x8000100"
//! is exact and says nothing about who owns 0x8000100. The image does: its
//! symbol table carries the names, and this turns the immediates a line
//! already prints into names, appended after the text a reader can still
//! see. A branch into the middle of a function, a load from a named global,
//! both come back named; an address the table does not carry leaves the line
//! alone (RA8EMU-1247).
//!
//! The lookup is the same search-not-an-index walk the symbol reader uses:
//! an image carries a few thousand symbols, a disassembly pane asks for one
//! per line, and nothing here needs an allocator. Every name is a slice into
//! the image's own bytes, valid as long as the image is.
const dwarf = @import("dwarf/dwarf.zig");

const elf = @import("ra8_board").image.elf;
const known = @import("annotation_names.zig");
const labels = @import("labels.zig");
const local_names = @import("annotation_locals.zig");
const std = @import("std");
const symbols = @import("symbols.zig");
const text = @import("ra8_chip").core.cpu.text.text;

fn mappingSymbol(name: []const u8) bool {
    if (name.len < 2 or name[0] != '$') return false;
    if (name[1] != 't' and name[1] != 'd' and name[1] != 'a') return false;
    return name.len == 2 or name[2] == '.';
}

/// The name the image puts on `address`, or null when none matches. An
/// exact symbol wins whichever kind it is: a branch target needs a
/// function, a load target needs a global, and the table already knows
/// which is which.
pub fn symbolAt(image: elf.Image, address: u32) ?[]const u8 {
    var walk = symbols.Walk.init(image);
    var fallback: ?[]const u8 = null;
    while (walk.next()) |named| {
        if (named.kind == symbols.symbol_type.section or named.kind == symbols.symbol_type.file) continue;
        if (mappingSymbol(named.name)) continue;
        const target = if (named.kind == symbols.symbol_type.func) named.value & ~@as(u32, 1) else named.value;
        if (target != address) continue;
        if (named.kind == symbols.symbol_type.func or named.kind == symbols.symbol_type.object) return named.name;
        if (fallback == null) fallback = named.name;
    }
    return fallback;
}

fn hexImmediate(slice: []const u8) ?u32 {
    const mark = std.mem.lastIndexOf(u8, slice, "#0x") orelse return null;
    const digits = mark + "#0x".len;
    var end: usize = digits;
    while (end < slice.len and std.ascii.isHex(slice[end])) : (end += 1) {}
    if (end == digits or end - digits > 8) return null;
    return std.fmt.parseInt(u32, slice[digits..end], 16) catch null;
}

/// Append the name of the address `into` already prints, if the image
/// carries one.
///
/// The candidate is the last "#0x" immediate in the text, read as
/// hexadecimal to the end of the digits: a branch prints its target there,
/// and so does a load from an absolute address. A line with no such
/// immediate, or an immediate the table does not name, is returned
/// untouched, so an unannotated line and a failed lookup look the same.
pub fn line(image: elf.Image, into: *text.Text) void {
    const address = hexImmediate(into.slice()) orelse return;
    if (symbolAt(image, address)) |name| {
        into.put(" ; {s}", .{name});
        return;
    }
    // No exact symbol: a covering function symbol still names the address,
    // relatively. Zero-sized symbols never reach here, so the offset is
    // always real.
    if (symbols.inside(image, address)) |site| {
        into.put(" ; {s}+0x{x}", .{ site.name, site.offset });
        return;
    }
    // No symbol names it: a local with fixed storage still can. A
    // DW_OP_addr location is absolute, so the walk matches it directly;
    // an image without debug sections answers null at once.
    if (dwarf.locals.atAddress(dwarf.locals.ofImage(image), address) catch null) |name| {
        into.put(" ; {s}", .{name});
        return;
    }
    if (known.find(address)) |name| into.put(" ; {s}", .{name});
}

/// Locals are matched only within the instruction's own active DWARF scope.
pub fn at(image: ?elf.Image, address: u32, into: *text.Text) void {
    atWithLabels(image, address, into, null);
}

pub fn atWithLabels(image: ?elf.Image, address: u32, into: *text.Text, view: ?labels.View) void {
    if (labelImmediate(into.slice(), view)) |name| {
        into.put(" ; {s}", .{name});
    } else {
        appendAddressName(image, into);
    }
    if (image) |loaded| local_names.appendWithLabels(loaded, address, into, view);
}

fn labelImmediate(instruction: []const u8, view: ?labels.View) ?[]const u8 {
    const names = view orelse return null;
    return names.nameAt(hexImmediate(instruction) orelse return null);
}

fn appendAddressName(image: ?elf.Image, into: *text.Text) void {
    if (image) |loaded| {
        line(loaded, into);
    } else {
        const value = hexImmediate(into.slice()) orelse return;
        if (known.find(value)) |name| into.put(" ; {s}", .{name});
    }
}

test "annotate mappingSymbol and hexImmediate parse valid tokens and reject malformed ones" {
    try std.testing.expect(mappingSymbol("$t"));
    try std.testing.expect(mappingSymbol("$d.0"));
    try std.testing.expect(mappingSymbol("$a"));
    try std.testing.expect(!mappingSymbol("$x"));
    try std.testing.expect(!mappingSymbol("$"));
    try std.testing.expect(!mappingSymbol("$tool"));
    try std.testing.expect(!mappingSymbol("main"));
    try std.testing.expectEqual(@as(?u32, 0x2200_1234), hexImmediate("ldr r0, #0x22001234"));
    try std.testing.expectEqual(@as(?u32, 0xABCD), hexImmediate("mov #0x10, #0xABCD"));
    try std.testing.expectEqual(@as(?u32, null), hexImmediate("nop"));
    try std.testing.expectEqual(@as(?u32, null), hexImmediate("mov r0, #0x"));
    try std.testing.expectEqual(@as(?u32, null), hexImmediate("mov r0, #0x123456789"));
}

test "annotate line and atWithLabels resolve known registers and user labels" {
    const empty_elf = std.mem.zeroes([52]u8);
    const empty_img: elf.Image = .{ .bytes = &empty_elf };
    var t1: text.Text = .{};
    t1.put("nop", .{});
    line(empty_img, &t1);
    try std.testing.expectEqualStrings("nop", t1.slice());

    var t2: text.Text = .{};
    t2.put("ldr r0, #0xE000ED04", .{});
    line(empty_img, &t2);
    try std.testing.expect(std.mem.indexOf(u8, t2.slice(), " ; ") != null);

    var map: labels.Map = .{};
    try map.set(.{ .core = .cpu0, .address = 0x2200_0100 }, "g_tick", 4);
    var t3: text.Text = .{};
    t3.put("ldr r1, #0x22000100", .{});
    atWithLabels(null, 0x0200_0000, &t3, .{ .map = &map, .core = .cpu0 });
    try std.testing.expectEqualStrings("ldr r1, #0x22000100 ; g_tick", t3.slice());
}
