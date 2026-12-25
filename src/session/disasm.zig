//! One instruction, in text, for the fault path and the debugger.
//!
//! When a run ends on a fault the PC alone is not much of an answer. Give this
//! the bytes at the PC and it gives back "str r1, [r0]", decoded by the Zig
//! core's own table and printed by its group printers (RA8EMU-17), in the
//! spelling the parity digest tests pin. No C is involved (RA8EMU-249).
const annotate = @import("annotate.zig");
const annotation_literal = @import("annotation_literal.zig");

const core_view = @import("core_view.zig");
const Instr = @import("ra8_chip").core.cpu.instr.Instr;
const labels = @import("labels.zig");
const printers = @import("ra8_chip").core.cpu.text.disasm;
const std = @import("std");
const symbols = @import("symbols.zig");
const text = @import("ra8_chip").core.cpu.text.text;

pub const Error = error{NothingDecoded};

pub const Text = text.Text;

/// Decode the single instruction at `address` from `bytes`: two bytes for a
/// 16-bit encoding, four for a 32-bit one, little-endian halfwords.
pub fn one(address: u32, bytes: []const u8) Error!Text {
    const instr = fromBytes(address, bytes) orelse return Error.NothingDecoded;
    return printers.one(instr) orelse Error.NothingDecoded;
}

fn fromBytes(address: u32, bytes: []const u8) ?Instr {
    if (bytes.len < 2) return null;
    const hw1 = halfword(bytes[0..2]);
    if (!Instr.isWide(hw1)) return .{ .address = address, .hw1 = hw1, .size = 2 };
    if (bytes.len < 4) return null;
    return .{ .address = address, .hw1 = hw1, .hw2 = halfword(bytes[2..4]), .size = 4 };
}

fn halfword(pair: *const [2]u8) u16 {
    return @as(u16, pair[0]) | (@as(u16, pair[1]) << 8);
}

pub const max_rows = 64;
pub const Row = struct {
    address: u32,
    size: u32 = 2,
    bytes: [4]u8 = @splat(0),
    text: Text = .{},
    function: []const u8 = "",
    offset: u32 = 0,
};

/// The embedding/pane API: bounded rows, read from this core's current memory.
/// Instruction bytes remain available even when a decoder does not know them.
pub fn capture(core: core_view.View, image: ?symbols.Image, start: u32, into: []Row) !u32 {
    return captureWithLabels(core, image, start, into, null);
}

pub fn captureWithLabels(
    core: core_view.View,
    image: ?symbols.Image,
    start: u32,
    into: []Row,
    names: ?labels.View,
) !u32 {
    if (into.len > max_rows or start & 1 != 0) return error.BadDisassemblyRange;
    var address = start;
    for (into) |*row| {
        row.* = readWithLabels(core, image, address, names);
        address = std.math.add(u32, address, row.size) catch return error.BadDisassemblyRange;
    }
    return address;
}

/// Append symbol, DWARF local, and literal annotations to an already-decoded disassembly `into` buffer.
pub fn annotateLine(core: ?core_view.View, image: ?symbols.Image, address: u32, bytes: []const u8, into: *Text) void {
    annotateWithLabels(core, image, address, bytes, into, null);
}

pub fn annotateWithLabels(
    core: ?core_view.View,
    image: ?symbols.Image,
    address: u32,
    bytes: []const u8,
    into: *Text,
    names: ?labels.View,
) void {
    annotate.atWithLabels(image, address, into, names);
    const live_core = core orelse return;
    const instr = fromBytes(address, bytes) orelse return;
    annotation_literal.append(live_core, instr, into);
}

pub fn read(core: core_view.View, image: ?symbols.Image, address: u32) Row {
    return readWithLabels(core, image, address, null);
}

fn readWithLabels(core: core_view.View, image: ?symbols.Image, address: u32, names: ?labels.View) Row {
    var row: Row = .{ .address = address };
    function(image, &row);
    if (names) |view| {
        if (view.nameAt(address)) |name| {
            row.function = name;
            row.offset = 0;
        }
    }
    core.read(address, row.bytes[0..2]) catch {
        row.text.put("<unreadable>", .{});
        return row;
    };
    const first = halfword(row.bytes[0..2]);
    if (Instr.isWide(first)) {
        row.size = 4;
        core.read(address +% 2, row.bytes[2..4]) catch {
            row.text.put("<unreadable>", .{});
            return row;
        };
    }
    row.text = one(address, row.bytes[0..row.size]) catch {
        row.text.put("<undecoded 0x{X:0>4}>", .{first});
        return row;
    };
    annotateWithLabels(core, image, address, row.bytes[0..row.size], &row.text, names);
    return row;
}

fn function(image: ?symbols.Image, row: *Row) void {
    const loaded = image orelse return;
    if (symbols.inside(loaded, row.address)) |site| {
        row.function = site.name;
        row.offset = site.offset;
    } else if (annotate.symbolAt(loaded, row.address)) |name| {
        row.function = name;
    }
}

/// One canonical backend/CLI line. Callers keep structured Row fields as well.
pub fn write(row: Row, writer: *std.Io.Writer) !void {
    try writer.print("0x{X:0>8}", .{row.address});
    if (row.function.len != 0) {
        try writer.print(" <{s}+0x{x}>", .{ row.function, row.offset });
    }
    try writer.print(": {s}\n", .{row.text.slice()});
}

test "disasm one decodes 16-bit Thumb and rejects truncated narrow or wide buffers" {
    const nop_txt = try one(0x0200_0000, &.{ 0x00, 0xBF });
    try std.testing.expectEqualStrings("nop", nop_txt.slice());
    try std.testing.expectError(Error.NothingDecoded, one(0x0200_0000, &.{0x00}));
    try std.testing.expectError(Error.NothingDecoded, one(0x0200_0000, &.{ 0x00, 0xF0 }));
}

test "disasm capture validates bounds and write formats with or without function" {
    var mem: DisasmRam = .{};
    var cpu: DisasmCpu = .{ .bus = mem.asBus() };
    const v: core_view.View = .{ .zig = .{ .cpu = &cpu } };
    var too_many: [max_rows + 1]Row = undefined;
    try std.testing.expectError(error.BadDisassemblyRange, capture(v, null, 0, &too_many));
    var rows: [2]Row = undefined;
    try std.testing.expectError(error.BadDisassemblyRange, capture(v, null, 1, &rows));
    try std.testing.expectError(error.BadDisassemblyRange, capture(v, null, 0xFFFF_FFFE, &rows));
    const end_addr = try capture(v, null, 0, rows[0..1]);
    try std.testing.expectEqual(@as(u32, 2), end_addr);
    try std.testing.expectEqualStrings("<unreadable>", rows[0].text.slice());
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var r: Row = .{ .address = 0x0200_0010, .function = "main", .offset = 4 };
    r.text.put("nop", .{});
    try write(r, &out.writer);
    try std.testing.expectEqualStrings("0x02000010 <main+0x4>: nop\n", out.written());
}

const DisasmBus = @import("ra8_chip").core.cpu.bus;
const DisasmCpu = @import("ra8_chip").core.cpu.cpu.Cpu;

const DisasmRam = struct {
    fn asBus(self: *DisasmRam) DisasmBus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = readFn, .write = writeFn } };
    }
    fn readFn(_: *anyopaque, _: u32, _: []u8) DisasmBus.Error!void {
        return DisasmBus.Error.Unmapped;
    }
    fn writeFn(_: *anyopaque, _: u32, _: []const u8) DisasmBus.Error!void {
        return DisasmBus.Error.Unmapped;
    }
};
