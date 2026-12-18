//! The NPU share of the test root: every test file under tests/chip/periph/npu/,
//! pulled in by tests/all.zig.
test {
    _ = @import("vela/dma_test.zig");
    _ = @import("vela/hx6538_conv_parity_test.zig");
    _ = @import("vela/hx6538_elem_parity_test.zig");
    _ = @import("vela/hx6538_pool_parity_test.zig");
    _ = @import("vela/ra8p1_npub_test.zig");
}
