//! ICMR3.ACKBT write protection (HUM Ch 39.2.5 Note 1, p 2376).
//!
//! ACKWP must already be set before the write that changes ACKBT (three
//! separate writes: enable, modify ACKBT, disable). Setting or clearing ACKBT
//! in the same write that sets ACKWP is refused and counted. Other ICMR3 bits
//! are unprotected.
const flag = @import("flags.zig");

pub const Ack = struct {
    /// Stores that tried to move ACKBT with ACKWP not yet in force.
    protected: u32 = 0,

    /// The byte ICMR3 actually takes. `held` is what the register read back
    /// before this access, so the enable it carries is the one already in
    /// force.
    pub fn apply(self: *Ack, held: u8, value: u8) u8 {
        const enabled = held & flag.icmr3.ackwp != 0;
        const moves = (held ^ value) & flag.icmr3.ackbt != 0;
        if (enabled or !moves) return value;
        self.protected +%= 1;
        return (value & ~flag.icmr3.ackbt) | (held & flag.icmr3.ackbt);
    }

    pub fn quiet(self: *const Ack) bool {
        return self.protected == 0;
    }
};
