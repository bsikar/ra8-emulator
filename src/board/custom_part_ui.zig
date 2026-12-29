//! Declarative UI control metadata and storage status seams for `CustomPart`
//! plugins (`ra8.board.custom_part_ui`, RA8EMU-1607).
//!
//! Kept beside `custom_part.zig` so UI/workbench descriptors stay focused and
//! both files stay well below the 400-line gate limit.
const std = @import("std");

pub const StorageSnapshot = struct {
    present: bool = false,
    mounted: bool = false,
    capacity_bytes: u64 = 0,
};

pub const StorageOps = struct {
    snapshotFn: ?*const fn (instance: *anyopaque) StorageSnapshot = null,
};

pub const ControlKind = enum {
    button,
    toggle,
    slider,
    select,
};

pub const ControlDescriptor = struct {
    cmd: []const u8,
    label: []const u8,
    kind: ControlKind = .button,
    group: []const u8 = "General",
    default_arg: []const u8 = "",
    min: i64 = 0,
    max: i64 = 100,
    step: i64 = 1,
    unit: []const u8 = "",
    options: []const []const u8 = &.{},
};

test "StorageSnapshot and ControlDescriptor defaults are zero-overhead and well-formed" {
    const st: StorageSnapshot = .{};
    try std.testing.expect(!st.present);
    try std.testing.expect(!st.mounted);
    try std.testing.expectEqual(@as(u64, 0), st.capacity_bytes);

    const ctl: ControlDescriptor = .{
        .cmd = "battery.soc",
        .label = "Battery SoC",
        .kind = .slider,
        .group = "Power",
        .min = 0,
        .max = 100,
        .step = 5,
        .unit = "%",
    };
    try std.testing.expectEqualStrings("battery.soc", ctl.cmd);
    try std.testing.expectEqual(ControlKind.slider, ctl.kind);
    try std.testing.expectEqual(@as(i64, 100), ctl.max);
}
