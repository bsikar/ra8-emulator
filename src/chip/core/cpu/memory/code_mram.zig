//! Code-MRAM guest write-gate hook: gates guest stores (`initiator != .none`)
//! targeting the Code-MRAM / flash region on the controller's `MRCPC*` and
//! `MRCBPROT*` state while preserving ELF loader (`program`) and debugger
//! (`.none` / `rawWrite`) writes (RA8EMU-1765).
const Initiator = @import("initiator.zig").Initiator;

pub const Hook = struct {
    context: *anyopaque,
    allowWrite: *const fn (context: *anyopaque, initiator: Initiator, address: u32, len: usize) bool,
};

pub fn allowWrite(store: anytype, initiator: Initiator, base: u32, address: u32, len: usize) bool {
    if (initiator == .none or base != store.map_desc.flashBase()) return true;
    const h = store.codeMram() orelse return true;
    return h.allowWrite(h.context, initiator, address, len);
}
