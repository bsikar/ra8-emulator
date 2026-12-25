//! Resolve labels only for DWARF locals that are active in the selected frame.
const std = @import("std");

const labels = @import("labels.zig");
const locals = @import("dwarf/locals.zig");
const vars = @import("dwarf/vars.zig");

pub fn keyOf(view: labels.View, local: vars.Variable) ?labels.Key {
    const die = std.math.cast(u32, local.die_offset) orelse return null;
    var scope: labels.Scope = .{ .entry = die, .storage = .address };
    const address = switch (local.location) {
        .address => |address| address,
        .frame => |offset| blk: {
            scope.storage = .frame_offset;
            break :blk offsetKey(offset) orelse return null;
        },
        .in_register => |reg| blk: {
            scope.storage = .register;
            break :blk reg;
        },
        .register_offset => |location| blk: {
            scope.storage = .register_offset;
            scope.register = location.reg;
            break :blk offsetKey(location.offset) orelse return null;
        },
        .read_only => return null,
    };
    return .{ .core = view.core, .address = address, .frame = scope };
}

fn offsetKey(offset: i64) ?u32 {
    const signed = std.math.cast(i32, offset) orelse return null;
    return @bitCast(signed);
}

pub fn nameOf(view: labels.View, local: vars.Variable) ?[]const u8 {
    const key = keyOf(view, local) orelse return null;
    const entry = view.map.at(key) orelse return null;
    return entry.name();
}

pub fn byName(view: labels.View, sections: locals.Sections, pc: u32, wanted: []const u8) !?vars.Variable {
    if (!hasLocalName(view, wanted)) return null;
    var rows: [64]locals.Local = undefined;
    const count = try locals.inFunction(sections, pc, &rows);
    var found: ?vars.Variable = null;
    for (rows[0..count]) |row| {
        const variable = (try vars.findLocal(sections, pc, row.name)) orelse continue;
        const name = nameOf(view, variable) orelse continue;
        if (!std.mem.eql(u8, name, wanted)) continue;
        if (found) |prior| {
            if (prior.die_offset != variable.die_offset) return error.AmbiguousLabel;
        }
        found = variable;
    }
    return found;
}

fn hasLocalName(view: labels.View, wanted: []const u8) bool {
    for (view.map.entries[0..view.map.len]) |*entry| {
        if (entry.key.core != view.core or entry.key.frame == null) continue;
        if (std.mem.eql(u8, entry.name(), wanted)) return true;
    }
    return false;
}

pub fn hasLocals(view: labels.View) bool {
    for (view.map.entries[0..view.map.len]) |entry| {
        if (entry.key.core == view.core and entry.key.frame != null) return true;
    }
    return false;
}

test "label_locals keyOf maps storage kinds and rejects out-of-range offsets or read_only" {
    var map: labels.Map = .{};
    const v: labels.View = .{ .map = &map, .core = .cpu0 };
    const k_addr = keyOf(v, .{ .name = "g", .scope = .local, .type_info = .{}, .die_offset = 10, .location = .{ .address = 0x2200_0000 } }).?;
    try std.testing.expectEqual(labels.Storage.address, k_addr.frame.?.storage);
    const k_frm = keyOf(v, .{ .name = "f", .scope = .local, .type_info = .{}, .die_offset = 11, .location = .{ .frame = -16 } }).?;
    try std.testing.expectEqual(labels.Storage.frame_offset, k_frm.frame.?.storage);
    try std.testing.expectEqual(@as(u32, @bitCast(@as(i32, -16))), k_frm.address);
    const k_reg = keyOf(v, .{ .name = "r", .scope = .local, .type_info = .{}, .die_offset = 12, .location = .{ .in_register = 4 } }).?;
    try std.testing.expectEqual(@as(u32, 4), k_reg.address);
    const k_ro = keyOf(v, .{ .name = "o", .scope = .local, .type_info = .{}, .die_offset = 13, .location = .{ .register_offset = .{ .reg = 7, .offset = 8 } } }).?;
    try std.testing.expectEqual(@as(u8, 7), k_ro.frame.?.register);
    try std.testing.expectEqual(@as(?labels.Key, null), keyOf(v, .{ .name = "c", .scope = .local, .type_info = .{}, .die_offset = 14, .location = .{ .read_only = .const_value } }));
    try std.testing.expectEqual(@as(?labels.Key, null), keyOf(v, .{ .name = "big", .scope = .local, .type_info = .{}, .die_offset = @as(u64, std.math.maxInt(u32)) + 1, .location = .{ .address = 0 } }));
    try std.testing.expectEqual(@as(?labels.Key, null), keyOf(v, .{ .name = "huge", .scope = .local, .type_info = .{}, .die_offset = 15, .location = .{ .frame = std.math.maxInt(i64) } }));
}

test "label_locals nameOf, hasLocalName, and hasLocals filter by core" {
    var map: labels.Map = .{};
    const v0: labels.View = .{ .map = &map, .core = .cpu0 };
    const v1: labels.View = .{ .map = &map, .core = .cpu1 };
    const local: vars.Variable = .{ .name = "x", .scope = .local, .type_info = .{}, .die_offset = 42, .location = .{ .frame = -4 } };
    try std.testing.expect(!hasLocals(v0));
    try map.set(keyOf(v0, local).?, "counter", 4);
    try std.testing.expect(hasLocals(v0));
    try std.testing.expect(!hasLocals(v1));
    try std.testing.expect(hasLocalName(v0, "counter"));
    try std.testing.expect(!hasLocalName(v1, "counter"));
    try std.testing.expectEqualStrings("counter", nameOf(v0, local).?);
    try std.testing.expectEqual(@as(?[]const u8, null), nameOf(v1, local));
}
