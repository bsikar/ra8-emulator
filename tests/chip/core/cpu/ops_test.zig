//! Covers src/chip/core/cpu/ops.zig: pulls in the test file for every instruction
//! group under src/chip/core/cpu/ops/, so tests/all.zig carries one line for
//! all of them.

test {
    _ = @import("ops/security_round_trip_test.zig");
    _ = @import("ops/nsc_fp_callee_test.zig");
    _ = @import("ops/mve_lob_tp_loop_test.zig");
    _ = @import("ops/mve_lob_tp_exception_test.zig");
    _ = @import("ops/mve_float_complex_ops_test.zig");
    _ = @import("ops/hx6538_mve_parity_test.zig");
}
