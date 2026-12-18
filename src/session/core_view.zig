//! One core as the debugger reads it (RA8EMU-105): the Zig core behind
//! src/session/zig/core.zig. The session and its views read registers and
//! memory through this. The union has one arm, so a second kind of core can join without touching the callers.
const std = @import("std");

const bus = @import("ra8_chip").core.cpu.bus;
pub const Cortex = @import("ra8_chip").core.cpu.cortex.Cortex;
const test_ra8_chip = @import("ra8_chip");
const zig_core = @import("zig/core.zig");

/// Only memory can fail: the Zig core's register file always answers.
pub const Error = bus.Error;

pub const View = union(enum) {
    zig: zig_core.ZigCore,

    pub fn register(self: View, which: Cortex) Error!u32 {
        return switch (self) {
            .zig => |core| core.register(which),
        };
    }

    pub fn stack(self: View) zig_core.StackMarks {
        return switch (self) {
            .zig => |core| core.stack(),
        };
    }

    pub fn setRegister(self: View, which: Cortex, value: u32) Error!void {
        switch (self) {
            .zig => |core| core.setRegister(which, value),
        }
    }

    pub fn read(self: View, address: u32, into: []u8) Error!void {
        return switch (self) {
            .zig => |core| core.read(address, into),
        };
    }

    pub fn readWord(self: View, address: u32) Error!u32 {
        return switch (self) {
            .zig => |core| core.readWord(address),
        };
    }

    pub fn write(self: View, address: u32, bytes: []const u8) Error!void {
        return switch (self) {
            .zig => |core| core.write(address, bytes),
        };
    }
};

const test_self = @This();

const test_bus = test_ra8_chip.core.cpu.bus;
const Cpu = test_ra8_chip.core.cpu.cpu.Cpu;
const test_View = test_self.View;

/// 64 bytes of RAM at address 0, the vector table first.
const Ram = struct {
    bytes: [64]u8 = @splat(0),

    fn view(self: *Ram) test_bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) test_bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        if (address + into.len > self.bytes.len) return test_bus.Error.Unmapped;
        @memcpy(into, self.bytes[address..][0..into.len]);
    }

    fn write(ctx: *anyopaque, address: u32, from: []const u8) test_bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        if (address + from.len > self.bytes.len) return test_bus.Error.Unmapped;
        @memcpy(self.bytes[address..][0..from.len], from);
    }
};

/// Write a register and a word, then read both back, through `view`.
fn roundTrip(view: test_View, address: u32) !void {
    try view.setRegister(.r4, 0xCAFE_F00D);
    try std.testing.expectEqual(@as(u32, 0xCAFE_F00D), try view.register(.r4));
    try view.write(address, &[_]u8{ 0x78, 0x56, 0x34, 0x12 });
    try std.testing.expectEqual(@as(u32, 0x1234_5678), try view.readWord(address));
    var bytes: [2]u8 = undefined;
    try view.read(address + 2, &bytes);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x34, 0x12 }, &bytes);
}

test "the Zig core reads and writes through the view" {
    var memory: Ram = .{};
    var cpu: Cpu = .{ .bus = memory.view() };
    try roundTrip(.{ .zig = .{ .cpu = &cpu } }, 0x20);
    try std.testing.expectEqual(@as(u32, 0xCAFE_F00D), cpu.regs.low[4]);
}

test "an unmapped read is an error on the Zig core" {
    var memory: Ram = .{};
    var cpu: Cpu = .{ .bus = memory.view() };
    const view: test_View = .{ .zig = .{ .cpu = &cpu } };
    try std.testing.expectError(test_bus.Error.Unmapped, view.readWord(0x1000));
}

test {
    _ = zig_core;
}
