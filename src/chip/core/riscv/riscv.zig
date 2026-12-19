//! Standalone RISC-V RV32IMC co-processor core, ESP32-C6 transport model,
//! synchronized dual-ISA co-simulator, and ISA conformance suite
//! (RA8EMU-1466..1468, RA8EMU-1470).
pub const arch_test = @import("arch_test.zig");
pub const bus = @import("bus.zig");
pub const cosim = @import("cosim.zig");
pub const cpu = @import("cpu.zig");
pub const csr = @import("csr.zig");
pub const decode_c = @import("decode_c.zig");
pub const esp32c6 = @import("esp32c6.zig");
pub const exec_m = @import("exec_m.zig");

test {
    _ = bus;
    _ = csr;
    _ = decode_c;
    _ = exec_m;
    _ = cpu;
    _ = esp32c6;
    _ = cosim;
    _ = arch_test;
}
