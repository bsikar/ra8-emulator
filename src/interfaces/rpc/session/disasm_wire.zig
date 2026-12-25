//! Bounded annotated disassembly wire requests and compact packed row streams.
const std = @import("std");

const proto = @import("rpc.zig");
const workspace_wire = @import("../workspace_wire.zig");

pub const capability: u32 = 1 << 22;
pub const Request = struct { core: proto.Core, address: u32, count: u16 };
pub const Reply = struct {
    core: proto.Core,
    count: u16,
    next: u32,
    text: []const u8,
    pub const max_len = .{ .text = 32_768 };
};

pub const disasm_max_rows: usize = 64;
pub const disasm_text_cap: usize = 96;
pub const disasm_sym_cap: usize = 48;
pub const disasm_pseudo_cap: usize = 128;
/// Widest row: 4 (addr) + 1 (size) + 1 (decoded) + 4 (raw) + 1 + text + 1 + sym + 1 + pseudo.
pub const disasm_row_bytes: usize =
    4 + 1 + 1 + 4 + 1 + disasm_text_cap + 1 + disasm_sym_cap + 1 + disasm_pseudo_cap;
pub const disasm_bytes: usize = disasm_max_rows * disasm_row_bytes;

pub const DisasmAsk = struct {
    core: proto.Core,
    address: u32 = 0,
    count: u8 = 24,
    /// When 1, start from the core's current PC (ignoring `address`).
    use_pc: u8 = 0,
};

pub const DisasmReply = struct {
    core: proto.Core,
    pc: u32,
    count: u8,
    rows: []const u8,
    pub const max_len = .{ .rows = disasm_bytes };
};

pub const DisasmRow = struct {
    address: u32,
    size: u8,
    decoded: u8,
    raw: [4]u8 = .{ 0, 0, 0, 0 },
    text: []const u8 = "",
    symbol: []const u8 = "",
    pseudo: []const u8 = "",
};

pub const Error = error{ Oversize, Truncated };

pub fn put(out: []u8, at: *usize, row: DisasmRow) Error!void {
    const tlen = @min(row.text.len, disasm_text_cap);
    const slen = @min(row.symbol.len, disasm_sym_cap);
    const plen = @min(row.pseudo.len, disasm_pseudo_cap);
    const needed = 4 + 1 + 1 + 4 + 1 + tlen + 1 + slen + 1 + plen;
    if (at.* > out.len or needed > out.len - at.*) return Error.Oversize;
    std.mem.writeInt(u32, out[at.*..][0..4], row.address, .little);
    out[at.* + 4] = row.size;
    out[at.* + 5] = row.decoded;
    @memcpy(out[at.* + 6 ..][0..4], &row.raw);
    out[at.* + 10] = @intCast(tlen);
    @memcpy(out[at.* + 11 ..][0..tlen], row.text[0..tlen]);
    const sym_at = at.* + 11 + tlen;
    out[sym_at] = @intCast(slen);
    @memcpy(out[sym_at + 1 ..][0..slen], row.symbol[0..slen]);
    const pseudo_at = sym_at + 1 + slen;
    out[pseudo_at] = @intCast(plen);
    @memcpy(out[pseudo_at + 1 ..][0..plen], row.pseudo[0..plen]);
    at.* = pseudo_at + 1 + plen;
}

pub const Reader = struct {
    rest: []const u8,

    pub fn next(self: *Reader) Error!?DisasmRow {
        if (self.rest.len == 0) return null;
        if (self.rest.len < 13) return Error.Truncated;
        const address = std.mem.readInt(u32, self.rest[0..4], .little);
        const size = self.rest[4];
        const decoded = self.rest[5];
        var raw: [4]u8 = undefined;
        @memcpy(&raw, self.rest[6..10]);
        const tlen: usize = self.rest[10];
        if (11 + tlen + 1 > self.rest.len) return Error.Truncated;
        const text = self.rest[11 .. 11 + tlen];
        const slen: usize = self.rest[11 + tlen];
        const sym_end = 12 + tlen + slen;
        if (sym_end + 1 > self.rest.len) return Error.Truncated;
        const symbol = self.rest[12 + tlen .. sym_end];
        const plen: usize = self.rest[sym_end];
        const total = sym_end + 1 + plen;
        if (total > self.rest.len) return Error.Truncated;
        const pseudo = self.rest[sym_end + 1 .. total];
        self.rest = self.rest[total..];
        return .{
            .address = address,
            .size = size,
            .decoded = decoded,
            .raw = raw,
            .text = text,
            .symbol = symbol,
            .pseudo = pseudo,
        };
    }
};

const disasm_wire = @This();

test "disassembly request bytes and method identifier are stable" {
    var buffer: [64]u8 = undefined;
    const encoded = try proto.encode(proto.Disassemble, .{ .core = .cpu0, .address = 0x100, .count = 4 }, &buffer);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 1, 0, 0, 4, 0 }, encoded);
    try std.testing.expectEqual(@as(u16, 0x01A0), @backingInt(proto.Method.disassemble));
    try std.testing.expect(@backingInt(proto.Method.disassemble) != @backingInt(workspace_wire.Method.list));
    try std.testing.expectError(error.Truncated, proto.decode(proto.Disassemble, encoded[0..6]));
}

test "DisasmRow packing and Reader round-trip" {
    var buf: [512]u8 = undefined;
    var at: usize = 0;

    const r1: proto.DisasmRow = .{
        .address = 0x0200_0008,
        .size = 2,
        .decoded = 1,
        .raw = .{ 0x10, 0xb5, 0x00, 0x00 },
        .text = "push {r4, lr}",
        .symbol = "Reset_Handler",
        .pseudo = "save({r4, lr})",
    };
    const r2: proto.DisasmRow = .{
        .address = 0x0200_000a,
        .size = 4,
        .decoded = 1,
        .raw = .{ 0x00, 0xf0, 0x20, 0xf8 },
        .text = "bl #0x200004e",
        .symbol = "",
        .pseudo = "r0 = main()",
    };

    try disasm_wire.put(&buf, &at, r1);
    try disasm_wire.put(&buf, &at, r2);

    var reader: disasm_wire.Reader = .{ .rest = buf[0..at] };
    const d1 = (try reader.next()).?;
    try std.testing.expectEqual(r1.address, d1.address);
    try std.testing.expectEqual(r1.size, d1.size);
    try std.testing.expectEqual(r1.decoded, d1.decoded);
    try std.testing.expectEqualSlices(u8, &r1.raw, &d1.raw);
    try std.testing.expectEqualStrings(r1.text, d1.text);
    try std.testing.expectEqualStrings(r1.symbol, d1.symbol);
    try std.testing.expectEqualStrings(r1.pseudo, d1.pseudo);

    const d2 = (try reader.next()).?;
    try std.testing.expectEqual(r2.address, d2.address);
    try std.testing.expectEqual(r2.size, d2.size);
    try std.testing.expectEqualStrings(r2.text, d2.text);
    try std.testing.expectEqualStrings("", d2.symbol);
    try std.testing.expectEqualStrings(r2.pseudo, d2.pseudo);
    try std.testing.expectEqual(@as(?proto.DisasmRow, null), try reader.next());

    var trunc_reader: disasm_wire.Reader = .{ .rest = buf[0 .. at - 2] };
    _ = (try trunc_reader.next()).?;
    try std.testing.expectError(error.Truncated, trunc_reader.next());
}

test "Disasmwire rejects truncated buffers" {
    var reader: disasm_wire.Reader = .{ .rest = &.{ 1, 2, 3 } };
    try std.testing.expectError(error.Truncated, reader.next());
}

test "put rejects overflowing cursor without integer wraparound" {
    var out: [64]u8 = undefined;
    var at: usize = std.math.maxInt(usize) - 2;
    try std.testing.expectError(
        Error.Oversize,
        put(&out, &at, .{ .address = 0x1000, .size = 2, .decoded = 1 }),
    );
}
