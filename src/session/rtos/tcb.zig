//! ThreadX `TX_THREAD` control-block layout derived from ELF DWARF metadata
//! (RA8EMU-1611).
//!
//! Scope: ThreadX (`_tx_*` ABI) only. Images without ThreadX symbols report no
//! RTOS detected; images without DWARF `.debug_info` (or stripped builds) fall
//! back to the standard Cortex-M GNU port offsets (empty `TX_THREAD_EXTENSION_*`
//! macros: `+8,+12,+16,+20,+40,+44,+48,+136`). When DWARF struct metadata for
//! `TX_THREAD_STRUCT` / `TX_THREAD` is present, member offsets are read from
//! `DW_TAG_member` / `DW_AT_data_member_location` so builds with non-empty
//! `TX_THREAD_EXTENSION_*` macros resolve accurately.
const std = @import("std");

const dwarf_cursor = @import("../dwarf/cursor.zig");
const dwarf_info = @import("../dwarf/info.zig");
const dwarf_locals = @import("../dwarf/locals.zig");
const elf = @import("ra8_board").image.elf;

const Cursor = dwarf_cursor.Cursor;

const tag_member: u64 = 0x0d;
const tag_structure_type: u64 = 0x13;

const attr_name: u64 = 0x03;
const attr_data_member_location: u64 = 0x38;
const attr_declaration: u64 = 0x3c;

const op_plus_uconst: u8 = 0x23;

/// Byte offsets of inspected fields inside ThreadX's `TX_THREAD` struct.
pub const Layout = struct {
    stack_ptr: u32 = 8,
    stack_start: u32 = 12,
    stack_end: u32 = 16,
    stack_size: u32 = 20,
    name: u32 = 40,
    priority: u32 = 44,
    state: u32 = 48,
    created_next: u32 = 136,
    /// True when at least one field offset was derived from DWARF metadata.
    from_dwarf: bool = false,
};

/// Default Cortex-M GNU ThreadX offsets (empty `TX_THREAD_EXTENSION_*`).
pub const defaults: Layout = .{};

/// Derive `TX_THREAD` field offsets from an ELF image's DWARF `.debug_info`,
/// falling back to `defaults` when debug metadata is absent or unreadable.
pub fn fromImage(image: elf.Image) Layout {
    return fromSections(dwarf_locals.ofImage(image));
}

/// Derive `TX_THREAD` field offsets from raw DWARF sections, falling back to
/// `defaults` when absent, truncated, or without a `TX_THREAD` definition.
pub fn fromSections(sections: dwarf_locals.Sections) Layout {
    if (sections.info.len == 0 or sections.abbrev.len == 0) return defaults;
    return scanAllUnits(sections) catch defaults;
}

fn scanAllUnits(sections: dwarf_locals.Sections) dwarf_cursor.Error!Layout {
    var offset: usize = 0;
    while (offset < sections.info.len) {
        var cursor = Cursor{ .bytes = sections.info, .at = offset };
        const length = try cursor.int(u32);
        if (length >= 0xFFFF_FFF0) return defaults;
        const end = std.math.add(usize, cursor.at, length) catch return defaults;
        if (end > sections.info.len) return defaults;
        cursor.bytes = sections.info[0..end];
        if (try dwarf_info.header(&cursor, sections.abbrev)) |table| {
            if (try scanUnit(&cursor, table, sections.str)) |found| return found;
        }
        offset = end;
    }
    return defaults;
}

const MemberDie = struct {
    name: []const u8 = "",
    offset: ?u32 = null,
    is_decl: bool = false,
};

const ScanState = struct {
    depth: usize = 0,
    target_depth: ?usize = null,
    layout: Layout = defaults,
    matched: usize = 0,

    fn popScope(self: *ScanState) ?Layout {
        if (self.depth > 0) self.depth -= 1;
        const td = self.target_depth orelse return null;
        if (self.depth >= td) return null;
        self.target_depth = null;
        if (self.matched == 0) return null;
        self.layout.from_dwarf = true;
        return self.layout;
    }

    fn visit(self: *ScanState, cur_depth: usize, spec: dwarf_locals.Spec, info: MemberDie) void {
        if (self.target_depth == null) {
            if (spec.tag == tag_structure_type and spec.children and !info.is_decl and isThreadStruct(info.name)) {
                self.target_depth = cur_depth + 1;
                self.layout = defaults;
                self.matched = 0;
            }
            return;
        }
        if (cur_depth != self.target_depth.? or spec.tag != tag_member) return;
        const off = info.offset orelse return;
        if (applyMember(&self.layout, info.name, off)) self.matched += 1;
    }
};

fn scanUnit(cursor: *Cursor, abbrev: []const u8, str: []const u8) dwarf_cursor.Error!?Layout {
    var state: ScanState = .{};
    while (!cursor.done()) {
        const code = try cursor.uleb();
        if (code == 0) {
            if (state.popScope()) |done| return done;
            continue;
        }
        const spec = try dwarf_locals.specOf(abbrev, code);
        const info = try readDie(cursor, spec, str);
        const cur_depth = state.depth;
        if (spec.children) state.depth += 1;
        state.visit(cur_depth, spec, info);
    }
    if (state.matched > 0) {
        state.layout.from_dwarf = true;
        return state.layout;
    }
    return null;
}

fn applyAttr(out: *MemberDie, name: u64, attr: anytype) void {
    switch (name) {
        attr_name => if (attr.text) |text| {
            out.name = text;
        },
        attr_declaration => if (attr.number != 0) {
            out.is_decl = true;
        },
        attr_data_member_location => out.offset = parseLocation(attr),
        else => {},
    }
}

fn readDie(cursor: *Cursor, spec: dwarf_locals.Spec, str: []const u8) dwarf_cursor.Error!MemberDie {
    var out: MemberDie = .{};
    var abbrev = spec.cursor;
    while (true) {
        const name = try abbrev.uleb();
        const kind = try abbrev.uleb();
        if (name == 0 and kind == 0) break;
        const implicit: i64 = if (kind == dwarf_locals.form.implicit_const) try abbrev.sleb() else 0;
        const attr = try dwarf_locals.readAttr(cursor, kind, implicit, str);
        applyAttr(&out, name, attr);
    }
    return out;
}

fn parseLocation(attr: anytype) ?u32 {
    if (attr.block) |block| {
        var c = Cursor{ .bytes = block };
        const op = c.byte() catch return null;
        if (op != op_plus_uconst) return null;
        const val = c.uleb() catch return null;
        return std.math.cast(u32, val);
    }
    return std.math.cast(u32, attr.number);
}

fn isThreadStruct(name: []const u8) bool {
    return std.mem.eql(u8, name, "TX_THREAD_STRUCT") or std.mem.eql(u8, name, "TX_THREAD");
}

fn applyMember(layout: *Layout, field: []const u8, off: u32) bool {
    if (std.mem.eql(u8, field, "tx_thread_stack_ptr")) {
        layout.stack_ptr = off;
        return true;
    }
    if (std.mem.eql(u8, field, "tx_thread_stack_start")) {
        layout.stack_start = off;
        return true;
    }
    if (std.mem.eql(u8, field, "tx_thread_stack_end")) {
        layout.stack_end = off;
        return true;
    }
    if (std.mem.eql(u8, field, "tx_thread_stack_size")) {
        layout.stack_size = off;
        return true;
    }
    if (std.mem.eql(u8, field, "tx_thread_name")) {
        layout.name = off;
        return true;
    }
    if (std.mem.eql(u8, field, "tx_thread_priority")) {
        layout.priority = off;
        return true;
    }
    if (std.mem.eql(u8, field, "tx_thread_state")) {
        layout.state = off;
        return true;
    }
    if (std.mem.eql(u8, field, "tx_thread_created_next")) {
        layout.created_next = off;
        return true;
    }
    return false;
}

test "fromSections falls back to Cortex-M defaults when DWARF is absent" {
    const got = fromSections(.{});
    try std.testing.expect(!got.from_dwarf);
    try std.testing.expectEqual(@as(u32, 8), got.stack_ptr);
    try std.testing.expectEqual(@as(u32, 12), got.stack_start);
    try std.testing.expectEqual(@as(u32, 16), got.stack_end);
    try std.testing.expectEqual(@as(u32, 20), got.stack_size);
    try std.testing.expectEqual(@as(u32, 40), got.name);
    try std.testing.expectEqual(@as(u32, 44), got.priority);
    try std.testing.expectEqual(@as(u32, 48), got.state);
    try std.testing.expectEqual(@as(u32, 136), got.created_next);
}

fn appendUleb(list: *std.ArrayList(u8), allocator: std.mem.Allocator, value: u64) !void {
    var v = value;
    while (true) {
        var b: u8 = @truncate(v & 0x7F);
        v >>= 7;
        if (v != 0) b |= 0x80;
        try list.append(allocator, b);
        if (v == 0) break;
    }
}

fn appendU16(list: *std.ArrayList(u8), allocator: std.mem.Allocator, v: u16) !void {
    var buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &buf, v, .little);
    try list.appendSlice(allocator, &buf);
}

fn appendU32(list: *std.ArrayList(u8), allocator: std.mem.Allocator, v: u32) !void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, v, .little);
    try list.appendSlice(allocator, &buf);
}

fn appendMember(info: *std.ArrayList(u8), alloc: std.mem.Allocator, code: u8, name: []const u8, off: u64) !void {
    try info.append(alloc, code);
    try info.appendSlice(alloc, name);
    try info.append(alloc, 0);
    if (code == 3) {
        try appendUleb(info, alloc, off);
    } else {
        // DWARF 2/3 DW_FORM_block1 with DW_OP_plus_uconst
        var expr: std.ArrayList(u8) = .empty;
        defer expr.deinit(alloc);
        try expr.append(alloc, op_plus_uconst);
        try appendUleb(&expr, alloc, off);
        try info.append(alloc, @intCast(expr.items.len));
        try info.appendSlice(alloc, expr.items);
    }
}

test "fromSections derives shifted TX_THREAD offsets from DWARF struct metadata" {
    const alloc = std.testing.allocator;
    var abbrev: std.ArrayList(u8) = .empty;
    defer abbrev.deinit(alloc);
    // Abbrev 1: compile_unit with children, no attrs
    try abbrev.appendSlice(alloc, &.{ 1, 0x11, 1, 0, 0 });
    // Abbrev 2: structure_type with children, DW_AT_name (DW_FORM_string)
    try abbrev.appendSlice(alloc, &.{ 2, 0x13, 1, 0x03, 0x08, 0, 0 });
    // Abbrev 3: member no children, DW_AT_name (string), DW_AT_data_member_location (udata)
    try abbrev.appendSlice(alloc, &.{ 3, 0x0d, 0, 0x03, 0x08, 0x38, 0x0f, 0, 0 });
    // Abbrev 4: member no children, DW_AT_name (string), DW_AT_data_member_location (block1)
    try abbrev.appendSlice(alloc, &.{ 4, 0x0d, 0, 0x03, 0x08, 0x38, 0x0a, 0, 0 });
    try abbrev.append(alloc, 0);

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);
    try appendU16(&body, alloc, 4); // DWARF v4
    try appendU32(&body, alloc, 0); // abbrev offset
    try body.append(alloc, 4); // address size
    try body.append(alloc, 1); // compile_unit
    try body.append(alloc, 2); // TX_THREAD_STRUCT
    try body.appendSlice(alloc, "TX_THREAD_STRUCT");
    try body.append(alloc, 0);
    // Simulate non-empty TX_THREAD_EXTENSION_0 (+16 bytes before name) and EXTENSION_1 (+8 before created_next)
    try appendMember(&body, alloc, 3, "tx_thread_stack_ptr", 8);
    try appendMember(&body, alloc, 3, "tx_thread_stack_start", 12);
    try appendMember(&body, alloc, 3, "tx_thread_stack_end", 16);
    try appendMember(&body, alloc, 3, "tx_thread_stack_size", 20);
    try appendMember(&body, alloc, 4, "tx_thread_name", 56);
    try appendMember(&body, alloc, 3, "tx_thread_priority", 60);
    try appendMember(&body, alloc, 3, "tx_thread_state", 64);
    try appendMember(&body, alloc, 4, "tx_thread_created_next", 160);
    try body.appendSlice(alloc, &.{ 0, 0 }); // close struct, close CU

    var info: std.ArrayList(u8) = .empty;
    defer info.deinit(alloc);
    try appendU32(&info, alloc, @intCast(body.items.len));
    try info.appendSlice(alloc, body.items);

    const got = fromSections(.{ .info = info.items, .abbrev = abbrev.items });
    try std.testing.expect(got.from_dwarf);
    try std.testing.expectEqual(@as(u32, 56), got.name);
    try std.testing.expectEqual(@as(u32, 60), got.priority);
    try std.testing.expectEqual(@as(u32, 64), got.state);
    try std.testing.expectEqual(@as(u32, 160), got.created_next);
}
