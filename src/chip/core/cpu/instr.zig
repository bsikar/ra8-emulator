//! One fetched Thumb instruction: where it sits, its halfwords and its width.
const std = @import("std");

const bus = @import("bus.zig");

const chip_root = @import("../../root.zig");

pub const Instr = struct {
    address: u32,
    hw1: u16,
    /// The second halfword of a 32-bit encoding; zero for a 16-bit one.
    hw2: u16 = 0,
    /// 2 or 4 bytes.
    size: u32,

    /// Whether a first halfword opens a 32-bit encoding: bits [15:11] are
    /// 0b11101, 0b11110 or 0b11111.
    pub fn isWide(hw1: u16) bool {
        return (hw1 >> 11) >= 0b11101;
    }

    /// Fetch the instruction at `address`, reading the second halfword only
    /// when the first one says there is one.
    pub fn fetch(from: bus.Bus, address: u32) bus.Error!Instr {
        const hw1 = try from.fetchHalf(address);
        if (!isWide(hw1)) return .{ .address = address, .hw1 = hw1, .size = 2 };
        const hw2 = try from.fetchHalf(address +% 2);
        return .{ .address = address, .hw1 = hw1, .hw2 = hw2, .size = 4 };
    }

    /// `0x08001234: 0xf3af 0x8000`, the shape an unknown-encoding report and
    /// a lockstep divergence print an instruction in.
    pub fn format(self: Instr, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("0x{x:0>8}: 0x{x:0>4}", .{ self.address, self.hw1 });
        if (self.size == 4) try writer.print(" 0x{x:0>4}", .{self.hw2});
    }
};

const test_bus = chip_root.core.cpu.bus;

const Rom = struct {
    bytes: []const u8,

    fn view(self: *Rom) test_bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) test_bus.Error!void {
        const self: *Rom = @ptrCast(@alignCast(ctx));
        if (address + into.len > self.bytes.len) return test_bus.Error.Unmapped;
        @memcpy(into, self.bytes[address..][0..into.len]);
    }

    fn write(ctx: *anyopaque, address: u32, from: []const u8) test_bus.Error!void {
        _ = .{ ctx, address, from };
        return test_bus.Error.Unmapped;
    }
};

test "the top five bits pick the width" {
    try std.testing.expect(!Instr.isWide(0xBF00)); // nop
    try std.testing.expect(!Instr.isWide(0xE7FE)); // b .  (0b11100)
    try std.testing.expect(Instr.isWide(0xE92D)); // push.w (0b11101)
    try std.testing.expect(Instr.isWide(0xF3AF)); // nop.w (0b11110)
    try std.testing.expect(Instr.isWide(0xF8D0)); // ldr.w (0b11111)
}

test "fetch reads a second halfword only for a wide encoding" {
    // bf00 nop ; f3af 8000 nop.w
    var rom: Rom = .{ .bytes = &.{ 0x00, 0xBF, 0xAF, 0xF3, 0x00, 0x80 } };
    const narrow = try Instr.fetch(rom.view(), 0);
    try std.testing.expectEqual(@as(u32, 2), narrow.size);
    const wide = try Instr.fetch(rom.view(), 2);
    try std.testing.expectEqual(@as(u32, 4), wide.size);
    try std.testing.expectEqual(@as(u16, 0x8000), wide.hw2);
    // A wide first halfword at the end of memory has nothing to pair with.
    var cut: Rom = .{ .bytes = &.{ 0x00, 0xBF, 0xAF, 0xF3 } };
    try std.testing.expectError(test_bus.Error.Unmapped, Instr.fetch(cut.view(), 2));
}

test "an instruction prints its address and halfwords" {
    var buf: [64]u8 = undefined;
    const narrow: Instr = .{ .address = 0x0800_0010, .hw1 = 0xDE00, .size = 2 };
    try std.testing.expectEqualStrings("0x08000010: 0xde00", try std.fmt.bufPrint(&buf, "{f}", .{narrow}));
    const wide: Instr = .{ .address = 0x0800_0012, .hw1 = 0xF7F0, .hw2 = 0xA000, .size = 4 };
    try std.testing.expectEqualStrings("0x08000012: 0xf7f0 0xa000", try std.fmt.bufPrint(&buf, "{f}", .{wide}));
}
