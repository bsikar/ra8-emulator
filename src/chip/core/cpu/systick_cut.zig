//! A store that arms SysTick ends the stretch in flight (RA8EMU-464).
//!
//! A `--cpu zig` run cuts each stretch from the SysTick period armed when
//! the stretch begins, and at reset nothing is armed, so the first stretch
//! is a whole boundary wide.
//! `ra8_time_init` arms SysTick inside it, and the periods that stretch then
//! covers collapse into one pend: blink_hal ran 5 ms behind the part from
//! boot that way. Seeing the store, and ending the stretch after the
//! instruction that made it, keeps the next boundary cut from the period the
//! firmware just armed. src/chip/periph/systick_arm.zig holds the rule; this
//! only finds the timer a store lands on and latches the cut.
const std = @import("std");

const banked = @import("../banked.zig");
const bus = @import("bus.zig");
const clocks = @import("../../periph/clocks.zig");
const memmap = @import("../memmap.zig");
const systick_arm = @import("../../periph/systick_arm.zig");

const chip_root = @import("../../root.zig");

/// The timer that caused a cut and its state before the instruction's stores.
pub const Pending = struct {
    bank: Bank = .secure,
    old_reload: u32 = 0,
    old_control: u8 = 0,
    old_current: u32 = 0,
    current_written: bool = false,

    pub const Bank = enum(u8) { secure, non_secure };

    pub fn valid(self: Pending) bool {
        if (self.old_reload > clocks.counter_mask or self.old_current > clocks.counter_mask) return false;
        if (self.old_control & ~@as(u8, clocks.csr_enable | clocks.csr_tickint) != 0) return false;
        if (self.old_reload != 0 and self.old_control & clocks.csr_enable == 0) return false;
        return self.current_written or self.old_current == 0;
    }
};

const Prior = struct { reload: u32, control: u8, current: u32, current_written: bool = false };

/// The SysTick timers a core's stores can arm, and the cut they latch.
pub const Cut = struct {
    /// The Secure timer and the Non-secure one at the alias; null skips one.
    clocks: [2]?*clocks.Clocks = .{ null, null },
    /// The core using an unlanded bus view; null means addresses are landed.
    requester: ?*const banked.Banked = null,
    /// CPU slot count identifies all stores made by one instruction.
    instruction: ?*const u64 = null,
    /// Set by a store that re-sized a period; read by `Cpu.run` after every
    /// instruction and taken by the stretch loop.
    fired: bool = false,
    pending: ?Pending = null,
    seen: [2]?Prior = .{ null, null },
    seen_slot: ?u64 = null,

    /// Look at a store before it lands: the rule needs the two registers as
    /// they stand. Only word stores count.
    pub fn see(self: *Cut, memory: bus.Bus, address: u32, bytes: []const u8) bus.Error!void {
        if (bytes.len != 4) return;
        self.resetSlotIfChanged();
        const ns_normal = self.isNsNormal(address);
        const landed = if (ns_normal) address + 0x2_0000 else address;
        const word = std.mem.readInt(u32, bytes[0..4], .little);
        for (self.clocks, 0..) |slot, index| {
            const clock = slot orelse continue;
            try self.seeClock(memory, index, clock, landed, ns_normal, word);
        }
    }

    fn resetSlotIfChanged(self: *Cut) void {
        const slot = self.instruction orelse return;
        if (self.seen_slot == null or self.seen_slot.? != slot.*) {
            self.seen = .{ null, null };
            self.seen_slot = slot.*;
        }
    }

    fn isNsNormal(self: *const Cut, address: u32) bool {
        const state = self.requester orelse return false;
        if (self.clocks[1] == null or state.current != .non_secure) return false;
        return address == memmap.syst.csr or address == memmap.syst.rvr or address == memmap.syst.cvr;
    }

    fn seeClock(
        self: *Cut,
        memory: bus.Bus,
        index: usize,
        clock: anytype,
        landed: u32,
        ns_normal: bool,
        word: u32,
    ) bus.Error!void {
        const offset = offsetOf(clock.words, landed) orelse return;
        const csr = try memory.readWord(if (ns_normal) memmap.syst.csr else clock.words.csr);
        const rvr = try memory.readWord(if (ns_normal) memmap.syst.rvr else clock.words.rvr);
        try self.capturePrior(memory, index, clock.words.cvr, ns_normal, csr, rvr);
        const prior = &self.seen[index].?;
        const bank: Pending.Bank = if (index == 0) .secure else .non_secure;
        if (offset == memmap.syst.cvr) {
            self.noteCvrWrite(prior, bank);
            return;
        }
        if (systick_arm.observe(offset, word, csr, rvr) == .none) return;
        clock.armed();
        self.fired = true;
        self.pending = .{
            .bank = bank,
            .old_reload = prior.reload,
            .old_control = prior.control,
            .old_current = if (prior.current_written) prior.current else 0,
            .current_written = prior.current_written,
        };
    }

    fn capturePrior(
        self: *Cut,
        memory: bus.Bus,
        index: usize,
        cvr_addr: u32,
        ns_normal: bool,
        csr: u32,
        rvr: u32,
    ) bus.Error!void {
        if (self.seen[index] != null) return;
        const cvr = try memory.readWord(if (ns_normal) memmap.syst.cvr else cvr_addr);
        self.seen[index] = .{
            .reload = if (csr & clocks.csr_enable != 0) rvr & clocks.counter_mask else 0,
            .control = @intCast(csr & (clocks.csr_enable | clocks.csr_tickint)),
            .current = cvr & clocks.counter_mask,
        };
    }

    fn noteCvrWrite(self: *Cut, prior: anytype, bank: Pending.Bank) void {
        prior.current_written = true;
        if (self.pending) |*pending| {
            if (pending.bank == bank) {
                pending.old_current = prior.current;
                pending.current_written = true;
            }
        }
    }

    /// Take the cut, clearing the clocks' own latches with it, so one
    /// store ends one stretch.
    pub fn take(self: *Cut) bool {
        return self.takePending() != null;
    }

    pub fn takePending(self: *Cut) ?Pending {
        const info = if (self.fired) self.pending else null;
        self.fired = false;
        self.pending = null;
        self.seen = .{ null, null };
        self.seen_slot = null;
        for (self.clocks) |slot| if (slot) |clock| {
            _ = clock.took();
        };
        return info;
    }
};

/// The register a store lands on, as the rule's normal-window offset.
fn offsetOf(words: clocks.Words, address: u32) ?u32 {
    if (!words.present) return null;
    if (address == words.csr) return memmap.syst.csr;
    if (address == words.rvr) return memmap.syst.rvr;
    if (address == words.cvr) return memmap.syst.cvr;
    return null;
}

const test_bus = chip_root.core.cpu.bus;

const test_Clocks = chip_root.periph.clocks.Clocks;

const test_Words = chip_root.periph.clocks.Words;

/// The two SysTick windows, the normal one and the Non-secure alias.
const Ram = struct {
    const normal: u32 = 0xE000_E000;
    const alias: u32 = 0xE002_E000;
    lo: [0x40]u8 = @splat(0),
    hi: [0x40]u8 = @splat(0),

    fn view(self: *Ram) test_bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn slot(self: *Ram, address: u32, len: usize) test_bus.Error![]u8 {
        if (address >= normal and address - normal + len <= self.lo.len) return self.lo[address - normal ..][0..len];
        if (address >= alias and address - alias + len <= self.hi.len) return self.hi[address - alias ..][0..len];
        return test_bus.Error.Unmapped;
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) test_bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        @memcpy(into, try self.slot(address, into.len));
    }

    fn write(ctx: *anyopaque, address: u32, from: []const u8) test_bus.Error!void {
        const self: *Ram = @ptrCast(@alignCast(ctx));
        @memcpy(try self.slot(address, from.len), from);
    }
};

fn test_word(value: u32) [4]u8 {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    return bytes;
}

/// Store through the cut, then into RAM, in the order the board bus does.
fn store(cut: *Cut, ram: *Ram, address: u32, value: u32) !void {
    const bytes = test_word(value);
    try cut.see(ram.view(), address, &bytes);
    try ram.view().write(address, &bytes);
}

const test_csr = (test_Words{}).csr;

const test_rvr = (test_Words{}).rvr;

const test_cvr = (test_Words{}).cvr;

test "cut tail zero old reload remains legal with either ENABLE state" {
    for ([_]u8{ 0, 1, 2, 3 }) |control| {
        try std.testing.expect((Pending{ .old_control = control }).valid());
        try std.testing.expectEqual(control & 1 != 0, (Pending{ .old_control = control, .old_reload = 9 }).valid());
        var ram: Ram = .{};
        var clock: test_Clocks = .{};
        var cut: Cut = .{ .clocks = .{ &clock, null } };
        try ram.view().write(test_csr, &test_word(control));
        try store(&cut, &ram, test_rvr, 9);
        if (control & 1 == 0) try store(&cut, &ram, test_csr, control | 1);
        const pending = cut.takePending().?;
        try std.testing.expect(pending.valid());
        try std.testing.expectEqual(@as(u32, 0), pending.old_reload);
        try std.testing.expectEqual(control, pending.old_control);
    }
}

test "cut tail CVR before or after rearm retains the first counter" {
    for ([_]bool{ false, true }) |counter_first| {
        var ram: Ram = .{};
        var clock: test_Clocks = .{};
        var slot: u64 = 4;
        var cut: Cut = .{ .clocks = .{ &clock, null }, .instruction = &slot };
        try ram.view().write(test_csr, &test_word(5));
        try ram.view().write(test_rvr, &test_word(9));
        try ram.view().write(test_cvr, &test_word(8));
        if (counter_first) try store(&cut, &ram, test_cvr, 0);
        try store(&cut, &ram, test_csr, 7);
        try store(&cut, &ram, test_rvr, 4);
        if (!counter_first) try store(&cut, &ram, test_cvr, 0);
        const pending = cut.takePending().?;
        try std.testing.expect(pending.valid());
        try std.testing.expect(pending.current_written);
        try std.testing.expectEqual(@as(u32, 8), pending.old_current);
        try std.testing.expectEqual(@as(u8, 1), pending.old_control);
        slot += 1;
        try store(&cut, &ram, test_rvr, 6);
        const next = cut.takePending().?;
        try std.testing.expect(!next.current_written);
        try std.testing.expectEqual(@as(u32, 0), next.old_current);
    }
}

test "starting the counter with a reload staged cuts the stretch once" {
    var ram: Ram = .{};
    var clock: test_Clocks = .{};
    var cut: Cut = .{ .clocks = .{ &clock, null } };
    try store(&cut, &ram, test_rvr, 8399);
    try std.testing.expect(!cut.fired);
    try store(&cut, &ram, test_csr, 0x7);
    try std.testing.expect(cut.fired);
    try std.testing.expectEqual(@as(u64, 1), clock.rearms);
    try std.testing.expectEqual(Pending.Bank.secure, cut.pending.?.bank);
    try std.testing.expectEqual(@as(u32, 0), cut.pending.?.old_reload);
    try std.testing.expect(cut.take());
    try std.testing.expect(!cut.take());
    try std.testing.expect(!clock.restart);
}

test "a running counter cuts only when its reload moves" {
    var ram: Ram = .{};
    var clock: test_Clocks = .{};
    var cut: Cut = .{ .clocks = .{ &clock, null } };
    try store(&cut, &ram, test_rvr, 8399);
    try store(&cut, &ram, test_csr, 0x7);
    _ = cut.take();
    try store(&cut, &ram, test_rvr, 8399);
    try std.testing.expect(!cut.fired);
    try store(&cut, &ram, test_rvr, 4199);
    try std.testing.expectEqual(@as(u32, 8399), cut.pending.?.old_reload);
    try std.testing.expect(cut.take());
}

test "the Non-secure timer is watched at its own words" {
    var ram: Ram = .{};
    var secure: test_Clocks = .{};
    var non_secure: test_Clocks = .{ .words = test_Words.non_secure };
    var cut: Cut = .{ .clocks = .{ &secure, &non_secure } };
    try store(&cut, &ram, test_Words.non_secure.rvr, 999);
    try store(&cut, &ram, test_Words.non_secure.csr, 0x7);
    try std.testing.expect(cut.fired);
    try std.testing.expectEqual(@as(u64, 0), secure.rearms);
    try std.testing.expectEqual(@as(u64, 1), non_secure.rearms);
    try std.testing.expectEqual(Pending.Bank.non_secure, cut.pending.?.bank);
}

test "a narrow store never cuts" {
    var ram: Ram = .{};
    var clock: test_Clocks = .{};
    var cut: Cut = .{ .clocks = .{ &clock, null } };
    try store(&cut, &ram, test_rvr, 8399);
    const half = [_]u8{ 0x07, 0x00 };
    try cut.see(ram.view(), test_csr, &half);
    try std.testing.expect(!cut.fired);
}

test "multiple stores retain the first state of their instruction" {
    var ram: Ram = .{};
    var clock: test_Clocks = .{};
    var slot: u64 = 2;
    var cut: Cut = .{ .clocks = .{ &clock, null }, .instruction = &slot };
    try store(&cut, &ram, test_rvr, 9);
    try store(&cut, &ram, test_csr, 7);
    try store(&cut, &ram, test_rvr, 4);
    try std.testing.expectEqual(@as(u32, 0), cut.pending.?.old_reload);
    try std.testing.expectEqual(@as(u8, 0), cut.pending.?.old_control);
    try std.testing.expectEqual(@as(u64, 2), clock.rearms);
    _ = cut.takePending();

    slot += 1;
    try store(&cut, &ram, test_rvr, 9);
    try store(&cut, &ram, test_csr, 5);
    _ = cut.takePending();
    slot += 1;
    try store(&cut, &ram, test_csr, 7);
    try store(&cut, &ram, test_rvr, 4);
    try std.testing.expectEqual(@as(u32, 9), cut.pending.?.old_reload);
    try std.testing.expectEqual(@as(u8, 5 & 3), cut.pending.?.old_control);
}
