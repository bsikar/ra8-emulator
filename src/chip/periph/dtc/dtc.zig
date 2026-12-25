//! DTC: the data transfer controller, which moves bytes on an interrupt
//! without waking the CPU.
//!
//! The DTC is not triggered by a register write the way the DMAC is. It is
//! activated by an INTERRUPT: an ICU slot whose IELSR.DTCE bit is set hands
//! its event to the controller instead of straight to the core, the
//! controller reads the descriptor that slot points at, moves what it says,
//! and only lets the CPU see the interrupt once the descriptor has run out.
//! That is why this block is the first consumer of the DTCE bit
//! src/chip/periph/icu/icu.zig has been carrying with nothing reading it.
//!
//!   DTCCR  (+0x00, 8b)  RRS, the read-skip bit (src/chip/periph/dtc/skip.zig)
//!   DTCVBR (+0x04, 32b) the vector table: one TI pointer per ICU slot
//!   DTCST  (+0x0C, 8b)  DTCST b0, the module start bit
//!   DTCSTS (+0x0E, 16b) ACT b15 and the vector number of the last transfer
//!
//! Ported from board_periph_dtc.c on dev, with three of its behaviours
//! corrected rather than carried over, each named in the decisions below: dev
//! moves the whole descriptor on one activation, ignores DTCST entirely, and
//! never writes the descriptor back.
//!
//! ELC software-event triggers (`ELSEGRn`) dispatch immediately on the
//! triggering store so the DTC sees the live `IELSRn.DTCE` state and completes
//! before subsequent CPU instructions read the destination or disarm the slot
//! (HUM Ch 18.3, 18.4, 19.2.2). Asynchronous peripheral events activate at the
//! chunk boundary where the board drains due events.
const std = @import("std");

const chip_root = @import("../../root.zig");

/// DTCSAR, the two controllers' security attribution word in CPSCU.
pub const attribution = @import("sar.zig");
const bytelanes = @import("../bytelanes.zig");
const dma_copy = @import("../dma_copy.zig");
const icu = @import("../icu/icu.zig");
const periph = @import("../registry.zig");
pub const regs = @import("regs.zig");
pub const skip = @import("skip.zig");
pub const xfer = @import("xfer.zig");

/// The read-skip cache lives next door; re-exported so a caller holding the
/// block also has the RRS vocabulary.
pub const readskip = skip;

/// R_DTC geometry (ra8_dtc_regs.h): DTCCR..DTCSTS sit in the first 0x40.
pub const win_base: u32 = 0x4000_AC00;
pub const win_span: u32 = 0x40;

pub const off = struct {
    pub const dtccr: u32 = 0x00;
    pub const dtcvbr: u32 = 0x04;
    pub const dtcst: u32 = 0x0C;
    pub const dtcsts: u32 = 0x0E;
};

pub const field = struct {
    /// DTCST.DTCST b0: the module start bit. Clear, and no event activates.
    pub const start: u8 = 0x01;
    /// DTCSTS.ACT b15: a transfer is in progress right now.
    pub const active: u16 = 0x8000;
    /// DTCSTS.VECN[7:0]: the vector number of that transfer.
    pub const vector: u16 = 0x00FF;
    /// A vector-table entry's b0 is a privilege attribute, not address.
    const ti_address: u32 = 0xFFFF_FFFE;
};

/// One vector-table entry per ICU slot, four bytes each.
const entry_bytes: u32 = 4;

/// Why an activation moved nothing. All of these read as a plain interrupt to
/// the firmware, so they are counted and reported rather than passed over.
pub const Refusal = union(enum) {
    /// DTCST.DTCST is clear: the controller was never started, so silicon
    /// leaves the interrupt to the CPU. dev shadows DTCST and transfers
    /// anyway, so a firmware that forgets it works there and not on a bench.
    stopped,
    /// DTCVBR is zero, or the slot's vector-table entry is.
    unprogrammed,
    /// The descriptor's counts are already spent.
    exhausted,
    /// Memory refused a descriptor read, a write-back, or a unit.
    unreadable,
    /// A descriptor shape this model will not invent a transfer for.
    unsupported: xfer.Unsupported,
};

pub fn refusalName(reason: Refusal) []const u8 {
    return switch (reason) {
        .unsupported => |detail| @tagName(detail),
        else => @tagName(reason),
    };
}

/// What one copy got through. `short` means memory refused a unit partway
/// into a block: the units before it are in the destination and stay there,
/// because a transfer is not a transaction on silicon either.
const Moved = struct {
    units: u32,
    short: bool,
};

/// What one activation did, so the board knows whether the CPU still sees the
/// interrupt behind it.
pub const Outcome = struct {
    slot: usize,
    units: u32,
    bytes: u32,
    /// The descriptor ran out on this activation, so DTCE came down.
    complete: bool,
    /// Whether the interrupt reaches the core at all.
    interrupt: bool,
};

/// The control registers, the activation path, and the counters behind the
/// end-of-run line.
pub const Dtc = struct {
    dtccr: u8 = 0,
    dtcvbr: u32 = 0,
    dtcst: u8 = 0,
    dtcsts: u16 = 0,
    /// Activations that actually moved something.
    activations: u32 = 0,
    units: u64 = 0,
    bytes: u64 = 0,
    /// Descriptors that ran out, each one clearing its slot's DTCE.
    completions: u32 = 0,
    /// Interrupts the controller swallowed because the descriptor had more to
    /// move and MRB.DISEL was clear.
    suppressed: u32 = 0,
    refused: u32 = 0,
    last_refusal: ?Refusal = null,
    /// DTCCR.RRS: the descriptor copy the controller is holding.
    cache: skip.Cache = .{},
    /// DTC1, CPU1's own controller at this same address (HUM Rev 1.30 ch 18:
    /// DTC0 is reachable only from CPU0, DTC1 only from CPU1). Set on DTC0;
    /// the window then serves whichever one `issuer` names.
    twin: ?*Dtc = null,
    issuer: ?*const periph.Issuer = null,
    /// The ICU table whose DTCE bits start this controller: CPU1's for DTC1.
    table: periph.Issuer = .cpu0,

    pub fn init() Dtc {
        return .{};
    }

    /// A run that never programmed the block stays out of the report.
    pub fn quiet(self: *const Dtc) bool {
        return self.activations == 0 and self.refused == 0 and self.dtcvbr == 0;
    }

    pub fn started(self: *const Dtc) bool {
        return self.dtcst & field.start != 0;
    }

    /// An event fired. If an ICU slot links it with DTCE set this is a DTC
    /// activation: run the descriptor and answer with what moved. Null means
    /// the event is not the controller's and the board raises it as usual,
    /// which is also what a refused activation leaves behind.
    pub fn activate(self: *Dtc, core: anytype, events: *icu.Icu, event: u16) ?Outcome {
        const slot = events.dtcSlotOn(self.table, event) orelse return null;
        if (!self.started()) return self.refuse(.stopped);
        const at = self.descriptorAt(core, slot) orelse return self.refuse(.unprogrammed);
        const vector = vectorOf(slot);
        var info = self.fetch(core, at, vector) orelse return self.refuse(.unreadable);
        if (info.unsupported()) |reason| return self.refuse(.{ .unsupported = reason });
        if (info.exhausted()) return self.refuse(.exhausted);
        const moved = self.copy(core, info);
        if (moved.short) return self.stopShort(core, at, &info, vector, moved.units);
        info.advance();
        if (!writeInfo(core, at, info)) return self.refuse(.unreadable);
        self.cache.keep(vector, info);
        return self.settle(events, slot, info, moved.units * info.unit());
    }

    /// The descriptor this activation runs. With RRS set and the same vector
    /// as last time the controller never looks at RAM, so an edit made there
    /// since is not seen; that is the whole point of the bit, and the reason
    /// the in-tree driver toggles it after rewriting the table.
    fn fetch(self: *Dtc, core: anytype, at: u32, vector: u8) ?xfer.Info {
        if (self.cache.fetch(self.dtccr, vector)) |held| return held;
        return readInfo(core, at);
    }

    /// Book the activation and decide who gets the interrupt. With DISEL
    /// clear the CPU only hears about the last transfer, which is the whole
    /// point of the controller: an ISR per byte would cost more than the copy.
    fn settle(self: *Dtc, events: *icu.Icu, slot: usize, info: xfer.Info, moved: u32) Outcome {
        self.activations +%= 1;
        self.dtcsts = vectorOf(slot);
        const complete = info.exhausted();
        if (complete) {
            events.clearDtceOn(self.table, slot);
            self.completions +%= 1;
        }
        const interrupt = complete or info.interrupt_each;
        if (!interrupt) {
            events.clearIrOn(self.table, slot);
            self.suppressed +%= 1;
        }
        return .{
            .slot = slot,
            .units = moved / @max(info.unit(), 1),
            .bytes = moved,
            .complete = complete,
            .interrupt = interrupt,
        };
    }

    /// The TI block the slot's vector-table entry points at. Bit 0 of the
    /// entry is a privilege attribute rather than part of the address.
    fn descriptorAt(self: *const Dtc, core: anytype, slot: usize) ?u32 {
        if (self.dtcvbr == 0) return null;
        const entry = self.dtcvbr +% entry_bytes * @as(u32, @intCast(slot));
        const pointer = core.readWord(entry) catch return null;
        const at = pointer & field.ti_address;
        return if (at == 0) null else at;
    }

    /// Move one activation's worth: a single unit in normal mode, one block in
    /// block mode. Answers what actually moved, which in block mode is not
    /// always the whole block.
    fn copy(self: *Dtc, core: anytype, info: xfer.Info) Moved {
        const unit = info.unit();
        const units = info.burst();
        var source = info.sar;
        var dest = info.dar;
        var done: u32 = 0;
        if (info.source == .increment and info.destination == .increment and units > 1) {
            done = dma_copy.copyIncrementing(core, &source, &dest, unit, units);
        } else {
            const source_step = info.step(info.source);
            const dest_step = info.step(info.destination);
            var cell: [4]u8 = undefined;
            while (done < units) : (done += 1) {
                const slice = cell[0..unit];
                core.read(source, slice) catch break;
                core.write(dest, slice) catch break;
                source = xfer.walk(source, source_step);
                dest = xfer.walk(dest, dest_step);
            }
        }
        self.units += done;
        self.bytes += done * unit;
        return .{ .units = done, .short = done < units };
    }

    /// A block that stopped partway. The units that landed are already in the
    /// destination and already booked, so the descriptor is written back with
    /// its addresses over them: leaving it where it started would hand the
    /// next activation the same bytes again and deny in the counters that
    /// these ever moved. The count is NOT spent, because the block did not
    /// complete, and the activation is still a refusal, so DTCE stays up and
    /// the CPU gets the interrupt the controller could not absorb.
    fn stopShort(self: *Dtc, core: anytype, at: u32, info: *xfer.Info, vector: u8, units: u32) ?Outcome {
        info.walkBy(units);
        _ = writeInfo(core, at, info.*);
        self.cache.keep(vector, info.*);
        return self.refuse(.unreadable);
    }

    fn refuse(self: *Dtc, reason: Refusal) ?Outcome {
        self.last_refusal = reason;
        self.refused +%= 1;
        return null;
    }

    /// An access is the bytes it names, low lane first. DTCST and DTCSTS share
    /// the word at +0x0C, so a word read there answers both: the start bit in
    /// the low lane and the status word two lanes up, which is what a driver
    /// that reads the pair in one go is asking for.
    pub fn read(self: *Dtc, address: u32, width: u3) u32 {
        const start = address -% win_base;
        var answer: u32 = 0;
        var index: u32 = 0;
        while (index < bytelanes.span(width)) : (index += 1) {
            answer = bytelanes.place(answer, self.readByte(start +% index), index);
        }
        return answer;
    }

    /// The same rule for a store, in ascending lane order. A byte no register
    /// owns holds nothing, and DTCSTS is written by the controller rather than
    /// the firmware, so a store there is dropped rather than shadowed.
    pub fn write(self: *Dtc, address: u32, width: u3, value: u32) void {
        const start = address -% win_base;
        var index: u32 = 0;
        while (index < bytelanes.span(width)) : (index += 1) {
            self.writeByte(start +% index, bytelanes.byteAt(value, index));
        }
    }

    fn readByte(self: *const Dtc, offset: u32) u8 {
        const place = regs.owner(offset) orelse return 0;
        const shift = bytelanes.shift(place.index);
        return switch (place.reg) {
            .dtccr => self.dtccr,
            .dtcvbr => @truncate(self.dtcvbr >> shift),
            .dtcst => self.dtcst,
            .dtcsts => @truncate(@as(u32, self.dtcsts) >> shift),
        };
    }

    /// One byte into the register that owns it, leaving the rest of that
    /// register where it was: a driver is free to program the vector base in
    /// two halfword stores, and both of them have to land.
    fn writeByte(self: *Dtc, offset: u32, byte: u8) void {
        const place = regs.owner(offset) orelse return;
        if (!regs.writable(place.reg)) return;
        switch (place.reg) {
            .dtccr => {
                self.cache.latch(self.dtccr, byte);
                self.dtccr = byte;
            },
            .dtcvbr => self.dtcvbr = fold(self.dtcvbr, place.index, byte),
            .dtcst => self.dtcst = byte,
            .dtcsts => {},
        }
    }

    pub fn block(self: *Dtc) periph.Block {
        return .{
            .name = "DTC transfers",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

/// The descriptor as it stands in memory. CRB and CRA share the last word,
/// CRB in the low half.
fn readInfo(core: anytype, at: u32) ?xfer.Info {
    const mr = core.readWord(at +% xfer.off.mr) catch return null;
    const sar = core.readWord(at +% xfer.off.sar) catch return null;
    const dar = core.readWord(at +% xfer.off.dar) catch return null;
    const counts = core.readWord(at +% xfer.off.counts) catch return null;
    return xfer.Info.decode(mr, sar, dar, @truncate(counts), @truncate(counts >> 16));
}

/// Put the walked addresses and the spent counts back where the controller
/// found them. dev never does this, so a second activation there re-reads the
/// original descriptor and copies the same bytes to the same place forever.
fn writeInfo(core: anytype, at: u32, info: xfer.Info) bool {
    core.writeWord(at +% xfer.off.sar, info.sar) catch return false;
    core.writeWord(at +% xfer.off.dar, info.dar) catch return false;
    core.writeWord(at +% xfer.off.counts, info.packedCounts()) catch return false;
    return true;
}

/// Put one byte back into a wider register at its own lane.
fn fold(current: u32, index: u32, byte: u8) u32 {
    const shift = bytelanes.shift(index);
    const window = @as(u32, 0xFF) << shift;
    return (current & ~window) | (@as(u32, byte) << shift);
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    return serving(context).read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    serving(context).write(address, width, value);
}

/// The controller the core in front of the bus reaches: DTC1 for CPU1 when
/// a twin is set, DTC0 otherwise.
fn serving(context: *anyopaque) *Dtc {
    const self: *Dtc = @ptrCast(@alignCast(context));
    const twin = self.twin orelse return self;
    const issuer = self.issuer orelse return self;
    return if (issuer.* == .cpu1) twin else self;
}

/// The vector number behind an ICU slot, which is what DTCSTS reports and
/// what the read skip compares one activation against the next.
fn vectorOf(slot: usize) u8 {
    return @truncate(@as(u16, @intCast(icu.exceptionFor(slot))) & field.vector);
}

/// The address of one vector-table entry, so a test or a later slice does not
/// redo the arithmetic.
pub fn entryAddress(vector_base: u32, slot: usize) u32 {
    return vector_base +% entry_bytes * @as(u32, @intCast(slot));
}

test "the control registers read back what the driver wrote" {
    var unit = dtc.Dtc.init();
    unit.write(dtc.win_base + dtc.off.dtccr, 1, 0x08);
    unit.write(dtc.win_base + dtc.off.dtcvbr, 4, 0x2000_4000);
    unit.write(dtc.win_base + dtc.off.dtcst, 1, 0x01);
    try std.testing.expectEqual(@as(u32, 0x08), unit.read(dtc.win_base + dtc.off.dtccr, 1));
    try std.testing.expectEqual(@as(u32, 0x2000_4000), unit.read(dtc.win_base + dtc.off.dtcvbr, 4));
    try std.testing.expectEqual(@as(u32, 0x01), unit.read(dtc.win_base + dtc.off.dtcst, 1));
    try std.testing.expect(unit.started());
}

test "DTCSTS is the controller's to write, not the firmware's" {
    var unit = dtc.Dtc.init();
    unit.write(dtc.win_base + dtc.off.dtcsts, 2, 0xFFFF);
    try std.testing.expectEqual(@as(u32, 0), unit.read(dtc.win_base + dtc.off.dtcsts, 2));
}

test "an event no slot links with DTCE is not the controller's" {
    var cells = Cells{};
    const memory = Memory{ .cells = &cells };
    var links = test_icu.Icu.init();
    var unit = scene(memory, &links, byte_copy, 0, 4);
    links.links[test_slot] = test_event; // linked, but DTCE clear: an ordinary interrupt
    try std.testing.expectEqual(@as(?dtc.Outcome, null), unit.activate(memory, &links, test_event));
    try std.testing.expectEqual(@as(u32, 0), unit.refused);
}

test "one activation moves one unit and writes the descriptor back" {
    var cells = Cells{};
    const memory = Memory{ .cells = &cells };
    var links = test_icu.Icu.init();
    var unit = scene(memory, &links, byte_copy, 0, 4);
    memory.poke(source_at, 0xA5);
    const moved = unit.activate(memory, &links, test_event).?;
    try std.testing.expectEqual(@as(u32, 1), moved.units);
    try std.testing.expectEqual(@as(u32, 1), moved.bytes);
    try std.testing.expectEqual(@as(u8, 0xA5), memory.byteAt(dest_at));
    try std.testing.expectEqual(@as(u32, source_at + 1), try memory.readWord(ti_at + xfer.off.sar));
    try std.testing.expectEqual(@as(u32, dest_at + 1), try memory.readWord(ti_at + xfer.off.dar));
    try std.testing.expectEqual(@as(u32, 3 << 16), try memory.readWord(ti_at + xfer.off.counts));
}

test "the core hears nothing while the descriptor still has units left" {
    var cells = Cells{};
    const memory = Memory{ .cells = &cells };
    var links = test_icu.Icu.init();
    var unit = scene(memory, &links, byte_copy, 0, 4);
    const moved = unit.activate(memory, &links, test_event).?;
    try std.testing.expect(!moved.interrupt);
    try std.testing.expect(!moved.complete);
    try std.testing.expectEqual(@as(u32, 1), unit.suppressed);
}

test "MRB.DISEL gives the core every transfer" {
    var cells = Cells{};
    const memory = Memory{ .cells = &cells };
    var links = test_icu.Icu.init();
    var unit = scene(memory, &links, mode(0b0000_1000, 0b0010_1000), 0, 4);
    const moved = unit.activate(memory, &links, test_event).?;
    try std.testing.expect(moved.interrupt);
    try std.testing.expectEqual(@as(u32, 0), unit.suppressed);
}

test "the last unit finishes the descriptor and takes DTCE down" {
    var cells = Cells{};
    const memory = Memory{ .cells = &cells };
    var links = test_icu.Icu.init();
    var unit = scene(memory, &links, byte_copy, 0, 1);
    const moved = unit.activate(memory, &links, test_event).?;
    try std.testing.expect(moved.complete);
    try std.testing.expect(moved.interrupt);
    try std.testing.expectEqual(@as(u32, 1), unit.completions);
    try std.testing.expectEqual(@as(?usize, null), links.dtcSlotFor(test_event));
    try std.testing.expectEqual(test_event, links.links[test_slot] & test_icu.field.iels);
}

test "a spent descriptor is refused rather than run again" {
    var cells = Cells{};
    const memory = Memory{ .cells = &cells };
    var links = test_icu.Icu.init();
    var unit = scene(memory, &links, byte_copy, 0, 0);
    try std.testing.expectEqual(@as(?dtc.Outcome, null), unit.activate(memory, &links, test_event));
    try std.testing.expectEqual(dtc.Refusal.exhausted, unit.last_refusal.?);
}

test "a controller that was never started moves nothing" {
    var cells = Cells{};
    const memory = Memory{ .cells = &cells };
    var links = test_icu.Icu.init();
    var unit = scene(memory, &links, byte_copy, 0, 4);
    unit.write(dtc.win_base + dtc.off.dtcst, 1, 0);
    memory.poke(source_at, 0x5A);
    try std.testing.expectEqual(@as(?dtc.Outcome, null), unit.activate(memory, &links, test_event));
    try std.testing.expectEqual(dtc.Refusal.stopped, unit.last_refusal.?);
    try std.testing.expectEqual(@as(u8, 0), memory.byteAt(dest_at));
}

test "no vector base and no table entry are both refused as unprogrammed" {
    var cells = Cells{};
    const memory = Memory{ .cells = &cells };
    var links = test_icu.Icu.init();
    var unit = scene(memory, &links, byte_copy, 0, 4);
    unit.write(dtc.win_base + dtc.off.dtcvbr, 4, 0);
    try std.testing.expectEqual(@as(?dtc.Outcome, null), unit.activate(memory, &links, test_event));
    try std.testing.expectEqual(dtc.Refusal.unprogrammed, unit.last_refusal.?);

    unit.write(dtc.win_base + dtc.off.dtcvbr, 4, test_vector_base);
    try memory.writeWord(dtc.entryAddress(test_vector_base, test_slot), 0);
    try std.testing.expectEqual(@as(?dtc.Outcome, null), unit.activate(memory, &links, test_event));
    try std.testing.expectEqual(dtc.Refusal.unprogrammed, unit.last_refusal.?);
}

test "the privilege bit of a table entry is not part of the address" {
    var cells = Cells{};
    const memory = Memory{ .cells = &cells };
    var links = test_icu.Icu.init();
    var unit = scene(memory, &links, byte_copy, 0, 2);
    try memory.writeWord(dtc.entryAddress(test_vector_base, test_slot), ti_at | 1);
    memory.poke(source_at, 0x3C);
    const moved = unit.activate(memory, &links, test_event).?;
    try std.testing.expectEqual(@as(u32, 1), moved.bytes);
    try std.testing.expectEqual(@as(u8, 0x3C), memory.byteAt(dest_at));
}

test "a descriptor this model will not invent a transfer for is named" {
    var cells = Cells{};
    const memory = Memory{ .cells = &cells };
    var links = test_icu.Icu.init();
    var unit = scene(memory, &links, mode(0b0100_1000, 0b0000_1000), 0, 4);
    try std.testing.expectEqual(@as(?dtc.Outcome, null), unit.activate(memory, &links, test_event));
    try std.testing.expectEqual(xfer.Unsupported.repeat_mode, unit.last_refusal.?.unsupported);
    try std.testing.expectEqualStrings("repeat_mode", dtc.refusalName(unit.last_refusal.?));
}

test "one block activation moves a whole block and spends a block count" {
    var cells = Cells{};
    const memory = Memory{ .cells = &cells };
    var links = test_icu.Icu.init();
    var unit = scene(memory, &links, mode(0b1000_1000, 0b0000_1000), 2, 0x0404);
    for (0..4) |index| {
        memory.poke(source_at + @as(u32, @intCast(index)), @intCast(index + 1));
    }
    const moved = unit.activate(memory, &links, test_event).?;
    try std.testing.expectEqual(@as(u32, 4), moved.units);
    try std.testing.expectEqual(@as(u32, 4), moved.bytes);
    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{ 1, 2, 3, 4 },
        cells.bytes[dest_at - cells.base ..][0..4],
    );
    try std.testing.expectEqual(@as(u32, 0x0404_0001), try memory.readWord(ti_at + xfer.off.counts));
}

test "a fixed destination takes the whole run, the way a data register does" {
    var cells = Cells{};
    const memory = Memory{ .cells = &cells };
    var links = test_icu.Icu.init();
    var unit = scene(memory, &links, mode(0b1000_1000, 0), 1, 0x0303);
    for (0..3) |index| {
        memory.poke(source_at + @as(u32, @intCast(index)), @intCast(0x10 + index));
    }
    _ = unit.activate(memory, &links, test_event).?;
    try std.testing.expectEqual(@as(u8, 0x12), memory.byteAt(dest_at));
    try std.testing.expectEqual(@as(u8, 0), memory.byteAt(dest_at + 1));
}

test "a word copy moves four bytes a unit" {
    var cells = Cells{};
    const memory = Memory{ .cells = &cells };
    var links = test_icu.Icu.init();
    var unit = scene(memory, &links, mode(0b0010_1000, 0b0000_1000), 0, 2);
    try memory.writeWord(source_at, 0xDEAD_BEEF);
    const moved = unit.activate(memory, &links, test_event).?;
    try std.testing.expectEqual(@as(u32, 1), moved.units);
    try std.testing.expectEqual(@as(u32, 4), moved.bytes);
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), try memory.readWord(dest_at));
}

test "a descriptor pointing outside memory is refused, not half copied" {
    var cells = Cells{};
    const memory = Memory{ .cells = &cells };
    var links = test_icu.Icu.init();
    var unit = scene(memory, &links, byte_copy, 0, 4);
    try memory.writeWord(ti_at + xfer.off.sar, 0x9000_0000);
    try std.testing.expectEqual(@as(?dtc.Outcome, null), unit.activate(memory, &links, test_event));
    try std.testing.expectEqual(dtc.Refusal.unreadable, unit.last_refusal.?);
}

test "an untouched controller stays out of the report" {
    var unit = dtc.Dtc.init();
    try std.testing.expect(unit.quiet());
    unit.write(dtc.win_base + dtc.off.dtcvbr, 4, test_vector_base);
    try std.testing.expect(!unit.quiet());
}

test "the last transfer's vector number lands in DTCSTS" {
    var cells = Cells{};
    const memory = Memory{ .cells = &cells };
    var links = test_icu.Icu.init();
    var unit = scene(memory, &links, byte_copy, 0, 4);
    _ = unit.activate(memory, &links, test_event).?;
    try std.testing.expectEqual(
        @as(u32, test_icu.exceptionFor(test_slot)),
        unit.read(dtc.win_base + dtc.off.dtcsts, 2),
    );
}

/// Block mode, byte units, both addresses incrementing, interrupt on the last
/// block. CRAH is the block size, so it is set per test.
const block_copy = mode(0b1000_1000, 0b0000_1000);

/// The window the Memory above serves ends here, so a block aimed at the last
/// bytes of it is refused partway through.
const past_window: u32 = 0x2000_0200;

/// A short-block scene laid out clear of the descriptor, the vector table and
/// each other: 0x30 bytes a block, of which only the first 0x20 have anywhere
/// to go. Overlapping the two would have the copy read what it just wrote.
const short_source: u32 = 0x2000_0040;

const short_dest: u32 = 0x2000_01E0;

const short_block: u32 = 0x30;

const short_fits: u32 = 0x20;

/// scene() with the two addresses moved and a block size that runs off the
/// end of the window.
fn shortScene(memory: Memory, links: *test_icu.Icu) dtc.Dtc {
    const unit = scene(memory, links, block_copy, 2, @intCast(short_block << 8));
    memory.writeWord(ti_at + xfer.off.sar, short_source) catch |err| @panic(@errorName(err));
    memory.writeWord(ti_at + xfer.off.dar, short_dest) catch |err| @panic(@errorName(err));
    return unit;
}

test "a block that walks off the end keeps the bytes that landed" {
    var cells = Cells{};
    const memory = Memory{ .cells = &cells };
    var links = test_icu.Icu.init();
    var unit = shortScene(memory, &links);
    memory.poke(short_source, 0x11);
    memory.poke(short_source + short_fits - 1, 0x22);

    try std.testing.expectEqual(@as(?dtc.Outcome, null), unit.activate(memory, &links, test_event));
    try std.testing.expectEqual(dtc.Refusal.unreadable, unit.last_refusal.?);
    try std.testing.expectEqual(@as(u8, 0x11), memory.byteAt(short_dest));
    try std.testing.expectEqual(@as(u8, 0x22), memory.byteAt(short_dest + short_fits - 1));
}

test "a short block books the bytes it moved and still leaves DTCE up" {
    var cells = Cells{};
    const memory = Memory{ .cells = &cells };
    var links = test_icu.Icu.init();
    var unit = shortScene(memory, &links);
    _ = unit.activate(memory, &links, test_event);
    try std.testing.expectEqual(@as(u64, short_fits), unit.units);
    try std.testing.expectEqual(@as(u64, short_fits), unit.bytes);
    try std.testing.expectEqual(@as(u32, 0), unit.activations);
    try std.testing.expectEqual(@as(u32, 0), unit.completions);
    try std.testing.expect(links.dtcSlotFor(test_event) != null);
}

test "a short block leaves the descriptor where the copy stopped" {
    var cells = Cells{};
    const memory = Memory{ .cells = &cells };
    var links = test_icu.Icu.init();
    var unit = shortScene(memory, &links);
    _ = unit.activate(memory, &links, test_event);
    try std.testing.expectEqual(short_source + short_fits, try memory.readWord(ti_at + xfer.off.sar));
    try std.testing.expectEqual(past_window, try memory.readWord(ti_at + xfer.off.dar));
    // The block never completed, so neither count has been paid.
    try std.testing.expectEqual(@as(u32, 2 | (short_block << 24)), try memory.readWord(ti_at + xfer.off.counts));
}

test "the next activation carries on rather than copying the same bytes again" {
    var cells = Cells{};
    const memory = Memory{ .cells = &cells };
    var links = test_icu.Icu.init();
    var unit = shortScene(memory, &links);
    _ = unit.activate(memory, &links, test_event);
    // Still nowhere to put them, so the second activation moves nothing at
    // all: the destination is already past the end, not back at the start.
    _ = unit.activate(memory, &links, test_event);
    try std.testing.expectEqual(@as(u64, short_fits), unit.units);
    try std.testing.expectEqual(@as(u32, 2), unit.refused);
    try std.testing.expectEqual(past_window, try memory.readWord(ti_at + xfer.off.dar));
}

test "a normal-mode unit memory refuses moves nothing and spends nothing" {
    var cells = Cells{};
    const memory = Memory{ .cells = &cells };
    var links = test_icu.Icu.init();
    var unit = scene(memory, &links, byte_copy, 0, 4);
    memory.writeWord(ti_at + xfer.off.dar, 0x3000_0000) catch unreachable;

    try std.testing.expectEqual(@as(?dtc.Outcome, null), unit.activate(memory, &links, test_event));
    try std.testing.expectEqual(dtc.Refusal.unreadable, unit.last_refusal.?);
    try std.testing.expectEqual(@as(u64, 0), unit.bytes);
    try std.testing.expectEqual(@as(u32, source_at), try memory.readWord(ti_at + xfer.off.sar));
    try std.testing.expectEqual(@as(u32, 4 << 16), try memory.readWord(ti_at + xfer.off.counts));
}

test "a whole block still spends its count and moves every unit" {
    var cells = Cells{};
    const memory = Memory{ .cells = &cells };
    var links = test_icu.Icu.init();
    var unit = scene(memory, &links, block_copy, 2, 0x10 << 8);
    memory.poke(source_at + 0x0F, 0x33);
    const moved = unit.activate(memory, &links, test_event).?;
    try std.testing.expectEqual(@as(u32, 0x10), moved.units);
    try std.testing.expectEqual(@as(u32, 0x10), moved.bytes);
    try std.testing.expectEqual(@as(u8, 0x33), memory.byteAt(dest_at + 0x0F));
    try std.testing.expectEqual(@as(u32, 1 | (0x10 << 24)), try memory.readWord(ti_at + xfer.off.counts));
}

test {
    _ = attribution;
    _ = regs;
    _ = skip;
    _ = xfer;
}

const dtc = @This();

const test_icu = chip_root.periph.icu;

/// The bytes of a run, and a handle onto them. The controller takes its
/// memory by value the way it takes a real engine, so the handle holds a
/// pointer: a copy of it still reaches the same storage.
const Cells = struct {
    base: u32 = 0x2000_0000,
    bytes: [512]u8 = @splat(0),
};

/// A stand-in for the machine's memory: one flat window, with the four calls
/// the controller makes of a core. A real engine is the other implementation;
/// this one keeps a descriptor test off the core.
const Memory = struct {
    cells: *Cells,

    fn window(self: Memory, address: u32, span: u32) ?[]u8 {
        if (address < self.cells.base) return null;
        const start = address - self.cells.base;
        if (start + span > self.cells.bytes.len) return null;
        return self.cells.bytes[start .. start + span];
    }

    pub fn read(self: Memory, address: u32, into: []u8) !void {
        const from = self.window(address, @intCast(into.len)) orelse return error.Unmapped;
        @memcpy(into, from);
    }

    pub fn write(self: Memory, address: u32, bytes: []const u8) !void {
        const into = self.window(address, @intCast(bytes.len)) orelse return error.Unmapped;
        @memcpy(into, bytes);
    }

    pub fn readWord(self: Memory, address: u32) !u32 {
        var word: [4]u8 = undefined;
        try self.read(address, &word);
        return std.mem.readInt(u32, &word, .little);
    }

    pub fn writeWord(self: Memory, address: u32, value: u32) !void {
        var word: [4]u8 = undefined;
        std.mem.writeInt(u32, &word, value, .little);
        try self.write(address, &word);
    }

    pub fn byteAt(self: Memory, address: u32) u8 {
        return self.cells.bytes[address - self.cells.base];
    }

    pub fn poke(self: Memory, address: u32, value: u8) void {
        self.cells.bytes[address - self.cells.base] = value;
    }
};

const test_vector_base: u32 = 0x2000_0000;

const ti_at: u32 = 0x2000_0100;

const source_at: u32 = 0x2000_0140;

const dest_at: u32 = 0x2000_0180;

const test_event: u16 = 0x0CC;

const test_slot: usize = 7;

fn mode(mra: u8, mrb: u8) u32 {
    return (@as(u32, mra) << 24) | (@as(u32, mrb) << 16);
}

/// A byte copy, both addresses incrementing, interrupt on the last transfer.
const byte_copy = mode(0b0000_1000, 0b0000_1000);

/// Put a vector-table entry and a descriptor in memory and hand back a
/// controller pointed at them, with the ICU slot linked and DTCE set.
fn scene(memory: Memory, links: *test_icu.Icu, mr: u32, crb: u16, cra: u16) dtc.Dtc {
    memory.writeWord(dtc.entryAddress(test_vector_base, test_slot), ti_at) catch |err| @panic(@errorName(err));
    memory.writeWord(ti_at + xfer.off.mr, mr) catch |err| @panic(@errorName(err));
    memory.writeWord(ti_at + xfer.off.sar, source_at) catch |err| @panic(@errorName(err));
    memory.writeWord(ti_at + xfer.off.dar, dest_at) catch |err| @panic(@errorName(err));
    memory.writeWord(ti_at + xfer.off.counts, @as(u32, crb) | (@as(u32, cra) << 16)) catch |err| @panic(@errorName(err));
    links.* = test_icu.Icu.init();
    links.links[test_slot] = test_event | test_icu.field.dtce;
    var unit = dtc.Dtc.init();
    unit.write(dtc.win_base + dtc.off.dtcvbr, 4, test_vector_base);
    unit.write(dtc.win_base + dtc.off.dtcst, 1, dtc.field.start);
    return unit;
}

test "chunked block copy preserves forward-overlap unit-by-unit semantics" {
    var cells = Cells{};
    const memory = Memory{ .cells = &cells };
    var links = test_icu.Icu.init();
    var unit = scene(memory, &links, mode(0x88, 0x08), 1, 0x0606);
    memory.poke(source_at, 0x5A);
    try memory.writeWord(ti_at + xfer.off.dar, source_at + 1);
    const moved = unit.activate(memory, &links, test_event).?;
    try std.testing.expectEqual(@as(u32, 6), moved.bytes);
    try std.testing.expectEqualSlices(
        u8,
        &[_]u8{ 0x5A, 0x5A, 0x5A, 0x5A, 0x5A, 0x5A, 0x5A },
        cells.bytes[source_at - cells.base ..][0..7],
    );
}
