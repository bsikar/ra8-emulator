//! Observable unmodelled RSIP-E50D peripheral aperture (0x403B_0000..0x403B_0FFF).
//!
//! On RA8D2 and RA8P1 silicon (HUM Ch 52, pp. 3302-3307), the RSIP-E50D
//! hardware register interface is sealed behind vendor procedure blobs rather
//! than a public register map. This emulator intentionally provides no
//! synthetic register map, no canned digests, and no fabricated entropy.
//!
//! Why silent zero-entropy / RAZ-WI pass is prohibited:
//! - Returning zero on unmodelled reads prevents sparse-bus alternating polls
//!   (0 / 0xFFFF_FFFF) from faking hardware readiness, NOT a valid crypto or
//!   TRNG outcome.
//! - A silent RAZ/WI black-hole would hide firmware probing RSIP-E50D control,
//!   key, or TRNG registers and let zero-entropy readback masquerade as a pass.
//!
//! Contract enforced here:
//! - Every read and write in 0x403B_0000..0x403B_0FFF (and its Non-secure alias
//!   0x503B_0000..0x503B_0FFF) is recorded in per-instance `Rsip` telemetry,
//!   including Secure vs Non-secure alias counts, width, last write value, and
//!   a bounded table of distinct offsets (`max_tracked_offsets`).
//! - The block marks `unmodelled = true` so accesses are never counted in
//!   `Bus.counters.modelled` and never allocate sparse shadow cells.
//! - Default mode (`strict = false`) preserves compatibility with boot fixtures
//!   that probe RSIP registers (read returns 0, write is ignored) while marking
//!   `contractViolation() == true` and surfacing every access in text/JSON
//!   end-of-run reports and `fromBlock` session introspection.
//! - Strict mode (`strict = true`) records the access, increments
//!   `faulted_reads` / `faulted_writes`, and faults via `faultFn` so CPU loads
//!   and stores raise a precise BusFault (`error.Unmapped` on `BoardBus`).
//! - Non-invasive `peek` always returns zero and never mutates telemetry.
//! - Software cryptography on the Cortex-M85 remains completely decoupled from
//!   this peripheral window.
const std = @import("std");

const periph = @import("registry.zig");

/// RSIP-E50D aperture geometry. The peripheral bus folds the Non-secure alias
/// (0x503B_0000..0x503B_0FFF) onto this canonical Secure base.
pub const win_base: u32 = 0x403B_0000;
pub const win_span: u32 = 0x1000;
/// Maximum distinct offsets retained individually before counting overflow.
pub const max_tracked_offsets: usize = 16;

/// Aggregated access counters for one canonical offset within the RSIP window.
const TrackedOffset = struct {
    offset: u32,
    reads: u64 = 0,
    writes: u64 = 0,
    ns_reads: u64 = 0,
    ns_writes: u64 = 0,
    last_write_value: u32 = 0,
    last_width: u3 = 0,
};

const ResolvedAccess = struct {
    offset: u32,
    nonsecure: bool,
};

/// Per-board observable contract and telemetry for the unmodelled RSIP window.
pub const Rsip = struct {
    /// When true, every read/write faults on `Bus.tryRead`/`Bus.tryWrite`
    /// after recording telemetry. Default false keeps probing fixtures green.
    strict: bool = false,
    /// Optional link to `Bus.nonsecure` populated by `attach(&bus)`.
    nonsecure_flag: ?*const bool = null,
    reads: u64 = 0,
    writes: u64 = 0,
    ns_reads: u64 = 0,
    ns_writes: u64 = 0,
    faulted_reads: u64 = 0,
    faulted_writes: u64 = 0,
    last_offset: ?u32 = null,
    last_width: u3 = 0,
    last_write_value: u32 = 0,
    last_access: ?periph.Access = null,
    last_nonsecure: bool = false,
    offsets: [max_tracked_offsets]TrackedOffset = undefined,
    offset_count: usize = 0,
    overflow_offsets: u64 = 0,

    pub fn init() Rsip {
        return .{};
    }

    pub fn quiet(self: *const Rsip) bool {
        return self.reads == 0 and self.writes == 0;
    }

    /// True whenever firmware touched the unmodelled RSIP-E50D aperture.
    /// Zero-readback RAZ/WI output must not be accepted for crypto/TRNG checks.
    pub fn contractViolation(self: *const Rsip) bool {
        return !self.quiet();
    }

    fn totalAccesses(self: *const Rsip) u64 {
        return self.reads + self.writes;
    }

    pub fn distinctOffsets(self: *const Rsip) u64 {
        return @as(u64, self.offset_count) + self.overflow_offsets;
    }

    pub fn trackedOffsets(self: *const Rsip) []const TrackedOffset {
        return self.offsets[0..self.offset_count];
    }

    /// Bind Secure/Non-secure attribution to `bus` and register the aperture.
    pub fn attach(self: *Rsip, bus: *periph.Bus) periph.Error!void {
        self.nonsecure_flag = &bus.nonsecure;
        try bus.add(self.block());
    }

    /// Record a read and return zero (strict mode subsequently faults).
    pub fn read(self: *Rsip, address: u32, width: u3) u32 {
        const resolved = self.classifyAddress(address);
        if (resolved.offset >= win_span) return 0;
        self.reads += 1;
        if (resolved.nonsecure) self.ns_reads += 1;
        if (self.strict) self.faulted_reads += 1;
        self.updateLast(resolved, width, .read, null);
        self.recordOffset(resolved, width, .read, null);
        return 0;
    }

    /// Record a write and discard the value (strict mode subsequently faults).
    pub fn write(self: *Rsip, address: u32, width: u3, value: u32) void {
        const resolved = self.classifyAddress(address);
        if (resolved.offset >= win_span) return;
        self.writes += 1;
        if (resolved.nonsecure) self.ns_writes += 1;
        if (self.strict) self.faulted_writes += 1;
        self.updateLast(resolved, width, .write, value);
        self.recordOffset(resolved, width, .write, value);
    }

    /// Non-invasive debugger/bus peek matches zero readback without telemetry.
    pub fn peek(self: *const Rsip, address: u32, width: u3) u32 {
        _ = .{ self, address, width };
        return 0;
    }

    /// Bounded unmodelled bus block covering 0x403B_0000..0x403B_0FFF.
    pub fn block(self: *Rsip) periph.Block {
        return .{
            .name = "RSIP",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = peekThunk,
            .faultFn = faultThunk,
            .unmodelled = true,
        };
    }

    fn classifyAddress(self: *const Rsip, address: u32) ResolvedAccess {
        const canonical = periph.canonicalize(address);
        const flag_ns = if (self.nonsecure_flag) |flag| flag.* else false;
        return .{
            .offset = canonical -% win_base,
            .nonsecure = flag_ns or (canonical != address),
        };
    }

    fn updateLast(self: *Rsip, resolved: ResolvedAccess, width: u3, access: periph.Access, value: ?u32) void {
        self.last_offset = resolved.offset;
        self.last_width = width;
        self.last_access = access;
        self.last_nonsecure = resolved.nonsecure;
        if (value) |v| self.last_write_value = v;
    }

    fn recordOffset(self: *Rsip, resolved: ResolvedAccess, width: u3, access: periph.Access, value: ?u32) void {
        if (self.findOffsetSlot(resolved.offset)) |idx| {
            applyOffset(&self.offsets[idx], resolved.nonsecure, width, access, value);
            return;
        }
        if (self.offset_count < max_tracked_offsets) {
            self.offsets[self.offset_count] = .{ .offset = resolved.offset };
            applyOffset(&self.offsets[self.offset_count], resolved.nonsecure, width, access, value);
            self.offset_count += 1;
            return;
        }
        self.overflow_offsets += 1;
    }

    fn findOffsetSlot(self: *const Rsip, offset: u32) ?usize {
        for (self.offsets[0..self.offset_count], 0..) |entry, idx| {
            if (entry.offset == offset) return idx;
        }
        return null;
    }
};

fn applyOffset(slot: *TrackedOffset, nonsecure: bool, width: u3, access: periph.Access, value: ?u32) void {
    slot.last_width = width;
    switch (access) {
        .read => {
            slot.reads += 1;
            if (nonsecure) slot.ns_reads += 1;
        },
        .write => {
            slot.writes += 1;
            if (nonsecure) slot.ns_writes += 1;
            if (value) |v| slot.last_write_value = v;
        },
    }
}

/// Recover the observable RSIP instance from a registered bus block.
pub fn fromBlock(blk: periph.Block) ?*const Rsip {
    if (blk.readFn != readThunk) return null;
    return @ptrCast(@alignCast(blk.context));
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Rsip = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Rsip = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

fn peekThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Rsip = @ptrCast(@alignCast(context));
    return self.peek(address, width);
}

fn faultThunk(context: *anyopaque) bool {
    const self: *const Rsip = @ptrCast(@alignCast(context));
    return self.strict;
}

test "RSIP records Secure and Non-secure accesses without faking modelled state" {
    var bus = periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = Rsip.init();
    try unit.attach(&bus);

    try std.testing.expect(unit.quiet());
    try std.testing.expect(!unit.contractViolation());
    try std.testing.expectEqual(@as(?u32, 0), bus.peek(win_base + 0x10, 4));
    try std.testing.expect(unit.quiet());

    try std.testing.expectEqual(@as(?u32, 0), bus.tryRead(win_base + 0x10, 4));
    try std.testing.expectEqual(@as(?u32, 0), bus.tryRead(win_base + periph.ns_offset + 0x10, 2));
    try std.testing.expect(bus.tryWrite(win_base + 0x10, 4, 0xCAFE_BABE));
    try std.testing.expect(bus.tryWrite(win_base + periph.ns_offset + 0x10, 1, 0x5A));
    try std.testing.expectEqual(@as(?u32, 0), bus.peek(win_base + 0x10, 4));

    try std.testing.expect(unit.contractViolation());
    try std.testing.expectEqual(@as(u64, 2), unit.reads);
    try std.testing.expectEqual(@as(u64, 2), unit.writes);
    try std.testing.expectEqual(@as(u64, 1), unit.ns_reads);
    try std.testing.expectEqual(@as(u64, 1), unit.ns_writes);
    try std.testing.expectEqual(@as(u64, 4), unit.totalAccesses());
    try std.testing.expectEqual(@as(u64, 1), unit.distinctOffsets());
    try std.testing.expectEqual(@as(?u32, 0x10), unit.last_offset);
    try std.testing.expectEqual(@as(u3, 1), unit.last_width);
    try std.testing.expectEqual(@as(u32, 0x5A), unit.last_write_value);
    try std.testing.expectEqual(@as(?periph.Access, .write), unit.last_access);
    try std.testing.expect(unit.last_nonsecure);

    try std.testing.expectEqual(@as(usize, 0), bus.unmodelledAddresses());
    try std.testing.expectEqual(@as(u64, 0), bus.counters.modelled);
    try std.testing.expectEqual(@as(u64, 2), bus.counters.reads);
    try std.testing.expectEqual(@as(u64, 2), bus.counters.writes);

    const recovered = fromBlock(bus.blockFor(win_base).?.*).?;
    try std.testing.expectEqual(&unit, recovered);
}

test "RSIP strict mode faults reads and writes while preserving telemetry" {
    var bus = periph.Bus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = Rsip.init();
    unit.strict = true;
    try unit.attach(&bus);

    try std.testing.expectEqual(@as(?u32, null), bus.tryRead(win_base + 0x04, 4));
    try std.testing.expect(!bus.tryWrite(win_base + periph.ns_offset + 0x08, 4, 0x1234_5678));
    try std.testing.expectEqual(@as(?u32, 0), bus.peek(win_base + 0x04, 4));

    try std.testing.expectEqual(@as(u64, 1), unit.reads);
    try std.testing.expectEqual(@as(u64, 1), unit.writes);
    try std.testing.expectEqual(@as(u64, 0), unit.ns_reads);
    try std.testing.expectEqual(@as(u64, 1), unit.ns_writes);
    try std.testing.expectEqual(@as(u64, 1), unit.faulted_reads);
    try std.testing.expectEqual(@as(u64, 1), unit.faulted_writes);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), unit.last_write_value);
    try std.testing.expectEqual(@as(u64, 2), unit.distinctOffsets());
    try std.testing.expectEqual(@as(u64, 0), bus.counters.modelled);
}

test "RSIP tracks up to max_tracked_offsets and counts overflow" {
    var unit = Rsip.init();
    for (0..max_tracked_offsets + 3) |i| {
        const addr = win_base + @as(u32, @intCast(i * 4));
        _ = unit.read(addr, 4);
    }
    try std.testing.expectEqual(@as(usize, max_tracked_offsets), unit.trackedOffsets().len);
    try std.testing.expectEqual(@as(u64, 3), unit.overflow_offsets);
    try std.testing.expectEqual(@as(u64, max_tracked_offsets + 3), unit.distinctOffsets());
    try std.testing.expectEqual(@as(u64, max_tracked_offsets + 3), unit.reads);
}

test "out-of-window RSIP accesses stay quiet and do not trip contractViolation" {
    var unit = Rsip.init();
    try std.testing.expectEqual(@as(u32, 0), unit.read(win_base + win_span, 4));
    unit.write(win_base - 4, 4, 0xDEAD_BEEF);
    try std.testing.expect(unit.quiet());
    try std.testing.expect(!unit.contractViolation());
}
