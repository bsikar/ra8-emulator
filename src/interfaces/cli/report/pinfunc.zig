//! The pin-routing part of the end-of-run report: how many pins the firmware
//! actually programmed, and every write the protect gate turned away.
//!
//! A refused pin write is the quiet one. It does not fault and the driver
//! never learns of it, so the run has to say it out loud or the bring-up bug
//! looks like a dead peripheral rather than a missing unlock.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const ra8_board = @import("ra8_board");
const ra8_chip = @import("ra8_chip");
const Writer = @import("../report.zig").Writer;

pub fn sections(board: *Board, out: Writer) !void {
    const unit = &board.pinfunc;
    if (unit.quiet() and board.pins.direction_refused == 0) return;
    try out.print("PFS: {d} pin function write(s) landed\n", .{unit.programmed});
    if (unit.direction_refused != 0) {
        try out.print("PFS: REFUSED direction in {d} write(s), unsupported by the pad\n", .{unit.direction_refused});
    }
    if (board.pins.direction_refused != 0) {
        try out.print(
            "GPIO: REFUSED direction in {d} write(s), unsupported by the pad\n",
            .{board.pins.direction_refused},
        );
    }
    if (unit.guard.refused != 0) {
        try out.print(
            "PFS: REFUSED {d} pin function write(s), PWPRS.PFSWE was never set\n",
            .{unit.guard.refused},
        );
    }
    if (unit.ordering.glitched != 0) {
        try out.print(
            "PFS: {d} pin(s) handed straight from one peripheral function to another, clear " ++
                "PMR before programming a new PSEL\n",
            .{unit.ordering.glitched},
        );
    }
    if (unit.guard.ignored_keys != 0) {
        try out.print(
            "PFS: IGNORED {d} store(s) asking for PFSWE while B0WI still stood\n",
            .{unit.guard.ignored_keys},
        );
    }
}

const pfs = ra8_chip.periph.pfs;
const gpio = ra8_chip.periph.gpio;

fn render(board: *ra8_board.board.Board) !std.Io.Writer.Allocating {
    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer text.deinit();
    try sections(board, &text.writer);
    return text;
}

test "an untouched pin block adds no report" {
    var board = ra8_board.board.Board.init(std.testing.allocator);
    defer board.deinit();
    var text = try render(&board);
    defer text.deinit();
    try std.testing.expectEqual(@as(usize, 0), text.written().len);
}

test "PFS direction refusal is distinct from missing write protection unlock" {
    var board = ra8_board.board.Board.init(std.testing.allocator);
    defer board.deinit();
    const at = pfs.Pfs.pinAddress(2, 0);
    board.pinfunc.guard.write(pfs.protect.off.pwprs, 0);
    board.pinfunc.guard.write(pfs.protect.off.pwprs, pfs.protect.field.pfswe);
    board.pinfunc.write(at, 4, 4);
    var text = try render(&board);
    defer text.deinit();
    try std.testing.expect(
        std.mem.indexOf(u8, text.written(), "PFS: REFUSED direction in 1 write(s), unsupported by the pad\n") != null,
    );
    try std.testing.expect(std.mem.indexOf(u8, text.written(), "PWPRS.PFSWE was never set") == null);
}

test "GPIO-only direction refusal is reported even when PFS is quiet" {
    var board = ra8_board.board.Board.init(std.testing.allocator);
    defer board.deinit();
    board.pins.applyWrite(gpio.regAddress(2, gpio.pcntr1), 4, 1);
    var text = try render(&board);
    defer text.deinit();
    try std.testing.expectEqualStrings(
        "PFS: 0 pin function write(s) landed\nGPIO: REFUSED direction in 1 write(s), unsupported by the pad\n",
        text.written(),
    );
}
