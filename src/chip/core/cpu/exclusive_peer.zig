//! The global half of the exclusive monitor across the two cores
//! (RA8EMU-134). Each core's local monitor is its `Cpu.exclusive` tag. A
//! store either core makes into the aligned word the other core tagged
//! clears that tag, so the other core's next STREX fails, as the global
//! monitor does on silicon. CLREX, exception entry and return stay local.
const std = @import("std");

const Cpu = @import("cpu.zig").Cpu;

const chip_root = @import("../../root.zig");
const fixture = @import("exception/test_ram.zig");

/// The other core's local monitor, as one core's bus sees it.
pub const Peer = struct {
    tag: *?u32,

    /// A store of `len` bytes at `address` landed: clear the other core's
    /// tag when the store touches the word it covers.
    pub fn stored(self: Peer, address: u32, len: usize) void {
        const tagged = self.tag.* orelse return;
        const word: u64 = tagged & ~@as(u32, 3);
        const start: u64 = address;
        if (len > 0 and start < word + 4 and start +| len > word) self.tag.* = null;
    }
};

/// Make `a` and `b` watch each other's stores, on the buses they hold now.
pub fn pair(a: *Cpu, b: *Cpu) void {
    a.bus.peer = .{ .tag = &b.exclusive };
    b.bus.peer = .{ .tag = &a.exclusive };
}

/// Stop both cores watching: `a` is going away.
pub fn unpair(a: *Cpu, b: *Cpu) void {
    a.bus.peer = null;
    b.bus.peer = null;
}

const test_bus = chip_root.core.cpu.bus;

const exclusive_peer = @This();

const test_Cpu = chip_root.core.cpu.cpu.Cpu;

const Instr = chip_root.core.cpu.instr.Instr;

const ex = chip_root.core.cpu.ops.exclusive;

/// Shared SRAM both cores store into.
const Shared = struct {
    const base: u32 = 0x2200_0000;
    bytes: [64]u8 = @splat(0),

    fn view(self: *Shared) test_bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn span(self: *Shared, address: u32, len: usize) test_bus.Error![]u8 {
        if (address < base or address - base + len > self.bytes.len) return test_bus.Error.Unmapped;
        return self.bytes[address - base ..][0..len];
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) test_bus.Error!void {
        const self: *Shared = @ptrCast(@alignCast(ctx));
        @memcpy(into, try self.span(address, into.len));
    }

    fn write(ctx: *anyopaque, address: u32, from: []const u8) test_bus.Error!void {
        const self: *Shared = @ptrCast(@alignCast(ctx));
        @memcpy(try self.span(address, from.len), from);
    }
};

fn storedOver(tagged: ?u32, address: u32, len: usize) ?u32 {
    var tag = tagged;
    (exclusive_peer.Peer{ .tag = &tag }).stored(address, len);
    return tag;
}

test "a store into the tagged word clears the tag" {
    try std.testing.expectEqual(@as(?u32, null), storedOver(0x2200_0010, 0x2200_0010, 4));
    try std.testing.expectEqual(@as(?u32, null), storedOver(0x2200_0010, 0x2200_0013, 1));
    try std.testing.expectEqual(@as(?u32, null), storedOver(0x2200_0012, 0x2200_0010, 2));
    // A doubleword store that ends in the tagged word.
    try std.testing.expectEqual(@as(?u32, null), storedOver(0x2200_0014, 0x2200_0010, 8));
}

test "a store beside the tagged word keeps the tag" {
    try std.testing.expectEqual(@as(?u32, 0x2200_0010), storedOver(0x2200_0010, 0x2200_000C, 4));
    try std.testing.expectEqual(@as(?u32, 0x2200_0010), storedOver(0x2200_0010, 0x2200_0014, 4));
    try std.testing.expectEqual(@as(?u32, null), storedOver(null, 0x2200_0010, 4));
}

test "paired cores clear each other's monitor through their buses" {
    var shared: Shared = .{};
    var cpu0: test_Cpu = .{ .bus = shared.view() };
    var cpu1: test_Cpu = .{ .bus = shared.view() };
    exclusive_peer.pair(&cpu0, &cpu1);
    cpu0.exclusive = 0x2200_0020;
    cpu1.exclusive = 0x2200_0030;
    // CPU1's store to its own tagged word leaves its tag to STREX.
    try cpu1.bus.writeWord(0x2200_0030, 7);
    try std.testing.expectEqual(@as(?u32, 0x2200_0030), cpu1.exclusive);
    try std.testing.expectEqual(@as(?u32, 0x2200_0020), cpu0.exclusive);
    // CPU1 storing into CPU0's word breaks CPU0's reservation.
    try cpu1.bus.writeWord(0x2200_0020, 1);
    try std.testing.expectEqual(@as(?u32, null), cpu0.exclusive);
    // And CPU0 storing into CPU1's word breaks CPU1's.
    try cpu0.bus.writeWord(0x2200_0030, 2);
    try std.testing.expectEqual(@as(?u32, null), cpu1.exclusive);
}

test "unpaired cores watch nothing" {
    var shared: Shared = .{};
    var cpu0: test_Cpu = .{ .bus = shared.view() };
    var cpu1: test_Cpu = .{ .bus = shared.view() };
    exclusive_peer.pair(&cpu0, &cpu1);
    exclusive_peer.unpair(&cpu0, &cpu1);
    cpu0.exclusive = 0x2200_0020;
    try cpu1.bus.writeWord(0x2200_0020, 1);
    try std.testing.expectEqual(@as(?u32, 0x2200_0020), cpu0.exclusive);
}

/// One wide exclusive instruction on `cpu`, as its decoder runs it.
fn exec(cpu: *test_Cpu, hw1: u16, hw2: u16) !void {
    const instr: Instr = .{ .address = fixture.code, .hw1 = hw1, .hw2 = hw2, .size = 4 };
    try ex.group.decode(instr).?(cpu, instr);
}

test "a spinlock taken by one core makes the other core's strex fail" {
    var ram: fixture.Ram = .{};
    const lock: u32 = fixture.base + 0x200;
    var cpu0 = try fixture.boot(&ram);
    var cpu1 = try fixture.boot(&ram);
    exclusive_peer.pair(&cpu0, &cpu1);
    defer exclusive_peer.unpair(&cpu0, &cpu1);
    cpu0.regs.low[0] = lock;
    cpu1.regs.low[0] = lock;
    cpu0.regs.low[3] = 1;
    cpu1.regs.low[3] = 2;
    // Both cores see the lock free.
    try exec(&cpu0, 0xE850, 0x1F00); // ldrex r1, [r0]
    try exec(&cpu1, 0xE850, 0x1F00);
    try std.testing.expectEqual(@as(u32, 0), cpu0.regs.low[1]);
    try std.testing.expectEqual(@as(u32, 0), cpu1.regs.low[1]);
    // CPU1 takes it first.
    try exec(&cpu1, 0xE840, 0x3200); // strex r2, r3, [r0]
    try std.testing.expectEqual(@as(u32, 0), cpu1.regs.low[2]);
    // CPU0's reservation went with CPU1's store, so its strex stores nothing.
    try exec(&cpu0, 0xE840, 0x3200);
    try std.testing.expectEqual(@as(u32, 1), cpu0.regs.low[2]);
    try std.testing.expectEqual(@as(u32, 2), ram.word(lock));
}

test "exclusive peer handles zero-length and maxInt(usize) stores without u64 overflow" {
    try std.testing.expectEqual(@as(?u32, 0x2200_0004), storedOver(0x2200_0004, 0x2200_0004, 0));
    try std.testing.expectEqual(@as(?u32, null), storedOver(0xFFFF_FFFC, 0xFFFF_FFFC, std.math.maxInt(usize)));
    try std.testing.expectEqual(@as(?u32, 0x2200_0000), storedOver(0x2200_0000, 0x2200_0004, std.math.maxInt(usize)));
}
