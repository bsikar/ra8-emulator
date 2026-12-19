//! Freestanding `std.Io` adapter for `wasm32-freestanding` (RA8EMU-1445).
//!
//! Inherits `std.Io.failing` for all host OS syscalls (filesystem, sockets,
//! processes) and provides a deterministic host clock fed by JS via
//! `ra8_wasm_set_host_time_ns`.
const std = @import("std");

pub const ClockIo = struct {
    host_time_ns: u64 = 0,

    pub fn setHostTimeNs(self: *ClockIo, now_ns: u64) void {
        self.host_time_ns = now_ns;
    }

    pub fn hostTimeNs(self: *const ClockIo) u64 {
        return self.host_time_ns;
    }

    pub fn io(self: *ClockIo) std.Io {
        return .{
            .userdata = self,
            .vtable = &vtable,
        };
    }

    fn now(userdata: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
        const ptr = userdata orelse return .zero;
        const self: *const ClockIo = @ptrCast(@alignCast(ptr));
        return std.Io.Timestamp.fromNanoseconds(@as(i96, self.host_time_ns));
    }

    const vtable: std.Io.VTable = blk: {
        var vt = std.Io.failing.vtable.*;
        vt.now = now;
        break :blk vt;
    };
};

// --- tests ---

test "ClockIo reports host timestamps without host OS syscalls" {
    var clock: ClockIo = .{};
    try std.testing.expectEqual(@as(i96, 0), std.Io.Timestamp.now(clock.io(), .real).toNanoseconds());
    clock.setHostTimeNs(123_456_789);
    try std.testing.expectEqual(@as(i96, 123_456_789), std.Io.Timestamp.now(clock.io(), .real).toNanoseconds());
}
