//! The console line a run waits on: `--until TEXT`.
//!
//! The bench's `uart_scrape` mode ends a run as soon as the line it expects
//! has been printed. Here the run otherwise goes on to its whole modelled
//! window, and a firmware that idles in a busy-wait delay after printing
//! its verdict (reflow_webp_demo spins on DWT_CYCCNT every frame) burns
//! that window an instruction at a time. `--until` ends it the way the bench
//! does: the first finished console line that contains TEXT ends the run
//! immediately after the instruction that completed that line.
//!
//! A line is matched when it finishes, from the console sink. The stop
//! lands between instructions. The text is a plain substring, as
//! the confs' HIL_EXPECT is (it carries `+` and `.` literally).
const std = @import("std");

pub const Until = struct {
    /// The text a finished line has to contain. Empty matches nothing.
    needle: []const u8,
    /// A finished line contained it.
    seen: bool = false,
    /// The run ended because of it, which the caller can ask afterwards.
    reached: bool = false,

    /// Hand over one finished console line.
    pub fn line(self: *Until, text: []const u8) void {
        if (self.needle.len == 0) return;
        if (std.mem.indexOf(u8, text, self.needle) != null) self.seen = true;
    }

    /// Does the run end at this boundary?
    pub fn met(self: *Until) bool {
        if (!self.seen) return false;
        self.reached = true;
        return true;
    }
};

const until = @This();

test "a line without the text does not end the run" {
    var wait = until.Until{ .needle = "decode=96x96 PASS" };
    wait.line("reflow-webp-demo: boot");
    try std.testing.expect(!wait.met());
    try std.testing.expect(!wait.reached);
}

test "a line containing the text ends the run at the next boundary" {
    var wait = until.Until{ .needle = "decode=96x96 PASS" };
    wait.line("reflow-webp-demo: decode=96x96 PASS");
    try std.testing.expect(wait.met());
    try std.testing.expect(wait.reached);
}

test "the text matches literally, plus and dot included" {
    var wait = until.Until{ .needle = "cache+mpu PASS" };
    wait.line("cache_mpu_hil: cacheXmpu PASS");
    try std.testing.expect(!wait.met());
    wait.line("cache_mpu_hil: cache+mpu PASS");
    try std.testing.expect(wait.met());
}

test "a later line does not take the match back" {
    var wait = until.Until{ .needle = "PASS" };
    wait.line("x PASS");
    wait.line("idle");
    try std.testing.expect(wait.met());
}

test "empty text matches nothing" {
    var wait = until.Until{ .needle = "" };
    wait.line("anything");
    try std.testing.expect(!wait.met());
}
