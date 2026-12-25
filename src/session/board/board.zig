//! board: the files of src/session/board/.

pub const attachment_graph = @import("attachment_graph.zig");
pub const boundary = @import("boundary.zig");
pub const camera = @import("camera.zig");
pub const core_stream = @import("core_stream.zig");
pub const display = @import("display.zig");
pub const events = @import("events.zig");
pub const faults = @import("faults/faults.zig");
pub const leds = @import("leds.zig");
pub const plug = @import("plug.zig");
pub const recorded_c6 = @import("recorded_c6.zig");
pub const recorded_camera = @import("recorded_camera.zig");
pub const recorded_usbip = @import("recorded_usbip.zig");
pub const rtc = @import("rtc.zig");
pub const schedule = @import("schedule.zig");
pub const speed = @import("speed.zig");
pub const state = @import("state.zig");

test {
    _ = attachment_graph;
    _ = boundary;
    _ = camera;
    _ = events;
    _ = plug;
    _ = state;
}
