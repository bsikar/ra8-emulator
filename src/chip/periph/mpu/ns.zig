//! Where the Non-secure MPU's registers live on the Zig core's bus
//! (RA8EMU-447).
//!
//! The MPU is banked between the Security states (DDI0553A.k B3.5): Secure
//! code on 0xE000_ED90.. programs the Secure MPU, Non-secure code on the
//! same addresses programs the Non-secure one, and Secure code reaches the
//! Non-secure MPU through the MPU_NS alias at 0xE002_ED90... Every MPU
//! register is banked whole, so the Non-secure copy is kept where wholly
//! banked SCS words keep theirs: the normal address + the alias offset.

const std = @import("std");

const alias = @import("../scs_alias.zig");

const chip_root = @import("../../root.zig");
const store_memory = @import("../test_store_memory.zig");

/// MPU_TYPE through MPU_MAIR1, every byte.
pub const span = alias.Span{ .first = 0xE000_ED90, .last = 0xE000_EDC7 };

/// How far the Non-secure copy sits above the normal window.
pub const offset: u32 = alias.offset;

/// The Non-secure copy an access names, or null when it is not the
/// Non-secure view of an MPU register. `secure` is the accessing state.
pub fn copyOf(given: u32, secure: bool) ?u32 {
    const target = switch (alias.route(given, secure)) {
        .register => |t| t,
        .outside, .res0 => return null,
    };
    if (target.view != .non_secure or !span.covers(target.address)) return null;
    return target.address + offset;
}

/// The normal-window address of a Non-secure copy address, or null.
pub fn normalOf(address: u32) ?u32 {
    if (address < offset) return null;
    const normal = address - offset;
    return if (span.covers(normal)) normal else null;
}

/// Put the hardwired region count in the Non-secure MPU_TYPE too. TYPE is
/// banked like every MPU register, so without this Non-secure code reads a
/// zero DREGION through its own view and decides the MPU has no regions.
pub fn prime(core: anytype, type_value: u32) !void {
    try core.writeWord(span.first + offset, type_value);
}

const memmap = chip_root.core.memmap;

const registry = chip_root.periph.registry;

const mpu_ns = @This();

const BoardBus = chip_root.core.cpu.board_bus.BoardBus;

const Banked = chip_root.core.banked.Banked;

const rbar_alias: u32 = memmap.mpu.rbar + mpu_ns.offset;

const rnr_alias: u32 = memmap.mpu.rnr + mpu_ns.offset;

test "the Non-secure view of an MPU register names its copy" {
    try std.testing.expectEqual(rbar_alias, mpu_ns.copyOf(memmap.mpu.rbar, false).?);
    try std.testing.expectEqual(rbar_alias, mpu_ns.copyOf(rbar_alias, true).?);
    try std.testing.expectEqual(@as(?u32, null), mpu_ns.copyOf(memmap.mpu.rbar, true));
}

test "Non-secure code on the alias and words outside the MPU name no copy" {
    try std.testing.expectEqual(@as(?u32, null), mpu_ns.copyOf(rbar_alias, false));
    try std.testing.expectEqual(@as(?u32, null), mpu_ns.copyOf(0xE000_ED8C, false));
    try std.testing.expectEqual(@as(?u32, null), mpu_ns.copyOf(0xE000_EDC8, false));
    try std.testing.expectEqual(@as(u32, 0xE002_EDC4), mpu_ns.copyOf(memmap.mpu.mair1, false).?);
}

test "normalOf takes a copy address back and nothing else" {
    try std.testing.expectEqual(memmap.mpu.rbar, mpu_ns.normalOf(rbar_alias).?);
    try std.testing.expectEqual(@as(?u32, null), mpu_ns.normalOf(memmap.mpu.rbar));
    try std.testing.expectEqual(@as(?u32, null), mpu_ns.normalOf(0x10));
}

fn storeWord(board: *BoardBus, address: u32, value: u32) !void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    try board.view().write(address, &bytes);
}

fn region(board: *BoardBus, rnr: u32, number: u32, rbar: u32, value: u32) !void {
    try storeWord(board, rnr, number);
    try storeWord(board, rbar, value);
}

test "Secure and Non-secure MPU programming stay apart on the Zig bus" {
    const memory = try store_memory.open();
    defer store_memory.close(memory);
    var periph = registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var secure_mpu = chip_root.periph.mpu.Mpu.init();
    var ns_mpu = chip_root.periph.mpu.Mpu.init();
    var state: Banked = .{};
    var board: BoardBus = .{
        .memory = .{ .store = .{ .store = memory.store } },
        .periph = &periph,
        .security = &state,
        .scs = .{ .regions = &secure_mpu, .regions_ns = &ns_mpu },
    };
    try region(&board, memmap.mpu.rnr, 4, memmap.mpu.rbar, 0x2200_0000);
    try region(&board, rnr_alias, 2, rbar_alias, 0x2210_0000);
    state.current = .non_secure;
    try region(&board, memmap.mpu.rnr, 3, memmap.mpu.rbar, 0x2220_0000);
    try std.testing.expectEqual(@as(u32, 0x2200_0000), secure_mpu.table[4].rbar);
    try std.testing.expectEqual(@as(u32, 0), secure_mpu.table[2].rbar);
    try std.testing.expectEqual(@as(u32, 0), secure_mpu.table[3].rbar);
    try std.testing.expectEqual(@as(u32, 0x2210_0000), ns_mpu.table[2].rbar);
    try std.testing.expectEqual(@as(u32, 0x2220_0000), ns_mpu.table[3].rbar);
    try std.testing.expectEqual(@as(u32, 0), ns_mpu.table[4].rbar);
    try storeWord(&board, memmap.mpu.rnr, 2);
    try std.testing.expectEqual(@as(u32, 0x2210_0000), try board.view().readWord(memmap.mpu.rbar));
    state.current = .secure;
    try std.testing.expectEqual(@as(u32, 0x2200_0000), try board.view().readWord(memmap.mpu.rbar));
    try std.testing.expectEqual(@as(u32, 0x2210_0000), try board.view().readWord(rbar_alias));
}

test "with no Non-secure MPU wired the alias keeps its old path" {
    const memory = try store_memory.open();
    defer store_memory.close(memory);
    var periph = registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var secure_mpu = chip_root.periph.mpu.Mpu.init();
    var board: BoardBus = .{
        .memory = .{ .store = .{ .store = memory.store } },
        .periph = &periph,
        .scs = .{ .regions = &secure_mpu },
    };
    try region(&board, memmap.mpu.rnr, 4, memmap.mpu.rbar, 0x2200_0000);
    try std.testing.expectEqual(@as(u32, 0x2200_0000), secure_mpu.table[4].rbar);
}

test "prime puts the region count in the Non-secure MPU_TYPE word" {
    const Fake = struct {
        address: u32 = 0,
        value: u32 = 0,
        pub fn writeWord(self: *@This(), address: u32, value: u32) !void {
            self.address = address;
            self.value = value;
        }
    };
    var fake: Fake = .{};
    try mpu_ns.prime(&fake, 0x800);
    try std.testing.expectEqual(memmap.mpu.type_ + mpu_ns.offset, fake.address);
    try std.testing.expectEqual(@as(u32, 0x800), fake.value);
}
