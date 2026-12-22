//! End-of-run RSIP-E50D unmodelled-aperture report.
//!
//! Silent zero-readback (RAZ/WI) must never be mistaken for valid hardware
//! crypto or TRNG entropy output. When firmware touches 0x403B_0000..0x403B_0FFF
//! (or its Non-secure alias 0x503B_0000..0x503B_0FFF), this section prints the
//! recorded counts, offset breakdown, and any strict-mode faults.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const periph_rsip = @import("ra8_chip").periph.rsip;

const Writer = *std.Io.Writer;

/// Emit RSIP-E50D access telemetry when firmware touched the aperture.
pub fn section(board: *const Board, out: Writer) !void {
    const unit = &board.rsip;
    if (unit.quiet()) return;
    try out.print(
        "RSIP: UNMODELLED CRYPTO/TRNG APERTURE ACCESSED ({d} read, {d} written, " ++
            "{d} NS read, {d} NS written, {d} distinct offset(s))\n",
        .{ unit.reads, unit.writes, unit.ns_reads, unit.ns_writes, unit.distinctOffsets() },
    );
    try out.print(
        "RSIP: RAZ/WI zero readback is NOT valid for crypto, key, or TRNG entropy validation\n",
        .{},
    );
    if (unit.faulted_reads != 0 or unit.faulted_writes != 0) {
        try out.print(
            "RSIP: strict mode faulted {d} read(s) and {d} write(s)\n",
            .{ unit.faulted_reads, unit.faulted_writes },
        );
    }
    for (unit.trackedOffsets()) |entry| {
        const addr = periph_rsip.win_base + entry.offset;
        try out.print(
            "RSIP: 0x{X:0>8} (+0x{X:0>3}) read={d} write={d} ns_read={d} ns_write={d} " ++
                "width={d} last_write=0x{X:0>8}\n",
            .{
                addr,
                entry.offset,
                entry.reads,
                entry.writes,
                entry.ns_reads,
                entry.ns_writes,
                entry.last_width,
                entry.last_write_value,
            },
        );
    }
    if (unit.overflow_offsets != 0) {
        try out.print("RSIP: {d} more offset(s) not listed\n", .{unit.overflow_offsets});
    }
}

test "a quiet board emits no RSIP report lines" {
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    try section(&board, &text.writer);
    try std.testing.expectEqual(@as(usize, 0), text.written().len);
}

test "RSIP report surfaces warning, NS counts, strict faults, and overflow" {
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    board.rsip.strict = true;
    _ = board.rsip.read(periph_rsip.win_base + 0x10, 4);
    board.rsip.write(periph_rsip.win_base + 0x1000_0010, 2, 0xABCD);
    for (0..periph_rsip.max_tracked_offsets + 1) |i| {
        _ = board.rsip.read(periph_rsip.win_base + 0x100 + @as(u32, @intCast(i * 4)), 4);
    }
    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer text.deinit();
    try section(&board, &text.writer);
    const out = text.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "UNMODELLED CRYPTO/TRNG APERTURE ACCESSED") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "NOT valid for crypto, key, or TRNG entropy validation") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "strict mode faulted 18 read(s) and 1 write(s)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "0x403B0010 (+0x010)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "last_write=0x0000ABCD") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "2 more offset(s) not listed") != null);
}
