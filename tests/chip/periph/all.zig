//! The peripheral tests, listed in one place so tests/all.zig carries a
//! single line for them (RA8EMU-63). Every file under tests/chip/periph/ is reached
//! from here, directly or through a file listed here.
test {
    _ = @import("bytelanes.zig");
    _ = @import("dtc/arm_disarm.zig");
    _ = @import("dtc/core.zig");
    _ = @import("eth/all.zig");
    _ = @import("glcdc/event.zig");
    _ = @import("gpio/pins.zig");
    _ = @import("time/all.zig");
    _ = @import("i3c/i3c.zig");
    _ = @import("npu/all.zig");
    _ = @import("rsip.zig");
    _ = @import("riic/ack.zig");
    _ = @import("riic/restart.zig");
    _ = @import("riic/stop.zig");
    _ = @import("riic/riic.zig");
    _ = @import("riic/held.zig");
    _ = @import("sdhi/fifo.zig");
    _ = @import("sdhi/sdhi.zig");
    _ = @import("usbhs/dfifo.zig");
    _ = @import("usbhs/hold.zig");
    _ = @import("usbhs/storage.zig");
    _ = @import("usbhs/xfer/xfer.zig");
    _ = @import("usbhs/xfer_summary.zig");
    _ = @import("xspi/xspi.zig");
    _ = @import("xspi/reset.zig");
    _ = @import("icu/pin_irq.zig");
    _ = @import("sci/input.zig");
    _ = @import("usbhs/xfer/loop.zig");
    _ = @import("rtt/multi_mcu.zig");
    _ = @import("target_model_parity.zig");
    _ = @import("parity_suite.zig");
}
