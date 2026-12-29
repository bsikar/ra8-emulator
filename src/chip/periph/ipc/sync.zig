//! IPCSEMn and the NMI windows: the half of the IPC block below the channels.
//!
//! Everything under offset 0xC0 in the IPC window is the cross-core handshake
//! that is not a message: sixteen hardware semaphores and, per unit, a
//! one-bit NMI doorbell. The channel FIFOs above carry the payload; these
//! carry the right to touch what the payload points at.
//!
//!   IPCSEM0..15   +0x000 .. +0x03C, 4 bytes apart, LOCK at bit 0
//!   IPC0NMI       +0x080  STA, +0x084 SET, +0x088 CLR   (CPU1 -> CPU0)
//!   IPC1NMI       +0x090  STA, +0x094 SET, +0x098 CLR   (CPU0 -> CPU1)
//!
//! A SEMAPHORE IS TAKEN BY READING IT. HUM Ch 3.2.3 p 210: the set condition
//! for LOCK is the read itself, and the read hands back the value from
//! BEFORE the set. So a claimant that reads 0 has just won the lock, and one
//! that reads 1 found it already held by somebody else. Release is the
//! opposite direction and the usual one: write a 1 to LOCK to clear it.
//! ra8_ipc_sem_try_take in the firmware is exactly that pair, and
//! ra8_ipc_sem_is_locked has to release after a diagnostic read precisely
//! because the read took the lock as a side effect.
//!
//! That side effect is the whole reason this file exists. Before it, the
//! region was a plain shadow: a read answered the last word written, so a
//! core that claimed a semaphore read back 0 and believed it won, and the
//! second core reading the same register also read 0 and believed the same
//! thing. Two winners, no contention ever reported, and a firmware bug that
//! only shows up on silicon. dev is worse again: it answers zero to every
//! read down here and drops every write, so a driver spinning on
//! ra8_ipc_sem_take_timeout gets 0 forever and always wins.
//!
//! A READ THAT CANNOT CARRY LOCK CANNOT TAKE IT. LOCK is bit 0, so it lives
//! in the lowest byte of the word and an access that does not name that byte
//! carries none of it. The take used to fire on any read landing anywhere in
//! a semaphore's word, and the caller above then cut the answer down to the
//! lanes the access named, which above bit 0 is nothing. So a byte read at
//! IPCSEM0+1 took a lock that was free and answered 0, and 0 is precisely
//! what ra8_ipc_sem_try_take reads as "we just acquired": the probe took the
//! lock and the next honest claimant was told it had won a lock somebody
//! else was holding. TWO WINNERS, which is the exact failure this file's
//! read side effect exists to make visible rather than to manufacture. Now
//! an access that names no part of LOCK takes nothing, is counted, and reads
//! back zero, leaving the lock where it stood.
//!
//! THE WRITE SIDE ALREADY HAD THIS RIGHT, the same way sci.zig's TDR did
//! before its read side was fixed: release() tests `value & sem.lock`, so a
//! byte store of 1 at IPCSEM0+1 arrives merged as 0x0100 and releases
//! nothing. Only the read direction was missing the rule.
//!
//! NOT MODELLED, AND NOT GUESSED: IPCSAR / IPCPAR, the security and
//! privilege attribution for these registers, which live in CPSCU at
//! 0x4000_8610 and not in this window. An NMI a core raises at itself is
//! latched and counted but nothing is delivered: the NMI path into the
//! engine is a later slice, and the status bit a driver polls is the part a
//! headless run can check today.
const std = @import("std");

const chip_root = @import("../../root.zig");

/// Semaphore geometry (ra8_hal/regs/ipc.zig, IPCSEM0 0x000 .. IPCSEM15 0x03C).
pub const sem = struct {
    pub const base: u32 = 0x000;
    pub const count: usize = 16;
    pub const stride: u32 = 0x4;
    pub const span: u32 = stride * count;
    /// LOCK, bit 0: set by reading, cleared by writing a one.
    pub const lock: u32 = 0x0000_0001;
};

/// NMI geometry: two unit windows, 0x10 apart, three registers each.
pub const nmi = struct {
    pub const base: u32 = 0x080;
    pub const units: usize = 2;
    pub const stride: u32 = 0x10;
    pub const span: u32 = stride * units;
    pub const off_sta: u32 = 0x00;
    const off_set: u32 = 0x04;
    pub const off_clr: u32 = 0x08;
    /// The single request bit each of the three registers carries.
    pub const bit: u32 = 0x0000_0001;
};

/// What a read of a semaphore told the reader, which is not what it left
/// behind: the value returned is the state before the read took the lock.
const Claim = enum { won, contended };

/// One semaphore: a lock bit, and enough counting to say who lost.
const Semaphore = struct {
    locked: bool = false,
    /// Reads that found it free and therefore took it.
    takes: u32 = 0,
    /// Reads that found it already held.
    contentions: u32 = 0,
    /// Writes of a one that dropped a lock that was standing.
    releases: u32 = 0,
    /// Writes of a one at a lock nobody held.
    stray_releases: u32 = 0,
    /// Reads that named no part of LOCK, so they took nothing.
    unnamed_reads: u32 = 0,

    pub fn quiet(self: *const Semaphore) bool {
        return !self.locked and self.takes == 0 and self.contentions == 0 and
            self.releases == 0 and self.stray_releases == 0 and
            self.unnamed_reads == 0;
    }

    /// The read: hand back the value as it stood, then set LOCK regardless.
    /// Both halves matter, and the second is the one a shadow never does.
    pub fn take(self: *Semaphore) Claim {
        const held = self.locked;
        self.locked = true;
        if (held) {
            self.contentions +%= 1;
            return .contended;
        }
        self.takes +%= 1;
        return .won;
    }

    /// Write-one-to-clear. A zero written here says nothing at all, which is
    /// why a driver clearing a lock with a plain store of zero never does.
    pub fn release(self: *Semaphore, value: u32) void {
        if (value & sem.lock == 0) return;
        if (self.locked) {
            self.releases +%= 1;
        } else {
            self.stray_releases +%= 1;
        }
        self.locked = false;
    }
};

/// One NMI doorbell: the latched request, and the traffic over it.
const Doorbell = struct {
    pending: bool = false,
    /// Writes of a one at NMISET.
    sends: u32 = 0,
    /// Sends that landed on a request already standing: the receiver has not
    /// acknowledged the first one, and on silicon the second is not a second
    /// NMI, it is the same bit still up.
    coalesced: u32 = 0,
    /// Writes of a one at NMICLR that dropped a standing request.
    acks: u32 = 0,
    nmi_due: bool = false,

    pub fn quiet(self: *const Doorbell) bool {
        return !self.pending and self.sends == 0 and self.coalesced == 0 and
            self.acks == 0;
    }

    pub fn set(self: *Doorbell, value: u32) void {
        if (value & nmi.bit == 0) return;
        self.sends +%= 1;
        if (self.pending) {
            self.coalesced +%= 1;
        } else {
            self.nmi_due = true;
        }
        self.pending = true;
    }

    pub fn clear(self: *Doorbell, value: u32) void {
        if (value & nmi.bit == 0) return;
        if (self.pending) self.acks +%= 1;
        self.pending = false;
    }

    pub fn status(self: *const Doorbell) u32 {
        return if (self.pending) nmi.bit else 0;
    }
};

/// Where an offset below the channel windows lands.
pub const Target = union(enum) {
    semaphore: usize,
    nmi_status: usize,
    nmi_set: usize,
    nmi_clear: usize,
};

/// Decode an IPC window offset below 0xC0. Null means the gaps: 0x040..0x07F
/// and the two unused words in each NMI unit window, which stay shadow.
pub fn decode(offset: u32) ?Target {
    if (offset < sem.span) return .{ .semaphore = offset / sem.stride };
    if (offset < nmi.base or offset >= nmi.base + nmi.span) return null;
    const relative = offset - nmi.base;
    const unit = relative / nmi.stride;
    return switch ((relative % nmi.stride) & ~@as(u32, 3)) {
        nmi.off_sta => .{ .nmi_status = unit },
        nmi.off_set => .{ .nmi_set = unit },
        nmi.off_clr => .{ .nmi_clear = unit },
        else => null,
    };
}

/// The semaphore file and both doorbells, as one thing the IPC block owns.
pub const Sync = struct {
    semaphores: [sem.count]Semaphore = @splat(Semaphore{}),
    doorbells: [nmi.units]Doorbell = @splat(Doorbell{}),

    pub fn quiet(self: *const Sync) bool {
        for (&self.semaphores) |*one| {
            if (!one.quiet()) return false;
        }
        for (&self.doorbells) |*one| {
            if (!one.quiet()) return false;
        }
        return true;
    }

    /// Semaphores currently held, for the end-of-run line.
    pub fn held(self: *const Sync) usize {
        var total: usize = 0;
        for (&self.semaphores) |*one| {
            if (one.locked) total += 1;
        }
        return total;
    }

    /// Reads that found a semaphore already taken, across the whole file.
    pub fn contentions(self: *const Sync) u32 {
        var total: u32 = 0;
        for (&self.semaphores) |*one| {
            total +%= one.contentions;
        }
        return total;
    }

    /// The read side. Returns null for an offset this file does not own, so
    /// the caller falls through to its shadow.
    ///
    /// `named` is the bits of the word the access actually reaches, which
    /// decides whether a semaphore read is a take at all: LOCK is bit 0 and
    /// an access that does not name it cannot carry it either way.
    pub fn read(self: *Sync, offset: u32, named: u32) ?u32 {
        const target = decode(offset) orelse return null;
        return switch (target) {
            .semaphore => |index| blk: {
                if (named & sem.lock == 0) {
                    self.semaphores[index].unnamed_reads +%= 1;
                    break :blk 0;
                }
                break :blk switch (self.semaphores[index].take()) {
                    .won => 0,
                    .contended => sem.lock,
                };
            },
            .nmi_status => |unit| self.doorbells[unit].status(),
            // SET and CLR are actions; a read of one finds nothing behind it.
            .nmi_set, .nmi_clear => 0,
        };
    }

    /// Whether `times` more reads like this one would each find the same
    /// semaphore held and change only its contended count; when so, they
    /// are counted. Times 0 only asks (RA8EMU-595). A free semaphore does
    /// not repeat (the read takes it), nor does NMI status, which the other
    /// core can set.
    pub fn repeat(self: *Sync, offset: u32, named: u32, times: u64) bool {
        const target = decode(offset) orelse return false;
        const index = switch (target) {
            .semaphore => |at| at,
            else => return false,
        };
        const one = &self.semaphores[index];
        if (named & sem.lock == 0 or !one.locked) return false;
        one.contentions +%= @truncate(times);
        return true;
    }

    /// The write side. Returns whether this file took the store.
    pub fn write(self: *Sync, offset: u32, value: u32) bool {
        const target = decode(offset) orelse return false;
        switch (target) {
            .semaphore => |index| self.semaphores[index].release(value),
            .nmi_set => |unit| self.doorbells[unit].set(value),
            .nmi_clear => |unit| self.doorbells[unit].clear(value),
            // NMISTA is status, and status does not take a store.
            .nmi_status => {},
        }
        return true;
    }

    pub fn takeNmi(self: *Sync, unit: usize) bool {
        if (unit >= nmi.units) return false;
        const hit = self.doorbells[unit].nmi_due;
        self.doorbells[unit].nmi_due = false;
        return hit;
    }
};

/// The address of one semaphore inside the IPC window, relative to its base.
pub fn semOffset(index: usize) u32 {
    return sem.base + @as(u32, @intCast(index)) * sem.stride;
}

/// The address of one NMI register inside the IPC window, relative to base.
fn nmiOffset(unit: usize, register: u32) u32 {
    return nmi.base + @as(u32, @intCast(unit)) * nmi.stride + register;
}

const ipc = chip_root.periph.ipc;

const sync = @This();

const sem_lock = sync.sem.lock;

const nmi_bit = sync.nmi.bit;

fn semAddress(index: usize) u32 {
    return ipc.win_base + sync.semOffset(index);
}

fn nmiAddress(unit: usize, register: u32) u32 {
    return ipc.win_base + sync.nmiOffset(unit, register);
}

test "a read of a free semaphore answers zero and takes the lock" {
    var unit = ipc.Ipc.init();
    try std.testing.expectEqual(@as(u32, 0), unit.read(semAddress(0), 4));
    try std.testing.expect(unit.locks.semaphores[0].locked);
    try std.testing.expectEqual(@as(u32, 1), unit.locks.semaphores[0].takes);
}

test "the second claimant is told it lost" {
    var unit = ipc.Ipc.init();
    _ = unit.read(semAddress(3), 4);
    try std.testing.expectEqual(sem_lock, unit.read(semAddress(3), 4));
    try std.testing.expectEqual(@as(u32, 1), unit.locks.semaphores[3].contentions);
    try std.testing.expectEqual(@as(u32, 1), unit.locks.contentions());
}

test "a contended read leaves the lock standing for the holder" {
    var unit = ipc.Ipc.init();
    _ = unit.read(semAddress(5), 4);
    _ = unit.read(semAddress(5), 4);
    try std.testing.expect(unit.locks.semaphores[5].locked);
    try std.testing.expectEqual(@as(usize, 1), unit.locks.held());
}

test "writing a one releases the lock" {
    var unit = ipc.Ipc.init();
    _ = unit.read(semAddress(7), 4);
    unit.write(semAddress(7), 4, sem_lock);
    try std.testing.expect(!unit.locks.semaphores[7].locked);
    try std.testing.expectEqual(@as(u32, 1), unit.locks.semaphores[7].releases);
    try std.testing.expectEqual(@as(u32, 0), unit.read(semAddress(7), 4));
}

test "writing a zero releases nothing" {
    var unit = ipc.Ipc.init();
    _ = unit.read(semAddress(2), 4);
    unit.write(semAddress(2), 4, 0);
    try std.testing.expect(unit.locks.semaphores[2].locked);
    try std.testing.expectEqual(@as(u32, 0), unit.locks.semaphores[2].releases);
}

test "a release nobody was holding is counted apart" {
    var unit = ipc.Ipc.init();
    unit.write(semAddress(1), 4, sem_lock);
    try std.testing.expectEqual(@as(u32, 1), unit.locks.semaphores[1].stray_releases);
    try std.testing.expectEqual(@as(u32, 0), unit.locks.semaphores[1].releases);
}

test "the sixteen semaphores are separate locks" {
    var unit = ipc.Ipc.init();
    _ = unit.read(semAddress(0), 4);
    try std.testing.expectEqual(@as(u32, 0), unit.read(semAddress(15), 4));
    try std.testing.expectEqual(@as(usize, 2), unit.locks.held());
    try std.testing.expectEqual(sem_lock, unit.read(semAddress(15), 4));
}

test "the semaphore file ends before the gap at 0x40" {
    try std.testing.expect(sync.decode(sync.semOffset(15)) != null);
    try std.testing.expect(sync.decode(sync.sem.span) == null);
}

test "the gap above the semaphores is still shadow" {
    var unit = ipc.Ipc.init();
    const address = ipc.win_base + 0x40;
    unit.write(address, 4, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), unit.read(address, 4));
}

test "a narrow read of a semaphore still takes the lock" {
    var unit = ipc.Ipc.init();
    try std.testing.expectEqual(@as(u32, 0), unit.read(semAddress(4), 1));
    try std.testing.expect(unit.locks.semaphores[4].locked);
    try std.testing.expectEqual(@as(u32, 1), unit.read(semAddress(4), 1));
}

test "NMISET raises the status bit the receiver polls" {
    var unit = ipc.Ipc.init();
    try std.testing.expectEqual(@as(u32, 0), unit.read(nmiAddress(0, sync.nmi.off_sta), 4));
    unit.write(nmiAddress(0, sync.nmi.off_set), 4, nmi_bit);
    try std.testing.expectEqual(nmi_bit, unit.read(nmiAddress(0, sync.nmi.off_sta), 4));
    try std.testing.expectEqual(@as(u32, 1), unit.locks.doorbells[0].sends);
}

test "NMICLR drops it again" {
    var unit = ipc.Ipc.init();
    unit.write(nmiAddress(1, sync.nmi.off_set), 4, nmi_bit);
    unit.write(nmiAddress(1, sync.nmi.off_clr), 4, nmi_bit);
    try std.testing.expectEqual(@as(u32, 0), unit.read(nmiAddress(1, sync.nmi.off_sta), 4));
    try std.testing.expectEqual(@as(u32, 1), unit.locks.doorbells[1].acks);
}

test "a second send onto a standing request is the same bit, not a second NMI" {
    var unit = ipc.Ipc.init();
    unit.write(nmiAddress(0, sync.nmi.off_set), 4, nmi_bit);
    unit.write(nmiAddress(0, sync.nmi.off_set), 4, nmi_bit);
    try std.testing.expectEqual(@as(u32, 2), unit.locks.doorbells[0].sends);
    try std.testing.expectEqual(@as(u32, 1), unit.locks.doorbells[0].coalesced);
    try std.testing.expectEqual(nmi_bit, unit.read(nmiAddress(0, sync.nmi.off_sta), 4));
}

test "the two NMI units are separate doorbells" {
    var unit = ipc.Ipc.init();
    unit.write(nmiAddress(0, sync.nmi.off_set), 4, nmi_bit);
    try std.testing.expectEqual(@as(u32, 0), unit.read(nmiAddress(1, sync.nmi.off_sta), 4));
    try std.testing.expect(unit.locks.doorbells[0].pending);
    try std.testing.expect(!unit.locks.doorbells[1].pending);
}

test "a store at NMISTA is refused, the way a status register is" {
    var unit = ipc.Ipc.init();
    unit.write(nmiAddress(0, sync.nmi.off_sta), 4, nmi_bit);
    try std.testing.expectEqual(@as(u32, 0), unit.read(nmiAddress(0, sync.nmi.off_sta), 4));
    try std.testing.expect(!unit.locks.doorbells[0].pending);
}

test "a zero written at SET or CLR says nothing" {
    var unit = ipc.Ipc.init();
    unit.write(nmiAddress(0, sync.nmi.off_set), 4, 0);
    try std.testing.expectEqual(@as(u32, 0), unit.locks.doorbells[0].sends);
    unit.write(nmiAddress(0, sync.nmi.off_set), 4, nmi_bit);
    unit.write(nmiAddress(0, sync.nmi.off_clr), 4, 0);
    try std.testing.expect(unit.locks.doorbells[0].pending);
}

test "the unused words in an NMI window stay shadow" {
    var unit = ipc.Ipc.init();
    const address = ipc.win_base + sync.nmiOffset(0, 0x0C);
    unit.write(address, 4, 0x1234_5678);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), unit.read(address, 4));
}

test "an untouched block stays out of the report, a taken lock does not" {
    var unit = ipc.Ipc.init();
    try std.testing.expect(unit.quiet());
    _ = unit.read(semAddress(9), 4);
    try std.testing.expect(!unit.quiet());
}

test "the channel windows are untouched by all of this" {
    var unit = ipc.Ipc.init();
    _ = unit.read(semAddress(0), 4);
    unit.write(nmiAddress(0, sync.nmi.off_set), 4, nmi_bit);
    for (&unit.channels) |*channel| {
        try std.testing.expect(channel.quiet());
    }
}

test "a byte read above LOCK takes nothing and leaves the lock free" {
    var unit = ipc.Ipc{};
    try std.testing.expectEqual(@as(u32, 0), unit.read(semAddress(6) + 1, 1));
    // The lock was never taken, so the next honest claimant wins it.
    try std.testing.expectEqual(@as(u32, 0), unit.read(semAddress(6), 4));
    try std.testing.expectEqual(sem_lock, unit.read(semAddress(6), 4));
}

test "a byte read above LOCK leaves a held lock held" {
    var unit = ipc.Ipc{};
    _ = unit.read(semAddress(8), 4);
    try std.testing.expectEqual(@as(u32, 0), unit.read(semAddress(8) + 3, 1));
    try std.testing.expectEqual(sem_lock, unit.read(semAddress(8), 4));
}

test "a halfword read of the upper half cannot carry LOCK either" {
    var unit = ipc.Ipc{};
    try std.testing.expectEqual(@as(u32, 0), unit.read(semAddress(1) + 2, 2));
    try std.testing.expectEqual(@as(u32, 0), unit.read(semAddress(1), 4));
}

test "a halfword read of the lower half does carry LOCK and takes it" {
    var unit = ipc.Ipc{};
    try std.testing.expectEqual(@as(u32, 0), unit.read(semAddress(10), 2));
    try std.testing.expectEqual(sem_lock, unit.read(semAddress(10), 4));
}

test "reads too narrow to carry LOCK are counted" {
    var unit = ipc.Ipc{};
    _ = unit.read(semAddress(11) + 1, 1);
    _ = unit.read(semAddress(11) + 2, 2);
    try std.testing.expectEqual(@as(u32, 2), unit.locks.semaphores[11].unnamed_reads);
    try std.testing.expectEqual(@as(u32, 0), unit.locks.semaphores[11].takes);
    try std.testing.expect(!unit.locks.semaphores[11].locked);
}

test "a semaphore reached only by unnamed reads is not quiet" {
    var unit = ipc.Ipc{};
    try std.testing.expect(unit.locks.semaphores[12].quiet());
    _ = unit.read(semAddress(12) + 1, 1);
    try std.testing.expect(!unit.locks.semaphores[12].quiet());
}

test "a held semaphore repeats and counts each repeated read as contended" {
    var unit = ipc.Ipc.init();
    _ = unit.read(semAddress(2), 4);
    try std.testing.expect(unit.locks.repeat(sync.semOffset(2), sem_lock, 0));
    try std.testing.expectEqual(@as(u32, 0), unit.locks.semaphores[2].contentions);
    try std.testing.expect(unit.locks.repeat(sync.semOffset(2), sem_lock, 40));
    try std.testing.expectEqual(@as(u32, 40), unit.locks.semaphores[2].contentions);
    try std.testing.expect(unit.locks.semaphores[2].locked);
}

test "a free semaphore, an unnamed lane and NMI status never repeat" {
    var unit = ipc.Ipc.init();
    try std.testing.expect(!unit.locks.repeat(sync.semOffset(1), sem_lock, 5));
    try std.testing.expect(!unit.locks.semaphores[1].locked);
    _ = unit.read(semAddress(1), 4);
    try std.testing.expect(!unit.locks.repeat(sync.semOffset(1), 0, 5));
    try std.testing.expect(!unit.locks.repeat(sync.nmiOffset(0, 0), nmi_bit, 5));
    try std.testing.expectEqual(@as(u32, 0), unit.locks.semaphores[1].contentions);
}

test "the IPC block's repeat reaches the semaphore through the peripheral bus" {
    var unit = ipc.Ipc.init();
    var bus = chip_root.periph.registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    try bus.add(unit.block());
    try std.testing.expect(!bus.repeat(semAddress(4), 4, 0));
    _ = bus.read(semAddress(4), 4);
    const reads = bus.counters.reads;
    try std.testing.expect(bus.repeat(semAddress(4), 4, 9));
    try std.testing.expectEqual(reads + 9, bus.counters.reads);
    try std.testing.expectEqual(@as(u32, 9), unit.locks.semaphores[4].contentions);
}

test "sub-word NMI register offsets decode to the NMI register instead of falling through to shadow" {
    var unit = ipc.Ipc.init();
    unit.write(nmiAddress(0, sync.nmi.off_sta) + 1, 1, 0xAB);
    try std.testing.expectEqual(@as(u32, 0), unit.read(nmiAddress(0, sync.nmi.off_sta) + 1, 1));
    unit.write(nmiAddress(0, sync.nmi.off_set) + 1, 1, 0xCD);
    try std.testing.expectEqual(@as(u32, 0), unit.read(nmiAddress(0, sync.nmi.off_set) + 1, 1));
    unit.write(nmiAddress(0, sync.nmi.off_clr) + 1, 1, 0xEF);
    try std.testing.expectEqual(@as(u32, 0), unit.read(nmiAddress(0, sync.nmi.off_clr) + 1, 1));
    try std.testing.expect(unit.quiet());
}
