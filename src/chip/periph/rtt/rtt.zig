//! The debug probe side of SEGGER RTT: find the firmware's control block across
//! the active machine's RAM windows, drain up-buffers (`aUp[0..N]`), and write
//! host-to-target input into down-buffers (`aDown[0..N]`).
//!
//! This owns no register window. RTT is a plain-RAM protocol, so the debug
//! probe scans the active machine's writable on-chip RAM windows (derived from
//! `memory.store.map_desc`) for the ten-byte ID the block starts with, drains
//! configured up-buffer rings, stores advanced read offsets back, and writes
//! host down-buffer bytes into `aDown[ch]` advancing `WrOff`.
//!
//! Key model invariants enforced here:
//!
//! THE RING HAS TO BE IN RAM OF THE ACTIVE MACHINE. Every up- and down-buffer
//! descriptor's storage span is validated against `memory.store.map_desc`
//! (`block.memoryHolds`) before any read or write. Candidates whose ring lies
//! outside mapped writable RAM are refused and counted.
//!
//! MULTI-MCU DISCOVERY FROM MACHINE MEMORY WINDOWS. `scan()` iterates every
//! scannable on-chip RAM region in `memory.store.map_desc` (primary `.sram`
//! first, then DTCM / secondary SRAM / Standby SRAM / ITCM), so `RA8D2`/`RA8P1`
//! SRAM + DTCM, `RA8E1` SRAM1 (`0x2206_0000`) + DTCM, `RA4T1` SRAM0
//! (`0x2000_0000`), and `HX6538` SRAM0..2 + DTCM are all discovered cleanly
//! without probing unmapped holes.
//!
//! A FORGOTTEN BLOCK RE-ARMS THE SCAN. Forgetting a clobbered or torn-down
//! block re-arms exponential backoff instead of scanning every tick.
//!
//! A TORN-DOWN BLOCK IS NOT DRAINED. Up-buffer counts and descriptors are
//! re-validated on every drain and down-buffer write.
const std = @import("std");

const chip_root = @import("../../root.zig");

pub const block = @import("block.zig");
const Guest = @import("../../core/cpu/memory/guest/guest.zig").Guest;
const memmap = @import("../../core/memmap.zig");
const text = @import("line.zig");

pub const line = text;

/// Default RA8 SRAM window retained for callers that reference the legacy
/// constant; live scans always use the active `memory.store.map_desc` windows.
pub const search = memmap.Window{
    .base = memmap.sram_base,
    .end = memmap.sram_end,
};

/// Scan cadence and per-tick bounds. A run whose firmware never uses RTT pays
/// a handful of scans, not one per chunk.
pub const cadence = struct {
    /// Chunk boundaries before the first scan.
    const first_scan: u32 = 1;
    /// Longest gap the backoff grows to.
    const max_gap: u32 = 1024;
    /// Bytes staged per scan sub-read.
    pub const step: u32 = 4096;
    /// Bytes drained per tick per channel.
    pub const drain: u32 = 4096;
    /// Per-channel host staging capacity for down-buffer bytes queued prior to
    /// control-block discovery or while a target down-buffer ring is full.
    pub const down_queue: usize = 64;
    /// Up-buffer channels with dedicated line assemblers (`0..max_line_channels - 1`).
    /// Higher up-channels (`4..limits.max_up - 1`) still drain and advance `RdOff`.
    pub const max_line_channels: usize = 4;
    /// Down-buffer channels with pre-discovery / backpressure staging queues
    /// (`0..max_queued_down - 1`). Higher down-channels still write directly.
    pub const max_queued_down: usize = 4;
};

/// Fixed-capacity FIFO queue holding host-to-target bytes waiting for space in
/// a target RTT down-buffer.
pub const DownQueue = struct {
    buf: [cadence.down_queue]u8 = @splat(0),
    head: u16 = 0,
    len: u16 = 0,

    pub fn push(self: *DownQueue, bytes: []const u8) usize {
        const cap: usize = self.buf.len;
        const space = cap - @as(usize, self.len);
        const take_n = @min(space, bytes.len);
        for (bytes[0..take_n]) |b| {
            const idx = (@as(usize, self.head) + @as(usize, self.len)) % cap;
            self.buf[idx] = b;
            self.len += 1;
        }
        return take_n;
    }

    pub fn peekContiguous(self: *const DownQueue) []const u8 {
        if (self.len == 0) return &.{};
        const h: usize = self.head;
        const run = @min(@as(usize, self.len), self.buf.len - h);
        return self.buf[h..][0..run];
    }

    pub fn consume(self: *DownQueue, n: usize) void {
        const drop = @min(n, @as(usize, self.len));
        self.head = @intCast((@as(usize, self.head) + drop) % self.buf.len);
        self.len -= @intCast(drop);
    }

    pub fn empty(self: *const DownQueue) bool {
        return self.len == 0;
    }
};

/// The drain and down-buffer model: what has been found, what has been drained
/// across channels `0..N`, and what host input has been written to target down
/// buffers.
pub const Rtt = struct {
    /// The machine whose RAM is scanned. A board built by a test without one
    /// finds nothing, which is the only way this is ever null.
    memory: ?Guest = null,
    /// Up-buffer channel 0 line assembler.
    line: text.Line = .{},
    /// Up-buffer channels `1..cadence.max_line_channels - 1` line assemblers.
    extra_lines: [cadence.max_line_channels - 1]text.Line = @splat(.{}),
    /// Per-channel drained byte totals (`0..limits.max_up - 1`).
    channel_drained: [block.limits.max_up]u32 = @splat(0),
    /// Per-channel host-to-target written byte totals (`0..limits.max_down - 1`).
    channel_down_written: [block.limits.max_down]u32 = @splat(0),
    /// Per-channel host staging queues for down-buffer bytes waiting to flush.
    down_queues: [cadence.max_queued_down]DownQueue = @splat(.{}),
    /// The control block, once a scan has validated one.
    found: ?u32 = null,
    /// Up- and down-buffer counts observed on the live control block.
    max_up_seen: u32 = 0,
    max_down_seen: u32 = 0,
    ticks: u32 = 0,
    next_scan: u32 = cadence.first_scan,
    scan_gap: u32 = cadence.first_scan,
    scans: u32 = 0,
    /// Total bytes drained across all up-buffer channels.
    drained: u32 = 0,
    /// Total bytes written across all down-buffer channels.
    down_written: u32 = 0,
    /// Blocks that went away under us: the ID stopped matching, or the
    /// firmware tore the descriptor down.
    forgotten: u32 = 0,
    /// Candidates whose ring was not in RAM.
    off_ram: u32 = 0,
    /// Descriptors read mid-update, left for the next tick.
    skipped: u32 = 0,

    /// One chunk boundary: scan until a block turns up, drain all active
    /// up-buffers, and flush any queued down-buffer input.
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
        if (self.found) |at| {
            self.flushAllDown(memory, at);
        }
    }

    /// Write host bytes into target down-buffer `channel` (`0..max_down - 1`).
    /// When a live control block is attached and the target ring has space,
    /// bytes are written directly into guest RAM; any remaining bytes (including
    /// input supplied before RTT discovery or while the ring is full) are queued
    /// and flushed on subsequent `tick()` calls. Returns total bytes accepted.
    pub fn pushDown(self: *Rtt, channel: u32, bytes: []const u8) usize {
        if (channel >= block.limits.max_down or bytes.len == 0) return 0;
        var accepted: usize = 0;
        const queued = channel < cadence.max_queued_down;
        if (self.memory) |memory| {
            if (self.found) |at| {
                if (queued) self.flushDownChannel(memory, at, channel);
                if (!queued or self.down_queues[channel].empty()) {
                    const wrote = self.writeDownToTarget(memory, at, channel, bytes);
                    accepted += wrote;
                    if (accepted == bytes.len) return accepted;
                }
            }
        }
        if (queued) {
            accepted += self.down_queues[channel].push(bytes[accepted..]);
        }
        return accepted;
    }

    /// Number of host bytes currently queued waiting to flush into `aDown[channel]`.
    pub fn pendingDown(self: *const Rtt, channel: u32) usize {
        if (channel >= cadence.max_queued_down) return 0;
        return self.down_queues[channel].len;
    }

    /// Line assembler for up-buffer `channel` (`0..cadence.max_line_channels - 1`).
    pub fn channelLine(self: *const Rtt, channel: u32) ?*const text.Line {
        if (channel == 0) return &self.line;
        if (channel < cadence.max_line_channels) return &self.extra_lines[channel - 1];
        return null;
    }

    fn channelLineMut(self: *Rtt, channel: u32) ?*text.Line {
        if (channel == 0) return &self.line;
        if (channel < cadence.max_line_channels) return &self.extra_lines[channel - 1];
        return null;
    }

    /// Total bytes drained from up-buffer `channel`.
    pub fn channelDrained(self: *const Rtt, channel: u32) u32 {
        if (channel >= block.limits.max_up) return 0;
        return self.channel_drained[channel];
    }

    /// Number of up-buffers declared by the active control block.
    pub fn activeUpChannels(self: *const Rtt) u32 {
        return self.max_up_seen;
    }

    /// Number of down-buffers declared by the active control block.
    pub fn activeDownChannels(self: *const Rtt) u32 {
        return self.max_down_seen;
    }

    /// Scan all writable on-chip RAM regions of the active machine's memory map:
    /// primary `.sram` regions first, then secondary on-chip RAM regions (DTCM,
    /// SRAM1/2, Standby SRAM, ITCM).
    fn scan(self: *Rtt, memory: Guest) void {
        self.scans +|= 1;
        const map = memory.store.map_desc;
        for (map.regions) |region| {
            if (region.role != .sram or !block.isScannableRam(region)) continue;
            if (self.scanWindow(memory, region.base, region.size)) return;
        }
        for (map.regions) |region| {
            if (region.role == .sram or !block.isScannableRam(region)) continue;
            if (self.scanWindow(memory, region.base, region.size)) return;
        }
    }

    /// Stage one RAM window a step at a time, carrying an ID-length overlap so
    /// a block straddling a boundary is still matched. Only the step itself
    /// holds candidate starts: the overlap completes a block beginning inside
    /// this step, and the next step owns anything beginning in it.
    fn scanWindow(self: *Rtt, memory: Guest, base: u32, size: u32) bool {
        var stage: [cadence.step + block.id.len]u8 = undefined;
        var offset: u32 = 0;
        while (offset < size) : (offset += cadence.step) {
            var want: u32 = cadence.step + block.id.len;
            if (offset + want > size) want = size - offset;
            if (want < block.id.len) return false;
            const starts = @min(cadence.step, want - block.id.len + 1);
            const at = base + offset;
            memory.read(at, stage[0..want]) catch return false;
            if (self.match(memory, at, stage[0..want], starts)) return true;
        }
        return false;
    }

    /// The first validated block in one staged window, latched.
    /// Candidates are found by jumping to the ID's first byte rather than
    /// trying every offset, so a scan over RAM with no block in it costs a
    /// memchr, not a compare per byte (RA8EMU-1120).
    fn match(self: *Rtt, memory: Guest, at: u32, staged: []const u8, starts: u32) bool {
        const map = memory.store.map_desc;
        var from: usize = 0;
        while (std.mem.indexOfScalarPos(u8, staged, from, block.id[0])) |index| : (from = index + 1) {
            if (index >= starts or index + block.id.len > staged.len) return false;
            if (!block.idAt(staged, index)) continue;
            const candidate = at + @as(u32, @intCast(index));
            const up = self.readUp(memory, candidate, 0) orelse continue;
            const count = readWord(memory, candidate + block.layout.max_up) orelse continue;
            if (block.checkInMap(map, count, up)) |why| {
                if (why == .ring_off_ram) self.off_ram +|= 1;
                continue;
            }
            const down_count = readWord(memory, candidate + block.layout.max_down) orelse 0;
            self.found = candidate;
            self.max_up_seen = count;
            self.max_down_seen = @min(down_count, block.limits.max_down);
            return true;
        }
        return false;
    }

    /// Drain all configured up-buffers (`aUp[0..max_up - 1]`), advancing each
    /// descriptor's read offset back in target RAM.
    fn drain(self: *Rtt, memory: Guest) void {
        const at = self.found.?;
        if (!self.stillThere(memory, at)) return;
        const map = memory.store.map_desc;
        const count = readWord(memory, at + block.layout.max_up) orelse return;
        const down_count = readWord(memory, at + block.layout.max_down) orelse 0;
        const up0 = self.readUp(memory, at, 0) orelse return;
        if (block.checkInMap(map, count, up0)) |why| {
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
        self.max_up_seen = count;
        self.max_down_seen = @min(down_count, block.limits.max_down);
        self.drainChannel(memory, at, 0, up0);
        var ch: u32 = 1;
        while (ch < count) : (ch += 1) {
            const up = self.readUp(memory, at, ch) orelse continue;
            if (block.checkChannel(map, up)) |why| {
                if (why == .ring_off_ram) self.off_ram +|= 1;
                if (why == .offset_past_ring) self.skipped +|= 1;
                continue;
            }
            self.drainChannel(memory, at, ch, up);
        }
    }

    fn drainChannel(self: *Rtt, memory: Guest, at: u32, channel: u32, up: block.Up) void {
        const pending = up.pending();
        if (pending == 0) return;
        var segment: [cadence.drain]u8 = undefined;
        const want = @min(pending, cadence.drain);
        const got = take(memory, up, want, &segment);
        if (got == 0) return;
        const advanced = (up.read + got) % up.size;
        memory.writeWord(at + block.layout.upOffset(channel) + block.layout.desc_read, advanced) catch return;
        if (self.channelLineMut(channel)) |target_line| {
            for (segment[0..got]) |byte| {
                target_line.feed(byte);
            }
        }
        self.channel_drained[channel] +|= got;
        self.drained +|= got;
    }

    fn flushAllDown(self: *Rtt, memory: Guest, at: u32) void {
        const max_ch = @min(self.max_down_seen, cadence.max_queued_down);
        if (max_ch == 0) return;
        var ch: u32 = 0;
        while (ch < max_ch) : (ch += 1) {
            if (!self.down_queues[ch].empty()) {
                self.flushDownChannel(memory, at, ch);
            }
        }
    }

    fn flushDownChannel(self: *Rtt, memory: Guest, at: u32, channel: u32) void {
        var guard: usize = 0;
        while (!self.down_queues[channel].empty() and guard < 2) : (guard += 1) {
            const chunk = self.down_queues[channel].peekContiguous();
            if (chunk.len == 0) break;
            const wrote = self.writeDownToTarget(memory, at, channel, chunk);
            if (wrote == 0) break;
            self.down_queues[channel].consume(wrote);
        }
    }

    fn writeDownToTarget(self: *Rtt, memory: Guest, at: u32, channel: u32, bytes: []const u8) usize {
        if (bytes.len == 0 or !self.stillThere(memory, at)) return 0;
        const map = memory.store.map_desc;
        const max_up = readWord(memory, at + block.layout.max_up) orelse return 0;
        const max_down = readWord(memory, at + block.layout.max_down) orelse return 0;
        if (max_up > block.limits.max_up or max_down > block.limits.max_down or channel >= max_down) return 0;
        const down = self.readDown(memory, at, max_up, channel) orelse return 0;
        if (block.checkDown(map, max_down, channel, down)) |why| {
            if (why == .ring_off_ram) self.off_ram +|= 1;
            if (why == .offset_past_ring) self.skipped +|= 1;
            return 0;
        }
        const avail = down.free();
        if (avail == 0) return 0;
        const want: u32 = @intCast(@min(@as(usize, avail), bytes.len));
        const first = down.firstWriteRun(want);
        memory.write(down.buf + down.write, bytes[0..first]) catch return 0;
        if (want > first) {
            memory.write(down.buf, bytes[first..want]) catch return 0;
        }
        const advanced = (down.write + want) % down.size;
        const desc_at = at + block.layout.downOffset(max_up, channel);
        memory.writeWord(desc_at + block.layout.desc_write, advanced) catch return 0;
        self.channel_down_written[channel] +|= want;
        self.down_written +|= want;
        return want;
    }

    /// The ring, in at most two runs around the wrap.
    fn take(memory: Guest, up: block.Up, want: u32, segment: *[cadence.drain]u8) u32 {
        const first = up.firstRun(want);
        memory.read(up.buf + up.read, segment[0..first]) catch return 0;
        if (want == first) return first;
        memory.read(up.buf, segment[first..want]) catch return first;
        return want;
    }

    /// Up-buffer `channel`'s descriptor as it stands right now.
    fn readUp(self: *Rtt, memory: Guest, at: u32, channel: u32) ?block.Up {
        _ = self;
        const base = at + block.layout.upOffset(channel);
        return .{
            .buf = readWord(memory, base + block.layout.desc_buf) orelse return null,
            .size = readWord(memory, base + block.layout.desc_size) orelse return null,
            .write = readWord(memory, base + block.layout.desc_write) orelse return null,
            .read = readWord(memory, base + block.layout.desc_read) orelse return null,
        };
    }

    /// Down-buffer `channel`'s descriptor as it stands right now.
    fn readDown(self: *Rtt, memory: Guest, at: u32, max_up: u32, channel: u32) ?block.Down {
        _ = self;
        const base = at + block.layout.downOffset(max_up, channel);
        return .{
            .buf = readWord(memory, base + block.layout.desc_buf) orelse return null,
            .size = readWord(memory, base + block.layout.desc_size) orelse return null,
            .write = readWord(memory, base + block.layout.desc_write) orelse return null,
            .read = readWord(memory, base + block.layout.desc_read) orelse return null,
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
        self.max_up_seen = 0;
        self.max_down_seen = 0;
        self.forgotten +|= 1;
        self.scan_gap = cadence.first_scan;
        self.next_scan = self.ticks +| self.scan_gap;
    }

    fn backOff(self: *Rtt) void {
        if (self.scan_gap < cadence.max_gap) self.scan_gap *= 2;
        self.next_scan = self.ticks +| self.scan_gap;
    }

    /// Nothing to say: no block was ever found and no text or down bytes moved.
    pub fn quiet(self: *const Rtt) bool {
        return self.found == null and self.line.quiet() and self.drained == 0 and
            self.down_written == 0 and self.off_ram == 0 and self.forgotten == 0;
    }
};

fn readWord(memory: Guest, at: u32) ?u32 {
    return memory.readWord(at) catch null;
}

const Store = chip_root.core.cpu.memory.store.Store;
const MemoryMap = chip_root.core.machine.memory.MemoryMap;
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
        return openMap(null);
    }

    fn openMap(map: ?*const MemoryMap) !Fixture {
        const store = try std.testing.allocator.create(Store);
        errdefer std.testing.allocator.destroy(store);
        store.* = if (map) |m| try Store.initFor(null, m) else try Store.init(null);
        const core: test_Guest = .{ .store = store };
        return .{ .store = store, .core = core, .model = .{ .memory = core } };
    }

    fn close(self: *Fixture) void {
        self.store.deinit();
        std.testing.allocator.destroy(self.store);
    }

    /// Write a control block header with `max_up` up-buffers and `max_down` down-buffers.
    fn plantHeader(self: *Fixture, at: u32, max_up: u32, max_down: u32) !void {
        try self.core.write(at, &block.id);
        try self.core.write(at + @as(u32, block.id.len), &@as([6]u8, @splat(0)));
        try self.core.writeWord(at + block.layout.max_up, max_up);
        try self.core.writeWord(at + block.layout.max_down, max_down);
    }

    /// Write descriptor fields for up-buffer `ch`.
    fn setUp(self: *Fixture, at: u32, ch: u32, buf: u32, size: u32) !void {
        const desc = at + block.layout.upOffset(ch);
        try self.core.writeWord(desc + block.layout.desc_name, 0);
        try self.core.writeWord(desc + block.layout.desc_buf, buf);
        try self.core.writeWord(desc + block.layout.desc_size, size);
        try self.core.writeWord(desc + block.layout.desc_write, 0);
        try self.core.writeWord(desc + block.layout.desc_read, 0);
        try self.core.writeWord(desc + block.layout.desc_flags, 0);
    }

    /// Write descriptor fields for down-buffer `ch`.
    fn setDown(self: *Fixture, at: u32, max_up: u32, ch: u32, buf: u32, size: u32) !void {
        const desc = at + block.layout.downOffset(max_up, ch);
        try self.core.writeWord(desc + block.layout.desc_name, 0);
        try self.core.writeWord(desc + block.layout.desc_buf, buf);
        try self.core.writeWord(desc + block.layout.desc_size, size);
        try self.core.writeWord(desc + block.layout.desc_write, 0);
        try self.core.writeWord(desc + block.layout.desc_read, 0);
        try self.core.writeWord(desc + block.layout.desc_flags, 0);
    }

    /// Write a control block whose up-buffer zero points at `buf`.
    fn plant(self: *Fixture, at: u32, buf: u32, size: u32, count: u32) !void {
        try self.plantHeader(at, count, 0);
        try self.setUp(at, 0, buf, size);
    }

    /// Put `bytes` into up-buffer `ch` and move its write offset like firmware.
    fn sayCh(self: *Fixture, at: u32, ch: u32, buf: u32, size: u32, bytes: []const u8) !void {
        const desc = at + block.layout.upOffset(ch);
        const write = try self.core.readWord(desc + block.layout.desc_write);
        for (bytes, 0..) |byte, index| {
            const addr = buf + @as(u32, @intCast((write + index) % size));
            try self.core.write(addr, &[_]u8{byte});
        }
        const moved: u32 = @intCast((write + bytes.len) % size);
        try self.core.writeWord(desc + block.layout.desc_write, moved);
    }

    /// Put `bytes` in up-buffer 0 at the default `cb_at`/`ring_at`.
    fn say(self: *Fixture, bytes: []const u8) !void {
        try self.sayCh(cb_at, 0, ring_at, ring_size, bytes);
    }

    /// Read available bytes out of down-buffer `ch` like target firmware does,
    /// advancing `RdOff`.
    fn recvDown(self: *Fixture, at: u32, max_up: u32, ch: u32, out: []u8) !usize {
        const desc = at + block.layout.downOffset(max_up, ch);
        const buf = try self.core.readWord(desc + block.layout.desc_buf);
        const size = try self.core.readWord(desc + block.layout.desc_size);
        const write = try self.core.readWord(desc + block.layout.desc_write);
        var read_off = try self.core.readWord(desc + block.layout.desc_read);
        var got: usize = 0;
        while (read_off != write and got < out.len) {
            var one: [1]u8 = undefined;
            try self.core.read(buf + read_off, &one);
            out[got] = one[0];
            got += 1;
            read_off = (read_off + 1) % size;
        }
        try self.core.writeWord(desc + block.layout.desc_read, read_off);
        return got;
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
    try fixture.core.writeWord(cb_at + block.layout.up0 + block.layout.desc_write, 0);
    try fixture.say("back\n");
    fixture.model.tick();
    try std.testing.expectEqualStrings("back", fixture.model.line.slice());
}

test "a block straddling the scan step boundary is still found" {
    var fixture = try Fixture.open();
    defer fixture.close();
    const straddle = 0x2200_0000 + rtt.cadence.step - 4;
    try fixture.plant(straddle, ring_at, ring_size, 1);
    fixture.settle();
    try std.testing.expectEqual(@as(?u32, straddle), fixture.model.found);
}

test "a model with no memory handle does nothing on tick" {
    var model = rtt.Rtt{};
    model.tick();
    try std.testing.expect(model.quiet());
    try std.testing.expectEqual(@as(u32, 0), model.ticks);
}

test "scan discovers RTT control blocks placed in DTCM, RA4T1 SRAM0, RA8E1 SRAM1, and HX6538 SRAM" {
    // 1. RA8D2/RA8P1 DTCM at 0x2000_0400.
    {
        var fix = try Fixture.open();
        defer fix.close();
        const dtcm_cb: u32 = 0x2000_0400;
        const dtcm_ring: u32 = 0x2000_0800;
        try fix.plant(dtcm_cb, dtcm_ring, 64, 1);
        try fix.sayCh(dtcm_cb, 0, dtcm_ring, 64, "dtcm-ok\n");
        fix.settle();
        try std.testing.expectEqual(@as(?u32, dtcm_cb), fix.model.found);
        try std.testing.expectEqualStrings("dtcm-ok", fix.model.line.slice());
    }
    // 2. RA4T1 SRAM0 at 0x2000_0000..0x2000_A000.
    {
        var fix = try Fixture.openMap(chip_root.vendor.renesas.ra4t1.machine.memory);
        defer fix.close();
        const ra4_cb: u32 = 0x2000_0200;
        const ra4_ring: u32 = 0x2000_0300;
        try fix.plant(ra4_cb, ra4_ring, 64, 1);
        try fix.sayCh(ra4_cb, 0, ra4_ring, 64, "ra4t1-ok\n");
        fix.settle();
        try std.testing.expectEqual(@as(?u32, ra4_cb), fix.model.found);
        try std.testing.expectEqualStrings("ra4t1-ok", fix.model.line.slice());
    }
    // 3. RA8E1 SRAM1 at 0x2206_0000..0x220E_0000 (without touching unmapped 0x2200_0000).
    {
        var fix = try Fixture.openMap(&chip_root.vendor.renesas.ra8e1.memory_map);
        defer fix.close();
        const e1_cb: u32 = 0x2206_0400;
        const e1_ring: u32 = 0x2206_0800;
        try fix.plant(e1_cb, e1_ring, 64, 1);
        try fix.sayCh(e1_cb, 0, e1_ring, 64, "ra8e1-ok\n");
        fix.settle();
        try std.testing.expectEqual(@as(?u32, e1_cb), fix.model.found);
        try std.testing.expectEqualStrings("ra8e1-ok", fix.model.line.slice());
    }
    // 4. HX6538 SRAM0 (0x2400_0000) and SRAM2 (0x2600_0000).
    {
        var fix = try Fixture.openMap(&chip_root.vendor.himax.hx6538.machine.memory_map);
        defer fix.close();
        const hx_cb: u32 = 0x2600_0200;
        const hx_ring: u32 = 0x2400_1000;
        try fix.plant(hx_cb, hx_ring, 64, 1);
        try fix.sayCh(hx_cb, 0, hx_ring, 64, "hx6538-ok\n");
        fix.settle();
        try std.testing.expectEqual(@as(?u32, hx_cb), fix.model.found);
        try std.testing.expectEqualStrings("hx6538-ok", fix.model.line.slice());
    }
}

test "multi-channel up-buffers drain channels 0..N independently and skip unconfigured channels" {
    var fix = try Fixture.open();
    defer fix.close();
    const r0: u32 = 0x2200_2000;
    const r2: u32 = 0x2200_2100;
    const r3: u32 = 0x2200_2200;
    try fix.plantHeader(cb_at, 4, 0);
    try fix.setUp(cb_at, 0, r0, 64);
    try fix.setUp(cb_at, 1, 0, 0); // unconfigured middle channel
    try fix.setUp(cb_at, 2, r2, 64);
    try fix.setUp(cb_at, 3, r3, 64);
    try fix.sayCh(cb_at, 0, r0, 64, "ch0-boot\n");
    try fix.sayCh(cb_at, 2, r2, 64, "ch2-log\n");
    try fix.sayCh(cb_at, 3, r3, 64, "ch3-trace");
    fix.settle();

    try std.testing.expectEqual(@as(u32, 4), fix.model.activeUpChannels());
    try std.testing.expectEqualStrings("ch0-boot", fix.model.channelLine(0).?.slice());
    try std.testing.expect(fix.model.channelLine(1).?.quiet());
    try std.testing.expectEqualStrings("ch2-log", fix.model.channelLine(2).?.slice());
    try std.testing.expectEqualStrings("ch3-trace", fix.model.channelLine(3).?.pending());
    try std.testing.expectEqual(@as(u32, 9), fix.model.channelDrained(0));
    try std.testing.expectEqual(@as(u32, 0), fix.model.channelDrained(1));
    try std.testing.expectEqual(@as(u32, 8), fix.model.channelDrained(2));
    try std.testing.expectEqual(@as(u32, 9), fix.model.channelDrained(3));
    try std.testing.expectEqual(@as(u32, 26), fix.model.drained);
}

test "down-buffers support immediate writes, ring wrap-around, and queued pre-discovery/backpressure flush" {
    var fix = try Fixture.open();
    defer fix.close();
    const up_ring: u32 = 0x2200_2000;
    const down0_ring: u32 = 0x2200_2100;
    const down1_ring: u32 = 0x2200_2200;

    // Queue bytes before RTT control block exists.
    try std.testing.expectEqual(@as(usize, 5), fix.model.pushDown(0, "early"));
    try std.testing.expectEqual(@as(usize, 5), fix.model.pendingDown(0));

    try fix.plantHeader(cb_at, 1, 2);
    try fix.setUp(cb_at, 0, up_ring, 64);
    try fix.setDown(cb_at, 1, 0, down0_ring, 8); // 7 usable bytes
    try fix.setDown(cb_at, 1, 1, down1_ring, 16);
    fix.settle();

    try std.testing.expectEqual(@as(u32, 2), fix.model.activeDownChannels());
    try std.testing.expectEqual(@as(usize, 0), fix.model.pendingDown(0));

    // Fill remaining 2 bytes directly and queue 4 overflow bytes.
    try std.testing.expectEqual(@as(usize, 6), fix.model.pushDown(0, "123456"));
    try std.testing.expectEqual(@as(usize, 4), fix.model.pendingDown(0));

    var rx: [32]u8 = undefined;
    const n1 = try fix.recvDown(cb_at, 1, 0, &rx);
    try std.testing.expectEqualStrings("early12", rx[0..n1]);

    // Next tick flushes queued bytes around the wrap boundary.
    fix.model.tick();
    try std.testing.expectEqual(@as(usize, 0), fix.model.pendingDown(0));
    const n2 = try fix.recvDown(cb_at, 1, 0, &rx);
    try std.testing.expectEqualStrings("3456", rx[0..n2]);

    // Secondary down-buffer channel 1 works independently.
    try std.testing.expectEqual(@as(usize, 4), fix.model.pushDown(1, "cmd\n"));
    const n3 = try fix.recvDown(cb_at, 1, 1, &rx);
    try std.testing.expectEqualStrings("cmd\n", rx[0..n3]);
    try std.testing.expectEqual(@as(u32, 15), fix.model.down_written);
}
