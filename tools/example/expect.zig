//! Verbatim pass/fail console verdict lines for examples without a `.hil.conf`.
//! Only firmware-printed strings belong here; judged against the last console line.
const std = @import("std");

const hil_conf = @import("hil_conf");

pub const Expect = struct {
    image: []const u8,
    /// The line, or part of it, a good run ends on.
    pass: []const u8,
    /// The line, or part of it, a bad run ends on.
    fail: []const u8,
};

const table = [_]Expect{
    .{
        .image = "lin_commander_hil.elf",
        .pass = "lin_commander_hil: frame sent",
        .fail = "lin_commander_hil: LIN TX error",
    },
    .{
        .image = "usb_host_file_ops.elf",
        .pass = "ra8d2 fileops: ALL FILE OPS PASSED",
        .fail = "ra8d2 fileops: FAIL",
    },
    .{
        .image = "devcfg_record_demo.elf",
        .pass = "devcfg_record_demo: unit UNPROVISIONED (read-only probe)",
        .fail = "devcfg_record_demo: unit provisioned",
    },
};

/// The README verdict for an image, matched on its whole file name.
pub fn find(image: []const u8) ?Expect {
    for (table) |entry| {
        if (std.mem.eql(u8, entry.image, image)) return entry;
    }
    return null;
}

/// Judges a row's last console line. A fail line wins over a pass line;
/// neither, or no console at all, leaves the row to the usual rules.
pub fn judge(expect: Expect, console: ?[]const u8) ?hil_conf.Judgement {
    const line = console orelse return null;
    if (std.mem.indexOf(u8, line, expect.fail) != null) return .fail;
    if (std.mem.indexOf(u8, line, expect.pass) != null) return .pass;
    return null;
}
