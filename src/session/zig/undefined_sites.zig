//! `--stop-on-undefined` on a Zig run: the sites the undefined-instruction
//! sweep found (src/chip/core/undefined_ops.zig), counted as the core reaches
//! them, and the run ended at the first one, before it executes.
//!
//! The core asks a fetch guard (src/chip/core/cpu/fetch_guard.zig) before every
//! instruction. The guard is only installed when the flag asks for it,
//! because it turns off the trip skipping a plain run relies on.
const cpu = @import("ra8_chip").core.cpu.cpu;
const elf = @import("ra8_board").image.elf;
const read_image = @import("ra8_board").image.load;
const undefined_ops = @import("ra8_chip").core.undefined_ops;

pub const Found = undefined_ops.Found;

/// The swept sites, each asked to end the run, or none without the flag.
pub fn resolve(image: elf.Image, wanted: bool) ?Found {
    if (!wanted) return null;
    const loaded = read_image.read(image) catch return null;
    var found = undefined_ops.sweep(loaded.image());
    found.stopOnRun();
    return found;
}

/// Count an arrival at `address` and say whether it ends the run.
pub fn arrive(found: *Found, address: u32) bool {
    const at = address & ~@as(u32, 1);
    for (found.kept()) |*site| {
        if (site.address != at) continue;
        site.runs += 1;
        return site.stop;
    }
    return false;
}

/// The guard the core asks before each instruction, or none when the sweep
/// found nothing, so an image without sites keeps its fast loop.
pub fn guard(found: *Found) ?cpu.FetchGuard {
    if (found.count == 0) return null;
    return .{ .context = found, .holdsFn = holdsThunk };
}

fn holdsThunk(context: *anyopaque, address: u32) bool {
    const found: *Found = @ptrCast(@alignCast(context));
    return arrive(found, address);
}

test "undefined_sites guard returns null when empty and non-null when populated" {
    var empty: Found = .{};
    try std.testing.expectEqual(@as(?cpu.FetchGuard, null), guard(&empty));
    var populated: Found = .{ .count = 1 };
    populated.sites[0] = .{ .address = 0x0200_0100, .encoding = 0xDE00, .stop = true };
    const fg = guard(&populated) orelse return error.TestUnexpectedResult;
    try std.testing.expect(fg.holdsFn(fg.context, 0x0200_0101));
    try std.testing.expectEqual(@as(u32, 1), populated.sites[0].runs);
}

test "undefined_sites arrive normalizes Thumb bit, counts runs, and obeys stop flag" {
    var found: Found = .{ .count = 2 };
    found.sites[0] = .{ .address = 0x0200_0020, .encoding = 0xDE00, .stop = false };
    found.sites[1] = .{ .address = 0x0200_0040, .encoding = 0xDE01, .stop = true };
    try std.testing.expect(!arrive(&found, 0x0200_0000));
    try std.testing.expect(!arrive(&found, 0x0200_0021));
    try std.testing.expectEqual(@as(u32, 1), found.sites[0].runs);
    try std.testing.expect(arrive(&found, 0x0200_0040));
    try std.testing.expectEqual(@as(u32, 1), found.sites[1].runs);
}

const std = @import("std");
