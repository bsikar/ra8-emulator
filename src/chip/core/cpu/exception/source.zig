//! Where the core learns what is pending. The core decides whether to take
//! it; the source is told what was taken and what returned so it can keep
//! the pending and active bits the firmware reads. In a full run that is the
//! NVIC model (nvic_source.zig); in a test, whatever the test needs.
const std = @import("std");

const bus = @import("../bus.zig");
const Entry = @import("active.zig").Entry;

const Fake_mod = @import("test_fake_source.zig");
const fixture = @import("test_ram.zig");

pub const Source = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        winner: *const fn (ctx: *anyopaque, through: bus.Bus) bus.Error!?Entry,
        taken: *const fn (ctx: *anyopaque, through: bus.Bus, number: u9) bus.Error!void,
        returned: *const fn (ctx: *anyopaque, through: bus.Bus, number: u9) bus.Error!void,
    };

    /// The most urgent pending, enabled exception, or null.
    pub fn winner(self: Source, through: bus.Bus) bus.Error!?Entry {
        return self.vtable.winner(self.ctx, through);
    }

    pub fn taken(self: Source, through: bus.Bus, number: u9) bus.Error!void {
        return self.vtable.taken(self.ctx, through, number);
    }

    pub fn returned(self: Source, through: bus.Bus, number: u9) bus.Error!void {
        return self.vtable.returned(self.ctx, through, number);
    }
};

const Fake = Fake_mod.Fake;

test "a source forwards each question to what it wraps" {
    var ram: fixture.Ram = .{};
    var fake: Fake = .{ .pending = .{ .number = 14, .priority = 0xFF } };
    const source = fake.source();
    try std.testing.expectEqual(@as(u9, 14), (try source.winner(ram.view())).?.number);
    try source.taken(ram.view(), 14);
    try source.returned(ram.view(), 14);
    try std.testing.expectEqual(@as(u32, 1), fake.taken);
    try std.testing.expectEqual(@as(?u9, 14), fake.last_returned);
    try std.testing.expect((try source.winner(ram.view())) == null);
}
