//! PVD field-write gates: FSAMP under a running digital filter (HUM Ch 8.2.4,
//! Ch 8.2.5) and PVDLVL/PVDE write rules on PVDmCMPCR (HUM Ch 8.2.2 p 303).
//!
//! FSAMP can only be modified while DFDIS = 1 (the DFDIS bit standing before
//! the store, not the one the store carries). A read-modify-write that keeps
//! FSAMP unchanged is never a refusal.
//!
//! PVDmCMPCR.PVDLVL can only be modified to a valid HUM Table 8.2 encoding
//! (0x03..0x0F; 0x00 and other reserved encodings are prohibited), can only be
//! changed while PVDE = 0, and must never be changed in the same write as PVDE.
const regs = @import("regs.zig");

/// Result of validating a candidate store to PVDmCMPCR / PVDnCMPCR.
pub const CompareVerdict = enum {
    accepted,
    prohibited_level,
    locked_compare,
};

/// The refusals, counted per block.
pub const Locked = struct {
    /// FSAMP changes dropped because the digital filter was still running.
    filters: u32 = 0,
    /// PVDLVL changes dropped because PVDE was set or changed simultaneously.
    levels: u32 = 0,

    pub fn quiet(self: *const Locked) bool {
        return self.filters == 0 and self.levels == 0;
    }

    /// What a store to PVDmCR0 actually lands.
    pub fn filter(self: *Locked, current: u8, value: u8) u8 {
        if (current & regs.control.dfdis != 0) return value;
        if (value & regs.control.fsamp == current & regs.control.fsamp) return value;
        self.filters +%= 1;
        return (value & ~regs.control.fsamp) | (current & regs.control.fsamp);
    }

    /// Validate a store to PVDmCMPCR / PVDnCMPCR (HUM Ch 8.2.2 p 303).
    pub fn compare(self: *Locked, current: u8, value: u8) CompareVerdict {
        const masked = value & (regs.compare.level | regs.compare.enable);
        const cur_lvl = current & regs.compare.level;
        const new_lvl = masked & regs.compare.level;
        const cur_en = current & regs.compare.enable;
        const new_en = masked & regs.compare.enable;
        if (regs.detectVoltage(new_lvl) == null) return .prohibited_level;
        const lvl_changed = new_lvl != cur_lvl;
        const en_changed = new_en != cur_en;
        if (lvl_changed and (en_changed or cur_en != 0)) {
            self.levels +%= 1;
            return .locked_compare;
        }
        return .accepted;
    }
};
