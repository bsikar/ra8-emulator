//! GTSTR (+0x04), GTSTP (+0x08), and GTCLR (+0x0C): bank-wide channel bitmasks
//! (HUM Ch 22.2.2 p 901).
//!
//! Bits CSTRTn/CSTOPn/CCLRn select channels by bit index, not by the window
//! address written through; writing multiple bits acts synchronously on all
//! named channels. Narrow stores act on the channel bits covered by their byte
//! lanes (e.g., byte offset +1 targets channels 8..15).
//!
//! `stray` counts stores that target a channel other than the window they were
//! written through (without refusing them). Readback of counting state is not
//! modelled; reads return the shadow value.
const std = @import("std");

const clk = @import("clock.zig");
const win = @import("window.zig");

const chip_root = @import("../../root.zig");

/// Which of the three a store asked for.
pub const Action = enum { start, stop, clear };

/// Which action register a channel-local offset belongs to, or null when the
/// offset is none of them.
pub fn which(local: u32) ?Action {
    if (local >= win.off.gtstr and local < win.off.gtstr + 4) return .start;
    if (local >= win.off.gtstp and local < win.off.gtstp + 4) return .stop;
    if (local >= win.off.gtclr and local < win.off.gtclr + 4) return .clear;
    return null;
}

/// Where a register starts, so an access can be placed inside it.
pub fn base(action: Action) u32 {
    return switch (action) {
        .start => win.off.gtstr,
        .stop => win.off.gtstp,
        .clear => win.off.gtclr,
    };
}

/// The channel bits an access carries, sitting where they belong in the
/// register: a byte store one in from the base names channels 8..15.
pub fn carried(lane: u32, width: u3, value: u32) u32 {
    if (lane >= 4 or width == 0) return 0;
    const kept: u32 = if (width >= 4)
        ~@as(u32, 0)
    else
        (@as(u32, 1) << @intCast(@as(u32, width) * 8)) - 1;
    const shift: u5 = @intCast(lane * 8);
    return (value & kept) << shift;
}

/// What the bank did with the three registers, so the report can tell a
/// synchronous start from fourteen separate ones.
pub const Sync = struct {
    /// Channel bits acted on, summed over every access.
    acted: u32 = 0,
    /// Accesses that named more than one channel, the synchronous case.
    together: u32 = 0,
    /// Bits naming a channel this bank does not carry.
    absent: u32 = 0,
    /// Accesses that named a channel but not the window they came through,
    /// the per-window-intent bug described in the header.
    stray: u32 = 0,

    pub fn quiet(self: *const Sync) bool {
        return self.acted == 0 and self.together == 0 and
            self.absent == 0 and self.stray == 0;
    }
};

/// Take one access and act on every channel it names. `channels` is the
/// bank's own array. What a bit does lives here rather than on the channel,
/// so the whole CSTRTn rule reads in one place.
pub fn dispatch(
    state: *Sync,
    action: Action,
    bits: u32,
    window: usize,
    channels: anytype,
) void {
    var named: u32 = 0;
    for (channels, 0..) |*channel, index| {
        if (index >= 32) break;
        if (bits & (@as(u32, 1) << @intCast(index)) == 0) continue;
        named += 1;
        switch (action) {
            .start => channel.cr |= clk.field.cst,
            .stop => channel.cr &= ~clk.field.cst,
            .clear => channel.cnt = 0,
        }
    }
    state.acted +%= named;
    if (named > 1) state.together +%= 1;
    const present: u32 = if (channels.len >= 32) ~@as(u32, 0) else (@as(u32, 1) << @intCast(channels.len)) - 1;
    state.absent +%= @popCount(bits & ~present);
    const own: u32 = if (window < 32) @as(u32, 1) << @intCast(window) else 0;
    if (bits != 0 and bits & own == 0) state.stray +%= 1;
}

const testing = std.testing;

const sync = @This();

const test_win = chip_root.periph.gpt.window;

const test_clk = chip_root.periph.gpt.clock;

/// Just enough of a channel for the dispatch to act on: the control byte it
/// sets CST in and the counter it zeroes.
const Stub = struct {
    cr: u32 = 0,
    cnt: u32 = 0,
};

fn bank() [14]Stub {
    return @as([14]Stub, @splat(.{}));
}

fn running(channel: Stub) bool {
    return channel.cr & test_clk.field.cst != 0;
}

test "each of the three offsets names its own action" {
    try testing.expectEqual(sync.Action.start, sync.which(test_win.off.gtstr).?);
    try testing.expectEqual(sync.Action.stop, sync.which(test_win.off.gtstp).?);
    try testing.expectEqual(sync.Action.clear, sync.which(test_win.off.gtclr).?);
}

test "an offset outside the three belongs to none of them" {
    try testing.expect(sync.which(test_win.off.gtcr) == null);
    try testing.expect(sync.which(test_win.off.gtcnt) == null);
}

test "a byte anywhere inside a register still names that register" {
    try testing.expectEqual(sync.Action.start, sync.which(test_win.off.gtstr + 3).?);
    try testing.expectEqual(sync.Action.stop, sync.which(test_win.off.gtstp + 1).?);
}

test "a whole-word store carries every bit it was given" {
    try testing.expectEqual(@as(u32, 0x0000_0007), sync.carried(0, 4, 0x0000_0007));
}

test "a byte store one in from the base names the upper channels" {
    try testing.expectEqual(@as(u32, 0x0000_0100), sync.carried(1, 1, 0x01));
    try testing.expectEqual(@as(u32, 0x0000_0000), sync.carried(1, 1, 0x00));
}

test "a narrow store carries nothing from the lanes it does not name" {
    try testing.expectEqual(@as(u32, 0x0000_0001), sync.carried(0, 1, 0xFFFF_FF01));
}

test "one store starts every channel it names" {
    var state = sync.Sync{};
    var channels = bank();
    sync.dispatch(&state, .start, 0b0111, 0, &channels);
    try testing.expect(running(channels[0]));
    try testing.expect(running(channels[1]));
    try testing.expect(running(channels[2]));
    try testing.expect(!running(channels[3]));
    try testing.expectEqual(@as(u32, 3), state.acted);
    try testing.expectEqual(@as(u32, 1), state.together);
}

test "a stop clears CST and a clear zeroes the count" {
    var state = sync.Sync{};
    var channels = bank();
    channels[2].cr = test_clk.field.cst;
    channels[2].cnt = 0x1234;
    sync.dispatch(&state, .clear, 0b0100, 2, &channels);
    try testing.expectEqual(@as(u32, 0), channels[2].cnt);
    try testing.expect(running(channels[2]));
    sync.dispatch(&state, .stop, 0b0100, 2, &channels);
    try testing.expect(!running(channels[2]));
}

test "a bit naming a channel this bank does not carry is counted" {
    var state = sync.Sync{};
    var channels = bank();
    sync.dispatch(&state, .start, @as(u32, 1) << 20, 0, &channels);
    try testing.expectEqual(@as(u32, 0), state.acted);
    try testing.expectEqual(@as(u32, 1), state.absent);
}

test "a store naming its own window is not stray" {
    var state = sync.Sync{};
    var channels = bank();
    sync.dispatch(&state, .start, 0b0001, 0, &channels);
    try testing.expectEqual(@as(u32, 0), state.stray);
}

test "a bank-wide start through channel 0 is not stray" {
    var state = sync.Sync{};
    var channels = bank();
    sync.dispatch(&state, .start, 0b0111, 0, &channels);
    try testing.expectEqual(@as(u32, 0), state.stray);
}

test "the deinit shape, CSTOP0 through another window, is stray" {
    var state = sync.Sync{};
    var channels = bank();
    channels[0].cr = test_clk.field.cst;
    sync.dispatch(&state, .stop, 0b0001, 5, &channels);
    try testing.expectEqual(@as(u32, 1), state.stray);
    // It really did stop channel 0: the count is what happened, not a refusal.
    try testing.expect(!running(channels[0]));
}

test "a store naming nobody at all is not stray" {
    var state = sync.Sync{};
    var channels = bank();
    sync.dispatch(&state, .stop, 0, 5, &channels);
    try testing.expectEqual(@as(u32, 0), state.stray);
    try testing.expect(state.quiet());
}

test "a bank that saw nothing is quiet" {
    const state = sync.Sync{};
    try testing.expect(state.quiet());
}

test "sync handles full 32-channel banks, out-of-range lanes, and high window index" {
    try std.testing.expectEqual(@as(u32, 0), sync.carried(4, 1, 0xFF));
    try std.testing.expectEqual(@as(u32, 0), sync.carried(0, 0, 0xFF));
    var wide = @as([32]Stub, @splat(.{}));
    var state: sync.Sync = .{};
    sync.dispatch(&state, .start, 0x8000_0001, 32, &wide);
    try testing.expect(running(wide[0]));
    try testing.expect(running(wide[31]));
    try testing.expectEqual(@as(u32, 0), state.absent);
    try testing.expectEqual(@as(u32, 1), state.stray);
}
