//! The board's timer units in a snapshot (RA8EMU-662): RTC, AGT, GPT and
//! its PWM delay generator, GPTP, WDT and IWDT, as one `timers` section.
//!
//! SysTick needs nothing here: its CSR, RVR and CVR live in the PPB words
//! of guest memory, which the memory section already carries. Board wiring
//! (which board owns these units) is RA8EMU-660's.
const std = @import("std");

const units = @import("ra8_snapshot").units;

const chip_root = @import("../root.zig");
const ra8_snapshot = @import("ra8_snapshot");

pub const Error = units.Error;

/// The units in format order. `board` is anything with these fields: the
/// Board, or a test's stand-in. Appending is a format change.
fn of(
    board: anytype,
) @TypeOf(.{
    &board.clock,
    &board.interval,
    &board.pwm,
    &board.pwm_delay,
    &board.ptp,
    &board.watchdog,
    &board.heartbeat,
}) {
    return .{
        &board.clock,
        &board.interval,
        &board.pwm,
        &board.pwm_delay,
        &board.ptp,
        &board.watchdog,
        &board.heartbeat,
    };
}

pub fn save(board: anytype, writer: anytype) !void {
    try units.save(writer, .timers, of(board));
}

pub fn load(board: anytype, bytes: []const u8) Error!void {
    try units.load(bytes, .timers, of(board));
}

const periph = chip_root.periph;

const file = ra8_snapshot.file;

const test_timers = @This();

/// The Board's timer fields, under the Board's names.
const Stand = struct {
    clock: periph.rtc.Rtc = .{},
    interval: periph.agt.Agt = .{},
    pwm: periph.gpt.Gpt = .{},
    pwm_delay: periph.gpt.pdg.Pdg = .{},
    ptp: periph.gptp.Gptp = .{},
    watchdog: periph.wdt.Wdt = .{},
    heartbeat: periph.iwdt.Iwdt = .{},
};

fn busy() Stand {
    var board: Stand = .{};
    board.clock.seconds = 3_600;
    board.clock.reg[4] = 0x59;
    board.clock.due_alarm = true;
    board.interval.channels[3].counter = 0x1234;
    board.interval.channels[3].underflows = 8;
    board.interval.pending = 0b1000;
    board.pwm.channels[2].cnt = 0xABCD;
    board.pwm.pending = true;
    board.pwm_delay.gtdlycr = 0x11;
    board.pwm_delay.codes[1][0][1] = 0x2F;
    board.ptp.starts = 4;
    board.ptp.ns_remainder = 17;
    board.watchdog.armed = true;
    board.watchdog.counter = 0x3FFF;
    board.heartbeat.option_word = 0xFFFF_FFFE;
    board.heartbeat.counter = 0x123;
    return board;
}

test "every timer unit round-trips" {
    const board = busy();
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try file.writeHeader(&list.writer);
    try test_timers.save(&board, &list.writer);
    var fresh: Stand = .{};
    try test_timers.load(&fresh, list.written());
    try std.testing.expectEqualDeep(board, fresh);
}

test "a file without a timers section is Missing and nothing changes" {
    var list = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer list.deinit();
    try file.writeHeader(&list.writer);
    var fresh: Stand = .{};
    fresh.watchdog.counter = 9;
    try std.testing.expectError(error.Missing, test_timers.load(&fresh, list.written()));
    try std.testing.expectEqual(@as(u32, 9), fresh.watchdog.counter);
}
