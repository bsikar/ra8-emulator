//! A history position on the wire, and the places a position may hold.
//!
//! The position type is the chip scheduler's own; nothing new is invented.
//! This file encodes one little-endian, and refuses the places a round
//! could not have had: an offset past the slots the round actually ran, a
//! CPU1 phase in a cut round, a board gap the atomic board tick never
//! pauses on, and a comparison across two branches, which is OtherLine
//! rather than some arbitrary order between branch numbers.
const std = @import("std");

const scheduler = @import("ra8_chip").core.scheduler;
const test_ra8_chip = @import("ra8_chip");

pub const Position = scheduler.Position;
pub const Phase = scheduler.position.Phase;
pub const Gap = scheduler.position.Gap;

pub const Error = error{ Impossible, OtherLine, Truncated, BadValue };

/// The bytes one encoded position occupies.
pub const encoded_len: usize = 18;

/// What the round a position names actually ran, straight from the state
/// scheduler's round record. The codec validates against these facts and
/// nothing else; it holds no opinion of its own about rounds.
const RoundFacts = struct {
    /// Slots CPU0 ran in the round.
    cpu0: u32 = 0,
    /// Slots CPU1 ran in the round. Zero in a cut round and whenever CPU1
    /// was held.
    cpu1: u32 = 0,
    /// The round was a cut round: CPU1's phase is absent from it entirely.
    cut: bool = false,
};

/// Encodes one position into its fixed 18-byte little-endian wire form.
pub fn encodeBytes(position: Position) [encoded_len]u8 {
    var out: [encoded_len]u8 = undefined;
    std.mem.writeInt(u32, out[0..4], position.branch, .little);
    std.mem.writeInt(u64, out[4..12], position.r, .little);
    out[12] = @backingInt(position.phase);
    std.mem.writeInt(u32, out[13..17], position.o, .little);
    out[17] = @backingInt(position.gap);
    return out;
}

/// Appends one position to `writer`: branch, r, phase, o, gap.
pub fn encode(writer: anytype, position: Position) !void {
    try writer.writeAll(&encodeBytes(position));
}

/// Reads one position out of `payload` at `*at`, refusing a phase or gap
/// outside its type and a payload that ends inside one.
pub fn decode(payload: []const u8, at: *usize) Error!Position {
    const branch = readInt(u32, payload, at) orelse return Error.Truncated;
    const r = readInt(u64, payload, at) orelse return Error.Truncated;
    const phase_byte = readInt(u8, payload, at) orelse return Error.Truncated;
    const o = readInt(u32, payload, at) orelse return Error.Truncated;
    const gap_byte = readInt(u8, payload, at) orelse return Error.Truncated;
    if (phase_byte > 2 or gap_byte > 1) return Error.BadValue;
    return .{
        .branch = branch,
        .r = r,
        .phase = @fromBackingInt(@intCast(phase_byte)),
        .o = o,
        .gap = @fromBackingInt(@intCast(gap_byte)),
    };
}

/// One little-endian integer, or null when the payload ends inside it.
fn readInt(comptime T: type, payload: []const u8, at: *usize) ?T {
    const span = @sizeOf(T);
    if (payload.len - at.* < span) return null;
    const raw = payload[at.*..][0..span];
    at.* += span;
    return std.mem.readInt(T, raw, .little);
}

/// Whether `position` is a place the round described by `facts` could have
/// had. The board phase is atomic (o 0 or 1, always at its retire gap), a
/// cut round has no CPU1 phase at all, and a CPU phase's offsets stop at
/// the slots it ran, with the phase's own start the one place o may sit at
/// an empty phase.
pub fn validate(position: Position, facts: RoundFacts) Error!void {
    switch (position.phase) {
        .cpu1 => if (facts.cut) return Error.Impossible,
        else => {},
    }
    const slots: u32 = switch (position.phase) {
        .cpu0 => facts.cpu0,
        .cpu1 => facts.cpu1,
        .board => 0,
    };
    switch (position.phase) {
        .cpu0, .cpu1 => {
            const at_start = position.o == 0 and position.gap == .retired;
            if (position.o >= slots and !at_start) return Error.Impossible;
        },
        .board => {
            if (position.o > 1 or position.gap != .retired) return Error.Impossible;
        },
    }
}

/// Orders two positions on one line; across lines there is no order, only
/// the fact that they are different lines.
pub fn compare(a: Position, b: Position) Error!std.math.Order {
    return scheduler.Position.order(a, b) orelse Error.OtherLine;
}

const test_self = @This();

const history_position = test_self;
const test_scheduler = test_ra8_chip.core.scheduler;

fn roundTrip(position: test_scheduler.Position) !history_position.Position {
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();
    try history_position.encode(&buf.writer, position);
    var at: usize = 0;
    return history_position.decode(buf.written(), &at);
}

test "a position round trips through its little-endian bytes" {
    const original: test_scheduler.Position = .{
        .branch = 3,
        .r = 0x1_0000_0002,
        .phase = .cpu1,
        .o = 7,
        .gap = .polled,
    };
    try std.testing.expectEqual(original, try roundTrip(original));
}

test "the places a cut round could not have had are refused" {
    const facts: history_position.RoundFacts = .{ .cpu0 = 5, .cpu1 = 0, .cut = true };
    try history_position.validate(.{ .r = 1, .phase = .cpu0, .o = 4, .gap = .polled }, facts);
    try history_position.validate(.{ .r = 1, .phase = .cpu0, .o = 0, .gap = .retired }, facts);
    try std.testing.expectError(
        error.Impossible,
        history_position.validate(.{ .r = 1, .phase = .cpu1, .o = 0, .gap = .retired }, facts),
    );
}

test "offsets stop at the slots the round ran" {
    const facts: history_position.RoundFacts = .{ .cpu0 = 3, .cpu1 = 2 };
    try history_position.validate(.{ .r = 2, .phase = .cpu0, .o = 2, .gap = .retired }, facts);
    try history_position.validate(.{ .r = 2, .phase = .cpu1, .o = 1, .gap = .polled }, facts);
    try std.testing.expectError(
        error.Impossible,
        history_position.validate(.{ .r = 2, .phase = .cpu0, .o = 3, .gap = .retired }, facts),
    );
    try std.testing.expectError(
        error.Impossible,
        history_position.validate(.{ .r = 2, .phase = .cpu1, .o = 2, .gap = .polled }, facts),
    );
    // An empty CPU1 phase holds only its own start.
    const held: history_position.RoundFacts = .{ .cpu0 = 4, .cpu1 = 0 };
    try history_position.validate(.{ .r = 2, .phase = .cpu1, .o = 0, .gap = .retired }, held);
    try std.testing.expectError(
        error.Impossible,
        history_position.validate(.{ .r = 2, .phase = .cpu1, .o = 0, .gap = .polled }, held),
    );
}

test "the board phase is atomic, at its retire gap, and never past its tick" {
    const facts: history_position.RoundFacts = .{ .cpu0 = 1, .cpu1 = 1 };
    try history_position.validate(.{ .r = 0, .phase = .board, .o = 0, .gap = .retired }, facts);
    try history_position.validate(.{ .r = 0, .phase = .board, .o = 1, .gap = .retired }, facts);
    try std.testing.expectError(
        error.Impossible,
        history_position.validate(.{ .r = 0, .phase = .board, .o = 2, .gap = .retired }, facts),
    );
    try std.testing.expectError(
        error.Impossible,
        history_position.validate(.{ .r = 0, .phase = .board, .o = 1, .gap = .polled }, facts),
    );
}

test "positions on different lines do not order, on one line they do" {
    const a: test_scheduler.Position = .{ .branch = 1, .r = 4, .phase = .cpu0, .o = 0, .gap = .retired };
    const b: test_scheduler.Position = .{ .branch = 2, .r = 0, .phase = .board, .o = 0, .gap = .retired };
    try std.testing.expectError(error.OtherLine, history_position.compare(a, b));
    const later = a;
    try std.testing.expectEqual(std.math.Order.gt, try history_position.compare(.{ .r = 5, .branch = 1 }, later));
}

test "a phase or gap outside its type is refused, and a short payload is torn" {
    var bytes: [18]u8 = undefined;
    std.mem.writeInt(u32, bytes[0..4], 0, .little);
    std.mem.writeInt(u64, bytes[4..12], 1, .little);
    bytes[12] = 3; // phase 3 does not exist
    std.mem.writeInt(u32, bytes[13..17], 0, .little);
    bytes[17] = 0;
    var at: usize = 0;
    try std.testing.expectError(error.BadValue, history_position.decode(&bytes, &at));
    at = 0;
    try std.testing.expectError(error.Truncated, history_position.decode(bytes[0..5], &at));
}
