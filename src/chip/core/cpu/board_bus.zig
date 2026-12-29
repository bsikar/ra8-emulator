//! The Zig core's bus in a full run: peripheral windows route to the board's
//! peripheral bus and everything else routes to the core's store.
const banked = @import("../banked.zig");
const bus = @import("bus.zig");

const chip_root = @import("../../root.zig");

pub const fault_clear = @import("../../periph/fault/clear.zig");
const fault_status = @import("../../periph/fault/status.zig");
const GuestBus = @import("memory/guest/bus.zig").GuestBus;
const memmap = @import("../memmap.zig");
const mpu = @import("../../periph/mpu/mpu.zig");
pub const mpu_check = @import("mpu_check.zig");
const mpu_ns = @import("../../periph/mpu/ns.zig");
pub const nvic_registers = @import("nvic_registers.zig");
const registry = @import("../../periph/registry.zig");
const scs_files = @import("scs_files.zig");
pub const scs_regs = @import("scs_regs.zig");
pub const scs_route = @import("scs_route.zig");
const std = @import("std");

const Scs = scs_files.Scs;

/// CFSR's banked bits, UFSR and MMFSR (src/chip/periph/scb/bank.zig).
const cfsr_banked: u32 = 0xFFFF_00FF;

pub const TouchedHook = struct {
    context: *anyopaque,
    touchFn: *const fn (context: *anyopaque, address: u32, is_write: bool) void,

    pub inline fn touch(self: TouchedHook, address: u32, is_write: bool) void {
        self.touchFn(self.context, address, is_write);
    }
};

pub const BoardBus = struct {
    memory: GuestBus,
    periph: *registry.Bus,
    /// The core this bus view belongs to, stamped on every peripheral access.
    issuer: registry.Issuer = .cpu0,
    /// The core's own SCS models its stores reach.
    scs: Scs = .{},
    /// The core's Security state, which picks the bank an SCS access lands
    /// on (scs_route.zig). Null is a core that only runs Secure.
    security: ?*const banked.Banked = null,
    /// The core's MPU check, asked about every access while it is armed.
    check: ?*mpu_check.Check = null,
    /// Touched section hook for reverse window tracking. Null when disarmed (zero cost).
    touched: ?TouchedHook = null,

    /// Ask `check` about every access, the direct MRAM/SRAM path included:
    /// a store that path took would land past an MPU refusal (RA8EMU-710).
    pub fn detachRetired(board: ?*BoardBus) void {
        if (board) |b| b.periph.detachRetired();
    }

    pub fn syncBoundary(board: ?*BoardBus) void {
        if (board) |b| b.periph.syncBoundary();
    }

    pub fn armCheck(self: *BoardBus, check: *mpu_check.Check) void {
        self.check = check;
        switch (self.memory) {
            .store => |*memory| memory.direct.checking = &check.armed,
        }
    }

    pub fn view(self: *BoardBus) bus.Bus {
        const memory = self.memory.view();
        return .{
            .ctx = self,
            .vtable = &.{
                .read = read,
                .write = write,
                .latch = latch,
                .repeat = repeat,
                .peek = peekRegister,
                .allowsExec = allowsExec,
                .touchesPeriph = touchesPeriph,
            },
            .direct = memory.direct,
            .lines = memory.lines,
            .register_state = .{ .ctx = self, .vtable = &.{ .read = readState, .write = writeState } },
        };
    }

    fn readState(ctx: *anyopaque, address: u32, into: []u8) bus.Error!void {
        const self: *BoardBus = @ptrCast(@alignCast(ctx));
        return self.memory.view().read(address, into);
    }

    fn writeState(ctx: *anyopaque, address: u32, bytes: []const u8) bus.Error!void {
        const self: *BoardBus = @ptrCast(@alignCast(ctx));
        if (self.touched) |t| t.touch(address, true);
        return self.memory.view().write(address, bytes);
    }

    fn isSecure(self: *const BoardBus) bool {
        return if (self.security) |state| state.current == .secure else true;
    }

    /// Whether the whole access sits in either peripheral window.
    pub fn inWindow(address: u32, len: usize) bool {
        for ([_]u32{ registry.base, registry.ns_base }) |window| {
            if (address < window) continue;
            const offset = address - window;
            if (offset <= registry.size and len <= registry.size - offset) return true;
        }
        return false;
    }

    fn width(len: usize) bus.Error!u3 {
        return switch (len) {
            1, 2, 4 => @intCast(len),
            else => bus.Error.Unmapped,
        };
    }

    inline fn inPpb(address: u32) bool {
        return address >= memmap.ppb_base and address < memmap.ppb_base + 0x0010_0000;
    }

    fn read(ctx: *anyopaque, given: u32, into: []u8) bus.Error!void {
        const self: *BoardBus = @ptrCast(@alignCast(ctx));
        if (!inPpb(given)) {
            if (self.check) |c| if (!c.allowsSpan(given, into.len, .load)) return bus.Error.Unmapped;
            if (self.periph.inWindow(given, into.len)) return self.readPeriph(given, into);
            return switch (self.memory) {
                .store => |*memory| memory.readDirect(given, into),
            };
        }
        if (try self.readIntercepted(given, into)) return;
        const address = self.landing(given) orelse return @memset(into, 0);
        if (self.check) |c| if (!c.allowsSpan(given, into.len, .load)) return bus.Error.Unmapped;
        if (!self.periph.inWindow(address, into.len)) return self.readNonPeriph(address, into);
        return self.readPeriph(address, into);
    }

    fn readNonPeriph(self: *BoardBus, address: u32, into: []u8) bus.Error!void {
        if (self.scs.load(address, into)) {
            if (self.touched) |t| t.touch(address, false);
            return;
        }
        return self.memory.view().read(address, into);
    }

    fn readPeriph(self: *BoardBus, address: u32, into: []u8) bus.Error!void {
        const w = try width(into.len);
        self.periph.issuer = self.issuer;
        const value = self.periph.tryRead(address, w) orelse return bus.Error.Unmapped;
        if (self.touched) |t| t.touch(address, false);
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, value, .little);
        @memcpy(into, bytes[0..into.len]);
    }

    fn readIntercepted(self: *BoardBus, given: u32, into: []u8) bus.Error!bool {
        if (!self.scs.has_security and inNsAlias(given)) {
            @memset(into, 0);
            return true;
        }
        if (nvic_registers.covers(given)) {
            try nvic_registers.readFor(self.memory.view(), given, self.isSecure(), self.scs.config.irq_lines, into);
            return true;
        }
        if (scs_route.wiredWith(self.security, given, self.scs.systicks, self.scs.has_security)) |halves| {
            try self.readSplit(halves, given, into);
            return true;
        }
        if (try scs_regs.read(self.scs.policy(), self.memory.view(), given, self.isSecure(), into)) {
            if (self.touched) |t| t.touch(given, false);
            return true;
        }
        return false;
    }

    /// Only a peripheral register repeats, and only when its block says so.
    fn repeat(ctx: *anyopaque, given: u32, len: usize, times: u64) bool {
        const self: *BoardBus = @ptrCast(@alignCast(ctx));
        if (scs_route.wiredWith(self.security, given, self.scs.systicks, self.scs.has_security) != null) return false;
        const address = self.landing(given) orelse return false;
        if (!self.periph.inWindow(address, len)) return false;
        if (self.check) |c| if (!c.allowsSpan(given, len, .load)) return false;
        const w = width(len) catch return false;
        self.periph.issuer = self.issuer;
        const done = self.periph.repeat(address, w, times);
        if (done) if (self.touched) |t| t.touch(address, false);
        return done;
    }

    /// Only a peripheral register peeks, and only when its block keeps one.
    fn peekRegister(ctx: *anyopaque, given: u32, into: []u8) bool {
        const self: *BoardBus = @ptrCast(@alignCast(ctx));
        if (scs_route.wiredWith(self.security, given, self.scs.systicks, self.scs.has_security) != null) return false;
        const address = self.landing(given) orelse return false;
        if (!self.periph.inWindow(address, into.len)) return false;
        if (self.check) |c| if (!c.allowsSpan(given, into.len, .load)) return false;
        const w = width(into.len) catch return false;
        self.periph.issuer = self.issuer;
        const value = self.periph.peek(address, w) orelse return false;
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, value, .little);
        @memcpy(into, bytes[0..into.len]);
        return true;
    }

    fn allowsExec(ctx: *anyopaque, address: u32, len: usize) bool {
        const self: *BoardBus = @ptrCast(@alignCast(ctx));
        if (self.periph.touchesWindow(address, len)) return false;
        return self.memory.view().allowsExec(address, len);
    }

    fn touchesPeriph(ctx: *anyopaque, address: u32, len: usize) ?bool {
        const self: *BoardBus = @ptrCast(@alignCast(ctx));
        return self.periph.touchesWindow(address, len);
    }

    fn write(ctx: *anyopaque, given: u32, bytes: []const u8) bus.Error!void {
        const self: *BoardBus = @ptrCast(@alignCast(ctx));
        if (!inPpb(given)) {
            if (self.check) |c| if (!c.allowsSpan(given, bytes.len, .store)) return bus.Error.Unmapped;
            if (self.periph.inWindow(given, bytes.len)) return self.writePeriph(given, bytes);
            return switch (self.memory) {
                .store => |*memory| memory.writeDirect(given, bytes),
            };
        }
        if (try self.writeIntercepted(given, bytes)) return;
        const address = self.landing(given) orelse return;
        if (self.check) |c| if (!c.allowsSpan(given, bytes.len, .store)) return bus.Error.Unmapped;
        if (!self.periph.inWindow(address, bytes.len)) return self.writeNonPeriph(address, bytes);
        return self.writePeriph(address, bytes);
    }

    fn writeNonPeriph(self: *BoardBus, address: u32, bytes: []const u8) bus.Error!void {
        if (address >= memmap.ppb_base and address < memmap.ppb_base + 0x0010_0000) {
            if (self.touched) |t| t.touch(address, true);
        }
        return self.scs.store(self.memory, address, bytes);
    }

    fn writePeriph(self: *BoardBus, address: u32, bytes: []const u8) bus.Error!void {
        var padded = @as([4]u8, @splat(0));
        const w = try width(bytes.len);
        @memcpy(padded[0..bytes.len], bytes);
        self.periph.issuer = self.issuer;
        if (!self.periph.tryWrite(address, w, std.mem.readInt(u32, &padded, .little))) {
            return bus.Error.Unmapped;
        }
        if (self.touched) |t| t.touch(address, true);
    }

    fn writeIntercepted(self: *BoardBus, given: u32, bytes: []const u8) bus.Error!bool {
        if (!self.scs.has_security and inNsAlias(given)) return true;
        if (nvic_registers.covers(given)) {
            if (self.touched) |t| t.touch(given, true);
            try nvic_registers.writeFor(self.memory.view(), given, self.isSecure(), self.scs.config.irq_lines, bytes);
            return true;
        }
        if (scs_route.wiredWith(self.security, given, self.scs.systicks, self.scs.has_security)) |halves| {
            try self.writeSplit(halves, given, bytes);
            return true;
        }
        if (try scs_regs.write(self.scs.policy(), self.memory.view(), given, self.isSecure(), bytes)) {
            if (self.touched) |t| t.touch(given, true);
            return true;
        }
        return false;
    }

    /// Where an access lands, or null for RES0: the SCS bank the core's
    /// state names, and once a Non-secure MPU is wired, that MPU's own copy
    /// for the Non-secure view of an MPU register (RA8EMU-447).
    fn landing(self: *const BoardBus, given: u32) ?u32 {
        const secure = if (self.security) |s| s.current == .secure else true;
        if (self.scs.regions_ns != null) if (mpu_ns.copyOf(given, secure)) |at| return at;
        return switch (scs_route.landWith(self.security, given, self.scs.systicks, self.scs.has_security)) {
            .at => |at| at,
            .res0 => null,
        };
    }

    /// A bit-by-bit SCB register read from its Non-secure view: the shared
    /// bits from the normal word, the banked ones from the Non-secure copy.
    fn readSplit(self: *BoardBus, halves: scs_route.Split, given: u32, into: []u8) bus.Error!void {
        if (self.touched) |t| t.touch(given, false);
        const within = given & 3;
        if (into.len > 4 - within) return bus.Error.Unmapped;
        const memory = self.memory.view();
        const merged = halves.read(try memory.readWord(halves.shared), try memory.readWord(halves.non_secure));
        var word: [4]u8 = undefined;
        std.mem.writeInt(u32, &word, merged, .little);
        @memcpy(into, word[within..][0..into.len]);
    }

    /// The write twin of readSplit: the bytes land on the merged word, the
    /// shared bits go back through Scs.store and the banked ones to the copy.
    fn writeSplit(self: *BoardBus, halves: scs_route.Split, given: u32, bytes: []const u8) bus.Error!void {
        if (self.touched) |t| t.touch(given, true);
        const within = given & 3;
        if (bytes.len > 4 - within) return bus.Error.Unmapped;
        const memory = self.memory.view();
        const shared = try memory.readWord(halves.shared);
        const copy = try memory.readWord(halves.non_secure);
        // A write-one-to-clear lane left unwritten clears nothing.
        var word: [4]u8 = undefined;
        std.mem.writeInt(u32, &word, if (halves.clears) 0 else halves.read(shared, copy), .little);
        @memcpy(word[within..][0..bytes.len], bytes);
        const words = halves.write(shared, copy, std.mem.readInt(u32, &word, .little));
        const pol = self.scs.policy();
        try scs_files.putWord(memory, halves.non_secure, scs_regs.maskShprWord(pol, halves.shared, words.non_secure));
        std.mem.writeInt(u32, &word, scs_regs.maskShprWord(pol, halves.shared, words.shared), .little);
        try self.scs.store(self.memory, halves.shared, &word);
    }

    /// CFSR, HFSR and SFSR as the Secure bank holds them, read past the
    /// write-one-to-clear model for the run report (RA8EMU-394).
    pub fn faults(self: *BoardBus) fault_status.Words {
        // A Non-secure fault's UFSR and MMFSR bits sit in the Non-secure
        // copy; folded in, the report shows one word (RA8EMU-444).
        const ns_bits = self.peek(memmap.scb.cfsr + 0x2_0000) & cfsr_banked;
        return .{
            .cfsr = self.peek(memmap.scb.cfsr) | ns_bits,
            .hfsr = self.peek(memmap.scb.hfsr),
            .sfsr = self.peek(0xE000_EDE4),
        };
    }

    fn peek(self: *BoardBus, given: u32) u32 {
        const address = switch (scs_route.land(null, given)) {
            .at => |at| at,
            .res0 => return 0,
        };
        return self.memory.view().readWord(address) catch 0;
    }

    /// The core raising a fault: set `bits` in the banked word straight in
    /// RAM. Going through `write` would reach Scs.store, whose
    /// write-one-to-clear takes every one written as an acknowledge and
    /// clears the bit it was asked to raise (RA8EMU-394).
    fn latch(ctx: *anyopaque, given: u32, bits: u32) bus.Error!void {
        const self: *BoardBus = @ptrCast(@alignCast(ctx));
        if (self.touched) |t| t.touch(given, true);
        if (scs_route.wiredWith(self.security, given, self.scs.systicks, self.scs.has_security)) |halves| {
            try self.raise(halves.non_secure, bits & halves.mask);
            return self.raise(halves.shared, bits & ~halves.mask);
        }
        const address = switch (scs_route.landWith(self.security, given, self.scs.systicks, self.scs.has_security)) {
            .at => |at| at,
            .res0 => return,
        };
        return self.raise(address, bits);
    }

    fn raise(self: *BoardBus, address: u32, bits: u32) bus.Error!void {
        if (bits == 0) return;
        const memory = self.memory.view();
        try scs_files.putWord(memory, address, try memory.readWord(address) | bits);
    }
};

fn inNsAlias(address: u32) bool {
    return address >= 0xE002_E000 and address <= 0xE002_EFFF;
}

test "a halfword store in the peripheral window reaches the peripheral" {
    var store = try Store.init(null);
    defer store.deinit();
    var periph = test_registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var probe: Probe = .{};
    try attach(&periph, &probe);
    var board: BoardBus = .{ .memory = .{ .store = .{ .store = &store } }, .periph = &periph };
    try board.view().write(test_at + 4, &[_]u8{ 0x1A, 0x80 });
    try std.testing.expectEqual(@as(u32, test_at + 4), probe.address);
    try std.testing.expectEqual(@as(u3, 2), probe.width);
    try std.testing.expectEqual(@as(u32, 0x801A), probe.value);
}

test "a read in the Non-secure alias comes back from the same peripheral" {
    var store = try Store.init(null);
    defer store.deinit();
    var periph = test_registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var probe: Probe = .{};
    try attach(&periph, &probe);
    var board: BoardBus = .{ .memory = .{ .store = .{ .store = &store } }, .periph = &periph };
    try std.testing.expectEqual(@as(u32, 0xA1B2_C3D4), try board.view().readWord(test_at + test_registry.ns_offset));
    try std.testing.expectEqual(@as(u3, 4), probe.width);
    var byte: [1]u8 = undefined;
    try board.view().read(test_at, &byte);
    try std.testing.expectEqual(@as(u8, 0xD4), byte[0]);
}

test "memory outside the windows still goes to guest memory" {
    var store = try Store.init(null);
    defer store.deinit();
    var periph = test_registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var board: BoardBus = .{ .memory = .{ .store = .{ .store = &store } }, .periph = &periph };
    try board.view().write(test_memmap.sram_base, &[_]u8{ 1, 2, 3, 4 });
    try std.testing.expectEqual(@as(u32, 0x0403_0201), get(&store, test_memmap.sram_base));
    try std.testing.expectEqual(@as(u32, 0), periph.counters.writes);
}

test "an access wider than one register is refused" {
    var store = try Store.init(null);
    defer store.deinit();
    var periph = test_registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var board: BoardBus = .{ .memory = .{ .store = .{ .store = &store } }, .periph = &periph };
    var wide: [8]u8 = undefined;
    try std.testing.expectError(error.Unmapped, board.view().read(test_at, &wide));
    try std.testing.expect(!BoardBus.inWindow(test_registry.base + test_registry.size - 2, 4));
    try std.testing.expect(BoardBus.inWindow(test_registry.ns_base, 4));
}

fn storeWord(board: *BoardBus, address: u32, value: u32) !void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    try board.view().write(address, &bytes);
}

test "SAU RBAR and RLAR bank through RNR on the Zig bus" {
    var store = try Store.init(null);
    defer store.deinit();
    var periph = test_registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var partitions = chip_root.periph.sau.Sau.init();
    var board: BoardBus = .{
        .memory = .{ .store = .{ .store = &store } },
        .periph = &periph,
        .scs = .{ .partitions = &partitions },
    };
    try storeWord(&board, test_memmap.sau.rnr, 1);
    try storeWord(&board, test_memmap.sau.rbar, 0x0200_0000);
    try storeWord(&board, test_memmap.sau.rlar, 0x0207_FFE1);
    try storeWord(&board, test_memmap.sau.rnr, 0);
    try std.testing.expectEqual(@as(u32, 0), try board.view().readWord(test_memmap.sau.rbar));
    try std.testing.expectEqual(@as(u32, 0), try board.view().readWord(test_memmap.sau.rlar));
    try storeWord(&board, test_memmap.sau.rnr, 1);
    try std.testing.expectEqual(@as(u32, 0x0200_0000), try board.view().readWord(test_memmap.sau.rbar));
    try std.testing.expectEqual(@as(u32, 0x0207_FFE1), try board.view().readWord(test_memmap.sau.rlar));
    try std.testing.expectEqual(@as(u32, 2), partitions.banked);
}

test "a bus with no SAU leaves the window as plain RAM" {
    var store = try Store.init(null);
    defer store.deinit();
    var periph = test_registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var board: BoardBus = .{ .memory = .{ .store = .{ .store = &store } }, .periph = &periph };
    try storeWord(&board, test_memmap.sau.rbar, 0x0200_0000);
    try storeWord(&board, test_memmap.sau.rnr, 1);
    try std.testing.expectEqual(@as(u32, 0x0200_0000), try board.view().readWord(test_memmap.sau.rbar));
}

test "MPU pairs bank through RNR on the Zig bus, aliases included" {
    var store = try Store.init(null);
    defer store.deinit();
    var periph = test_registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var regions = chip_root.periph.mpu.Mpu.init();
    var board: BoardBus = .{
        .memory = .{ .store = .{ .store = &store } },
        .periph = &periph,
        .scs = .{ .regions = &regions },
    };
    try storeWord(&board, test_memmap.mpu.rnr, 4);
    try storeWord(&board, test_memmap.mpu.rbar, 0x2200_0000);
    try storeWord(&board, test_memmap.mpu.rlar_a1, 0x2207_FFE1);
    try storeWord(&board, test_memmap.mpu.rnr, 0);
    try std.testing.expectEqual(@as(u32, 0), try board.view().readWord(test_memmap.mpu.rbar));
    try std.testing.expectEqual(@as(u32, 0), try board.view().readWord(test_memmap.mpu.rlar_a1));
    try storeWord(&board, test_memmap.mpu.rnr, 4);
    try std.testing.expectEqual(@as(u32, 0x2200_0000), try board.view().readWord(test_memmap.mpu.rbar));
    try std.testing.expectEqual(@as(u32, 0x2207_FFE1), try board.view().readWord(test_memmap.mpu.rlar_a1));
}

test "CFSR and HFSR clear the bits a store writes ones to" {
    var store = try Store.init(null);
    defer store.deinit();
    var periph = test_registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var clears = chip_self.fault_clear.Clears.init();
    var board: BoardBus = .{
        .memory = .{ .store = .{ .store = &store } },
        .periph = &periph,
        .scs = .{ .clears = &clears },
    };
    put(&store, test_memmap.scb.cfsr, 0x0001_0182);
    try storeWord(&board, test_memmap.scb.cfsr, 0x0000_0100);
    try std.testing.expectEqual(@as(u32, 0x0001_0082), try board.view().readWord(test_memmap.scb.cfsr));
    try board.view().write(test_memmap.scb.cfsr + 2, &[_]u8{ 0x01, 0x00 });
    try std.testing.expectEqual(@as(u32, 0x0000_0082), try board.view().readWord(test_memmap.scb.cfsr));
    put(&store, test_memmap.scb.hfsr, 0x4000_0002);
    try storeWord(&board, test_memmap.scb.hfsr, 0x4000_0000);
    try std.testing.expectEqual(@as(u32, 0x0000_0002), try board.view().readWord(test_memmap.scb.hfsr));
    try std.testing.expectEqual(@as(u32, 3), clears.stores);
}

test "a fault the core latches survives the CFSR, HFSR and SFSR write-one-to-clear" {
    var store = try Store.init(null);
    defer store.deinit();
    var periph = test_registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var clears = chip_self.fault_clear.Clears.init();
    var board: BoardBus = .{
        .memory = .{ .store = .{ .store = &store } },
        .periph = &periph,
        .scs = .{ .clears = &clears },
    };
    const sfsr: u32 = 0xE000_EDE4;
    for ([_][2]u32{
        .{ test_memmap.scb.cfsr, 0x0002_0000 },
        .{ test_memmap.scb.hfsr, 0x4000_0000 },
        .{ sfsr, 0x0000_0001 },
    }) |raise| {
        put(&store, raise[0], 0x0000_0002);
        try board.view().latch(raise[0], raise[1]);
        try std.testing.expectEqual(raise[1] | 0x0000_0002, try board.view().readWord(raise[0]));
    }
    try std.testing.expectEqual(@as(u32, 0), clears.stores);
}

test "word stores and loads of FPCCR, FPCAR and FPDSCR reach the core's FP state" {
    var store = try Store.init(null);
    defer store.deinit();
    var periph = test_registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var fp: chip_root.core.cpu.fpu.state.State = .{};
    var board: BoardBus = .{ .memory = .{ .store = .{ .store = &store } }, .periph = &periph, .scs = .{ .fp = &fp } };
    const fp_at = chip_root.core.cpu.fpu.scb.address;
    try storeWord(&board, fp_at.fpccr, 0x0000_0001);
    try storeWord(&board, fp_at.fpcar, 0x2000_0104);
    try storeWord(&board, fp_at.fpdscr, 0x0040_0000);
    try std.testing.expectEqual(@as(u32, 0x0000_0001), fp.context.readFpccr());
    try std.testing.expectEqual(@as(u32, 0x2000_0100), fp.context.fpcar);
    try std.testing.expectEqual(fp.context.fpdscr, try board.view().readWord(fp_at.fpdscr));
    try std.testing.expectEqual(@as(u32, 0x2000_0100), get(&store, fp_at.fpcar));
    fp.context.fpccr.lspact = 0;
    try std.testing.expectEqual(@as(u32, 0), try board.view().readWord(fp_at.fpccr));
}

test "a word store to CPACR on a board run lands in the core's FP state" {
    var store = try Store.init(null);
    defer store.deinit();
    var periph = test_registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var fp: chip_root.core.cpu.fpu.state.State = .{};
    var board: BoardBus = .{ .memory = .{ .store = .{ .store = &store } }, .periph = &periph, .scs = .{ .fp = &fp } };
    const cpacr = chip_root.core.cpu.fpu.scb.address.cpacr;
    try storeWord(&board, cpacr, chip_root.core.cpu.fpu.cpacr.full_access | 0x0000_000F);
    try std.testing.expectEqual(chip_root.core.cpu.fpu.cpacr.full_access, fp.cpacr);
    try std.testing.expectEqual(chip_root.core.cpu.fpu.cpacr.full_access, try board.view().readWord(cpacr));
    try std.testing.expectEqual(chip_root.core.cpu.fpu.cpacr.full_access, get(&store, cpacr));
}

test "faults reads the latched CFSR, HFSR and SFSR for the run report" {
    var store = try Store.init(null);
    defer store.deinit();
    var periph = test_registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var clears = chip_self.fault_clear.Clears.init();
    var board: BoardBus = .{
        .memory = .{ .store = .{ .store = &store } },
        .periph = &periph,
        .scs = .{ .clears = &clears },
    };
    try board.view().latch(test_memmap.scb.cfsr, 0x0002_0000);
    try board.view().latch(test_memmap.scb.hfsr, 0x4000_0000);
    try board.view().latch(0xE000_EDE4, 0x0000_0001);
    const words = board.faults();
    try std.testing.expectEqual(@as(u32, 0x0002_0000), words.cfsr);
    try std.testing.expectEqual(@as(u32, 0x4000_0000), words.hfsr);
    try std.testing.expectEqual(@as(u32, 0x0000_0001), words.sfsr);
}

test "a byte stored to STIM0 lands in the ITM and STIM0 reads FIFOREADY again" {
    const itm = chip_root.periph.itm;
    var store = try Store.init(null);
    defer store.deinit();
    var periph = test_registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var port: itm.Itm = .{ .tcr = itm.tcr_bits.itmena, .ter = 1 };
    var board: BoardBus = .{
        .memory = .{ .store = .{ .store = &store } },
        .periph = &periph,
        .scs = .{ .itm = &port },
    };
    try board.view().write(itm.base, "h");
    try board.view().write(itm.base, "i");
    try std.testing.expectEqualStrings("hi", port.output());
    try std.testing.expectEqual(itm.fifo_ready, try board.view().readWord(itm.base));
}

test "NVIC set writes accumulate and clear commands preserve unrelated lines" {
    var store = try Store.init(null);
    defer store.deinit();
    var periph = test_registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var board: BoardBus = .{ .memory = .{ .store = .{ .store = &store } }, .periph = &periph };
    const through = board.view();
    for ([_]u32{ test_memmap.nvic.iser, test_memmap.nvic.ispr }) |address| {
        try through.writeWord(address, 1);
        try through.writeWord(address, 2);
        try through.writeWord(address, 4);
        try through.writeWord(address, 0);
        try std.testing.expectEqual(@as(u32, 7), try through.readWord(address));
        try through.writeWord(address + 0x80, 2);
        try std.testing.expectEqual(@as(u32, 5), try through.readWord(address));
        try std.testing.expectEqual(@as(u32, 5), try through.readWord(address + 0x80));
    }
}

test "NVIC exception acknowledgments replace backing state through the quiet bus" {
    var store = try Store.init(null);
    defer store.deinit();
    var periph = test_registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var board: BoardBus = .{ .memory = .{ .store = .{ .store = &store } }, .periph = &periph };
    var pending: chip_root.core.cpu.exception.nvic_source.NvicSource = .{};
    var quiet: chip_root.core.cpu.exception.quiet_source.QuietSource = .{
        .inner = pending.source(),
        .memory = board.view(),
    };
    pending.clear_due = &quiet.clear_due;
    const through = quiet.bus();
    try through.writeWord(test_memmap.nvic.iser, 1);
    try through.writeWord(test_memmap.nvic.iser, 2);
    try through.writeWord(test_memmap.nvic.ispr, 1);
    try through.writeWord(test_memmap.nvic.ispr, 2);
    const source = quiet.source();
    const first = (try source.winner(through)).?;
    try std.testing.expectEqual(@as(u9, 16), first.number);
    try source.taken(through, first.number);
    try std.testing.expectEqual(@as(u32, 2), try through.readWord(test_memmap.nvic.ispr));
    try source.returned(through, first.number);
    try through.writeWord(test_memmap.nvic.icer, 2);
    try std.testing.expect((try source.winner(through)) == null);
    try through.writeWord(test_memmap.nvic.iser, 2);
    try std.testing.expectEqual(@as(u9, 17), (try source.winner(through)).?.number);
    try through.registers().writeWord(test_memmap.nvic.ispr, 0);
    try std.testing.expectEqual(@as(u32, 0), try through.readWord(test_memmap.nvic.ispr));
}

test "Non-secure IRQ selected through the alias acknowledges its shared pending bit" {
    var store = try Store.init(null);
    defer store.deinit();
    var periph = test_registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var state: chip_root.core.banked.Banked = .{};
    var board: BoardBus = .{ .memory = .{ .store = .{ .store = &store } }, .periph = &periph, .security = &state };
    var pending: chip_root.core.cpu.exception.nvic_source.NvicSource = .{ .banked = &state };
    const through = board.view();
    try through.writeWord(0xE000_E380, 1);
    try through.writeWord(test_memmap.nvic.iser + 0x20000, 1);
    try through.writeWord(test_memmap.nvic.ispr + 0x20000, 1);
    const found = (try pending.source().winner(through)).?;
    try std.testing.expectEqual(@as(u9, 16), found.number);
    try pending.source().taken(through, found.number);
    try std.testing.expectEqual(@as(u32, 0), try through.readWord(test_memmap.nvic.ispr));
}

test {
    _ = mpu_check;
    _ = nvic_registers;
    _ = scs_regs;
}

const chip_self = @This();

const test_memmap = chip_root.core.memmap;

const test_registry = chip_root.periph.registry;

const Store = chip_root.core.cpu.memory.store.Store;

fn put(store: *Store, address: u32, value: u32) void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    store.write(.none, address, &bytes) catch |err| @panic(@errorName(err));
}

fn get(store: *Store, address: u32) u32 {
    return std.mem.readInt(u32, store.span(address, 4).?[0..4], .little);
}

/// One register block that remembers the last access it saw.
const Probe = struct {
    address: u32 = 0,
    width: u3 = 0,
    value: u32 = 0,

    fn read(context: *anyopaque, address: u32, width: u3) u32 {
        const self: *Probe = @ptrCast(@alignCast(context));
        self.address = address;
        self.width = width;
        return 0xA1B2_C3D4;
    }

    fn write(context: *anyopaque, address: u32, width: u3, value: u32) void {
        const self: *Probe = @ptrCast(@alignCast(context));
        self.address = address;
        self.width = width;
        self.value = value;
    }
};

const test_at = test_registry.base + 0x8_0000;

fn attach(periph: *test_registry.Bus, probe: *Probe) !void {
    try periph.add(.{
        .name = "probe",
        .base = test_at,
        .size = 0x100,
        .context = probe,
        .readFn = Probe.read,
        .writeFn = Probe.write,
    });
}

test "BoardBus.inWindow rejects overflowing lengths without panic" {
    try std.testing.expect(BoardBus.inWindow(test_registry.base, 4));
    try std.testing.expect(!BoardBus.inWindow(test_registry.base + 4, std.math.maxInt(usize)));
    try std.testing.expect(!BoardBus.inWindow(test_registry.ns_base + test_registry.size - 2, 4));
}

test "BoardBus refuses 4-byte unaligned load and store straddling a 32-byte MPU boundary" {
    const test_mpu = chip_root.periph.mpu;
    var store = try Store.init(null);
    defer store.deinit();
    var periph = test_registry.Bus.init(std.testing.allocator);
    defer periph.deinit();

    const base = test_memmap.dtcm_base;
    // Region 0: 96 bytes RW at base..base+0x5F.
    // Region 1: 32 bytes RO, privileged-only at base+0x20..base+0x3F.
    var unit = test_mpu.Mpu{};
    unit.table[0] = test_mpu.Region.fromPair(
        base | test_mpu.field.rbar_ap_unprivileged,
        ((base + 0x5F) & test_mpu.field.address) | test_mpu.field.rlar_enable,
    );
    unit.table[1] = test_mpu.Region.fromPair(
        (base + 0x20) | test_mpu.field.rbar_ap_ro,
        ((base + 0x3F) & test_mpu.field.address) | test_mpu.field.rlar_enable,
    );
    unit.ctrl = test_mpu.field.ctrl_enable;

    put(&store, base + 0x1C, 0x1122_3344);
    put(&store, base + 0x20, 0x5566_7788);

    var board: BoardBus = .{
        .memory = .{ .store = .{ .store = &store, .fast_enabled = true } },
        .periph = &periph,
    };
    var check: mpu_check.Check = .{ .unit = &unit };
    board.armCheck(&check);
    const through = board.view();

    // Armed privileged: 4-byte unaligned store straddling base+0x20 into RO must fault without modifying RAM.
    check.arm(true, false);
    try std.testing.expectError(bus.Error.Unmapped, through.writeWord(base + 0x1E, 0xDEAD_BEEF));
    try std.testing.expectEqual(@as(?u32, base + 0x21), check.take());
    try std.testing.expectEqual(@as(u32, 0x1122_3344), get(&store, base + 0x1C));
    try std.testing.expectEqual(@as(u32, 0x5566_7788), get(&store, base + 0x20));

    // Armed privileged: 4-byte aligned store strictly inside RW succeeds.
    try through.writeWord(base + 0x1C, 0xCAFE_BABE);
    try std.testing.expectEqual(@as(u32, 0xCAFE_BABE), get(&store, base + 0x1C));

    // Armed unprivileged: 4-byte unaligned load straddling into privileged-only region must fault.
    check.arm(false, false);
    try std.testing.expectError(bus.Error.Unmapped, through.readWord(base + 0x1E));
    try std.testing.expectEqual(@as(?u32, base + 0x21), check.take());

    // Armed unprivileged: 4-byte unaligned load straddling past region 0 into background must fault.
    try std.testing.expectError(bus.Error.Unmapped, through.readWord(base + 0x5E));
    try std.testing.expectEqual(@as(?u32, base + 0x61), check.take());

    // PPB/SCS remains exempt while MPU is armed.
    try through.writeWord(test_memmap.nvic.iser, 1);
    try std.testing.expectEqual(@as(u32, 1), try through.readWord(test_memmap.nvic.iser));
    try std.testing.expectEqual(@as(?u32, null), check.take());
}
