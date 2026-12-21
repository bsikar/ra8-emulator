//! Deferred ICCR2.SP stop requests (HUM Ch 39.3.4, p 2400).
//!
//! A STOP requested while a receive byte is still staged or ICMR3.WAIT is held
//! is deferred until the last hold clears (clearing WAIT drops the bus). With
//! nothing holding it, STOP completes immediately.
pub const Stop = struct {
    /// A condition asked for and not yet fired.
    pending: bool = false,

    /// Stops that had to wait for the frame to finish. dev fired every one
    /// of them early.
    deferred: u32 = 0,

    /// Take the request. Answers true when the condition has to wait, so the
    /// caller leaves the transaction open.
    pub fn request(self: *Stop, held: bool) bool {
        if (!held) return false;
        self.pending = true;
        self.deferred +%= 1;
        return true;
    }

    /// Answers true on the access that lets a waiting condition fire.
    pub fn release(self: *Stop, held: bool) bool {
        if (!self.pending or held) return false;
        self.pending = false;
        return true;
    }

    pub fn clear(self: *Stop) void {
        self.pending = false;
    }

    pub fn quiet(self: *const Stop) bool {
        return self.deferred == 0;
    }
};
