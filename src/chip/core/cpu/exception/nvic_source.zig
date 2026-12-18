//! The NVIC model (src/chip/periph/nvic/nvic.zig) as the Zig core's exception source.
//! The model reads ICSR, SHPR3, ISER/ISPR and IPR through the core's own
//! bus; taking an exception clears its pending bit and sets its active bit,
//! and a return clears the active bit again.
//!
//! SysTick and PendSV are banked: the source reads their Non-secure copy
//! through the +0x2_0000 alias as Secure, so it is there whatever state is
//! running, and remembers which copy won so taking it clears that copy
//! (RA8EMU-438).
//!
//! The NVIC is one piece of hardware whatever state the core runs in, so the
//! source reads all of it as Secure: the normal window is then the Secure
//! copy, not whichever copy the running state's own view would land on
//! (RA8EMU-465).
const std = @import("std");

const banked_mod = @import("../../banked.zig");
const bus = @import("../bus.zig");
const Entry = @import("active.zig").Entry;
const memmap = @import("../../memmap.zig");
const nvic = @import("../../../periph/nvic/nvic.zig");
const nvic_banked = @import("../../../periph/nvic/banked.zig");
const nvic_clear = @import("../../../periph/nvic/clear.zig");
const nvic_registers = @import("../nvic_registers.zig");
const scs_alias = @import("../../../periph/scs_alias.zig");
const Source = @import("source.zig").Source;

const chip_root = @import("../../../root.zig");
const fixture = @import("test_ram.zig");

/// The bus in the shape the NVIC model's `core` parameter reads.
const Port = struct {
    through: bus.Bus,
    /// The running state, set to Secure while the Non-secure copy is reached.
    banked: ?*banked_mod.Banked = null,
    /// ICSR and SHPR3, both copies, as one pick already read them: the fold
    /// and the pick each read them, and every read crosses the whole bus
    /// (RA8EMU-1120). Neither register changes on a read; a write forgets.
    memo: Memo = .{},

    pub fn readWord(self: *Port, address: u32) bus.Error!u32 {
        if (bypassesCommands(address)) return self.through.registers().readWord(address);
        const slot = Memo.slotOf(address) orelse return self.through.readWord(address);
        if (self.memo.get(slot)) |value| return value;
        const value = try self.through.readWord(address);
        self.memo.put(slot, value);
        return value;
    }

    pub fn writeWord(self: *Port, address: u32, value: u32) bus.Error!void {
        if (Memo.slotOf(address)) |slot| self.memo.forget(slot);
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, value, .little);
        const memory = if (bypassesCommands(address)) self.through.registers() else self.through;
        return memory.write(address, &bytes);
    }

    pub fn readNonSecure(self: *Port, address: u32) bus.Error!u32 {
        const was = self.asSecure();
        defer self.restore(was);
        // A bus with nothing behind the alias has no Non-secure copy.
        return self.readWord(address + scs_alias.offset) catch |err| switch (err) {
            error.Unmapped => 0,
            else => err,
        };
    }

    pub fn writeNonSecure(self: *Port, address: u32, value: u32) bus.Error!void {
        const was = self.asSecure();
        defer self.restore(was);
        return self.writeWord(address + scs_alias.offset, value);
    }

    fn asSecure(self: *Port) ?banked_mod.State {
        const state = self.banked orelse return null;
        const was = state.current;
        state.current = .secure;
        return was;
    }

    fn restore(self: *Port, was: ?banked_mod.State) void {
        if (self.banked) |state| state.current = was orelse return;
    }
};

/// Words a pick reads more than once, read once.
const Memo = struct {
    values: [4]u32 = @splat(0),
    known: u4 = 0,

    fn slotOf(address: u32) ?u2 {
        const icsr = memmap.scb.icsr;
        const shpr3 = memmap.scb.shpr3;
        const alias = scs_alias.offset;
        if (address == icsr) return 0;
        if (address == shpr3) return 1;
        if (address == icsr + alias) return 2;
        if (address == shpr3 + alias) return 3;
        return null;
    }

    fn get(self: *const Memo, slot: u2) ?u32 {
        if (self.known & bit(slot) == 0) return null;
        return self.values[slot];
    }

    fn put(self: *Memo, slot: u2, value: u32) void {
        self.values[slot] = value;
        self.known |= bit(slot);
    }

    fn forget(self: *Memo, slot: u2) void {
        self.known &= ~bit(slot);
    }

    fn bit(slot: u2) u4 {
        return @as(u4, 1) << slot;
    }
};

pub const NvicSource = struct {
    model: nvic.Nvic = .{},
    /// The core's Security state; null on a bus with no Security routing.
    banked: ?*banked_mod.Banked = null,
    /// The banked exception the last winner took from the Non-secure copy.
    last_non_secure: ?u9 = null,
    /// Set when ICER or ICPR may hold a write the fold has not undone yet
    /// (QuietSource.clear_due). Null folds them on every pick.
    clear_due: ?*bool = null,

    pub fn source(self: *NvicSource) Source {
        return .{ .ctx = self, .vtable = &.{ .winner = winner, .taken = taken, .returned = returned } };
    }

    fn winner(ctx: *anyopaque, through: bus.Bus) bus.Error!?Entry {
        const self: *NvicSource = @ptrCast(@alignCast(ctx));
        var port: Port = .{ .through = through, .banked = self.banked };
        const was = port.asSecure();
        defer port.restore(was);
        // Fold the write-to-clear registers first, as the model's own
        // dispatch does: on this bus they are plain memory.
        if (self.linesDue()) {
            try nvic_clear.linesFor(&port, self.model.irq_lines);
            if (self.clear_due) |due| due.* = false;
        }
        try nvic_clear.pends(&port, nvic.clear_bits);
        try nvic_banked.fold(&port);
        const found = (try self.model.pick(&port, null)) orelse return null;
        self.last_non_secure = if (found.non_secure) @intCast(found.number) else null;
        return .{ .number = @intCast(found.number), .priority = found.priority, .non_secure = found.non_secure };
    }

    /// Whether the IRQ lines' clear registers need folding this pick: the
    /// six reads are skipped while nothing can have written them
    /// (RA8EMU-1120).
    fn linesDue(self: *const NvicSource) bool {
        const due = self.clear_due orelse return true;
        return due.*;
    }

    fn taken(ctx: *anyopaque, through: bus.Bus, number: u9) bus.Error!void {
        const self: *NvicSource = @ptrCast(@alignCast(ctx));
        var port: Port = .{ .through = through, .banked = self.banked };
        const was = port.asSecure();
        defer port.restore(was);
        if (self.last_non_secure == number) {
            self.last_non_secure = null;
            try nvic_banked.clear(&port, number);
        } else try nvic.clearPending(&port, number);
        try nvic.setActiveBit(&port, number, true);
    }

    fn returned(ctx: *anyopaque, through: bus.Bus, number: u9) bus.Error!void {
        const self: *NvicSource = @ptrCast(@alignCast(ctx));
        var port: Port = .{ .through = through, .banked = self.banked };
        const was = port.asSecure();
        defer port.restore(was);
        try nvic.setActiveBit(&port, number, false);
    }
};

fn bypassesCommands(address: u32) bool {
    if (nvic_registers.covers(address)) return true;
    const normal = if (address >= scs_alias.scs_ns.first and address <= scs_alias.scs_ns.last)
        address - scs_alias.offset
    else
        address;
    return normal >= memmap.nvic.iabr and normal - memmap.nvic.iabr < 0x40;
}

const test_icsr: u32 = 0xE000_ED04;

const test_shpr3: u32 = 0xE000_ED20;

const iser0: u32 = 0xE000_E100;

const ispr0: u32 = 0xE000_E200;

const iabr0: u32 = 0xE000_E300;

const ipr0: u32 = 0xE000_E400;

const icer0: u32 = 0xE000_E180;

test "nothing pending gives no winner" {
    var ram: fixture.Ram = .{};
    var t_nvic: NvicSource = .{};
    try std.testing.expect((try t_nvic.source().winner(ram.view())) == null);
}

test "PendSV comes with its SHPR3 priority and taking it clears the pend" {
    var ram: fixture.Ram = .{};
    var t_nvic: NvicSource = .{};
    ram.putWord(test_icsr, 1 << 28);
    ram.putWord(test_shpr3, 0xE0F0_0000);
    const source = t_nvic.source();
    const found = (try source.winner(ram.view())).?;
    try std.testing.expectEqual(@as(u9, 14), found.number);
    try std.testing.expectEqual(@as(u8, 0xF0), found.priority);
    try source.taken(ram.view(), 14);
    try std.testing.expectEqual(@as(u32, 0), ram.word(test_icsr) & (1 << 28));
}

test "an enabled IRQ line wins over a less urgent PendSV and is marked active" {
    var ram: fixture.Ram = .{};
    var t_nvic: NvicSource = .{};
    ram.putWord(test_icsr, 1 << 28);
    ram.putWord(test_shpr3, 0xF0F0_0000);
    ram.putWord(iser0, 1 << 3);
    ram.putWord(ispr0, 1 << 3);
    ram.putWord(ipr0, 0x4000_0000); // line 3 at 0x40
    const source = t_nvic.source();
    const found = (try source.winner(ram.view())).?;
    try std.testing.expectEqual(@as(u9, 16 + 3), found.number);
    try source.taken(ram.view(), found.number);
    try std.testing.expectEqual(@as(u32, 0), ram.word(ispr0));
    try std.testing.expectEqual(@as(u32, 1 << 3), ram.word(iabr0));
    try source.returned(ram.view(), found.number);
    try std.testing.expectEqual(@as(u32, 0), ram.word(iabr0));
}

test "a pending line that is not enabled is not a winner" {
    var ram: fixture.Ram = .{};
    var t_nvic: NvicSource = .{};
    ram.putWord(ispr0, 1 << 3);
    try std.testing.expect((try t_nvic.source().winner(ram.view())) == null);
}

test "two lines in the same group are taken in subpriority order" {
    var ram: fixture.Ram = .{};
    var t_nvic: NvicSource = .{};
    ram.putWord(iser0, (1 << 3) | (1 << 5));
    ram.putWord(ispr0, (1 << 3) | (1 << 5));
    ram.putWord(ipr0, 0x6000_0000); // line 3 at 0x60
    ram.putWord(ipr0 + 4, 0x0000_4000); // line 5 at 0x40
    const source = t_nvic.source();
    const first = (try source.winner(ram.view())).?;
    try std.testing.expectEqual(@as(u9, 16 + 5), first.number);
    try source.taken(ram.view(), first.number);
    const second = (try source.winner(ram.view())).?;
    try std.testing.expectEqual(@as(u9, 16 + 3), second.number);
    try std.testing.expectEqual(@as(u8, 0x60), second.priority);
}

test "equal priority and subpriority go to the lower exception number" {
    var ram: fixture.Ram = .{};
    var t_nvic: NvicSource = .{};
    ram.putWord(iser0, (1 << 2) | (1 << 6));
    ram.putWord(ispr0, (1 << 2) | (1 << 6));
    ram.putWord(ipr0, 0x0040_0000); // line 2 at 0x40
    ram.putWord(ipr0 + 4, 0x0040_0000); // line 6 at 0x40
    const found = (try t_nvic.source().winner(ram.view())).?;
    try std.testing.expectEqual(@as(u9, 16 + 2), found.number);
}

test "a Non-secure PendSV wins from its own copy and taking it clears only that copy" {
    var ram: fixture.Ram = .{};
    var t_nvic: NvicSource = .{};
    ram.putWord(test_icsr, 1 << 28);
    ram.putWord(test_shpr3, 0x00F0_0000);
    ram.putWord(test_icsr + 0x2_0000, 1 << 28);
    ram.putWord(test_shpr3 + 0x2_0000, 0x0040_0000);
    const source = t_nvic.source();
    const found = (try source.winner(ram.view())).?;
    try std.testing.expectEqual(@as(u9, 14), found.number);
    try std.testing.expectEqual(@as(u8, 0x40), found.priority);
    try std.testing.expect(found.non_secure);
    try source.taken(ram.view(), 14);
    try std.testing.expectEqual(@as(u32, 0), ram.word(test_icsr + 0x2_0000));
    try std.testing.expectEqual(@as(u32, 1 << 28), ram.word(test_icsr));
    const next = (try source.winner(ram.view())).?;
    try std.testing.expect(!next.non_secure);
}

/// The fixture RAM behind a bus that banks the normal SCS window by the
/// running state, as the board's SCS routing does: Non-secure code there
/// lands on the Non-secure copy.
const Routed = struct {
    ram: *fixture.Ram,
    state: *chip_root.core.banked.Banked,

    fn view(self: *Routed) chip_root.core.cpu.bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn land(self: *Routed, address: u32) u32 {
        const normal = address >= fixture.scs and address < fixture.scs + 0x1000;
        return if (normal and self.state.current == .non_secure) address + 0x2_0000 else address;
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) chip_root.core.cpu.bus.Error!void {
        const self: *Routed = @ptrCast(@alignCast(ctx));
        return self.ram.view().read(self.land(address), into);
    }

    fn write(ctx: *anyopaque, address: u32, from: []const u8) chip_root.core.cpu.bus.Error!void {
        const self: *Routed = @ptrCast(@alignCast(ctx));
        return self.ram.view().write(self.land(address), from);
    }
};

test "a Non-secure SysTick pended while Non-secure runs is taken Non-secure only" {
    var ram: fixture.Ram = .{};
    var state: chip_root.core.banked.Banked = .{};
    state.current = .non_secure;
    var routed: Routed = .{ .ram = &ram, .state = &state };
    var t_nvic: NvicSource = .{ .banked = &state };
    ram.putWord(test_icsr + 0x2_0000, 1 << 26);
    ram.putWord(test_shpr3 + 0x2_0000, 0x4000_0000);
    const source = t_nvic.source();
    const found = (try source.winner(routed.view())).?;
    try std.testing.expectEqual(@as(u9, 15), found.number);
    try std.testing.expect(found.non_secure);
    try std.testing.expectEqual(chip_root.core.banked.State.non_secure, state.current);
    try source.taken(routed.view(), 15);
    try std.testing.expectEqual(@as(u32, 0), ram.word(test_icsr + 0x2_0000));
    try std.testing.expect((try source.winner(routed.view())) == null);
}

test "the clear registers are folded only while marked due, and the fold clears the mark" {
    var ram: fixture.Ram = .{};
    var due = false;
    var t_nvic: NvicSource = .{ .clear_due = &due };
    ram.putWord(iser0, 1 << 3);
    ram.putWord(ispr0, 1 << 3);
    ram.putWord(icer0, 1 << 3);
    const source = t_nvic.source();
    // Not due: ICER is left alone, so line 3 is still enabled and wins.
    try std.testing.expectEqual(@as(u9, 16 + 3), (try source.winner(ram.view())).?.number);
    try std.testing.expectEqual(@as(u32, 1 << 3), ram.word(icer0));
    due = true;
    try std.testing.expect((try source.winner(ram.view())) == null);
    try std.testing.expectEqual(@as(u32, 0), ram.word(iser0));
    try std.testing.expectEqual(@as(u32, 0), ram.word(icer0));
    try std.testing.expect(!due);
}

test "a source with no mark folds the clear registers every pick" {
    var ram: fixture.Ram = .{};
    var t_nvic: NvicSource = .{};
    ram.putWord(iser0, 1 << 3);
    ram.putWord(ispr0, 1 << 3);
    ram.putWord(icer0, 1 << 3);
    try std.testing.expect((try t_nvic.source().winner(ram.view())) == null);
    try std.testing.expectEqual(@as(u32, 0), ram.word(iser0));
}
