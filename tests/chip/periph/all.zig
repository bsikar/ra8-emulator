//! The peripheral tests, listed in one place so tests/all.zig carries a
//! single line for them (RA8EMU-63). Every file under tests/chip/periph/ is reached
//! from here, directly or through a file listed here.
test {
    _ = @import("bytelanes_test.zig");
    _ = @import("dtc/arm_disarm_test.zig");
    _ = @import("dtc/core_test.zig");
    _ = @import("eth/all.zig");
    _ = @import("glcdc/event_test.zig");
    _ = @import("gpio/pins_test.zig");
    _ = @import("time/all.zig");
    _ = @import("i3c/held_test.zig");
    _ = @import("i3c/i3c_test.zig");
    _ = @import("npu/all_test.zig");
    _ = @import("rsip_test.zig");
    _ = @import("riic/ack_test.zig");
    _ = @import("riic/restart_test.zig");
    _ = @import("riic/stop_test.zig");
    _ = @import("riic/riic_test.zig");
    _ = @import("riic/held_test.zig");
    _ = @import("sdhi/fifo_test.zig");
    _ = @import("sdhi/sdhi_test.zig");
    _ = @import("usbhs/dfifo_test.zig");
    _ = @import("usbhs/hold_test.zig");
    _ = @import("usbhs/storage_test.zig");
    _ = @import("usbhs/tail_test.zig");
    _ = @import("usbhs/xfer/xfer_test.zig");
    _ = @import("usbhs/xfer_summary_test.zig");
    _ = @import("xspi/xspi_test.zig");
    _ = @import("xspi/reset_test.zig");
    _ = @import("icu/pin_irq_test.zig");
    _ = @import("sci/input_test.zig");
    _ = @import("usbhs/xfer/loop_test.zig");
}
