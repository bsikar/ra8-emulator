//! An exception source an inline test sets by hand: one pending exception or
//! none, and a record of what the core took and returned from.
const bus = @import("../bus.zig");
const Entry = @import("active.zig").Entry;
const source_mod = @import("source.zig");

pub const Fake = struct {
    pending: ?Entry = null,
    taken: u32 = 0,
    returned: u32 = 0,
    last_returned: ?u9 = null,

    pub fn source(self: *Fake) source_mod.Source {
        return .{ .ctx = self, .vtable = &.{ .winner = winner, .taken = take, .returned = ret } };
    }

    fn winner(ctx: *anyopaque, _: bus.Bus) bus.Error!?Entry {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        return self.pending;
    }

    fn take(ctx: *anyopaque, _: bus.Bus, number: u9) bus.Error!void {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.taken += 1;
        if (self.pending) |p| {
            if (p.number == number) self.pending = null;
        }
    }

    fn ret(ctx: *anyopaque, _: bus.Bus, number: u9) bus.Error!void {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.returned += 1;
        self.last_returned = number;
    }
};
