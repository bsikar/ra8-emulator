//! The native peer's commit window: one arbiter between the peer's own
//! progress and its watchdog. Every transition is one compare-and-swap, so
//! the two threads never both act on the same stage.
const std = @import("std");

pub const State = enum(u8) { starting, waiting, committing, settled, expired, abandoned };

pub const Window = struct {
    state: std.atomic.Value(State) = .init(.starting),

    /// The peer may write its bound reply only after this returns true.
    pub fn open(self: *Window) bool {
        return self.move(.starting, .waiting);
    }

    /// The watchdog may end a peer that never became bound only after this
    /// returns true, and from then on no bound reply is written.
    pub fn unready(self: *Window) bool {
        return self.move(.starting, .expired);
    }

    /// The peer may rename only after this returns true.
    pub fn claim(self: *Window) bool {
        return self.move(.waiting, .committing);
    }

    /// The watchdog may end a peer that never saw COMMIT only after this
    /// returns true, and from then on no COMMIT is honored.
    pub fn expire(self: *Window) bool {
        return self.move(.waiting, .expired);
    }

    /// The rename call has returned, whatever it reported. The peer may
    /// write its done reply only after this returns true.
    pub fn settle(self: *Window) bool {
        return self.move(.committing, .settled);
    }

    /// The watchdog may end a peer whose rename call has not returned only
    /// after this returns true, and from then on no done reply is written.
    pub fn abandon(self: *Window) bool {
        return self.move(.committing, .abandoned);
    }

    pub fn settled(self: *const Window) bool {
        return self.state.load(.seq_cst) == .settled;
    }

    fn move(self: *Window, from: State, to: State) bool {
        return self.state.cmpxchgStrong(from, to, .seq_cst, .seq_cst) == null;
    }
};

fn opened() Window {
    var window: Window = .{};
    std.debug.assert(window.open());
    return window;
}

test "a claimed commit window can no longer expire" {
    var window = opened();
    try std.testing.expect(window.claim());
    try std.testing.expect(!window.expire() and !window.claim() and !window.settled());
    try std.testing.expect(window.settle());
    try std.testing.expect(window.settled() and !window.expire());
}

test "an expired commit window honors no later COMMIT" {
    var window = opened();
    try std.testing.expect(window.expire());
    try std.testing.expect(!window.claim() and !window.expire() and !window.settled());
}

test "a peer that never became bound opens no window" {
    var window: Window = .{};
    try std.testing.expect(!window.claim() and !window.expire() and !window.settle() and !window.abandon());
    try std.testing.expect(window.unready());
    try std.testing.expect(!window.open() and !window.claim() and !window.unready());
}

test "an opened window can no longer end unready" {
    var window: Window = .{};
    try std.testing.expect(window.open());
    try std.testing.expect(!window.unready() and !window.open());
    try std.testing.expect(window.claim());
}

test "a rename abandoned in flight is never reported settled" {
    var window = opened();
    try std.testing.expect(!window.abandon());
    try std.testing.expect(window.claim());
    try std.testing.expect(window.abandon());
    try std.testing.expect(!window.settle() and !window.settled() and !window.abandon());
}

test "a settled rename can no longer be abandoned" {
    var window = opened();
    try std.testing.expect(window.claim() and window.settle());
    try std.testing.expect(!window.abandon() and !window.settle() and window.settled());
}
