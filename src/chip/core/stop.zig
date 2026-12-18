//! The counter in RAM a run waits on.
//!
//! The firmware's emulator-in-the-loop suite checks a progress counter
//! rather than a printed line for a good half of its apps: it asks for
//! `--stop-sym <sym> <N>` and a passing app finishes as soon as the counter
//! named by `<sym>` has climbed to `<N>`, instead of burning the rest of the
//! instruction budget spinning in its idle loop.
//!
//! The word is read at a chunk boundary, the same place the clocks are
//! charged and an exception is taken, so the stop lands between
//! instructions and never inside one. Reading it is the engine's job, not
//! this file's: everything here is arithmetic over a value it is handed,
//! which is what keeps the core's only C boundary in one place.

const std = @import("std");

/// The console line a run waits on (`--until`), reached as stop.until
/// because src/root.zig is at its line limit.
pub const until = @import("until.zig");

pub const Stop = struct {
    /// The address of the counter, resolved from the image's symbol table
    /// before the run starts.
    address: u32,
    /// The floor the counter has to reach. Reaching it exactly is enough,
    /// and climbing past it between two boundaries still counts: the suite
    /// asks for "at least N", never "exactly N".
    reaches: u32,
    /// Set when the run ended because the counter got there, which is what
    /// tells the report a stop was honoured rather than the budget spent.
    reached: bool = false,

    /// Has the counter climbed to its floor?
    ///
    /// An address that would not read is not a stop and is handed in as
    /// null: the run carries on to its instruction budget, which is the
    /// same outcome as a counter that never climbs. Treating an unreadable
    /// word as a met stop would report a pass for an app that faulted
    /// before it ever mapped its RAM.
    pub fn met(self: *Stop, seen: ?u32) bool {
        const value = seen orelse return false;
        if (value < self.reaches) return false;
        self.reached = true;
        return true;
    }
};

const stop = @This();

test "a counter below the floor is not a stop" {
    var watch = stop.Stop{ .address = 0x2200_0000, .reaches = 5 };
    try std.testing.expect(!watch.met(4));
    try std.testing.expect(!watch.reached);
}

test "a counter at the floor stops the run" {
    var watch = stop.Stop{ .address = 0x2200_0000, .reaches = 5 };
    try std.testing.expect(watch.met(5));
    try std.testing.expect(watch.reached);
}

test "a counter past the floor stops the run" {
    var watch = stop.Stop{ .address = 0x2200_0000, .reaches = 5 };
    try std.testing.expect(watch.met(9));
    try std.testing.expect(watch.reached);
}

test "a floor of zero is met by the first look" {
    var watch = stop.Stop{ .address = 0x2200_0000, .reaches = 0 };
    try std.testing.expect(watch.met(0));
    try std.testing.expect(watch.reached);
}

test "a word that will not read is not a stop" {
    var watch = stop.Stop{ .address = 0x2200_0000, .reaches = 0 };
    try std.testing.expect(!watch.met(null));
    try std.testing.expect(!watch.reached);
}

test "the reached flag stays up once the floor has been passed" {
    var watch = stop.Stop{ .address = 0x2200_0000, .reaches = 2 };
    try std.testing.expect(watch.met(2));
    try std.testing.expect(!watch.met(1));
    try std.testing.expect(watch.reached);
}
