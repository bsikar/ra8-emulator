//! Armv8-M NMI pending/clear helpers for SCB.ICSR.NMIPENDSET/NMIPENDCLR.
const candidates = @import("../candidate.zig");
const memmap = @import("../../core/memmap.zig");

/// Architectural exception number for NMI.
pub const number: u16 = 2;

/// SCB.ICSR bit 31 (NMIPENDSET) and bit 30 (NMIPENDCLR).
pub const icsr_pendset: u32 = 1 << 31;
pub const icsr_pendclr: u32 = 1 << 30;

/// Return NMI as a candidate when SCB.ICSR.NMIPENDSET is set.
pub fn pending(core: anytype) !?candidates.Candidate {
    const icsr = try core.readWord(memmap.scb.icsr);
    if (icsr & icsr_pendset == 0) return null;
    return .{ .number = number, .priority = 0 };
}

/// Clear SCB.ICSR.NMIPENDSET when NMI is taken.
pub fn clear(core: anytype) !void {
    const icsr = try core.readWord(memmap.scb.icsr);
    if (icsr & icsr_pendset != 0) try core.writeWord(memmap.scb.icsr, icsr & ~icsr_pendset);
}
