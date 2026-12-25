//! Reachable input-script ordering and arithmetic required by dispatch.
const std = @import("std");

const Script = @import("ra8_components").input_script.Script;

const frame_ns: u64 = 50_000_000;
pub fn valid(script: Script, board_ns: u64) bool {
    if (script.len > script.events.len or script.cursor > script.len or script.now_ns > board_ns) return false;
    const previous = validEvents(script) orelse return false;
    if (script.previous_at != previous) return false;
    if (script.button_release) |release| {
        if (release.at_ns < 100_000_000) return false;
    }
    if (script.active) |active| {
        if (!validActive(active, script.now_ns)) return false;
    }
    return true;
}

fn validEvents(script: Script) ?u64 {
    var previous: u64 = 0;
    for (script.events[0..script.len], 0..) |timed, index| {
        if (index != 0 and timed.at_ns < previous) return null;
        if (index < script.cursor and timed.at_ns > script.now_ns) return null;
        if (!validEvent(timed)) return null;
        previous = timed.at_ns;
    }
    return previous;
}

fn validEvent(timed: anytype) bool {
    return switch (timed.event) {
        .swipe => |s| gesture(timed.at_ns, s.duration_ns, s.from, s.to),
        .longpress => |p| timeFits(timed.at_ns, p.duration_ns),
        .button => |b| !b.down or timed.at_ns <= std.math.maxInt(u64) - 100_000_000,
        .tap => true,
    };
}

fn validActive(active: anytype, now_ns: u64) bool {
    return switch (active) {
        .swipe => |s| gesture(s.start, s.duration, s.from, s.to) and phase(s.start, s.next, now_ns),
        .longpress => |p| timeFits(p.start, p.duration) and phase(p.start, p.next, now_ns),
    };
}
fn timeFits(start: u64, duration: u64) bool {
    return start <= std.math.maxInt(u64) - frame_ns and duration <= std.math.maxInt(u64) - start - frame_ns;
}
fn phase(start: u64, next: u64, now: u64) bool {
    return start <= now and
        next >= start + frame_ns and
        (next - start) % frame_ns == 0 and
        next <= std.math.maxInt(u64) - frame_ns;
}
fn gesture(start: u64, duration: u64, from: anytype, to: anytype) bool {
    const dx = @abs(@as(i64, to.x) - from.x);
    const dy = @abs(@as(i64, to.y) - from.y);
    const factor = @max(1, @max(dx, dy));
    return timeFits(start, duration) and duration <= @as(u64, std.math.maxInt(i64)) / factor;
}
