//! DAP stepping granularity parsing and DWARF statement-level stepping helpers.
const std = @import("std");

const p = @import("protocol.zig");
const session = @import("ra8_session");

pub const Granularity = enum {
    statement,
    instruction,

    /// Parse optional DAP `granularity`. Omission defaults to `.statement`.
    pub fn parse(args: p.Value) !Granularity {
        const value = p.get(args, "granularity");
        if (value == .null) return .statement;
        const text = try p.text(value);
        if (std.mem.eql(u8, text, "instruction")) return .instruction;
        if (std.mem.eql(u8, text, "statement") or std.mem.eql(u8, text, "line")) return .statement;
        return error.UnsupportedGranularity;
    }
};

/// Origin DWARF source line recorded when a statement step begins.
pub const Origin = struct {
    line: u32,
    start_addr: u32,
    end_addr: u32,
    file_hash: u64,

    pub fn at(image: ?session.symbols.Image, pc: u32) ?Origin {
        const loaded = image orelse return null;
        const place = (session.dwarf.line.lookup(session.source.of(loaded), pc) catch return null) orelse return null;
        return .{
            .line = place.line,
            .start_addr = place.address,
            .end_addr = place.end,
            .file_hash = hashFile(place.file),
        };
    }

    pub fn sameStatement(self: Origin, image: ?session.symbols.Image, pc: u32) bool {
        const loaded = image orelse return false;
        const place = (session.dwarf.line.lookup(session.source.of(loaded), pc) catch null) orelse {
            return pc >= self.start_addr and pc < self.end_addr;
        };
        return place.line == self.line and hashFile(place.file) == self.file_hash;
    }
};

pub const StatementJob = struct {
    cmd: session.api.Run,
    origin: Origin,
    steps: u32 = 0,
    max_steps: u32 = 4096,

    /// Max statement sub-steps per `pump()` turn so `pause` remains responsive.
    pub const per_pump: u32 = 64;
};

fn hashFile(file: session.dwarf.line.File) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(file.directory);
    h.update("\x00");
    h.update(file.name);
    return h.final();
}

test "Granularity defaults to statement and rejects unknown values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const omitted = try std.json.parseFromSlice(p.Value, a, "{}", .{});
    const stmt = try std.json.parseFromSlice(p.Value, a, "{\"granularity\":\"statement\"}", .{});
    const line = try std.json.parseFromSlice(p.Value, a, "{\"granularity\":\"line\"}", .{});
    const insn = try std.json.parseFromSlice(p.Value, a, "{\"granularity\":\"instruction\"}", .{});
    const bad = try std.json.parseFromSlice(p.Value, a, "{\"granularity\":\"word\"}", .{});
    try std.testing.expectEqual(Granularity.statement, try Granularity.parse(omitted.value));
    try std.testing.expectEqual(Granularity.statement, try Granularity.parse(stmt.value));
    try std.testing.expectEqual(Granularity.statement, try Granularity.parse(line.value));
    try std.testing.expectEqual(Granularity.instruction, try Granularity.parse(insn.value));
    try std.testing.expectError(error.UnsupportedGranularity, Granularity.parse(bad.value));
}
