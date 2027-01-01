//! ra8_board: the board as a library (ADR 0004 sections 2 and 3, knowledge
//! base article RA8EMU-A-2). Board construction and wiring, the boundary,
//! the core clock, the event sink, the plug layer, the board profile, the
//! image loader, board memory and sizing, the run hook, and the snapshot of a
//! whole board and run. It imports the chip, the components and the
//! snapshot format, and nothing above it.
//!
//! The board's own files are exported by name. Each namespace below is the
//! index file beside its directory.
const std = @import("std");

pub const board = @import("board.zig");
pub const boundary = @import("boundary.zig");
pub const camera_install = @import("camera_install.zig");
pub const construct = @import("construct.zig");
pub const core_clock = @import("core_clock.zig");
pub const cpu0_store = @import("cpu0_store.zig");
pub const custom_part = @import("custom_part.zig");
pub const custom_part_hooks = @import("custom_part_hooks.zig");
pub const custom_part_media = @import("custom_part_media.zig");
pub const custom_part_selftest = @import("custom_part_selftest.zig");
pub const custom_part_ui = @import("custom_part_ui.zig");
pub const display_settled = @import("display_settled.zig");
pub const elc_dispatch = @import("elc_dispatch.zig");
pub const event_sink = @import("event_sink.zig");
pub const external = @import("external/external.zig");
pub const frame_capture = @import("frame_capture.zig");
pub const frame_tap = @import("frame_tap.zig");
pub const i2c = @import("i2c.zig");
pub const image = @import("image.zig");
pub const net = @import("net.zig");
pub const panels = @import("panels.zig");
pub const parts_manifest = @import("parts_manifest.zig");
pub const periph_ext = @import("periph_ext.zig");
pub const plug = @import("plug.zig");
pub const profile = @import("profile.zig");
pub const quiet_due = @import("quiet_due.zig");
pub const registry = @import("registry.zig");
pub const run_hook = @import("run_hook.zig");
pub const sizing = @import("sizing.zig");
pub const snapshot = @import("snapshot.zig");
pub const switches = @import("switches.zig");
pub const usb = @import("usb/usb.zig");
pub const vendor = @import("vendor.zig");
pub const wiring = @import("wiring.zig");

pub const BoardRegistry = registry.BoardRegistry;
pub const CustomPart = custom_part.CustomPart;

test {
    std.testing.refAllDecls(@This());
}
