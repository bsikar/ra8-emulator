//! Himax HX6538 dual-core IPC Mailbox (`MAILBOX` at `0x4400_A000` / `0x5400_A000`).
//!
//! Layout from `hx_drv_mb.h` and `libdriver.a`:
//!   +0x000  CM55M_STATUS (RO)  pending IRQ bitmap for CM55M (`IRQ7`)
//!   +0x004  CM55M_TRIG   (WO)  write 1s to assert bits in CM55M_STATUS
//!   +0x008  CM55M_CLR    (W1C) write 1s to clear bits in CM55M_STATUS
//!   +0x010  CM55S_STATUS (RO)  pending IRQ bitmap for CM55S (`IRQ7`)
//!   +0x014  CM55S_TRIG   (WO)  write 1s to assert bits in CM55S_STATUS
//!   +0x018  CM55S_CLR    (W1C) write 1s to clear bits in CM55S_STATUS
//!   +0x100..+0x15C  24 x 32-bit shared mailbox words
//!   +0x200..+0x25C  24 x atomic hardware mutexes (1=free/claim-on-read, write 1=release)
const std = @import("std");

const lanes = @import("../../../periph/lanes.zig");
const registry = @import("../../../periph/registry.zig");

pub const base: u32 = 0x5400_A000;
pub const size: u32 = 0x1000;
pub const irq_line: u16 = 7;
const share_count: usize = 24;
const mutex_count: usize = 24;

pub const regs = struct {
    const cm55m_status: u32 = 0x000;
    const cm55m_trig: u32 = 0x004;
    const cm55m_clr: u32 = 0x008;
    const cm55s_status: u32 = 0x010;
    const cm55s_trig: u32 = 0x014;
    const cm55s_clr: u32 = 0x018;
    const share_base: u32 = 0x100;
    const mutex_base: u32 = 0x200;
};

pub const Mailbox = struct {
    cm55m_status: u32 = 0,
    cm55s_status: u32 = 0,
    share: [share_count]u32 = @splat(0),
    mutex: [mutex_count]u32 = @splat(1),

    pub fn block(self: *Mailbox) registry.Block {
        return .{
            .name = "hx_mailbox",
            .base = base,
            .size = size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = peekThunk,
        };
    }

    pub fn pendingM(self: *const Mailbox) bool {
        return self.cm55m_status != 0;
    }

    pub fn pendingS(self: *const Mailbox) bool {
        return self.cm55s_status != 0;
    }

    pub fn read(self: *Mailbox, offset: u32) u32 {
        return switch (offset) {
            regs.cm55m_status, regs.cm55m_clr => self.cm55m_status,
            regs.cm55s_status, regs.cm55s_clr => self.cm55s_status,
            else => self.readArray(offset),
        };
    }

    pub fn peek(self: *const Mailbox, offset: u32) u32 {
        return switch (offset) {
            regs.cm55m_status, regs.cm55m_clr => self.cm55m_status,
            regs.cm55s_status, regs.cm55s_clr => self.cm55s_status,
            else => self.peekArray(offset),
        };
    }

    pub fn write(self: *Mailbox, offset: u32, value: u32) void {
        switch (offset) {
            regs.cm55m_trig => self.cm55m_status |= value,
            regs.cm55m_clr => self.cm55m_status &= ~value,
            regs.cm55s_trig => self.cm55s_status |= value,
            regs.cm55s_clr => self.cm55s_status &= ~value,
            else => self.writeArray(offset, value),
        }
    }

    fn readArray(self: *Mailbox, offset: u32) u32 {
        if (shareIndex(offset)) |idx| return self.share[idx];
        if (mutexIndex(offset)) |idx| {
            const prev = self.mutex[idx];
            if (prev != 0) self.mutex[idx] = 0;
            return prev;
        }
        return 0;
    }

    fn peekArray(self: *const Mailbox, offset: u32) u32 {
        if (shareIndex(offset)) |idx| return self.share[idx];
        if (mutexIndex(offset)) |idx| return self.mutex[idx];
        return 0;
    }

    fn writeArray(self: *Mailbox, offset: u32, value: u32) void {
        if (shareIndex(offset)) |idx| {
            self.share[idx] = value;
            return;
        }
        if (mutexIndex(offset)) |idx| {
            if (value & 1 != 0) self.mutex[idx] = 1;
        }
    }

    fn shareIndex(offset: u32) ?usize {
        if (offset < regs.share_base or offset >= regs.share_base + share_count * 4) return null;
        if (offset & 3 != 0) return null;
        return (offset - regs.share_base) / 4;
    }

    fn mutexIndex(offset: u32) ?usize {
        if (offset < regs.mutex_base or offset >= regs.mutex_base + mutex_count * 4) return null;
        if (offset & 3 != 0) return null;
        return (offset - regs.mutex_base) / 4;
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    if (width == 0 or address < base or address - base >= size) return 0;
    const self: *Mailbox = @ptrCast(@alignCast(context));
    const off = address - base;
    return lanes.part(self.read(lanes.word(off)), lanes.lane(off), width);
}

fn peekThunk(context: *anyopaque, address: u32, width: u3) u32 {
    if (width == 0 or address < base or address - base >= size) return 0;
    const self: *const Mailbox = @ptrCast(@alignCast(context));
    const off = address - base;
    return lanes.part(self.peek(lanes.word(off)), lanes.lane(off), width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    if (width == 0 or address < base or address - base >= size) return;
    const self: *Mailbox = @ptrCast(@alignCast(context));
    const off = address - base;
    const woff = lanes.word(off);
    const current = if (Mailbox.shareIndex(woff) != null) self.peek(woff) else 0;
    self.write(woff, lanes.merge(current, lanes.lane(off), width, value));
}

const mailbox = @This();

test "mailbox trigger and W1C clear isolate CM55M and CM55S status" {
    var mb: mailbox.Mailbox = .{};
    try std.testing.expect(!mb.pendingM());
    try std.testing.expect(!mb.pendingS());

    mb.write(mailbox.regs.cm55s_trig, 0x05);
    try std.testing.expect(!mb.pendingM());
    try std.testing.expect(mb.pendingS());
    try std.testing.expectEqual(@as(u32, 0x05), mb.read(mailbox.regs.cm55s_status));

    mb.write(mailbox.regs.cm55s_clr, 0x01);
    try std.testing.expectEqual(@as(u32, 0x04), mb.read(mailbox.regs.cm55s_status));
    mb.write(mailbox.regs.cm55s_clr, 0x04);
    try std.testing.expect(!mb.pendingS());

    mb.write(mailbox.regs.cm55m_trig, 0x80);
    try std.testing.expect(mb.pendingM());
    mb.write(mailbox.regs.cm55m_clr, 0x80);
    try std.testing.expect(!mb.pendingM());
}

test "mailbox shared words and read-to-claim atomic mutexes" {
    var mb: mailbox.Mailbox = .{};
    mb.write(mailbox.regs.share_base + 0 * 4, 0xDEAD_BEEF);
    mb.write(mailbox.regs.share_base + 23 * 4, 0xCAFE_BABE);
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), mb.read(mailbox.regs.share_base));
    try std.testing.expectEqual(@as(u32, 0xCAFE_BABE), mb.read(mailbox.regs.share_base + 23 * 4));

    // Mutexes reset to 1 (unlocked); first read claims (returns 1, clears to 0).
    try std.testing.expectEqual(@as(u32, 1), mb.peek(mailbox.regs.mutex_base + 4));
    try std.testing.expectEqual(@as(u32, 1), mb.read(mailbox.regs.mutex_base + 4));
    try std.testing.expectEqual(@as(u32, 0), mb.read(mailbox.regs.mutex_base + 4));

    mb.write(mailbox.regs.mutex_base + 4, 1);
    try std.testing.expectEqual(@as(u32, 1), mb.read(mailbox.regs.mutex_base + 4));
}

test "mailbox thunks respect byte lanes and isolate W1C narrow writes" {
    var mb: mailbox.Mailbox = .{};
    const blk = mb.block();
    blk.writeFn(blk.context, mailbox.base + mailbox.regs.share_base, 4, 0x1122_3344);
    blk.writeFn(blk.context, mailbox.base + mailbox.regs.share_base + 1, 1, 0xAA);
    try std.testing.expectEqual(@as(u32, 0x1122_AA44), blk.readFn(blk.context, mailbox.base + mailbox.regs.share_base, 4));
    try std.testing.expectEqual(@as(u32, 0xAA), blk.readFn(blk.context, mailbox.base + mailbox.regs.share_base + 1, 1));
    blk.writeFn(blk.context, mailbox.base + mailbox.regs.cm55m_trig, 4, 0x0101);
    blk.writeFn(blk.context, mailbox.base + mailbox.regs.cm55m_clr, 1, 0x01);
    try std.testing.expectEqual(@as(u32, 0x0100), mb.cm55m_status);
}

test "hx6538 mailbox thunks guard width zero and out-of-window addresses without claiming mutexes" {
    var mb: mailbox.Mailbox = .{};
    const blk = mb.block();
    const peek = blk.peekFn orelse return error.MissingPeek;

    // Width-0 read on a free mutex must return 0 and NOT claim it.
    try std.testing.expectEqual(@as(u32, 0), blk.readFn(blk.context, mailbox.base + 0x200, 0));
    try std.testing.expectEqual(@as(u32, 1), peek(blk.context, mailbox.base + 0x200, 4));
    try std.testing.expectEqual(@as(u32, 0), peek(blk.context, mailbox.base + 0x200, 0));

    // Width-0 write must not corrupt share words or trigger IRQs.
    mb.write(0x100, 0x1234_5678);
    blk.writeFn(blk.context, mailbox.base + 0x100, 0, 0xFFFF_FFFF);
    blk.writeFn(blk.context, mailbox.base + 0x004, 0, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), mb.peek(0x100));
    try std.testing.expect(!mb.pendingM());

    // Below-base and past-end addresses return 0 / no-op without underflow panic.
    try std.testing.expectEqual(@as(u32, 0), blk.readFn(blk.context, mailbox.base - 4, 4));
    try std.testing.expectEqual(@as(u32, 0), peek(blk.context, mailbox.base + mailbox.size, 4));
    blk.writeFn(blk.context, mailbox.base - 4, 4, 0x1);
    blk.writeFn(blk.context, mailbox.base + mailbox.size, 4, 0x1);
    try std.testing.expect(!mb.pendingM());
}

test "hx6538 mailbox mutex write zero leaves claimed mutex locked and bounds-checks index 24" {
    var mb: mailbox.Mailbox = .{};
    // Claim mutex 23 (last valid); writing 0 keeps it claimed; writing 1 releases it.
    try std.testing.expectEqual(@as(u32, 1), mb.read(0x200 + 23 * 4));
    try std.testing.expectEqual(@as(u32, 0), mb.peek(0x200 + 23 * 4));
    mb.write(0x200 + 23 * 4, 0);
    try std.testing.expectEqual(@as(u32, 0), mb.peek(0x200 + 23 * 4));
    mb.write(0x200 + 23 * 4, 1);
    try std.testing.expectEqual(@as(u32, 1), mb.peek(0x200 + 23 * 4));

    // Out-of-range (index 24) and unaligned direct offsets return 0 and ignore writes.
    mb.write(0x100 + 24 * 4, 0xABCD);
    mb.write(0x102, 0xABCD);
    mb.write(0x200 + 24 * 4, 1);
    try std.testing.expectEqual(@as(u32, 0), mb.read(0x100 + 24 * 4));
    try std.testing.expectEqual(@as(u32, 0), mb.read(0x102));
    try std.testing.expectEqual(@as(u32, 0), mb.peek(0x200 + 24 * 4));
    try std.testing.expectEqual(@as(u32, 0), mb.peek(0x202));
}

test "hx6538 mailbox status aliases, WO triggers, and peekThunk non-destructive reads" {
    var mb: mailbox.Mailbox = .{};
    const blk = mb.block();
    const peek = blk.peekFn orelse return error.MissingPeek;

    mb.write(0x004, 0x00AA_0055);
    mb.write(0x014, 0x000F_00F0);
    // TRIG registers are WO (read/peek 0); CLR aliases read back STATUS.
    try std.testing.expectEqual(@as(u32, 0), mb.read(0x004));
    try std.testing.expectEqual(@as(u32, 0), mb.peek(0x014));
    try std.testing.expectEqual(@as(u32, 0x00AA_0055), mb.read(0x008));
    try std.testing.expectEqual(@as(u32, 0x000F_00F0), mb.peek(0x018));

    // Halfword thunk reads/writes on share and CM55S_CLR isolate lanes.
    blk.writeFn(blk.context, mailbox.base + 0x108, 4, 0xAAAA_BBBB);
    blk.writeFn(blk.context, mailbox.base + 0x10A, 2, 0x1234);
    try std.testing.expectEqual(@as(u32, 0x1234_BBBB), peek(blk.context, mailbox.base + 0x108, 4));
    blk.writeFn(blk.context, mailbox.base + 0x01A, 2, 0x000F);
    try std.testing.expectEqual(@as(u32, 0x0000_00F0), mb.cm55s_status);
}

test "hx6538 mailbox all 24 shared slots and 24 mutexes operate independently" {
    var mb: mailbox.Mailbox = .{};
    for (0..24) |i| {
        const off: u32 = @intCast(i * 4);
        mb.write(0x100 + off, 0xA000_0000 | @as(u32, @intCast(i)));
        try std.testing.expectEqual(@as(u32, 1), mb.read(0x200 + off));
        try std.testing.expectEqual(@as(u32, 0), mb.read(0x200 + off));
    }
    for (0..24) |i| {
        const off: u32 = @intCast(i * 4);
        try std.testing.expectEqual(0xA000_0000 | @as(u32, @intCast(i)), mb.peek(0x100 + off));
        try std.testing.expectEqual(@as(u32, 0), mb.peek(0x200 + off));
    }
}
