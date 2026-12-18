//! DTC1, CPU1's own transfer controller (HUM Rev 1.30 ch 18), in the
//! end-of-run report. It prints nothing while DTC1 is untouched, so a
//! single-core run, or a dual-core image whose CPU1 never programs it, reads
//! exactly as before.
const std = @import("std");

const dtc = @import("ra8_chip").periph.dtc;
const ra8_chip = @import("ra8_chip");

/// The headline, and the refusal line when CPU1 took an interrupt the DTC
/// would not run. Takes any writer so a test can read the lines back.
pub fn section(unit: *const dtc.Dtc, out: anytype) !void {
    if (unit.quiet()) return;
    try out.print(
        "DTC1 (CPU1): {d} activation(s), {d} unit(s) / {d} byte(s) moved, {d} " ++
            "descriptor(s) finished, DTCVBR 0x{X:0>8}\n",
        .{ unit.activations, unit.units, unit.bytes, unit.completions, unit.dtcvbr },
    );
    if (unit.suppressed != 0) {
        try out.print(
            "DTC1 (CPU1): {d} interrupt(s) kept from the core while a descriptor still had units left\n",
            .{unit.suppressed},
        );
    }
    if (unit.refused == 0) return;
    try out.print(
        "DTC1 (CPU1): REFUSED {d} activation(s), last because of {s} (the core took the interrupt)\n",
        .{ unit.refused, dtc.refusalName(unit.last_refusal.?) },
    );
}

fn render(unit: *const dtc.Dtc) !std.Io.Writer.Allocating {
    var text: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer text.deinit();
    try section(unit, &text.writer);
    return text;
}

test "an untouched DTC1 adds nothing to the report" {
    const unit = dtc.Dtc.init();
    var text = try render(&unit);
    defer text.deinit();
    try std.testing.expectEqual(@as(usize, 0), text.written().len);
}

test "a DTC1 that moved data reports it as CPU1's" {
    var unit = dtc.Dtc.init();
    unit.activations = 3;
    unit.units = 3;
    unit.bytes = 12;
    unit.completions = 1;
    unit.dtcvbr = 0x2200_0400;
    var text = try render(&unit);
    defer text.deinit();
    try std.testing.expectEqualStrings(
        "DTC1 (CPU1): 3 activation(s), 3 unit(s) / 12 byte(s) moved, 1 descriptor(s) finished, DTCVBR 0x22000400\n",
        text.written(),
    );
}

test "a refused DTC1 activation is called out" {
    var unit = dtc.Dtc.init();
    unit.refused = 2;
    unit.last_refusal = .stopped;
    var text = try render(&unit);
    defer text.deinit();
    try std.testing.expect(std.mem.indexOf(u8, text.written(), "REFUSED 2 activation(s)") != null);
}
