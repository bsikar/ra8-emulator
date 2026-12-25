//! GTCR.MD: the shape a GPT channel counts in.
//!
//! GTCR (+0x2C) carries MD at bits 16..19 (ra8_gpt.c `ra8_gpt_gtcr_bits_t`,
//! `k_ra8_gpt_gtcr_md_shift = 16`, citing HUM Ch 22.2.5 "GTCR : General PWM
//! Timer Control Register" p 904..906). `ra8_gpt_mode_t` in ra8_gpt.h names
//! five encodings and no others:
//!
//!   0  saw-wave PWM, up-count
//!   1  saw-wave one-shot
//!   4  triangle-wave PWM, symmetric
//!   5  triangle-wave PWM 1
//!   6  triangle-wave PWM 2
//!
//! The field was stored and never read, so every channel counted up and
//! wrapped whatever its driver selected. `ra8_gpt_init` writes the mode on
//! every channel it brings up (line 345, `internal_gtcr(cfg->mode, ...)`) and
//! `ra8_gpt_three_phase_init` hands the same one to all three motor channels,
//! so a triangle channel sawed: a driver sampling GTCNT to find which half of
//! the cycle it was in read a ramp that only ever rose, and a one-shot
//! channel kept counting forever instead of stopping at the period. dev's
//! board_periph_timer.c has the same hole.
//!
//! A TRIANGLE COUNTS UP AND BACK DOWN. The cycle is twice the period: the
//! count rises to GTPR, turns, falls to zero, and turns again. Reaching the
//! period is the overflow (GTST.TCFPO) and returning to zero is the underflow
//! (GTST.TCFPU), which is the bit dev names and nothing in this tree could
//! raise before. A chunk of counting wider than the cycle folds, so the
//! direction after it is where the fold landed, not where it started.
//!
//! A ONE-SHOT STOPS AT THE PERIOD. It counts up once, raises the overflow,
//! and clears GTCR.CST, so the count stands at GTPR and a driver polling for
//! the stop sees it. That is the model's reading of "one-shot": the part also
//! holds the output at its final level, and there is no output here.
//!
//! A MODE SELECTED IS NOT A MODE COUNTED IN. MD is stored in GTCR beside
//! CST, so a driver that writes the whole control word to start a channel
//! also rewrites the shape, and nothing said so. `ra8_gpt_start_free_run`
//! does exactly that: it writes `GTCR = 0x00000001`, which is CST with MD
//! zero, so a channel `ra8_gpt_init` had configured as a one-shot counts as
//! saw PWM from the first start onward and never stops at its period. The
//! one-shot demo reaches this: it arms MD = 1, then starts, and the run
//! reported an ordinary free-running saw with nothing to say the shape it
//! asked for had been taken away. `Log` below remembers the first shape MD
//! was ever moved to and how many times it moved, so the report can name
//! both the shape a channel asked for and the one it actually counted in.
//!
//! NOT MODELLED, AND NOT GUESSED: what separates the three triangle
//! encodings. ra8_gpt.h names 4, 5 and 6 as "symmetric", "PWM 1" and "PWM 2",
//! and neither tree says how their duty loading differs; they count the same
//! triangle here, which is the part of the difference GTCNT can show. The
//! encodings nobody names (2, 3 and 7..15) count in saw mode rather than
//! being given an invented shape, and `name()` says the mode is unknown so
//! the run does not claim to have recognised it.
const std = @import("std");

const chip_root = @import("../../root.zig");

/// Where MD sits in GTCR (ra8_gpt.c, HUM Ch 22.2.5 p 904..906).
pub const field = struct {
    pub const md: u32 = 0x000F_0000;
    pub const shift: u5 = 16;
};

/// The MD encodings ra8_gpt.h names.
pub const Mode = enum(u32) {
    saw_pwm = 0,
    saw_one_shot = 1,
    triangle_pwm = 4,
    triangle_pwm2 = 5,
    triangle_pwm3 = 6,
    _,

    /// Does the count come back down after the period?
    pub fn symmetric(self: Mode) bool {
        return switch (self) {
            .triangle_pwm, .triangle_pwm2, .triangle_pwm3 => true,
            else => false,
        };
    }

    /// Does the channel stop itself at the end of one period?
    pub fn once(self: Mode) bool {
        return self == .saw_one_shot;
    }

    pub fn name(self: Mode) []const u8 {
        return switch (self) {
            .saw_pwm => "saw PWM",
            .saw_one_shot => "saw one-shot",
            .triangle_pwm => "triangle PWM",
            .triangle_pwm2 => "triangle PWM 1",
            .triangle_pwm3 => "triangle PWM 2",
            _ => "unknown counter mode",
        };
    }
};

/// The mode GTCR selects.
pub fn modeOf(cr: u32) Mode {
    return @fromBackingInt(@intCast((cr & field.md) >> field.shift));
}

/// What GTCR.MD has been set to over a channel's life. GTCR is written a
/// byte at a time, and MD sits in byte 2, so only a store that actually
/// moves the field counts: the other three bytes of a word store leave it
/// where it was and are not a mode change.
pub const Log = struct {
    /// The first shape MD was ever moved to, or null if it never moved.
    first: ?Mode = null,
    /// Stores that moved MD to a different encoding.
    changes: u32 = 0,

    /// Take a GTCR store. `after` is the word the access leaves behind and
    /// is returned unchanged, so a caller can write `cr = log.note(cr, x)`.
    pub fn note(self: *Log, before: u32, after: u32) u32 {
        const now = modeOf(after);
        if (now == modeOf(before)) return after;
        if (self.first == null) self.first = now;
        self.changes +%= 1;
        return after;
    }

    /// Did a later store move the channel off the shape it first asked for?
    pub fn overwritten(self: Log, now: Mode) bool {
        const first = self.first orelse return false;
        return first != now;
    }

    /// A channel whose MD never moved has nothing to report.
    pub fn quiet(self: Log) bool {
        return self.first == null;
    }
};

/// Where one chunk of counting left a channel.
pub const Step = struct {
    cnt: u32,
    /// Which way the count is going now. Always true outside a triangle.
    rising: bool = true,
    /// Times the count reached the period: GTST.TCFPO.
    peaks: u32 = 0,
    /// Times a triangle came back to zero: GTST.TCFPU.
    troughs: u32 = 0,
    /// A one-shot finished, so the channel clears its own start bit.
    halted: bool = false,
};

/// Count `delta` from `cnt` in the shape `mode` selects. `period` is the
/// channel's GTPR with its zero already resolved, so it is never zero.
pub fn advance(mode: Mode, cnt: u32, rising: bool, period: u32, delta: u64) Step {
    if (mode.symmetric()) return fold(cnt, rising, period, delta);
    const next = @as(u128, cnt) + delta;
    if (mode.once()) {
        if (next <= period) return .{ .cnt = @intCast(next) };
        return .{ .cnt = period, .peaks = 1, .halted = true };
    }
    const span = @as(u128, period) + 1;
    if (next <= period) return .{ .cnt = @intCast(next) };
    return .{
        .cnt = @intCast(next % span),
        .peaks = @intCast(@min(next / span, std.math.maxInt(u32))),
    };
}

/// The triangle. A position on the rising half is the count itself; one on
/// the falling half is the cycle less the count, so the whole ramp is a
/// single phase that advances and folds back.
fn fold(cnt: u32, rising: bool, period: u32, delta: u64) Step {
    const cycle = 2 * @as(u128, period);
    if (cycle == 0) return .{ .cnt = 0 };
    const phase = if (rising) @as(u128, cnt) else cycle - @min(@as(u128, cnt), cycle);
    const total = phase + delta;
    const landed = total % cycle;
    const peak_diff = reached(total, period, cycle) - reached(phase, period, cycle);
    return .{
        .cnt = if (landed <= period) @intCast(landed) else @intCast(cycle - landed),
        .rising = landed < period,
        .peaks = @intCast(@min(peak_diff, std.math.maxInt(u32))),
        .troughs = @intCast(@min(total / cycle, std.math.maxInt(u32))),
    };
}

/// How many peaks a phase of 0 up to `at` has passed. A peak sits at
/// `period` and every cycle after it, so the count of them in a chunk is the
/// difference between the two ends.
fn reached(at: u128, period: u32, cycle: u128) u128 {
    if (at < period) return 0;
    return (at - period) / cycle + 1;
}

/// The counts a chunk visited, so a compare can tell whether it was passed.
/// A turn widens the span to the end it turned at: reaching the period means
/// everything up to it was seen, and returning to zero means everything down
/// to it was.
pub const Span = struct {
    lo: u32,
    hi: u32,
};

pub fn visited(before: u32, step: Step, period: u32) Span {
    return .{
        .lo = if (step.troughs != 0) 0 else @min(before, step.cnt),
        .hi = if (step.peaks != 0) period else @max(before, step.cnt),
    };
}

/// Did this chunk finish a counting cycle? A saw's cycle ends where it wraps
/// and a one-shot's at the single peak that stops it, both of which are a
/// peak; a triangle's ends where it comes back to zero, which is a trough.
/// The end of a cycle is when a channel takes up its buffered compares and
/// its buffered period.
pub fn endedCycle(kind: Mode, moved: Step) bool {
    if (kind.symmetric()) return moved.troughs != 0;
    return moved.peaks != 0;
}

const testing = std.testing;

const test_md = chip_root.periph.gpt.mode;

const gpt = chip_root.periph.gpt;

/// A GTCR word carrying a mode encoding and the start bit.
fn control(encoding: u32) u32 {
    return gpt.control.cst | (encoding << test_md.field.shift);
}

test "an empty GTCR selects saw PWM" {
    try testing.expectEqual(test_md.Mode.saw_pwm, test_md.modeOf(0));
    try testing.expect(!test_md.Mode.saw_pwm.symmetric());
    try testing.expect(!test_md.Mode.saw_pwm.once());
}

test "each named encoding selects its own mode" {
    const named = [_]struct { encoding: u32, mode: test_md.Mode }{
        .{ .encoding = 0, .mode = .saw_pwm },
        .{ .encoding = 1, .mode = .saw_one_shot },
        .{ .encoding = 4, .mode = .triangle_pwm },
        .{ .encoding = 5, .mode = .triangle_pwm2 },
        .{ .encoding = 6, .mode = .triangle_pwm3 },
    };
    for (named) |case| {
        try testing.expectEqual(case.mode, test_md.modeOf(control(case.encoding)));
    }
}

test "the start bit and the prescaler do not disturb the mode" {
    const cr = control(4) | chip_root.periph.gpt.clock.field.tpcs;
    try testing.expectEqual(test_md.Mode.triangle_pwm, test_md.modeOf(cr));
}

test "an encoding nobody names counts as a saw and says so" {
    const unnamed = test_md.modeOf(control(7));
    try testing.expect(!unnamed.symmetric());
    try testing.expect(!unnamed.once());
    try testing.expectEqualStrings("unknown counter mode", unnamed.name());
}

test "a saw in range just advances" {
    const step = test_md.advance(.saw_pwm, 10, true, 1000, 15);
    try testing.expectEqual(@as(u32, 25), step.cnt);
    try testing.expectEqual(@as(u32, 0), step.peaks);
    try testing.expect(!step.halted);
}

test "a saw past the period wraps and counts every wrap" {
    const step = test_md.advance(.saw_pwm, 0, true, 99, 250);
    try testing.expectEqual(@as(u32, 50), step.cnt);
    try testing.expectEqual(@as(u32, 2), step.peaks);
    try testing.expectEqual(@as(u32, 0), step.troughs);
}

test "a one-shot stops at the period and halts the channel" {
    const step = test_md.advance(.saw_one_shot, 90, true, 99, 250);
    try testing.expectEqual(@as(u32, 99), step.cnt);
    try testing.expectEqual(@as(u32, 1), step.peaks);
    try testing.expect(step.halted);
}

test "a one-shot still inside its period keeps running" {
    const step = test_md.advance(.saw_one_shot, 10, true, 99, 20);
    try testing.expectEqual(@as(u32, 30), step.cnt);
    try testing.expect(!step.halted);
}

test "a triangle turns at the period and comes back down" {
    const step = test_md.advance(.triangle_pwm, 90, true, 100, 15);
    try testing.expectEqual(@as(u32, 95), step.cnt);
    try testing.expect(!step.rising);
    try testing.expectEqual(@as(u32, 1), step.peaks);
    try testing.expectEqual(@as(u32, 0), step.troughs);
}

test "a falling triangle keeps falling" {
    const step = test_md.advance(.triangle_pwm, 95, false, 100, 15);
    try testing.expectEqual(@as(u32, 80), step.cnt);
    try testing.expect(!step.rising);
    try testing.expectEqual(@as(u32, 0), step.peaks);
}

test "a triangle reaching zero turns again and counts the trough" {
    const step = test_md.advance(.triangle_pwm, 10, false, 100, 30);
    try testing.expectEqual(@as(u32, 20), step.cnt);
    try testing.expect(step.rising);
    try testing.expectEqual(@as(u32, 1), step.troughs);
    try testing.expectEqual(@as(u32, 0), step.peaks);
}

test "a chunk wider than the cycle counts every peak and trough" {
    const step = test_md.advance(.triangle_pwm, 0, true, 100, 400);
    try testing.expectEqual(@as(u32, 0), step.cnt);
    try testing.expectEqual(@as(u32, 2), step.peaks);
    try testing.expectEqual(@as(u32, 2), step.troughs);
}

test "the three triangle encodings count the same shape" {
    const shapes = [_]test_md.Mode{ .triangle_pwm, .triangle_pwm2, .triangle_pwm3 };
    for (shapes) |shape| {
        const step = test_md.advance(shape, 90, true, 100, 15);
        try testing.expectEqual(@as(u32, 95), step.cnt);
        try testing.expect(!step.rising);
    }
}

test "a visited span widens to the end a turn reached" {
    const turned = test_md.advance(.triangle_pwm, 90, true, 100, 15);
    const span = test_md.visited(90, turned, 100);
    try testing.expectEqual(@as(u32, 90), span.lo);
    try testing.expectEqual(@as(u32, 100), span.hi);

    const straight = test_md.advance(.triangle_pwm, 10, true, 100, 20);
    const flat = test_md.visited(10, straight, 100);
    try testing.expectEqual(@as(u32, 10), flat.lo);
    try testing.expectEqual(@as(u32, 30), flat.hi);
}

test "a channel in triangle mode falls back to zero and raises the underflow" {
    var channel = gpt.Channel{};
    channel.period.set(.live, gpt.step_per_tick);
    channel.cr = control(4);
    channel.rising = true;

    _ = channel.tick();
    try testing.expectEqual(@as(u32, gpt.step_per_tick), channel.cnt);
    try testing.expect(!channel.rising);
    try testing.expect(channel.st & gpt.status.tcfpo != 0);

    _ = channel.tick();
    try testing.expectEqual(@as(u32, 0), channel.cnt);
    try testing.expect(channel.st & gpt.status.tcfpu != 0);
    try testing.expectEqual(@as(u32, 1), channel.underflows);
}

test "a channel in one-shot mode stops itself at the period" {
    var channel = gpt.Channel{};
    channel.period.set(.live, 16);
    channel.cr = control(1);

    _ = channel.tick();
    try testing.expectEqual(@as(u32, 16), channel.cnt);
    try testing.expect(!channel.running());
    try testing.expectEqual(@as(u32, 1), channel.overflows);

    _ = channel.tick();
    try testing.expectEqual(@as(u32, 16), channel.cnt);
}

test "a saw channel is unchanged by the mode field being read" {
    var channel = gpt.Channel{};
    channel.period.set(.live, 0x0000_2000);
    channel.cr = gpt.control.cst;

    const wraps = channel.tick();
    try testing.expectEqual(@as(u32, 1), wraps);
    try testing.expectEqual(@as(u32, 0x0000_2000), channel.cnt);
    try testing.expect(channel.rising);
    try testing.expectEqual(@as(u32, 0), channel.underflows);
}

test "a triangle passing a compare on the way down still matches" {
    var channel = gpt.Channel{};
    channel.period.set(.live, gpt.step_per_tick);
    channel.cr = control(4);
    channel.compares.set(.a, gpt.step_per_tick / 2);

    _ = channel.tick();
    const rising_matches = channel.compares.matches(.a);
    try testing.expectEqual(@as(u32, 1), rising_matches);

    _ = channel.tick();
    try testing.expectEqual(@as(u32, 2), channel.compares.matches(.a));
    try testing.expect(channel.st & gpt.status.tcfa != 0);
}

test "a channel whose MD never moved has nothing to log" {
    var log = test_md.Log{};
    // Byte stores that leave MD where it was: CST going up and down.
    _ = log.note(control(0), control(0));
    _ = log.note(control(0), 0);
    try testing.expect(log.quiet());
    try testing.expectEqual(@as(u32, 0), log.changes);
    try testing.expect(!log.overwritten(.saw_pwm));
}

test "the first shape MD moves to is the one the channel asked for" {
    var log = test_md.Log{};
    _ = log.note(control(0), control(1));
    try testing.expect(!log.quiet());
    try testing.expectEqual(test_md.Mode.saw_one_shot, log.first.?);
    try testing.expectEqual(@as(u32, 1), log.changes);
    try testing.expect(!log.overwritten(.saw_one_shot));
}

test "a later store moving MD back is an overwrite, and the first shape stands" {
    var log = test_md.Log{};
    // ra8_gpt_init selects the one-shot, ra8_gpt_start_free_run writes
    // GTCR = 0x00000001, which is CST with MD zero.
    _ = log.note(control(0), control(1));
    _ = log.note(control(1), control(0));
    try testing.expectEqual(test_md.Mode.saw_one_shot, log.first.?);
    try testing.expectEqual(@as(u32, 2), log.changes);
    try testing.expect(log.overwritten(.saw_pwm));
}

test "a store that does not move MD is not a change" {
    var log = test_md.Log{};
    _ = log.note(control(0), control(4));
    const before = log.changes;
    // Three of the four byte stores of a word write leave MD alone.
    _ = log.note(control(4), control(4));
    _ = log.note(control(4), test_md.field.md & control(4));
    try testing.expectEqual(before, log.changes);
    try testing.expectEqual(test_md.Mode.triangle_pwm, log.first.?);
}

test "note hands the caller back the word it was given" {
    var log = test_md.Log{};
    try testing.expectEqual(control(1), log.note(control(0), control(1)));
    try testing.expectEqual(@as(u32, 0), log.note(control(1), 0));
}

test "a channel left in the shape it first asked for is not overwritten" {
    var log = test_md.Log{};
    _ = log.note(control(0), control(6));
    _ = log.note(control(6), control(6) & ~gpt.control.cst);
    try testing.expectEqual(@as(u32, 1), log.changes);
    try testing.expect(!log.overwritten(.triangle_pwm3));
}

test "advance saturates peak and trough counts on huge deltas without overflow" {
    const saw = test_md.advance(.saw_pwm, 1, true, 1, std.math.maxInt(u64));
    try std.testing.expectEqual(std.math.maxInt(u32), saw.peaks);
    const tri = test_md.advance(.triangle_pwm, 0, true, 1, std.math.maxInt(u64));
    try std.testing.expectEqual(std.math.maxInt(u32), tri.peaks);
    try std.testing.expectEqual(std.math.maxInt(u32), tri.troughs);
}
