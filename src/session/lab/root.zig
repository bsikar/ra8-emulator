//! Virtual Lab backend: PCAP-NG, logic/VCD/Sigrok, multi-board cluster,
//! virtual network fabrics, programmable link impairment, and audio PCM ring
//! (RA8EMU-1453, 1454, 1456..1460, ADR 0004 D20).
//!
//! Pure in-memory / `*std.Io.Writer` implementation with zero host file I/O.
const std = @import("std");

pub const audio_ring = @import("audio_ring.zig");
pub const ble_air = @import("ble_air.zig");
pub const canfd_bus = @import("canfd_bus.zig");
pub const cluster = @import("cluster.zig");
pub const eth_switch = @import("eth_switch.zig");
pub const impairment = @import("impairment.zig");
pub const logic = @import("logic.zig");
pub const pcapng = @import("pcapng.zig");
pub const sigrok = @import("sigrok.zig");
pub const uart_cross = @import("uart_cross.zig");
pub const vcd = @import("vcd.zig");

const e2e_tests = @import("e2e_tests.zig");

test {
    std.testing.refAllDecls(@This());
    _ = e2e_tests;
}
