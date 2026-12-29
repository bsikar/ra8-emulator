//! Bounded fan-out registry for GPIO port-change observers (RA8EMU-1594).
//!
//! Multiple board/companion models (e.g. ESP32-C6 sideband + CustomPart IC
//! monitors) observe GPIO ports simultaneously without silently clobbering
//! earlier registrations.
const std = @import("std");

pub const max_observers: usize = 8;
pub const Error = error{ObserversFull};

/// Fixed-capacity fan-out registry parameterized by the observed GPIO type.
pub fn Registry(comptime Target: type) type {
    return struct {
        const Self = @This();

        pub const Observer = struct {
            context: *anyopaque,
            changedFn: *const fn (*anyopaque, *Target, u8) void,
        };

        slots: [max_observers]?Observer = @splat(null),

        pub fn add(self: *Self, observer: Observer) Error!void {
            for (self.slots) |slot| {
                const held = slot orelse continue;
                if (held.context == observer.context and held.changedFn == observer.changedFn) return;
            }
            for (&self.slots) |*slot| {
                if (slot.* == null) {
                    slot.* = observer;
                    return;
                }
            }
            return Error.ObserversFull;
        }

        pub fn remove(
            self: *Self,
            context: *anyopaque,
            changedFn: *const fn (*anyopaque, *Target, u8) void,
        ) bool {
            for (&self.slots) |*slot| {
                const held = slot orelse continue;
                if (held.context == context and held.changedFn == changedFn) {
                    slot.* = null;
                    return true;
                }
            }
            return false;
        }

        pub fn contains(
            self: *const Self,
            context: *anyopaque,
            changedFn: *const fn (*anyopaque, *Target, u8) void,
        ) bool {
            for (self.slots) |slot| {
                const held = slot orelse continue;
                if (held.context == context and held.changedFn == changedFn) return true;
            }
            return false;
        }

        pub fn first(self: *const Self) ?Observer {
            for (self.slots) |slot| {
                if (slot) |held| return held;
            }
            return null;
        }

        pub fn count(self: *const Self) usize {
            var n: usize = 0;
            for (self.slots) |slot| {
                if (slot != null) n += 1;
            }
            return n;
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.first() == null;
        }

        pub fn clear(self: *Self) void {
            self.slots = @splat(null);
        }

        pub fn notify(self: *const Self, target: *Target, port: u8) void {
            for (self.slots) |slot| {
                if (slot) |held| held.changedFn(held.context, target, port);
            }
        }
    };
}

test "Registry dispatches to multiple observers, deduplicates, removes, and errors when full" {
    const Dummy = struct { value: u8 = 0 };
    const Reg = Registry(Dummy);
    const Sink = struct {
        hits: u32 = 0,
        last_port: u8 = 0,
        fn changed(ctx: *anyopaque, _: *Dummy, port: u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.hits += 1;
            self.last_port = port;
        }
    };

    var reg: Reg = .{};
    var dummy: Dummy = .{};
    var sinks: [max_observers + 1]Sink = @splat(.{});

    try std.testing.expect(reg.isEmpty());
    try reg.add(.{ .context = &sinks[0], .changedFn = Sink.changed });
    try reg.add(.{ .context = &sinks[0], .changedFn = Sink.changed });
    try std.testing.expectEqual(@as(usize, 1), reg.count());

    for (1..max_observers) |i| {
        try reg.add(.{ .context = &sinks[i], .changedFn = Sink.changed });
    }
    try std.testing.expectEqual(max_observers, reg.count());
    try std.testing.expectError(
        Error.ObserversFull,
        reg.add(.{ .context = &sinks[max_observers], .changedFn = Sink.changed }),
    );

    reg.notify(&dummy, 6);
    for (sinks[0..max_observers]) |s| {
        try std.testing.expectEqual(@as(u32, 1), s.hits);
        try std.testing.expectEqual(@as(u8, 6), s.last_port);
    }
    try std.testing.expectEqual(@as(u32, 0), sinks[max_observers].hits);

    try std.testing.expect(reg.remove(&sinks[0], Sink.changed));
    try std.testing.expect(!reg.contains(&sinks[0], Sink.changed));
    try reg.add(.{ .context = &sinks[max_observers], .changedFn = Sink.changed });
    reg.notify(&dummy, 3);
    try std.testing.expectEqual(@as(u32, 1), sinks[0].hits);
    try std.testing.expectEqual(@as(u32, 1), sinks[max_observers].hits);
}
