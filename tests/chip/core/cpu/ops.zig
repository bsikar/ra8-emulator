//! Covers src/chip/core/cpu/ops.zig: pulls in the test file for every instruction
//! group under src/chip/core/cpu/ops/, so tests/all.zig carries one line for
//! all of them.

test {
    _ = @import("ops/security_round_trip.zig");
    _ = @import("ops/nsc_fp_callee.zig");
    _ = @import("ops/mve_lob_tp_loop.zig");
    _ = @import("ops/mve_lob_tp_exception.zig");
    _ = @import("ops/mve_float_complex_ops.zig");
    _ = @import("ops/hx6538_mve_parity.zig");
}
