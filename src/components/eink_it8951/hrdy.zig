//! The panel's ready line (HRDY), driven from the board so an HRDY poll reads
//! a live ready/busy level rather than a static constant.
const std = @import("std");

const gpio = @import("ra8_chip").periph.gpio;

pub const port: u8 = 4;
pub const pin: u4 = 1;

/// Dynamic HRDY pin state: counts down busy polls after commands/refreshes so
/// firmware HRDY polling loops exercise busy-wait without deadlocking.
pub const State = struct {
    busy_polls: u32 = 0,
    forced_busy: bool = false,

    pub fn ready(self: *const State) bool {
        return !self.forced_busy and self.busy_polls == 0;
    }

    pub fn markBusy(self: *State, polls: u32) void {
        self.busy_polls = @max(self.busy_polls, polls);
    }

    pub fn poll(self: *State) bool {
        if (self.forced_busy) return false;
        if (self.busy_polls > 0) {
            self.busy_polls -= 1;
            return false;
        }
        return true;
    }

    pub fn sync(self: *const State, pins: *gpio.Gpio, pin_port: u8, pin_num: u4) void {
        pins.setInput(pin_port, pin_num, self.ready());
    }
};

test "dynamic HRDY counts down busy polls and syncs GPIO input level" {
    var pins = gpio.Gpio.init();
    var state: State = .{};
    try std.testing.expect(state.ready());
    state.sync(&pins, port, pin);
    try std.testing.expect(pins.pinLevel(port, pin));

    state.markBusy(2);
    state.sync(&pins, port, pin);
    try std.testing.expect(!pins.pinLevel(port, pin));
    try std.testing.expect(!state.poll());
    try std.testing.expect(!state.poll());
    try std.testing.expect(state.poll());
    state.sync(&pins, port, pin);
    try std.testing.expect(pins.pinLevel(port, pin));
}
