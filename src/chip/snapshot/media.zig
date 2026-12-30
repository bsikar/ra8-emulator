//! The board's self-contained media and comms units in a snapshot
//! (RA8EMU-678): the PDM microphone, CAN FD, ULPT, the voltage monitors,
//! and the MIPI PHY, CSI-2 receiver and DSI host, as one `media` section.
//!
//! None of these units point at anything, so every field is saved. The
//! units holding wiring (CEU, SSIE, IPC, NPU, modem, RTT, SPI, USB, PDCTR
//! and the Ethernet switch) are a separate section.
const std = @import("std");

const fields = @import("ra8_snapshot").fields;
const file = @import("ra8_snapshot").file;

pub const Error = file.Error || fields.Error || error{Missing};

/// Format order. Appending is a format change.
const parts = [_][]const u8{
    "microphone", "can",      "lowpower", "monitors",
    "link",       "receiver", "host",
};

fn skip(comptime name: []const u8) []const []const u8 {
    if (std.mem.eql(u8, name, "can")) return &.{"bus"};
    if (std.mem.eql(u8, name, "receiver")) return &.{"frame_source"};
    if (std.mem.eql(u8, name, "host")) return &.{"dcs_hook"};
    return &.{};
}

pub fn save(board: anytype, writer: anytype) !void {
    var counter: std.Io.Writer.Discarding = .init(&.{});
    try body(&counter.writer, board);
    try file.writeSectionHeader(writer, .media, counter.fullCount());
    try body(writer, board);
}

fn body(writer: anytype, board: anytype) !void {
    inline for (parts) |name| {
        try fields.writeExcept(writer, @field(board, name), skip(name));
    }
}

/// All or nothing: every part is read over a copy of itself, and the board
/// changes only once the whole section read cleanly.
pub fn load(board: anytype, bytes: []const u8) Error!void {
    const section = try file.Reader.find(bytes, .media) orelse return Error.Missing;
    var cursor: fields.Cursor = .{ .bytes = section.payload };
    var copies: Copies(@TypeOf(board)) = undefined;
    inline for (parts, 0..) |name, i| {
        copies[i] = @field(board, name);
        try fields.readOver(&cursor, &copies[i], skip(name));
    }
    if (!cursor.done()) return Error.BadValue;
    inline for (parts, 0..) |name, i| {
        @field(board, name) = copies[i];
    }
}

/// The types of `parts` in `Board`, as a tuple.
fn Copies(comptime Board: type) type {
    const Child = @typeInfo(Board).pointer.child;
    var types: [parts.len]type = undefined;
    for (parts, 0..) |name, i| {
        types[i] = @FieldType(Child, name);
    }
    return @Tuple(&types);
}
