//! Covers src/chip/periph/mram/persist.zig: nonvolatile extra-MRAM codec,
//! integrity checks, commit-failure rollback, and separation from debugger
//! snapshots.
const std = @import("std");
const ra8 = @import("ra8");

const arc = ra8.chip.periph.mram.arc;
const maci = ra8.chip.periph.maci;
const mram = ra8.chip.periph.mram;
const otp = ra8.chip.periph.mram.otp;
const persist = ra8.chip.periph.mram.persist;
const snap = ra8.chip.periph.mram.snapshot;
const store_memory = @import("../store_memory.zig");

const enter_pe: u32 = mram.field.key | mram.field.mentry;

fn reg(offset: u32) u32 {
    return mram.regs.base + offset;
}

const MemoryBacking = struct {
    allocator: std.mem.Allocator,
    bytes: ?[]u8 = null,
    commits: u32 = 0,
    fail_next: bool = false,

    fn deinit(self: *MemoryBacking) void {
        if (self.bytes) |buf| {
            self.allocator.free(buf);
        }
        self.bytes = null;
    }

    fn hook(self: *MemoryBacking) persist.Backing {
        return .{ .context = self, .commitFn = commit };
    }

    fn commit(context: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *MemoryBacking = @ptrCast(@alignCast(context));
        if (self.fail_next) return error.SimulatedWriteFailure;
        const copy = try self.allocator.dupe(u8, bytes);
        if (self.bytes) |old| {
            self.allocator.free(old);
        }
        self.bytes = copy;
        self.commits += 1;
    }
};

fn programWord(unit: *mram.Mram, target: u32, word: u32) void {
    unit.write(reg(mram.regs.off_mentryr), 4, enter_pe);
    unit.write(reg(mram.regs.off_msaddr), 4, target);
    unit.commandWrite(1, maci.opcode.program);
    unit.commandWrite(1, 8);
    unit.commandWrite(2, @truncate(word));
    unit.commandWrite(2, @truncate(word >> 16));
    var idx: usize = 2;
    while (idx < 8) : (idx += 1) {
        unit.commandWrite(2, 0xFFFF);
    }
    unit.commandWrite(1, maci.opcode.final);
}

fn incrementSec(unit: *mram.Mram) void {
    unit.write(reg(mram.regs.off_mentryr), 4, enter_pe);
    unit.write(reg(mram.regs.off_mcntselr), 1, arc.sel_sec);
    unit.commandWrite(1, maci.opcode.increment_counter);
    unit.commandWrite(1, maci.opcode.final);
}

test "nonvolatile persistence round-trips OTP cells and ARC counters into a fresh instance" {
    var store: MemoryBacking = .{ .allocator = std.testing.allocator };
    defer store.deinit();

    {
        const core = try store_memory.open();
        defer store_memory.close(core);
        var bus = ra8.chip.periph.registry.Bus.init(std.testing.allocator);
        defer bus.deinit();
        var unit = mram.Mram.init(std.testing.allocator);
        defer unit.deinit();
        unit.backing = store.hook();
        try unit.attach(&bus, core);

        programWord(&unit, otp.window.lo, 2);
        incrementSec(&unit);
        incrementSec(&unit);
        try std.testing.expectEqual(@as(u32, 3), store.commits);
    }

    // Reopen into a completely fresh controller and guest memory store.
    const core2 = try store_memory.open();
    defer store_memory.close(core2);
    var bus2 = ra8.chip.periph.registry.Bus.init(std.testing.allocator);
    defer bus2.deinit();
    var fresh = mram.Mram.init(std.testing.allocator);
    defer fresh.deinit();
    try fresh.attach(&bus2, core2);
    try fresh.loadPersisted(store.bytes.?);

    try std.testing.expectEqual(@as(u32, 2), try core2.readWord(otp.window.lo));
    try std.testing.expectEqual(@as(u64, 0b11), fresh.counters.sec);
    try std.testing.expectEqual(@as(u32, 0b11), try core2.readWord(arc.window.sec_addr));
}

test "corrupted or truncated persistence bytes are rejected without mutating live MRAM" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();
    programWord(&unit, otp.window.lo, 7);
    incrementSec(&unit);

    const encoded = try unit.savePersisted(std.testing.allocator);
    defer std.testing.allocator.free(encoded);

    var target = mram.Mram.init(std.testing.allocator);
    defer target.deinit();
    try std.testing.expectError(persist.Error.Truncated, target.loadPersisted(encoded[0 .. encoded.len - 1]));

    const bad_crc = try std.testing.allocator.dupe(u8, encoded);
    defer std.testing.allocator.free(bad_crc);
    bad_crc[bad_crc.len - 1] ^= 0x01;
    try std.testing.expectError(persist.Error.BadChecksum, target.loadPersisted(bad_crc));

    const bad_magic = try std.testing.allocator.dupe(u8, encoded);
    defer std.testing.allocator.free(bad_magic);
    bad_magic[0] ^= 0xFF;
    try std.testing.expectError(persist.Error.BadMagic, target.loadPersisted(bad_magic));

    try std.testing.expectEqual(@as(u32, 0), target.otp.live());
    try std.testing.expectEqual(@as(u64, 0), target.counters.sec);
}

test "commit failure rolls back OTP and ARC mutations and latches PRGERR" {
    var store: MemoryBacking = .{ .allocator = std.testing.allocator };
    defer store.deinit();
    const core = try store_memory.open();
    defer store_memory.close(core);
    var bus = ra8.chip.periph.registry.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();
    unit.backing = store.hook();
    try unit.attach(&bus, core);

    // Seed ARC_SEC to 1 cleanly first.
    incrementSec(&unit);
    try std.testing.expectEqual(@as(u32, 1), unit.counters.secCount());

    // Fail the next backing commit: OTP program must roll back and latch PRGERR.
    store.fail_next = true;
    programWord(&unit, otp.window.lo, 1);
    try std.testing.expect(unit.locked);
    try std.testing.expect(unit.read(reg(mram.regs.off_mstatr), 4) & mram.field.prgerr != 0);
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), try core.readWord(otp.window.lo));
    try std.testing.expectEqual(@as(u32, 0), unit.otp.live());

    // Release command lock and fail an ARC increment commit: ARC must stay at 1.
    unit.commandWrite(1, maci.opcode.status_clear);
    incrementSec(&unit);
    try std.testing.expect(unit.locked);
    try std.testing.expect(unit.read(reg(mram.regs.off_mstatr), 4) & mram.field.prgerr != 0);
    try std.testing.expectEqual(@as(u32, 1), unit.counters.secCount());
    try std.testing.expectEqual(@as(u32, 1), try core.readWord(arc.window.sec_addr));
}

test "debugger snapshot restore stays distinct from nonvolatile backing persistence" {
    var store: MemoryBacking = .{ .allocator = std.testing.allocator };
    defer store.deinit();
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();
    unit.backing = store.hook();

    // Advance ARC to 1 and take a debugger snapshot.
    incrementSec(&unit);
    var snap_buf = std.Io.Writer.Allocating.init(std.testing.allocator);
    defer snap_buf.deinit();
    try snap.write(&snap_buf.writer, &unit);

    // Advance ARC to 2 (persisted to backing store).
    incrementSec(&unit);
    try std.testing.expectEqual(@as(u32, 2), unit.counters.secCount());
    const commits_before_restore = store.commits;

    // Debugger snapshot restore rolls back the in-memory emulator state to 1
    // without touching the host nonvolatile backing file.
    var cursor: ra8.snapshot.fields.Cursor = .{ .bytes = snap_buf.written() };
    var staged = try snap.read(&cursor, &unit);
    staged.install(&unit, try staged.build());
    try std.testing.expectEqual(@as(u32, 1), unit.counters.secCount());
    try std.testing.expectEqual(commits_before_restore, store.commits);
    try std.testing.expect(unit.backing != null);

    // Reopening the nonvolatile backing still reflects the persisted counter (2).
    var reopened = mram.Mram.init(std.testing.allocator);
    defer reopened.deinit();
    try reopened.loadPersisted(store.bytes.?);
    try std.testing.expectEqual(@as(u32, 2), reopened.counters.secCount());
}
