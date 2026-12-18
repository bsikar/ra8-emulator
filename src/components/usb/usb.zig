//! usb: the files of src/components/usb/.

pub const echo = @import("echo/device.zig");
pub const loop_cable = @import("loop_cable/cable.zig");
pub const stick = @import("stick/stick.zig");

test {
    _ = echo;
    _ = loop_cable;
    _ = stick;
}
