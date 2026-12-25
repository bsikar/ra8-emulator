//! The NOR part on the far side of XSPI0's manual-command engine. The chip
//! owns this contract: the part (src/components/nor_flash) implements it and
//! the board plugs it in, so this block never imports a part.
pub const Nor = struct {
    context: *anyopaque,
    vtable: *const VTable,
    /// The part's page: a program's address counter wraps inside it.
    page_len: u32,

    pub const VTable = struct {
        capacityFn: *const fn (*const anyopaque) u32,
        jedecWordFn: *const fn (*const anyopaque) u24,
        byteFn: *const fn (*const anyopaque, u32) u8,
        /// False when the part could not find room to hold the program.
        programFn: *const fn (*anyopaque, u32, u8) bool,
        eraseFn: *const fn (*anyopaque, u32) void,
    };

    pub fn capacity(self: Nor) u32 {
        return self.vtable.capacityFn(self.context);
    }

    pub fn jedecWord(self: Nor) u24 {
        return self.vtable.jedecWordFn(self.context);
    }

    pub fn byte(self: Nor, address: u32) u8 {
        return self.vtable.byteFn(self.context, address);
    }

    pub fn program(self: Nor, address: u32, value: u8) bool {
        return self.vtable.programFn(self.context, address, value);
    }

    /// Erase the sector the address falls in.
    pub fn erase(self: Nor, address: u32) void {
        self.vtable.eraseFn(self.context, address);
    }

    /// Whether `len` bytes from `address` are all on the part.
    pub fn holds(self: Nor, address: u32, len: u32) bool {
        return @as(u64, address) + len <= self.capacity();
    }

    /// Where the index-th byte of a program starting at `address` lands.
    pub fn programStep(self: Nor, address: u32, index: u32) u32 {
        const page = address & ~(self.page_len - 1);
        return page + ((address +% index) % self.page_len);
    }

    pub fn crossesPage(self: Nor, address: u32, len: u32) bool {
        if (len == 0) return false;
        return @as(u64, address % self.page_len) + len > self.page_len;
    }
};

test "xspi nor forwards vtable calls and enforces capacity bounds without u32 overflow" {
    var fake: FakeNor = .{};
    const dev = fake.nor();
    try std.testing.expectEqual(@as(u32, 4096), dev.capacity());
    try std.testing.expectEqual(@as(u24, 0xEF4018), dev.jedecWord());
    try std.testing.expect(dev.program(16, 0x5A));
    try std.testing.expectEqual(@as(u8, 0x5A), dev.byte(16));
    dev.erase(16);
    try std.testing.expectEqual(@as(u8, 0xFF), dev.byte(16));
    try std.testing.expect(dev.holds(4092, 4));
    try std.testing.expect(!dev.holds(4093, 4));
    try std.testing.expect(!dev.holds(std.math.maxInt(u32), 1));
}

test "xspi nor programStep wraps within page and crossesPage handles boundaries safely" {
    var fake: FakeNor = .{};
    const dev = fake.nor();
    try std.testing.expectEqual(@as(u32, 0x1FE), dev.programStep(0x1FE, 0));
    try std.testing.expectEqual(@as(u32, 0x1FF), dev.programStep(0x1FE, 1));
    try std.testing.expectEqual(@as(u32, 0x100), dev.programStep(0x1FE, 2));
    try std.testing.expectEqual(@as(u32, 0x101), dev.programStep(0x1FE, 3));
    try std.testing.expect(!dev.crossesPage(0x1FF, 0));
    try std.testing.expect(!dev.crossesPage(0x100, 256));
    try std.testing.expect(dev.crossesPage(0x101, 256));
    try std.testing.expect(dev.crossesPage(1, std.math.maxInt(u32)));
}

const std = @import("std");

const FakeNor = struct {
    mem: [4096]u8 = @splat(0xFF),

    fn nor(self: *FakeNor) Nor {
        return .{ .context = self, .vtable = &vtable, .page_len = 256 };
    }

    const vtable: Nor.VTable = .{
        .capacityFn = capFn,
        .jedecWordFn = jedecFn,
        .byteFn = byteFn,
        .programFn = progFn,
        .eraseFn = eraseFn,
    };

    fn capFn(_: *const anyopaque) u32 {
        return 4096;
    }

    fn jedecFn(_: *const anyopaque) u24 {
        return 0xEF4018;
    }

    fn byteFn(ctx: *const anyopaque, addr: u32) u8 {
        const self: *const FakeNor = @ptrCast(@alignCast(ctx));
        return self.mem[addr];
    }

    fn progFn(ctx: *anyopaque, addr: u32, val: u8) bool {
        const self: *FakeNor = @ptrCast(@alignCast(ctx));
        self.mem[addr] &= val;
        return true;
    }

    fn eraseFn(ctx: *anyopaque, _: u32) void {
        const self: *FakeNor = @ptrCast(@alignCast(ctx));
        @memset(&self.mem, 0xFF);
    }
};
