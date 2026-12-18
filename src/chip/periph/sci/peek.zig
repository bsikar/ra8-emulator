//! What a debugger sees of a SCI channel (RA8EMU-949).
//!
//! A read of RDR takes the oldest queued byte, so a memory pane refreshing
//! over SCI would eat the characters the firmware has not read yet. A peek
//! shows that byte and leaves it queued. Every other word a read answers is
//! already computed from state and changes nothing (CSR, FRSR, FTSR, the
//! control words, the LIN registers), so a peek of those is the read.
const std = @import("std");

const lanes = @import("../lanes.zig");
const sci = @import("sci.zig");

const chip_root = @import("../../root.zig");

/// The registry's peek for the SCI block.
pub fn thunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *sci.Sci = @ptrCast(@alignCast(context));
    return peek(self, address, width);
}

pub fn peek(self: *sci.Sci, address: u32, width: u3) u32 {
    const offset = address -% sci.win_base;
    const index = offset / sci.stride;
    if (index >= sci.channels) return 0;
    const local = offset % sci.stride;
    if (lanes.word(local) != sci.off_rdr) return self.read(address, width);
    return lanes.part(data(&self.channels[index], lanes.lane(local)), lanes.lane(local), width);
}

/// RDR as a read would answer it, without the take: the oldest queued byte
/// for an access naming RDAT with the receiver on, zero otherwise.
fn data(channel: *const sci.Channel, at: u32) u32 {
    if (at != 0 or !channel.readable()) return 0;
    return channel.rx.first() orelse 0;
}

const test_sci = chip_root.periph.sci;

const sci_peek = @This();

const test_channel: usize = 3;

fn open(unit: *test_sci.Sci) void {
    unit.write(test_sci.regAddress(test_channel, test_sci.off_ccr0), 4, test_sci.ccr0.te | test_sci.ccr0.re);
}

test "a peek of RDR shows the oldest byte and leaves it for the firmware" {
    var unit = test_sci.Sci.init();
    open(&unit);
    unit.feed(test_channel, "ok");
    const rdr = test_sci.regAddress(test_channel, test_sci.off_rdr);
    try std.testing.expectEqual(@as(u32, 'o'), sci_peek.peek(&unit, rdr, 4));
    try std.testing.expectEqual(@as(u32, 'o'), sci_peek.peek(&unit, rdr, 1));
    try std.testing.expectEqual(@as(u32, 0), sci_peek.peek(&unit, rdr + 1, 1));
    try std.testing.expectEqual(@as(u32, 0), unit.channels[test_channel].received);
    try std.testing.expectEqual(@as(u32, 'o'), unit.read(rdr, 4));
    try std.testing.expectEqual(@as(u32, 'k'), sci_peek.peek(&unit, rdr, 4));
}

test "a peek of RDR with the receiver off or nothing queued is zero" {
    var unit = test_sci.Sci.init();
    const rdr = test_sci.regAddress(test_channel, test_sci.off_rdr);
    unit.feed(test_channel, "x");
    try std.testing.expectEqual(@as(u32, 0), sci_peek.peek(&unit, rdr, 4));
    open(&unit);
    try std.testing.expectEqual(@as(u32, 'x'), sci_peek.peek(&unit, rdr, 4));
    _ = unit.read(rdr, 4);
    try std.testing.expectEqual(@as(u32, 0), sci_peek.peek(&unit, rdr, 4));
}

test "a peek of the status words matches the read and steps nothing" {
    var unit = test_sci.Sci.init();
    open(&unit);
    unit.feed(test_channel, "z");
    for ([_]u32{ test_sci.off_csr, test_sci.off_frsr, test_sci.off_ccr0 }) |offset| {
        const address = test_sci.regAddress(test_channel, offset);
        try std.testing.expectEqual(unit.read(address, 4), sci_peek.peek(&unit, address, 4));
    }
    try std.testing.expectEqual(@as(u32, 'z'), unit.read(test_sci.regAddress(test_channel, test_sci.off_rdr), 4));
}
