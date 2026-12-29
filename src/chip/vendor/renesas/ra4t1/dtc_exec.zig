//! RA4T1 DTC activation bridge: executes `chip.periph.dtc.Dtc` descriptors
//! against `ra4t1.icu.Icu` `IELSR.DTCE` slots using `periph.dtc.xfer` and
//! `periph.dma_copy`.
const std = @import("std");

const chip = @import("../../../root.zig");
const icu = @import("icu.zig");

const dtc = chip.periph.dtc;
const xfer = dtc.xfer;

pub const Outcome = struct {
    slot: usize,
    bytes: u32,
    interrupt: bool,
};

/// Activate `unit` if `events` has an `IELSR` slot with `DTCE == 1` matching `event_no`.
/// Returns `null` when no slot has `DTCE` armed for `event_no` or DTC is stopped.
pub fn activate(unit: *dtc.Dtc, core: anytype, events: *icu.Icu, event_no: u16) ?Outcome {
    const slot = events.dtcSlotFor(event_no) orelse return null;
    if (!unit.started()) return null;
    const desc_addr = core.readWord(unit.dtcvbr +% @as(u32, @intCast(slot)) * 4) catch return null;
    if (desc_addr == 0) return null;
    var info = readInfo(core, desc_addr) orelse return null;
    if (info.unsupported() != null or info.exhausted()) return null;
    const moved = copyOnce(core, &info);
    if (moved < info.burst()) return null;
    info.advance();
    if (!writeInfo(core, desc_addr, info)) return null;
    const done = info.exhausted();
    if (done) events.clearDtce(slot);
    unit.activations +|= 1;
    unit.bytes +|= moved * info.unit();
    return .{
        .slot = slot,
        .bytes = moved * info.unit(),
        .interrupt = done or info.interrupt_each,
    };
}

fn readInfo(core: anytype, at: u32) ?xfer.Info {
    const mr = core.readWord(at + xfer.off.mr) catch return null;
    const sar = core.readWord(at + xfer.off.sar) catch return null;
    const dar = core.readWord(at + xfer.off.dar) catch return null;
    const counts = core.readWord(at + xfer.off.counts) catch return null;
    return xfer.Info.decode(mr, sar, dar, @truncate(counts), @truncate(counts >> 16));
}

fn writeInfo(core: anytype, at: u32, info: xfer.Info) bool {
    core.writeWord(at + xfer.off.sar, info.sar) catch return false;
    core.writeWord(at + xfer.off.dar, info.dar) catch return false;
    core.writeWord(at + xfer.off.counts, info.packedCounts()) catch return false;
    return true;
}

fn copyOnce(core: anytype, info: *const xfer.Info) u32 {
    const width = info.unit();
    const units = info.burst();
    var src = info.sar;
    var dst = info.dar;
    var cell: [4]u8 = undefined;
    var done: u32 = 0;
    while (done < units) : (done += 1) {
        const slice = cell[0..width];
        core.read(src, slice) catch break;
        core.write(dst, slice) catch break;
        src = stepAddr(src, width, info.source);
        dst = stepAddr(dst, width, info.destination);
    }
    return done;
}

fn stepAddr(addr: u32, width: u32, mode: xfer.Addressing) u32 {
    return switch (mode) {
        .increment => addr +% width,
        .decrement => addr -% width,
        .fixed, .offset => addr,
    };
}

test "RA4T1 DTC bridge activates on IELSR.DTCE, copies memory, and clears DTCE on completion" {
    var store = try chip.core.cpu.memory.store.Store.initFor(null, chip.core.machine.catalog.ra4t1.memory);
    defer store.deinit();
    const guest = chip.core.cpu.memory.guest.Guest{ .store = &store };

    var unit = dtc.Dtc.init();
    var events = icu.Icu.init();

    const vbr: u32 = 0x2000_0400;
    const ti: u32 = 0x2000_0500;
    const src: u32 = 0x2000_0600;
    const dst: u32 = 0x2000_0700;
    try guest.writeWord(src, 0xCAFE_BABE);
    try guest.writeWord(vbr + 2 * 4, ti);
    const mr: u32 = (@as(u32, 0x28) << 24) | (@as(u32, 0x08) << 16);
    try guest.writeWord(ti + 0, mr);
    try guest.writeWord(ti + 4, src);
    try guest.writeWord(ti + 8, dst);
    try guest.writeWord(ti + 12, @as(u32, 1) << 16);

    unit.write(dtc.win_base + 0x04, 4, vbr);
    unit.write(dtc.win_base + 0x0C, 1, 1);
    events.write(icu.win_base + icu.ofs.ielsr + 2 * 4, 4, (1 << 24) | 0x0C6);

    const out = activate(&unit, guest.asInitiator(.dtc0), &events, 0x0C6) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), out.slot);
    try std.testing.expectEqual(@as(u32, 4), out.bytes);
    try std.testing.expect(out.interrupt);
    try std.testing.expectEqual(@as(u32, 0xCAFE_BABE), try guest.readWord(dst));
    try std.testing.expectEqual(@as(?usize, null), events.dtcSlotFor(0x0C6));
}
