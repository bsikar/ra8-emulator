//! The Zig core's own memory (RA8EMU-480/485), one import for src/root.zig.
pub const code_mram = @import("code_mram.zig");
pub const external_port = @import("external_port.zig");
pub const extra = @import("extra.zig");
pub const guest = @import("guest/guest.zig");
pub const initiator = @import("initiator.zig");
pub const load = @import("load.zig");
pub const memory_bus = @import("bus.zig");
pub const observer = @import("observer.zig");
pub const sram_ecc = @import("sram_ecc.zig");
pub const store = @import("store.zig");
pub const tlb = @import("tlb.zig");

test {
    _ = load;
    _ = extra;
    _ = guest;
    _ = initiator;
    _ = memory_bus;
    _ = tlb;
}
