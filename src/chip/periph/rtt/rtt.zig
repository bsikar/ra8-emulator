//! The debug probe side of SEGGER RTT: find the firmware's control block in
//! RAM, drain its terminal up-buffer, and surface the text.
//!
//! This owns no register window. RTT is a plain-RAM protocol, so the J-Link
//! scans target RAM for the ten-byte ID the block starts with, reads up-buffer
//! zero's ring, and stores the advanced read offset back so the firmware sees
//! the buffer emptying. That is all this file does, once per chunk boundary,
//! against the same SRAM the CPU is running out of. An RTT-logging image gets
//! its banner out of the emulator with no UART pin, exactly as it would in
//! JLinkRTTViewer.
//!
//! Key model invariants enforced here:
//!
//! THE RING HAS TO BE IN RAM, AND RAM IS ALL OF IT. dev checks the
//! descriptor's sizes and offsets and never checks where the storage pointer
//! points, then reads through it and stores four bytes of read offset back
//! through it. A block caught half-initialised, with a stale or garbage
//! pointer, has the emulator reading the peripheral window and calling the
//! result firmware output, and writing into an address the firmware never
//! meant as a ring. Here the whole ring must lie in RAM a debug probe can
//! reach, which is every region the loader maps as RAM, and a candidate that
//! does not is refused and counted. That is a wider rule than `search`
//! below, deliberately: the block is what the probe hunts for and a hunt is
//! bounded by what it costs, while the ring is one pointer away from a block
//! already in hand.
//!
//! A FORGOTTEN BLOCK RE-ARMS THE SCAN. dev forgets a clobbered block by
//! zeroing the address and leaves the scan cadence where it was, which is
//! already in the past, so from then on it scans the whole RAM window on every
//! single tick for the rest of the run. Here forgetting re-arms the backoff.
//!
//! A TORN-DOWN BLOCK IS NOT DRAINED. dev validates the up-buffer count once,
//! at discovery, and never reads it again, so an image that tears its RTT
//! block down keeps being drained through a descriptor it no longer publishes.
//! Re-read every drain here.
//!
//! THE FIRST SCAN IS AT THE FIRST BOUNDARY, not sixty-four chunks in: see
//! `cadence`.
//!
//! THE UNFINISHED LINE SURVIVES, and an over-long one is not counted as a line
//! the firmware ended: see line.zig.
//!
//! NOT MODELLED, AND NOT GUESSED: down-buffers (host to target input, which
//! nothing in this tree drives), up-buffers past channel zero, and the
//! descriptor's flags word, whose blocking modes only matter to a writer that
//! fills the ring faster than the probe empties it.
const std = @import("std");

const chip_root = @import("../../root.zig");

pub const block = @import("block.zig");
const Guest = @import("../../core/cpu/memory/guest/guest.zig").Guest;
const memmap = @import("../../core/memmap.zig");
const text = @import("line.zig");

pub const line = text;

/// The window the scan hunts a control block in: the SRAM this tree actually
/// maps, not dev's hard-coded four megabytes. A J-Link searches the ranges it
/// is configured with rather than the whole address space, and this is that
/// range. The ring the block points at is not held to it: see `rtt_block`.
pub const search = memmap.Window{
    .base = memmap.sram_base,
    .end = memmap.sram_end,
};

/// Bytes the scan covers.
fn searchSize() u32 {
    return search.end - search.base;
}

/// Scan cadence and per-tick bounds. A run whose firmware never uses RTT pays
/// a handful of scans, not one per chunk.
pub const cadence = struct {
    /// Chunk boundaries before the first scan. dev waits sixty-four, which in
    /// this tree's chunking is most of a short run: an image that logs a
    /// banner and stops is never looked for there. The probe starts looking
    /// at the first boundary here, and the backoff below is what keeps a
    /// firmware with no RTT in it from paying for a scan every chunk.
    const first_scan: u32 = 1;
    /// Longest gap the backoff grows to.
    const max_gap: u32 = 1024;
    /// Bytes staged per scan sub-read.
    pub const step: u32 = 4096;
    /// Bytes drained per tick.
    pub const drain: u32 = 4096;
};

/// The drain model: what has been found, what has been taken out of it, and
/// what the run should be told.
pub const Rtt = struct {
    /// The machine whose RAM is scanned. A board built by a test without one
    /// finds nothing, which is the only way this is ever null.
    memory: ?Guest = null,
    line: text.Line = .{},
    /// The control block, once a scan has validated one.
    found: ?u32 = null,
    ticks: u32 = 0,
    next_scan: u32 = cadence.first_scan,
    scan_gap: u32 = cadence.first_scan,
    scans: u32 = 0,
    drained: u32 = 0,
    /// Blocks that went away under us: the ID stopped matching, or the
    /// firmware tore the descriptor down.
    forgotten: u32 = 0,
    /// Candidates whose ring was not in RAM, dev's missing check.
    off_ram: u32 = 0,
    /// Descriptors read mid-update, left for the next tick.
    skipped: u32 = 0,
    stage: [cadence.step + block.id.len]u8 = undefined,
    segment: [cadence.drain]u8 = undefined,

    /// One chunk boundary: scan until a block turns up, then keep it drained.
    pub fn tick(self: *Rtt) void {
        const memory = self.memory orelse return;
        self.ticks +|= 1;
        if (self.found == null) {
            if (self.ticks < self.next_scan) return;
            self.scan(memory);
            if (self.found == null) {
                self.backOff();
                return;
            }
        }
        self.drain(memory);
    }

    /// Stage the RAM window a step at a time, carrying an ID-length overlap so
    /// a block straddling a boundary is still matched. Only the step itself
    /// holds candidate starts: the overlap is there to complete a block that
    /// begins inside this step, and the next step owns anything beginning in
    /// it, so no candidate is examined twice.
    fn scan(self: *Rtt, memory: Guest) void {
        self.scans +|= 1;
        const size = searchSize();
        var offset: u32 = 0;
        while (offset < size) : (offset += cadence.step) {
            var want: u32 = cadence.step + block.id.len;
            if (offset + want > size) want = size - offset;
            if (want < block.id.len) return;
            const starts = @min(cadence.step, want - block.id.len + 1);
            const at = search.base + offset;
            memory.read(at, self.stage[0..want]) catch return;
            if (self.match(memory, at, self.stage[0..want], starts)) return;
        }
    }

    /// The first validated block in one staged window, latched.
    /// Candidates are found by jumping to the ID's first byte rather than
    /// trying every offset, so a scan over RAM with no block in it costs a
    /// memchr, not a compare per byte (RA8EMU-1120).
    fn match(self: *Rtt, memory: Guest, at: u32, staged: []const u8, starts: u32) bool {
        var from: usize = 0;
        while (std.mem.indexOfScalarPos(u8, staged, from, block.id[0])) |index| : (from = index + 1) {
            if (index >= starts or index + block.id.len > staged.len) return false;
            if (!block.idAt(staged, index)) continue;
            const candidate = at + @as(u32, @intCast(index));
            const up = self.readUp(memory, candidate) orelse continue;
            const count = readWord(memory, candidate + block.layout.max_up) orelse continue;
            if (block.check(count, up)) |why| {
                if (why == .ring_off_ram) self.off_ram +|= 1;
                continue;
            }
            self.found = candidate;
            return true;
        }
        return false;
    }

    /// Take what the firmware has written since the last tick, and tell it so
    /// by storing the advanced read offset back.
    fn drain(self: *Rtt, memory: Guest) void {
        const at = self.found.?;
        if (!self.stillThere(memory, at)) return;
        const count = readWord(memory, at + block.layout.max_up) orelse return;
        const up = self.readUp(memory, at) orelse return;
        if (block.check(count, up)) |why| {
            switch (why) {
                // The firmware published a block and has taken it away again.
                .no_up_buffer, .too_many_up_buffers, .empty_ring => self.forget(),
                .ring_off_ram => {
                    self.off_ram +|= 1;
                    self.forget();
                },
                else => self.skipped +|= 1,
            }
            return;
        }
        const pending = up.pending();
        if (pending == 0) return;
        const want = @min(pending, cadence.drain);
        const got = self.take(memory, up, want);
        if (got == 0) return;
        const advanced = (up.read + got) % up.size;
        memory.writeWord(at + block.layout.up0 + block.layout.desc_read, advanced) catch return;
        for (self.segment[0..got]) |byte| {
            self.line.feed(byte);
        }
        self.drained +|= got;
    }

    /// The ring, in at most two runs around the wrap.
    fn take(self: *Rtt, memory: Guest, up: block.Up, want: u32) u32 {
        const first = up.firstRun(want);
        memory.read(up.buf + up.read, self.segment[0..first]) catch return 0;
        if (want == first) return first;
        memory.read(up.buf, self.segment[first..want]) catch return first;
        return want;
    }

    /// Up-buffer zero's descriptor as it stands right now.
    fn readUp(self: *Rtt, memory: Guest, at: u32) ?block.Up {
        _ = self;
        const up0 = at + block.layout.up0;
        return .{
            .buf = readWord(memory, up0 + block.layout.desc_buf) orelse return null,
            .size = readWord(memory, up0 + block.layout.desc_size) orelse return null,
            .write = readWord(memory, up0 + block.layout.desc_write) orelse return null,
            .read = readWord(memory, up0 + block.layout.desc_read) orelse return null,
        };
    }

    /// A warm reboot or a clobber takes the block away; the scan finds the
    /// next one.
    fn stillThere(self: *Rtt, memory: Guest, at: u32) bool {
        var head: [block.id.len]u8 = undefined;
        memory.read(at, &head) catch {
            self.forget();
            return false;
        };
        if (std.mem.eql(u8, &head, &block.id)) return true;
        self.forget();
        return false;
    }

    fn forget(self: *Rtt) void {
        self.found = null;
        self.forgotten +|= 1;
        self.scan_gap = cadence.first_scan;
        self.next_scan = self.ticks +| self.scan_gap;
    }

    fn backOff(self: *Rtt) void {
        if (self.scan_gap < cadence.max_gap) self.scan_gap *= 2;
        self.next_scan = self.ticks +| self.scan_gap;
    }

    /// Write host bytes into target down-buffer 0 (host -> target RTT input).
    pub fn writeDown(self: *Rtt, data: []const u8) usize {
        if (data.len == 0) return 0;
        const memory = self.memory orelse return 0;
        const base = self.found orelse return 0;
        if (!self.stillThere(memory, base)) return 0;
        const max_up = readWord(memory, base + block.layout.max_up) orelse return 0;
        const max_down = readWord(memory, base + block.layout.max_down) orelse return 0;
        if (max_up > block.limits.max_up or max_down == 0 or max_down > block.limits.max_up) return 0;
        const down_at = base + block.down0Offset(max_up);
        const down = block.Down{
            .buf = readWord(memory, down_at + block.layout.desc_buf) orelse return 0,
            .size = readWord(memory, down_at + block.layout.desc_size) orelse return 0,
            .write = readWord(memory, down_at + block.layout.desc_write) orelse return 0,
            .read = readWord(memory, down_at + block.layout.desc_read) orelse return 0,
        };
        if (block.check(max_down, down) != null) return 0;
        const count: usize = @min(data.len, @as(usize, down.freeSpace()));
        if (count == 0) return 0;
        var pos = down.write;
        for (data[0..count]) |b| {
            memory.write(down.buf + pos, &[_]u8{b}) catch return 0;
            pos = (pos + 1) % down.size;
        }
        memory.writeWord(down_at + block.layout.desc_write, pos) catch return 0;
        return count;
    }

    /// Nothing to say: no block was ever found and no text came out.
    pub fn quiet(self: *const Rtt) bool {
        return self.found == null and self.line.quiet() and self.drained == 0 and
            self.off_ram == 0 and self.forgotten == 0;
    }
};

fn readWord(memory: Guest, at: u32) ?u32 {
    return memory.readWord(at) catch null;
}

const Store = chip_root.core.cpu.memory.store.Store;

const test_Guest = chip_root.core.cpu.memory.guest.Guest;

const rtt = @This();

const cb_at: u32 = 0x2200_1000;

const ring_at: u32 = 0x2200_2000;

const ring_size: u32 = 64;

/// A machine with RAM and a control block laid out in it.
const Fixture = struct {
    store: *Store,
    core: test_Guest,
    model: rtt.Rtt,

    /// The store lives on the heap so the model's handle outlives a move.
    fn open() !Fixture {
        const store = try std.testing.allocator.create(Store);
        errdefer std.testing.allocator.destroy(store);
        store.* = try Store.init(null);
        const core: test_Guest = .{ .store = store };
        return .{ .store = store, .core = core, .model = .{ .memory = core } };
    }

    fn close(self: *Fixture) void {
        self.store.deinit();
        std.testing.allocator.destroy(self.store);
    }

    /// Write a control block whose up-buffer zero points at `buf`.
    fn plant(self: *Fixture, at: u32, buf: u32, size: u32, count: u32) !void {
        try self.core.write(at, &block.id);
        try self.core.write(at + @as(u32, block.id.len), &@as([6]u8, @splat(0)));
        try self.core.writeWord(at + block.layout.max_up, count);
        try self.core.writeWord(at + block.layout.max_down, 0);
        const up0 = at + block.layout.up0;
        try self.core.writeWord(up0 + block.layout.desc_name, 0);
        try self.core.writeWord(up0 + block.layout.desc_buf, buf);
        try self.core.writeWord(up0 + block.layout.desc_size, size);
        try self.core.writeWord(up0 + block.layout.desc_write, 0);
        try self.core.writeWord(up0 + block.layout.desc_read, 0);
        try self.core.writeWord(up0 + block.layout.desc_flags, 0);
    }

    /// Put `bytes` in the ring and move the write offset the way the firmware
    /// would.
    fn say(self: *Fixture, bytes: []const u8) !void {
        const up0 = cb_at + block.layout.up0;
        const write = try self.core.readWord(up0 + block.layout.desc_write);
        for (bytes, 0..) |byte, index| {
            const at = ring_at + @as(u32, @intCast((write + index) % ring_size));
            try self.core.write(at, &[_]u8{byte});
        }
        const moved: u32 = @intCast((write + bytes.len) % ring_size);
        try self.core.writeWord(up0 + block.layout.desc_write, moved);
    }

    fn readOffset(self: *Fixture) !u32 {
        return self.core.readWord(cb_at + block.layout.up0 + block.layout.desc_read);
    }

    /// Run the model past the first scan.
    fn settle(self: *Fixture) void {
        for (0..rtt.cadence.first_scan) |_| {
            self.model.tick();
        }
    }
};

test "a block is found and its text drained" {
    var fixture = try Fixture.open();
    defer fixture.close();
    try fixture.plant(cb_at, ring_at, ring_size, 1);
    try fixture.say("hello\n");
    fixture.settle();
    try std.testing.expectEqual(@as(?u32, cb_at), fixture.model.found);
    try std.testing.expectEqual(@as(u32, 6), fixture.model.drained);
    try std.testing.expectEqualStrings("hello", fixture.model.line.slice());
}

test "the read offset is stored back so the firmware sees the drain" {
    var fixture = try Fixture.open();
    defer fixture.close();
    try fixture.plant(cb_at, ring_at, ring_size, 1);
    try fixture.say("abc\n");
    fixture.settle();
    try std.testing.expectEqual(@as(u32, 4), try fixture.readOffset());
}

test "text written around the wrap comes out in order" {
    var fixture = try Fixture.open();
    defer fixture.close();
    try fixture.plant(cb_at, ring_at, ring_size, 1);
    try fixture.say(&@as([60]u8, @splat('x')) ++ "\n");
    fixture.settle();
    try fixture.say("wrapped\n");
    fixture.model.tick();
    try std.testing.expectEqualStrings("wrapped", fixture.model.line.slice());
    try std.testing.expectEqual(@as(u32, 2), fixture.model.line.lines);
}

test "the first boundary already scans, so a short run still finds the block" {
    var fixture = try Fixture.open();
    defer fixture.close();
    try fixture.plant(cb_at, ring_at, ring_size, 1);
    try fixture.say("early\n");
    fixture.model.tick();
    try std.testing.expectEqual(@as(u32, 1), fixture.model.scans);
    try std.testing.expectEqualStrings("early", fixture.model.line.slice());
}

test "a fruitless scan backs off instead of scanning every tick" {
    var fixture = try Fixture.open();
    defer fixture.close();
    // Sixty-four boundaries with no RTT anywhere in RAM.
    for (0..64) |_| {
        fixture.model.tick();
    }
    try std.testing.expect(fixture.model.scans <= 8);
    try std.testing.expect(fixture.model.scan_gap > rtt.cadence.first_scan);
}

test "a ring outside RAM is refused, where dev would read the peripheral window" {
    var fixture = try Fixture.open();
    defer fixture.close();
    try fixture.plant(cb_at, 0x4000_0000, ring_size, 1);
    fixture.settle();
    try std.testing.expectEqual(@as(?u32, null), fixture.model.found);
    try std.testing.expectEqual(@as(u32, 1), fixture.model.off_ram);
}

test "a half-built block is skipped and found once it is finished" {
    var fixture = try Fixture.open();
    defer fixture.close();
    try fixture.plant(cb_at, ring_at, 0, 1);
    fixture.settle();
    try std.testing.expectEqual(@as(?u32, null), fixture.model.found);
    try fixture.core.writeWord(cb_at + block.layout.up0 + block.layout.desc_size, ring_size);
    try fixture.say("late\n");
    for (0..64) |_| {
        fixture.model.tick();
    }
    try std.testing.expectEqualStrings("late", fixture.model.line.slice());
}

test "a clobbered block is forgotten and the scan is re-armed, not run every tick" {
    var fixture = try Fixture.open();
    defer fixture.close();
    try fixture.plant(cb_at, ring_at, ring_size, 1);
    fixture.settle();
    const scans = fixture.model.scans;
    try fixture.core.write(cb_at, &@as([block.id.len]u8, @splat(0)));
    fixture.model.tick();
    try std.testing.expectEqual(@as(?u32, null), fixture.model.found);
    try std.testing.expectEqual(@as(u32, 1), fixture.model.forgotten);
    // dev leaves the cadence in the past here and scans every tick for the
    // rest of the run; the backoff is re-armed, so sixty-four boundaries of
    // no block cost a handful of scans.
    for (0..64) |_| {
        fixture.model.tick();
    }
    try std.testing.expect(fixture.model.scans - scans <= 8);
}

test "a torn-down block stops being drained, which dev never notices" {
    var fixture = try Fixture.open();
    defer fixture.close();
    try fixture.plant(cb_at, ring_at, ring_size, 1);
    fixture.settle();
    try fixture.core.writeWord(cb_at + block.layout.max_up, 0);
    try fixture.say("gone\n");
    fixture.model.tick();
    try std.testing.expectEqual(@as(?u32, null), fixture.model.found);
    try std.testing.expectEqual(@as(u32, 0), fixture.model.line.lines);
}

test "a descriptor read mid-update is left for the next tick" {
    var fixture = try Fixture.open();
    defer fixture.close();
    try fixture.plant(cb_at, ring_at, ring_size, 1);
    fixture.settle();
    try fixture.core.writeWord(cb_at + block.layout.up0 + block.layout.desc_write, ring_size + 8);
    fixture.model.tick();
    try std.testing.expectEqual(@as(?u32, cb_at), fixture.model.found);
    try std.testing.expectEqual(@as(u32, 1), fixture.model.skipped);
}

test "an empty ring drains nothing and moves no offset" {
    var fixture = try Fixture.open();
    defer fixture.close();
    try fixture.plant(cb_at, ring_at, ring_size, 1);
    fixture.settle();
    fixture.model.tick();
    try std.testing.expectEqual(@as(u32, 0), fixture.model.drained);
    try std.testing.expectEqual(@as(u32, 0), try fixture.readOffset());
}

test "a block straddling a scan step is still found" {
    var fixture = try Fixture.open();
    defer fixture.close();
    const straddle = 0x2200_0000 + rtt.cadence.step - 4;
    try fixture.plant(straddle, ring_at, ring_size, 1);
    fixture.settle();
    try std.testing.expectEqual(@as(?u32, straddle), fixture.model.found);
}

test "a board with no machine behind it finds nothing" {
    var model = rtt.Rtt{};
    for (0..64) |_| {
        model.tick();
    }
    try std.testing.expectEqual(@as(u32, 0), model.ticks);
    try std.testing.expect(model.quiet());
}

test "a run that drained text is not quiet" {
    var fixture = try Fixture.open();
    defer fixture.close();
    try std.testing.expect(fixture.model.quiet());
    try fixture.plant(cb_at, ring_at, ring_size, 1);
    try fixture.say("up\n");
    fixture.settle();
    try std.testing.expect(!fixture.model.quiet());
}

test "a stray first ID byte and a partial ID ahead of the block do not hide it" {
    var fixture = try Fixture.open();
    defer fixture.close();
    try fixture.core.write(cb_at - 16, "SSEGGER RT");
    try fixture.plant(cb_at, ring_at, ring_size, 1);
    fixture.settle();
    try std.testing.expectEqual(@as(?u32, cb_at), fixture.model.found);
}

test "a scan over RAM with only stray first ID bytes finds nothing" {
    var fixture = try Fixture.open();
    defer fixture.close();
    try fixture.core.write(cb_at, "S S SEGGER");
    fixture.settle();
    try std.testing.expectEqual(@as(?u32, null), fixture.model.found);
    try std.testing.expectEqual(@as(u32, 1), fixture.model.scans);
}

test {
    _ = block;
    _ = text;
}

test "forgotten block is not quiet and saturating tick avoids u32 overflow" {
    var fixture = try Fixture.open();
    defer fixture.close();
    try fixture.plant(cb_at, ring_at, ring_size, 1);
    fixture.settle();
    try std.testing.expectEqual(@as(?u32, cb_at), fixture.model.found);
    // Clobber the ID before any text is drained: forgotten > 0 must mark model non-quiet.
    try fixture.core.write(cb_at, "XXXX");
    fixture.model.ticks = std.math.maxInt(u32) - 1;
    fixture.model.tick();
    try std.testing.expectEqual(@as(?u32, null), fixture.model.found);
    try std.testing.expectEqual(@as(u32, 1), fixture.model.forgotten);
    try std.testing.expectEqual(std.math.maxInt(u32), fixture.model.next_scan);
    try std.testing.expect(!fixture.model.quiet());
    fixture.model.tick();
    try std.testing.expectEqual(std.math.maxInt(u32), fixture.model.ticks);
}

test "writeDown delivers host bytes into RTT down-buffer 0 with ring wrap" {
    var fix = try Fixture.open();
    defer fix.close();
    try fix.plant(cb_at, ring_at, ring_size, 1);
    const down_ring: u32 = ring_at + 0x100;
    try fix.core.writeWord(cb_at + block.layout.max_down, 1);
    const down0 = cb_at + block.down0Offset(1);
    try fix.core.writeWord(down0 + block.layout.desc_name, 0);
    try fix.core.writeWord(down0 + block.layout.desc_buf, down_ring);
    try fix.core.writeWord(down0 + block.layout.desc_size, 8);
    try fix.core.writeWord(down0 + block.layout.desc_write, 6);
    try fix.core.writeWord(down0 + block.layout.desc_read, 6);
    try fix.core.writeWord(down0 + block.layout.desc_flags, 0);
    fix.model.tick();
    try std.testing.expectEqual(@as(?u32, cb_at), fix.model.found);
    try std.testing.expectEqual(@as(usize, 5), fix.model.writeDown("hello"));
    try std.testing.expectEqual(@as(u32, 3), try fix.core.readWord(down0 + block.layout.desc_write));
    var b: [1]u8 = undefined;
    try fix.core.read(down_ring + 6, &b);
    try std.testing.expectEqual(@as(u8, 'h'), b[0]);
    try fix.core.read(down_ring + 0, &b);
    try std.testing.expectEqual(@as(u8, 'l'), b[0]);
}
