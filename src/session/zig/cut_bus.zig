//! Observe SysTick stores while retaining the existing bus capabilities.
const bus = @import("ra8_chip").core.cpu.bus;
const Cut = @import("ra8_chip").core.cpu.cpu.systick_cut.Cut;

pub const CutBus = struct {
    inner: bus.Bus,
    cut: *Cut,

    pub fn view(self: *CutBus) bus.Bus {
        return .{
            .ctx = self,
            .vtable = &.{
                .read = read,
                .write = write,
                .latch = latch,
                .repeat = repeat,
                .peek = peek,
                .allowsExec = allowsExec,
                .touchesPeriph = touchesPeriph,
            },
            .lines = self.inner.lines,
            .register_state = self.inner.register_state,
            .miss = self.inner.miss,
            .tally = self.inner.tally,
        };
    }

    fn read(context: *anyopaque, address: u32, into: []u8) bus.Error!void {
        const self: *CutBus = @ptrCast(@alignCast(context));
        return self.inner.read(address, into);
    }

    fn write(context: *anyopaque, address: u32, bytes: []const u8) bus.Error!void {
        const self: *CutBus = @ptrCast(@alignCast(context));
        try self.cut.see(self.inner, address, bytes);
        return self.inner.write(address, bytes);
    }

    fn latch(context: *anyopaque, address: u32, bits: u32) bus.Error!void {
        const self: *CutBus = @ptrCast(@alignCast(context));
        return self.inner.latch(address, bits);
    }

    fn repeat(context: *anyopaque, address: u32, len: usize, times: u64) bool {
        const self: *CutBus = @ptrCast(@alignCast(context));
        return self.inner.repeat(address, len, times);
    }

    fn peek(context: *anyopaque, address: u32, into: []u8) bool {
        const self: *CutBus = @ptrCast(@alignCast(context));
        return self.inner.peek(address, into);
    }

    fn allowsExec(context: *anyopaque, address: u32, len: usize) bool {
        const self: *CutBus = @ptrCast(@alignCast(context));
        return self.inner.allowsExec(address, len);
    }

    fn touchesPeriph(context: *anyopaque, address: u32, len: usize) ?bool {
        const self: *CutBus = @ptrCast(@alignCast(context));
        return self.inner.touchesPeriph(address, len);
    }
};

test "cut_bus view forwards all bus operations and preserves metadata" {
    var fake: FakeInnerBus = .{};
    var cut: Cut = .{};
    var cb: CutBus = .{ .inner = fake.asBus(), .cut = &cut };
    const v = cb.view();
    try v.write(0x2200_0000, &.{ 0xAB, 0xCD });
    var out: [2]u8 = .{ 0, 0 };
    try v.read(0x2200_0000, &out);
    try std.testing.expectEqualSlices(u8, &.{ 0xAB, 0xCD }, &out);
    try v.latch(0xE000_E100, 0x55);
    try std.testing.expectEqual(@as(u32, 0x55), fake.last_latch);
    try std.testing.expect(v.repeat(0x2200_0000, 4, 2));
    var peeked: [2]u8 = .{ 0, 0 };
    try std.testing.expect(v.peek(0x2200_0000, &peeked));
    try std.testing.expectEqualSlices(u8, &.{ 0xAB, 0xCD }, &peeked);
    try std.testing.expect(v.allowsExec(0x0200_0000, 4));
    try std.testing.expectEqual(@as(?bool, false), v.touchesPeriph(0x2200_0000, 4));
}

const std = @import("std");

const FakeInnerBus = struct {
    buf: [8]u8 = @splat(0),
    last_latch: u32 = 0,

    fn asBus(self: *FakeInnerBus) bus.Bus {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: bus.Bus.VTable = .{
        .read = readFn,
        .write = writeFn,
        .latch = latchFn,
        .repeat = repeatFn,
        .peek = peekFn,
        .allowsExec = allowsExecFn,
        .touchesPeriph = touchesPeriphFn,
    };

    fn readFn(ctx: *anyopaque, _: u32, into: []u8) bus.Error!void {
        const self: *FakeInnerBus = @ptrCast(@alignCast(ctx));
        @memcpy(into, self.buf[0..into.len]);
    }

    fn writeFn(ctx: *anyopaque, _: u32, bytes: []const u8) bus.Error!void {
        const self: *FakeInnerBus = @ptrCast(@alignCast(ctx));
        @memcpy(self.buf[0..bytes.len], bytes);
    }

    fn latchFn(ctx: *anyopaque, _: u32, bits: u32) bus.Error!void {
        const self: *FakeInnerBus = @ptrCast(@alignCast(ctx));
        self.last_latch = bits;
    }

    fn repeatFn(_: *anyopaque, _: u32, _: usize, _: u64) bool {
        return true;
    }

    fn peekFn(ctx: *anyopaque, _: u32, into: []u8) bool {
        const self: *FakeInnerBus = @ptrCast(@alignCast(ctx));
        @memcpy(into, self.buf[0..into.len]);
        return true;
    }

    fn allowsExecFn(_: *anyopaque, _: u32, _: usize) bool {
        return true;
    }

    fn touchesPeriphFn(_: *anyopaque, _: u32, _: usize) ?bool {
        return false;
    }
};
