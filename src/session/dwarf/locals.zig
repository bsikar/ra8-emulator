//! Locals of a function from .debug_info: the DW_TAG_variable and
//! DW_TAG_formal_parameter DIEs under the frame's DW_TAG_subprogram,
//! with each one's name and location (RA8EMU-805).
//!
//! 32-bit DWARF 2 to 5 with 4-byte addresses, the same scope info.zig
//! reads. A location is taken only when it is exactly one of the four
//! shapes a stopped core can answer: an offset from the frame base
//! (DW_OP_fbreg), a register plus an offset (DW_OP_bregN), a register
//! (DW_OP_regN) or a fixed address (DW_OP_addr). Any other expression,
//! a multi-op one included, comes back with no location rather than a
//! guess, and the pane shows it as optimized out.
const std = @import("std");

const dwarf_cursor = @import("cursor.zig");
const dwarf_info = @import("info.zig");
const dwarf_line = @import("line/line.zig");
const elf = @import("ra8_board").image.elf;

const Cursor = dwarf_cursor.Cursor;
pub const Error = dwarf_cursor.Error;

/// The sections a locals walk reads.
pub const Sections = struct {
    info: []const u8 = &.{},
    abbrev: []const u8 = &.{},
    str: []const u8 = &.{},
};

/// The sections of an image, empty when it has none.
pub fn ofImage(image: elf.Image) Sections {
    return .{
        .info = dwarf_line.section(image, ".debug_info"),
        .abbrev = dwarf_line.section(image, ".debug_abbrev"),
        .str = dwarf_line.section(image, ".debug_str"),
    };
}

pub const tag = struct {
    pub const formal_parameter: u64 = 0x05;
    pub const variable: u64 = 0x34;
};

pub const attribute = struct {
    pub const location: u64 = 0x02;
    pub const name: u64 = 0x03;
    pub const byte_size: u64 = 0x0b;
    pub const type_ref: u64 = 0x49;
};

pub const form = struct {
    pub const addr: u64 = 0x01;
    const block2: u64 = 0x03;
    const block4: u64 = 0x04;
    pub const data2: u64 = 0x05;
    pub const data4: u64 = 0x06;
    pub const data8: u64 = 0x07;
    pub const string: u64 = 0x08;
    pub const block1: u64 = 0x0a;
    pub const data1: u64 = 0x0b;
    const flag_present: u64 = 0x19;
    pub const sdata: u64 = 0x0d;
    pub const strp: u64 = 0x0e;
    pub const udata: u64 = 0x0f;
    pub const indirect: u64 = 0x16;
    pub const exprloc: u64 = 0x18;
    const ref_addr: u64 = 0x10;
    const ref1: u64 = 0x11;
    const ref2: u64 = 0x12;
    const ref4: u64 = 0x13;
    const ref8: u64 = 0x14;
    const ref_udata: u64 = 0x15;
    pub const implicit_const: u64 = 0x21;
};

pub const op = struct {
    pub const addr: u8 = 0x03;
    pub const reg_base: u8 = 0x50;
    const breg_base: u8 = 0x70;
    pub const fbreg: u8 = 0x91;
};

/// Where a local lives, in a shape a stopped core can evaluate.
pub const Where = union(enum) {
    /// At an offset from the frame base (DW_OP_fbreg).
    frame: i64,
    /// In a register plus an offset (DW_OP_bregN).
    register: struct { reg: u8, offset: i64 },
    /// In a register outright (DW_OP_regN).
    in_register: u8,
    /// At a fixed address (DW_OP_addr).
    address: u32,
};

/// One local: its name and where it lives. `where` is null when the
/// location is a shape this reader does not take.
pub const Local = struct {
    name: []const u8,
    where: ?Where,
    /// The type's name and byte size when the image says both; empty
    /// and zero when the chain runs out before either.
    type_name: []const u8 = "",
    size: u32 = 0,
};

/// The locals of the function holding `address`, written into `into`,
/// and how many were written. Locals of nested lexical blocks count as
/// the function's; locals past `into`'s capacity are dropped.
pub fn inFunction(sections: Sections, address: u32, into: []Local) Error!usize {
    var written: usize = 0;
    var offset: usize = 0;
    while (offset < sections.info.len) {
        var cursor = Cursor{ .bytes = sections.info, .at = offset };
        const length = try cursor.int(u32);
        if (length >= 0xFFFF_FFF0) return Error.Unsupported;
        const end = cursor.at + length;
        if (end > sections.info.len) return Error.Truncated;
        cursor.bytes = sections.info[0..end];
        if (try dwarf_info.header(&cursor, sections.abbrev)) |table| {
            try scan(&cursor, table, sections, offset, address, into, &written);
        }
        offset = end;
    }
    return written;
}

/// The name of the local that lives at the fixed address `address`, or
/// null when none does. A DW_OP_addr location is the image's own static
/// storage, absolute by definition, so the walk reads every unit and
/// every scope and stops at the first match.
pub fn atAddress(sections: Sections, address: u32) Error!?[]const u8 {
    var offset: usize = 0;
    while (offset < sections.info.len) {
        var cursor = Cursor{ .bytes = sections.info, .at = offset };
        const length = try cursor.int(u32);
        if (length >= 0xFFFF_FFF0) return Error.Unsupported;
        const end = cursor.at + length;
        if (end > sections.info.len) return Error.Truncated;
        cursor.bytes = sections.info[0..end];
        if (try dwarf_info.header(&cursor, sections.abbrev)) |table| {
            if (try scanFixed(&cursor, table, sections, address)) |name| return name;
        }
        offset = end;
    }
    return null;
}

/// Every variable and parameter DIE in the unit, matched on a fixed
/// address location. No scope gating: a DW_OP_addr address is absolute,
/// so a local anywhere in the tree can answer.
fn readDieAttrs(cursor: *Cursor, spec: Spec, str: []const u8) Error!Die {
    var die = Die{};
    var abbrev_cursor = spec.cursor;
    while (true) {
        const name = try abbrev_cursor.uleb();
        const kind = try abbrev_cursor.uleb();
        if (name == 0 and kind == 0) break;
        const implicit: i64 = if (kind == form.implicit_const) try abbrev_cursor.sleb() else 0;
        die.take(name, try read(cursor, kind, implicit, str));
    }
    return die;
}

fn fixedNameAt(spec_tag: u64, die: Die, address: u32) ?[]const u8 {
    if (spec_tag != tag.variable and spec_tag != tag.formal_parameter) return null;
    const name = die.name orelse return null;
    const bytes = die.location orelse return null;
    const place = where(bytes) orelse return null;
    return switch (place) {
        .address => |at| if (at == address) name else null,
        else => null,
    };
}

fn scanFixed(cursor: *Cursor, table: []const u8, sections: Sections, address: u32) Error!?[]const u8 {
    while (!cursor.done()) {
        const code = try cursor.uleb();
        if (code == 0) continue;
        const spec = try specOf(table, code);
        const die = try readDieAttrs(cursor, spec, sections.str);
        if (fixedNameAt(spec.tag, die, address)) |name| return name;
    }
    return null;
}

/// One DIE's gathered attributes.
const Die = struct {
    low: ?u64 = null,
    high: ?u64 = null,
    high_is_end: bool = false,
    name: ?[]const u8 = null,
    location: ?[]const u8 = null,
    type_ref: ?u64 = null,
    type_global: bool = false,
    byte_size: ?u64 = null,

    fn take(self: *Die, name: u64, value: ?Attr) void {
        const seen = value orelse return;
        switch (name) {
            attribute.name => self.name = seen.text,
            attribute.location => self.location = seen.block,
            attribute.type_ref => {
                if (seen.number != 0) {
                    self.type_ref = seen.number;
                    self.type_global = seen.global;
                }
            },
            attribute.byte_size => self.byte_size = seen.number,
            dwarf_info.attribute.low_pc => {
                if (seen.address) self.low = seen.number;
            },
            dwarf_info.attribute.high_pc => {
                self.high = seen.number;
                self.high_is_end = seen.address;
            },
            else => {},
        }
    }

    /// Whether the DIE's [low, high) covers `address`.
    fn covers(self: Die, address: u32) bool {
        const low = self.low orelse return false;
        const high = self.high orelse return false;
        const end = if (self.high_is_end) high else low +| high;
        return address >= low and address < end;
    }
};

fn scan(
    cursor: *Cursor,
    table: []const u8,
    sections: Sections,
    unit: u64,
    address: u32,
    into: []Local,
    written: *usize,
) Error!void {
    var depth: usize = 0;
    var collect: ?usize = null;
    while (!cursor.done()) {
        const code = try cursor.uleb();
        if (code == 0) {
            popScope(&depth, &collect);
            continue;
        }
        const spec = try specOf(table, code);
        const die = try readDieAttrs(cursor, spec, sections.str);
        if (collect != null) {
            recordLocalIfMatching(spec.tag, die, sections, unit, into, written);
        } else if (spec.tag == dwarf_info.tag_subprogram and spec.children and die.covers(address)) {
            collect = depth;
        }
        if (spec.children) depth += 1;
    }
}

fn popScope(depth: *usize, collect: *?usize) void {
    if (depth.* == 0) return;
    depth.* -= 1;
    if (collect.* != null and depth.* == collect.*.?) collect.* = null;
}

fn recordLocalIfMatching(
    spec_tag: u64,
    die: Die,
    sections: Sections,
    unit: u64,
    into: []Local,
    written: *usize,
) void {
    if (spec_tag != tag.variable and spec_tag != tag.formal_parameter) return;
    if (written.* >= into.len) return;
    var local = Local{
        .name = die.name orelse "",
        .where = if (die.location) |bytes| where(bytes) else null,
    };
    if (die.type_ref) |ref| attachLocalType(&local, sections, unit, ref, die.type_global);
    into[written.*] = local;
    written.* += 1;
}

fn attachLocalType(local: *Local, sections: Sections, unit: u64, ref: u64, global: bool) void {
    const kind = (describeType(sections, unit, ref, global, 0) catch null) orelse return;
    if (kind.name) |text| local.type_name = text;
    if (kind.byte_size) |bytes| local.size = @truncate(bytes);
}

pub const Spec = struct { tag: u64, children: bool, cursor: Cursor };

/// The abbreviation `code`, its cursor on the first attribute spec.
pub fn specOf(abbrev: []const u8, code: u64) Error!Spec {
    var cursor = Cursor{ .bytes = abbrev };
    while (true) {
        const at = try cursor.uleb();
        if (at == 0) return Error.Unsupported;
        const spec_tag = try cursor.uleb();
        const children = (try cursor.byte()) != 0;
        if (at == code) return .{ .tag = spec_tag, .children = children, .cursor = cursor };
        while (true) {
            const name = try cursor.uleb();
            const kind = try cursor.uleb();
            if (name == 0 and kind == 0) break;
            if (kind == form.implicit_const) _ = try cursor.sleb();
        }
    }
}

const Attr = struct {
    number: u64 = 0,
    address: bool = false,
    global: bool = false,
    block: ?[]const u8 = null,
    text: ?[]const u8 = null,
};
pub const readAttr = read;

/// An attribute's value when its form carries one this reader needs,
/// else an empty one once the cursor is past it.
fn read(cursor: *Cursor, kind: u64, implicit: i64, str: []const u8) Error!Attr {
    return switch (kind) {
        form.addr => .{ .number = try cursor.int(u32), .address = true },
        form.ref_addr => .{ .number = try cursor.int(u32), .global = true },
        form.ref1 => .{ .number = try cursor.byte() },
        form.ref2 => .{ .number = try cursor.int(u16) },
        form.ref4 => .{ .number = try cursor.int(u32) },
        form.ref8 => .{ .number = try cursor.int(u64) },
        form.ref_udata => .{ .number = try cursor.uleb() },
        form.data1 => .{ .number = try cursor.byte() },
        form.data2 => .{ .number = try cursor.int(u16) },
        form.data4 => .{ .number = try cursor.int(u32) },
        form.data8 => .{ .number = try cursor.int(u64) },
        form.udata => .{ .number = try cursor.uleb() },
        form.sdata => .{ .number = @bitCast(try cursor.sleb()) },
        form.implicit_const => .{ .number = @bitCast(implicit) },
        form.flag_present => .{ .number = 1 },
        form.string => .{ .text = try cursor.string() },
        form.strp => .{ .text = try dwarf_cursor.stringAt(str, try cursor.int(u32)) },
        form.exprloc => .{
            .block = try cursor.take(
                std.math.cast(usize, try cursor.uleb()) orelse return Error.Truncated,
            ),
        },
        form.block1 => .{ .block = try cursor.take(try cursor.byte()) },
        form.block2 => .{ .block = try cursor.take(try cursor.int(u16)) },
        form.block4 => .{ .block = try cursor.take(try cursor.int(u32)) },
        form.indirect => read(cursor, try cursor.uleb(), implicit, str),
        else => {
            try dwarf_info.skip(cursor, kind);
            return .{};
        },
    };
}

/// Where an expression says, when it is exactly one shape.
fn where(bytes: []const u8) ?Where {
    var cursor = Cursor{ .bytes = bytes };
    const first = cursor.byte() catch return null;
    const found: Where = switch (first) {
        op.fbreg => .{ .frame = cursor.sleb() catch return null },
        op.breg_base...op.breg_base + 31 => .{
            .register = .{ .reg = first - op.breg_base, .offset = cursor.sleb() catch return null },
        },
        op.reg_base...op.reg_base + 31 => .{ .in_register = first - op.reg_base },
        op.addr => .{ .address = cursor.int(u32) catch return null },
        else => return null,
    };
    if (!cursor.done()) return null;
    return found;
}

/// The type of a local, from the type DIE its DW_AT_type names: its own
/// name and byte size, or the nearest the chain of DW_AT_type links
/// carries, depth-bounded so a cycle answers empty. Absolute offsets
/// (DW_FORM_ref_addr) skip the unit arithmetic.
fn describeType(sections: Sections, unit: u64, offset: u64, global: bool, depth: usize) Error!?Type {
    if (depth >= 4) return null;
    const at = if (global) offset else unit + offset;
    if (at >= sections.info.len) return null;
    const die = (try readTypeDie(sections, @intCast(at))) orelse return null;
    var found = Type{ .name = die.name, .byte_size = die.byte_size };
    if (die.type_ref) |ref| {
        mergeTypeFallback(&found, describeType(sections, unit, ref, die.type_global, depth + 1) catch null);
    }
    if (found.name == null and found.byte_size == null) return null;
    return found;
}

fn readTypeDie(sections: Sections, at: usize) Error!?Die {
    var cursor = Cursor{ .bytes = sections.info, .at = at };
    const code = try cursor.uleb();
    if (code == 0) return null;
    const spec = try specOf(sections.abbrev, code);
    var die = Die{};
    var abbrev_cursor = spec.cursor;
    while (true) {
        const name = try abbrev_cursor.uleb();
        const kind = try abbrev_cursor.uleb();
        if (name == 0 and kind == 0) break;
        const implicit: i64 = if (kind == form.implicit_const) try abbrev_cursor.sleb() else 0;
        die.take(name, try read(&cursor, kind, implicit, sections.str));
    }
    return die;
}

fn mergeTypeFallback(found: *Type, next: ?Type) void {
    const later = next orelse return;
    if (found.name == null) found.name = later.name;
    if (found.byte_size == null) found.byte_size = later.byte_size;
}

/// One type DIE's answer.
const Type = struct {
    name: ?[]const u8 = null,
    byte_size: ?u64 = null,
};

test "a function's locals come out with the four answerable locations" {
    var list: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer list.deinit();
    try test_unit(&list.writer, 4);
    const sections = test_locals.Sections{ .info = list.written(), .abbrev = &test_abbrev, .str = test_str };
    var into: [8]test_locals.Local = undefined;
    try std.testing.expectEqual(@as(usize, 6), try test_locals.inFunction(sections, 0x1000, &into));
    try expectLocal(into[0..], 0, "n", .{ .frame = 8 });
    try expectLocal(into[0..], 1, "c", .{ .register = .{ .reg = 13, .offset = 4 } });
    try expectLocal(into[0..], 2, "r", .{ .in_register = 5 });
    try expectLocal(into[0..], 3, "slot", .{ .address = 0x2000 });
    try expectLocal(into[0..], 4, "x", null);
    try expectLocal(into[0..], 5, "y", null);
}

test "a local with fixed storage answers by its address" {
    var list: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer list.deinit();
    try test_unit(&list.writer, 4);
    const sections = test_locals.Sections{ .info = list.written(), .abbrev = &test_abbrev, .str = test_str };
    try std.testing.expectEqualStrings("slot", (try test_locals.atAddress(sections, 0x2000)).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try test_locals.atAddress(sections, 0x2004));
    try std.testing.expectEqual(@as(?[]const u8, null), try test_locals.atAddress(sections, 0x1000));
}

test "a smaller buffer takes the first locals and says how many fit" {
    var list: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer list.deinit();
    try test_unit(&list.writer, 4);
    const sections = test_locals.Sections{ .info = list.written(), .abbrev = &test_abbrev, .str = test_str };
    var into: [2]test_locals.Local = undefined;
    try std.testing.expectEqual(@as(usize, 2), try test_locals.inFunction(sections, 0x1000, &into));
    try expectLocal(into[0..], 0, "n", .{ .frame = 8 });
    try expectLocal(into[0..], 1, "c", .{ .register = .{ .reg = 13, .offset = 4 } });
}

test "another function's address answers nothing here" {
    var list: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer list.deinit();
    try test_unit(&list.writer, 4);
    const sections = test_locals.Sections{ .info = list.written(), .abbrev = &test_abbrev, .str = test_str };
    var into: [8]test_locals.Local = undefined;
    try std.testing.expectEqual(@as(usize, 0), try test_locals.inFunction(sections, 0x0FFF, &into));
    try std.testing.expectEqual(@as(usize, 0), try test_locals.inFunction(sections, 0x1020, &into));
}

test "a DWARF 5 unit reads the same" {
    var list: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer list.deinit();
    try test_unit(&list.writer, 5);
    const sections = test_locals.Sections{ .info = list.written(), .abbrev = &test_abbrev, .str = test_str };
    var into: [8]test_locals.Local = undefined;
    try std.testing.expectEqual(@as(usize, 6), try test_locals.inFunction(sections, 0x1000, &into));
    try expectLocal(into[0..], 0, "n", .{ .frame = 8 });
}

test "a local carries its type's name and byte size" {
    var list: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer list.deinit();
    try test_unit(&list.writer, 4);
    const sections = test_locals.Sections{ .info = list.written(), .abbrev = &test_abbrev, .str = test_str };
    var into: [8]test_locals.Local = undefined;
    try std.testing.expectEqual(@as(usize, 6), try test_locals.inFunction(sections, 0x1000, &into));
    try std.testing.expectEqualStrings("char", into[3].type_name);
    try std.testing.expectEqual(@as(u32, 1), into[3].size);
    try std.testing.expectEqual(@as(u32, 0), into[0].size);
}

test "a childless function cannot collect sibling locals across exact ranges" {
    const scope_abbrev = test_abbrev ++ [_]u8{
        // Childless subprogram with [low_pc, high_pc).
        0x09, 0x2e, 0x00, 0x11, 0x01, 0x12, 0x06, 0x00, 0x00,
        // Lexical block with children and no attributes.
        0x0a, 0x0b, 0x01, 0x00, 0x00,
    };
    const scope_dies = [_]u8{
        0x01, 'f',  0x00,
        // Reset_Handler [0x3000, 0x3010), no children.
        0x09, 0x00, 0x30,
        0x00, 0x00, 0x10,
        0x00, 0x00, 0x00,
        // first [0x3010, 0x3020), alpha inside a lexical block.
        0x02, 0x10, 0x30,
        0x00, 0x00, 0x10,
        0x00, 0x00, 0x00,
        0x01, 0x0a, 0x04,
        'a',  'l',  'p',
        'h',  'a',  0x00,
        0x01, 0x50, 0x00,
        0x00,
        // An empty child-bearing function [0x3020, 0x3030).
        0x02, 0x20,
        0x30, 0x00, 0x00,
        0x10, 0x00, 0x00,
        0x00, 0x01, 0x00,
        // second [0x3030, 0x3040), beta directly under it.
        0x02, 0x30, 0x30,
        0x00, 0x00, 0x10,
        0x00, 0x00, 0x00,
        0x01, 0x04, 'b',
        'e',  't',  'a',
        0x00, 0x01, 0x51,
        0x00, 0x00,
    };
    var list: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer list.deinit();
    try list.writer.writeInt(u32, 7 + scope_dies.len, .little);
    try list.writer.writeInt(u16, 4, .little);
    try list.writer.writeInt(u32, 0, .little);
    try list.writer.writeByte(4);
    try list.writer.writeAll(&scope_dies);
    const sections = test_locals.Sections{ .info = list.written(), .abbrev = &scope_abbrev };
    var into: [4]test_locals.Local = undefined;
    for ([_]u32{ 0x2fff, 0x3000, 0x300f, 0x3020, 0x302f, 0x3040 }) |pc| {
        try std.testing.expectEqual(@as(usize, 0), try test_locals.inFunction(sections, pc, &into));
    }
    for ([_]u32{ 0x3010, 0x301f }) |pc| {
        try std.testing.expectEqual(@as(usize, 1), try test_locals.inFunction(sections, pc, &into));
        try expectLocal(&into, 0, "alpha", .{ .in_register = 0 });
    }
    for ([_]u32{ 0x3030, 0x303f }) |pc| {
        try std.testing.expectEqual(@as(usize, 1), try test_locals.inFunction(sections, pc, &into));
        try expectLocal(&into, 0, "beta", .{ .in_register = 1 });
    }
}

/// A unit: its length, version, any v5 fields, the header length, the
/// fixed fields, then the DIEs.
fn test_unit(list: *std.Io.Writer, version: u16) !void {
    const head: u32 = if (version >= 5) 8 else 7;
    try list.writeInt(u32, head + @as(u32, dies.len), .little);
    try list.writeInt(u16, version, .little);
    if (version >= 5) try list.writeAll(&.{ 0x01, 0x04 });
    try list.writeInt(u32, 0, .little);
    if (version < 5) try list.writeByte(0x04);
    try list.writeAll(&dies);
}

const test_self = @This();

const test_locals = test_self;

// 1: compile_unit with children, name string. 2: subprogram with
// children, low_pc addr, high_pc data4, decl_line data1. 3:
// formal_parameter, name string, location exprloc. 4: variable, name
// string, location exprloc. 5: variable, name strp, location exprloc.
// 6: variable, name string, location block1. 7: variable, no attributes
// of interest.
// 8: base_type, name string, byte_size data1.
const test_abbrev = [_]u8{
    0x01, 0x11, 0x01, 0x03, 0x08, 0x00, 0x00,
    0x02, 0x2e, 0x01, 0x11, 0x01, 0x12, 0x06,
    0x3b, 0x0b, 0x00, 0x00, 0x03, 0x05, 0x00,
    0x03, 0x08, 0x02, 0x18, 0x00, 0x00, 0x04,
    0x34, 0x00, 0x03, 0x08, 0x02, 0x18, 0x00,
    0x00, 0x05, 0x34, 0x00, 0x03, 0x0e, 0x02,
    0x18, 0x49, 0x13, 0x00, 0x00, 0x06, 0x34,
    0x00, 0x03, 0x08, 0x02, 0x0a, 0x00, 0x00,
    0x07, 0x34, 0x00, 0x00, 0x00, 0x08, 0x24,
    0x00, 0x03, 0x08, 0x0b, 0x0b, 0x00, 0x00,
};

// The DIEs: "f.c"; the function 0x1000 for 0x20 bytes on line 7; its
// parameter and locals with the four answerable locations and two the
// reader declines; the end of the function's children; a variable with
// no attributes of interest outside the function; the end of the
// unit's children.
// The base type sits as the unit's first child; slot's DW_AT_type
// ref4 names it at unit-relative offset 16 (the header's 11 bytes
// count toward the offset).
const dies = [_]u8{
    0x01, 0x66, 0x2E, 0x63, 0x00,
    0x08, 0x63, 0x68, 0x61, 0x72,
    0x00, 0x01, 0x02, 0x00, 0x10,
    0x00, 0x00, 0x20, 0x00, 0x00,
    0x00, 0x07, 0x03, 0x6E, 0x00,
    0x02, 0x91, 0x08, 0x04, 0x63,
    0x00, 0x02, 0x7D, 0x04, 0x04,
    0x72, 0x00, 0x01, 0x55, 0x05,
    0x00, 0x00, 0x00, 0x00, 0x05,
    0x03, 0x00, 0x20, 0x00, 0x00,
    0x10, 0x00, 0x00, 0x00, 0x06,
    0x78, 0x00, 0x01, 0x1E, 0x06,
    0x79, 0x00, 0x03, 0x91, 0x08,
    0x0A, 0x00, 0x07, 0x00, 0x00,
};

const test_str = "slot\x00";

fn expectLocal(found: []test_locals.Local, at: usize, name: []const u8, expected_where: ?test_locals.Where) !void {
    try std.testing.expectEqualStrings(name, found[at].name);
    try std.testing.expectEqualDeep(expected_where, found[at].where);
}
