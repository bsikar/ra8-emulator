//! Cross-module board + session.run.policy tests (watchdog reset soak hooks).
const std = @import("std");

const ra8 = @import("ra8");

const Board = ra8.board.board.Board;
const memmap = ra8.chip.core.memmap;
const reset = ra8.chip.periph.reset;
const scb = ra8.chip.periph.scb;

fn board() Board {
    return Board.init(std.testing.allocator);
}

const Ppb = struct {
    word: u32 = scb.key.status,
    slots: [16]Slot = @splat(Slot{}),

    const Slot = struct { at: u32 = 0, value: u32 = 0, used: bool = false };

    pub fn readWord(self: *Ppb, address: u32) !u32 {
        if (address == memmap.scb.aircr) return self.word;
        for (&self.slots) |*slot| {
            if (slot.used and slot.at == address) return slot.value;
        }
        return 0;
    }

    pub fn writeWord(self: *Ppb, address: u32, value: u32) !void {
        if (address == memmap.scb.aircr) {
            self.word = value;
            return;
        }
        for (&self.slots) |*slot| {
            if (slot.used and slot.at == address) {
                slot.value = value;
                return;
            }
        }
        for (&self.slots) |*slot| {
            if (slot.used) continue;
            slot.* = .{ .at = address, .value = value, .used = true };
            return;
        }
        return error.TooManyWords;
    }
};

test "a soak run notes a watchdog reset as its event at the virtual time it came" {
    var unit = board();
    defer unit.deinit();
    var ppb = Ppb{};
    var asked: ra8.session.run.policy.RunPolicy = .{};
    asked.soak.armed = true;
    asked.attach(&unit);
    unit.time.base.advance(2_500_000_000);
    unit.watchdog.reset_requested = true;
    try unit.takeResetRequests(&ppb);
    const event = asked.soak.event.?;
    try std.testing.expectEqual(@TypeOf(event.kind).watchdog_reset, event.kind);
    try std.testing.expectEqual(unit.time.base.now(), event.at_ns);
    try std.testing.expect(unit.causes.latched(reset.cause.wdtrf));
}

test "a run without --run-for keeps no soak event for a watchdog reset" {
    var unit = board();
    defer unit.deinit();
    var ppb = Ppb{};
    var asked: ra8.session.run.policy.RunPolicy = .{};
    asked.attach(&unit);
    unit.heartbeat.reset_requested = true;
    try unit.takeResetRequests(&ppb);
    try std.testing.expect(!asked.soak.ended());
}
