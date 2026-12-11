//! SRAM ECC memory-interception hook for bypass-mode 8-bit syndrome access
//! and error-check reads without slowing down normal DirectMemory traffic.
const Initiator = @import("initiator.zig").Initiator;

pub const Hook = struct {
    context: *anyopaque,
    active: *const bool,
    onRead: *const fn (context: *anyopaque, sram_bytes: []const u8, offset: usize, into: []u8) bool,
    onWrite: *const fn (context: *anyopaque, sram_bytes: []const u8, offset: usize, bytes: []const u8) bool,
};

pub fn onRead(store: anytype, initiator: Initiator, base: u32, offset: usize, into: []u8) bool {
    if (initiator == .none or base != store.map_desc.sramBase()) return false;
    const h = store.sramEcc() orelse return false;
    if (!h.active.*) return false;
    const backing = store.region(base) orelse return false;
    return h.onRead(h.context, backing, offset, into);
}

pub fn onWrite(store: anytype, initiator: Initiator, base: u32, offset: usize, data: []const u8) bool {
    if (initiator == .none or base != store.map_desc.sramBase()) return false;
    const h = store.sramEcc() orelse return false;
    if (!h.active.*) return false;
    const backing = store.region(base) orelse return false;
    return h.onWrite(h.context, backing, offset, data);
}
