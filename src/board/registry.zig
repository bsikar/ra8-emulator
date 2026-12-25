//! BoardRegistry: runtime registry of external `CustomPart` definitions
//! (`ra8.board.BoardRegistry`, RA8EMU-1512).
//!
//! Built-in MCU machines remain in `ra8_chip.core.machine.catalog`; external
//! tools, EIL suites, and MCP servers construct a `BoardRegistry`, register
//! their custom parts, and resolve `--part` names through `resolve()`.
const std = @import("std");

const catalog = @import("ra8_chip").core.machine.catalog;
const custom_part = @import("custom_part.zig");
const Machine = @import("ra8_chip").core.machine.Machine;

pub const CustomPart = custom_part.CustomPart;
pub const max_parts: usize = 32;

pub const Error = error{
    InvalidName,
    ReservedName,
    DuplicateName,
    UnknownBaseMcu,
    RegistryFull,
};

pub const CustomEntry = struct {
    part: *const CustomPart,
    base_machine: *const Machine,
};

pub const Resolved = union(enum) {
    builtin: *const Machine,
    custom: CustomEntry,

    pub fn baseMachine(self: Resolved) *const Machine {
        return switch (self) {
            .builtin => |m| m,
            .custom => |entry| entry.base_machine,
        };
    }

    pub fn name(self: Resolved) []const u8 {
        return switch (self) {
            .builtin => |m| m.name,
            .custom => |entry| entry.part.name,
        };
    }
};

pub const BoardRegistry = struct {
    entries: [max_parts]CustomEntry = undefined,
    len: usize = 0,

    pub fn init() BoardRegistry {
        return .{};
    }

    pub fn defaultRegistry() BoardRegistry {
        return .{};
    }

    pub fn fromSlice(parts: []const *const CustomPart) Error!BoardRegistry {
        var reg = BoardRegistry.init();
        for (parts) |part| {
            try reg.register(part);
        }
        return reg;
    }

    pub fn register(self: *BoardRegistry, part: *const CustomPart) Error!void {
        try validateName(self, part.name);
        for (part.aliases) |alias| {
            if (std.mem.eql(u8, alias, part.name)) return Error.DuplicateName;
            try validateName(self, alias);
        }
        try checkAliasUniqueness(part.aliases);
        const base = part.resolveBaseMachine() orelse return Error.UnknownBaseMcu;
        if (self.len >= self.entries.len) return Error.RegistryFull;
        self.entries[self.len] = .{ .part = part, .base_machine = base };
        self.len += 1;
    }

    pub fn find(self: *const BoardRegistry, name: []const u8) ?*const CustomPart {
        const entry = self.findEntry(name) orelse return null;
        return entry.part;
    }

    pub fn findEntry(self: *const BoardRegistry, name: []const u8) ?CustomEntry {
        for (self.entries[0..self.len]) |entry| {
            if (entry.part.matchesName(name)) return entry;
        }
        return null;
    }

    pub fn resolve(self: *const BoardRegistry, name: []const u8) ?Resolved {
        if (self.findEntry(name)) |entry| return .{ .custom = entry };
        if (catalog.find(name)) |machine| return .{ .builtin = machine };
        return null;
    }

    pub fn contains(self: *const BoardRegistry, name: []const u8) bool {
        return self.findEntry(name) != null;
    }

    pub fn count(self: *const BoardRegistry) usize {
        return self.len;
    }

    pub fn items(self: *const BoardRegistry) []const CustomEntry {
        return self.entries[0..self.len];
    }
};

fn validateName(reg: *const BoardRegistry, name: []const u8) Error!void {
    if (!isValidName(name)) return Error.InvalidName;
    if (catalog.find(name) != null) return Error.ReservedName;
    if (reg.findEntry(name) != null) return Error.DuplicateName;
}

fn checkAliasUniqueness(aliases: []const []const u8) Error!void {
    for (aliases, 0..) |alias, i| {
        for (aliases[i + 1 ..]) |other| {
            if (std.mem.eql(u8, alias, other)) return Error.DuplicateName;
        }
    }
}

fn isValidName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |c| {
        const ok = std.ascii.isAlphanumeric(c) or c == '-' or c == '_';
        if (!ok) return false;
    }
    return true;
}

fn testMount(_: ?*anyopaque, _: std.mem.Allocator, _: *custom_part.MountHost) anyerror!*anyopaque {
    return @ptrFromInt(0x1000);
}

const test_vtable: custom_part.VTable = .{ .mountFn = testMount };

test "BoardRegistry registers custom parts, resolves aliases, and falls back to built-ins" {
    const part_a: CustomPart = .{
        .name = "sample-board",
        .aliases = &.{"sample-v1"},
        .label = "Sample Board",
        .base_mcu = "ra8p1",
        .vtable = &test_vtable,
    };
    var reg = try BoardRegistry.fromSlice(&.{&part_a});
    try std.testing.expectEqual(@as(usize, 1), reg.count());
    try std.testing.expect(reg.contains("sample-board"));
    try std.testing.expect(reg.contains("sample-v1"));
    try std.testing.expectEqual(&part_a, reg.find("sample-v1").?);

    const resolved_custom = reg.resolve("sample-board").?;
    try std.testing.expect(resolved_custom == .custom);
    try std.testing.expectEqual(&catalog.ra8p1, resolved_custom.baseMachine());

    const resolved_builtin = reg.resolve("ra8d2").?;
    try std.testing.expect(resolved_builtin == .builtin);
    try std.testing.expectEqual(&catalog.ra8d2, resolved_builtin.baseMachine());
    try std.testing.expectEqual(@as(?Resolved, null), reg.resolve("does-not-exist"));
}

test "BoardRegistry rejects invalid, reserved, duplicate, and unknown-MCU parts" {
    var reg = BoardRegistry.init();
    const empty_name: CustomPart = .{ .name = "", .label = "Bad", .vtable = &test_vtable };
    try std.testing.expectError(Error.InvalidName, reg.register(&empty_name));

    const reserved: CustomPart = .{ .name = "ra8p1", .label = "Clash", .vtable = &test_vtable };
    try std.testing.expectError(Error.ReservedName, reg.register(&reserved));

    const unknown_mcu: CustomPart = .{
        .name = "bad-mcu",
        .label = "Bad MCU",
        .base_mcu = "unknown-chip",
        .vtable = &test_vtable,
    };
    try std.testing.expectError(Error.UnknownBaseMcu, reg.register(&unknown_mcu));

    const good: CustomPart = .{
        .name = "ext-board",
        .aliases = &.{"ext-1"},
        .label = "Ext",
        .vtable = &test_vtable,
    };
    try reg.register(&good);
    try std.testing.expectError(Error.DuplicateName, reg.register(&good));

    const dup_alias: CustomPart = .{
        .name = "ext-board-2",
        .aliases = &.{"ext-1"},
        .label = "Ext 2",
        .vtable = &test_vtable,
    };
    try std.testing.expectError(Error.DuplicateName, reg.register(&dup_alias));
}
