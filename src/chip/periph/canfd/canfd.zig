//! CAN-FD controllers (0x4038_0000 / 0x4038_2000): MB0..3, RX FIFO0..7, bus hook, TEC/REC.
const std = @import("std");

pub const bus_ext = @import("bus_ext.zig");
pub const counters = @import("counters.zig");
pub const error_flags = @import("error_flags.zig");
pub const fifo = @import("fifo.zig");
const lanes = @import("../lanes.zig");
const periph = @import("../registry.zig");
pub const regs = @import("regs.zig");
pub const rx = @import("rx/rx.zig");
pub const sleep = @import("sleep.zig");
pub const tx_status = @import("tx_status.zig");

pub const win_span = regs.win_span;
pub const off_cnctr = regs.off_cnctr;
pub const off_cnsts = regs.off_cnsts;
pub const off_gctr = regs.off_gctr;
pub const off_gsts = regs.off_gsts;
pub const off_tmsts0 = regs.off_tmsts0;
pub const off_rfsts0 = regs.off_rfsts0;
pub const off_rfpctr0 = regs.off_rfpctr0;
pub const off_tmc0 = regs.off_tmc0;
pub const off_afl = regs.off_afl;
pub const off_rf0 = regs.off_rf0;
pub const off_tm0 = regs.off_tm0;
pub const field = regs.field;
pub const event = regs.event;
pub const Due = regs.Due;
pub const Mode = regs.Mode;
pub const BusHook = bus_ext.BusHook;

const WriteOutcome = struct {
    rx_delivered: bool = false,
    tx_completed: bool = false,
    err_raised: bool = false,
    tx_frame: ?fifo.Frame = null,
};

pub const Unit = struct {
    global: Mode = .reset,
    channel: Mode = .reset,
    dozing: sleep.Pair = .{},
    tmc: u32 = 0,
    tx: tx_status.Status = .{},
    extra_tx: bus_ext.ExtraTx = .{},
    faults: error_flags.Errors = .{},
    err_counters: counters.Counters = .{},
    queue: fifo.Fifo = .{},
    extra_rx: [7]bus_ext.RxSlot = @splat(.{}),
    shadow: [win_span / 4]u32 = @splat(0),
    sent: u32 = 0,
    received: u32 = 0,
    filtered: u32 = 0,
    refused: u32 = 0,
    lost: u32 = 0,
    rx_sts: rx.status.Status = .{},
    unarmed: u32 = 0,
    rx: rx.config.Config = .{},
    starved: u32 = 0,
    faked: u32 = 0,

    pub fn quiet(self: *const Unit) bool {
        if (self.sent != 0 or self.refused != 0 or self.starved != 0 or self.faked != 0) return false;
        if (self.unarmed != 0 or !self.faults.quiet() or !self.err_counters.quiet()) return false;
        if (!self.rx.quiet() or !self.tx.quiet() or !self.extra_tx.quiet()) return false;
        if (!self.dozing.quiet() or !self.rx_sts.quiet()) return false;
        for (&self.extra_rx) |*slot| {
            if (!slot.quiet()) return false;
        }
        return self.global == .reset and self.channel == .reset;
    }

    pub fn running(self: *const Unit) bool {
        return self.global == .operation and self.channel == .operation;
    }

    fn globalStatus(self: *const Unit) u32 {
        return switch (self.global) {
            .reset => field.grststs,
            .halt => field.ghltsts,
            .operation => 0,
        };
    }

    fn channelStatus(self: *const Unit) u32 {
        const mode_bits: u32 = switch (self.channel) {
            .reset => field.crststs,
            .halt => field.chltsts,
            .operation => 0,
        };
        return mode_bits | self.err_counters.cnstsBits();
    }

    fn fifoStatus(self: *const Unit, idx: usize) u32 {
        if (idx == 0) return self.rx_sts.read(self.queue.empty(), self.queue.full());
        return if (idx < regs.rx_fifo_count) self.extra_rx[idx - 1].statusWord() else field.rfemp;
    }

    pub fn accepts(self: *const Unit, id: u32) bool {
        return self.matchFifoMask(id) != 0;
    }

    pub fn matchFifoMask(self: *const Unit, id: u32) u8 {
        var active = false;
        var mask_out: u8 = 0;
        for (0..regs.afl.count) |slot| {
            const entry = off_afl + @as(u32, @intCast(slot)) * regs.afl.stride;
            const m = self.shadow[entry / 4 + 1] & fifo.id_mask.extended;
            if (m == 0) continue;
            active = true;
            const wanted = self.shadow[entry / 4] & fifo.id_mask.extended;
            if (id & m == wanted & m) mask_out |= bus_ext.fifoMaskFromP1(self.shadow[entry / 4 + 3]);
        }
        return if (active) mask_out else 0x01;
    }

    pub fn configureRxFifo(self: *Unit, idx: usize, word: u32) void {
        if (idx == 0) {
            self.rx.store(word, self.global == .reset);
        } else if (idx < regs.rx_fifo_count) {
            self.extra_rx[idx - 1].cfg.store(word, self.global == .reset);
        }
    }

    pub fn rxFifoWord(self: *const Unit, idx: usize, word_idx: u32) u32 {
        if (idx == 0) return self.queue.word(word_idx);
        return if (idx < regs.rx_fifo_count) self.extra_rx[idx - 1].queue.word(word_idx) else 0;
    }

    pub fn popFifo(self: *Unit, idx: usize) void {
        const ok = if (idx == 0) self.queue.pop() else if (idx < regs.rx_fifo_count)
            self.extra_rx[idx - 1].queue.pop()
        else
            true;
        if (!ok) self.starved +%= 1;
    }

    pub fn deliverRx(self: *Unit, frame: fifo.Frame) bool {
        const dest_mask = self.matchFifoMask(frame.id());
        if (dest_mask == 0) {
            self.filtered +%= 1;
            return false;
        }
        var delivered = false;
        for (0..regs.rx_fifo_count) |idx| {
            if (dest_mask & (@as(u8, 1) << @intCast(idx)) == 0) continue;
            if (self.pushToFifo(idx, frame)) delivered = true;
        }
        if (delivered) self.err_counters.recordRxSuccess();
        return delivered;
    }

    fn pushToFifo(self: *Unit, idx: usize, frame: fifo.Frame) bool {
        const cfg = if (idx == 0) &self.rx else &self.extra_rx[idx - 1].cfg;
        const queue = if (idx == 0) &self.queue else &self.extra_rx[idx - 1].queue;
        const sts = if (idx == 0) &self.rx_sts else &self.extra_rx[idx - 1].sts;
        if (!cfg.enabled()) {
            self.unarmed +%= 1;
            return false;
        }
        if (!queue.push(frame)) {
            self.lost +%= 1;
            sts.lose();
            return false;
        }
        self.received +%= 1;
        return true;
    }

    fn transmitMb(self: *Unit, mb: usize, loopback: bool) WriteOutcome {
        if (!self.running() or self.err_counters.bus_off) {
            self.refused +%= 1;
            return .{};
        }
        const tx_st = self.extra_tx.statusSlot(&self.tx, mb);
        if (!tx_st.accepts()) return .{};
        var frame = fifo.Frame{};
        const base_word = bus_ext.mbOffset(mb) / 4;
        for (&frame.words, 0..) |*word, index| {
            word.* = self.shadow[base_word + index];
        }
        self.sent +%= 1;
        self.extra_tx.clearTmtr(&self.tmc, mb);
        tx_st.complete();
        self.err_counters.recordTxSuccess();
        const tx_ie = (self.shadow[regs.off_tmiec / 4] & (@as(u32, 1) << @intCast(mb))) != 0;
        const rx_hit = if (loopback) self.deliverRx(frame) else false;
        return .{ .rx_delivered = rx_hit, .tx_completed = tx_ie, .tx_frame = frame };
    }

    fn readWord(self: *const Unit, offset: u32) u32 {
        if (offset >= off_rf0 and offset < off_rf0 + bus_ext.frame_span) return self.queue.word((offset - off_rf0) / 4);
        if (offset >= regs.off_rf1 and offset < regs.off_rf1 + bus_ext.frame_span) {
            return self.extra_rx[0].queue.word((offset - regs.off_rf1) / 4);
        }
        return switch (offset) {
            off_gsts => self.globalStatus() | self.dozing.global.statusBit(),
            off_cnsts => self.channelStatus() | self.dozing.channel.statusBit(),
            off_rfsts0 => self.fifoStatus(0),
            regs.off_rfsts1 => self.fifoStatus(1),
            rx.config.off_rfcc0 => self.rx.word,
            regs.off_rfcc1 => self.extra_rx[0].cfg.word,
            off_tmc0 => self.extra_tx.packTmc(self.tmc),
            off_tmsts0 => self.extra_tx.packSts(self.tx.word),
            error_flags.off => self.faults.read(),
            off_rfpctr0, regs.off_rfpctr1 => 0,
            else => self.shadow[offset / 4],
        };
    }

    fn writeTmc(self: *Unit, byte: u32, width: u3, value: u32, loopback: bool) WriteOutcome {
        const req = self.extra_tx.storeTmc(&self.tmc, byte, width, value);
        var out: WriteOutcome = .{};
        for (0..regs.tx_mb_count) |mb| {
            if (req & (@as(u4, 1) << @intCast(mb)) == 0) continue;
            const res = self.transmitMb(mb, loopback);
            out.rx_delivered = out.rx_delivered or res.rx_delivered;
            out.tx_completed = out.tx_completed or res.tx_completed;
            if (res.tx_frame != null) out.tx_frame = res.tx_frame;
        }
        return out;
    }

    fn writeWord(self: *Unit, offset: u32, byte: u32, width: u3, value: u32, loopback: bool) WriteOutcome {
        switch (offset) {
            off_gctr => self.writeGlobalCtr(offset, byte, width, value),
            off_cnctr => return self.writeChannelCtr(offset, byte, width, value),
            off_gsts, off_cnsts => self.faked +%= 1,
            off_rfsts0 => self.rx_sts.store(byte, width, value),
            regs.off_rfsts1 => self.extra_rx[0].sts.store(byte, width, value),
            off_tmsts0 => self.extra_tx.storeSts(&self.tx, byte, width, value),
            off_tmc0 => return self.writeTmc(byte, width, value, loopback),
            error_flags.off => self.faults.store(byte, width, value),
            off_rfpctr0 => self.popFifo(0),
            regs.off_rfpctr1 => self.popFifo(1),
            rx.config.off_rfcc0 => self.rx.store(lanes.merge(self.rx.word, byte, width, value), self.global == .reset),
            regs.off_rfcc1 => self.extra_rx[0].cfg.store(
                lanes.merge(self.extra_rx[0].cfg.word, byte, width, value),
                self.global == .reset,
            ),
            else => self.shadow[offset / 4] = lanes.merge(self.shadow[offset / 4], byte, width, value),
        }
        return .{};
    }

    fn writeGlobalCtr(self: *Unit, offset: u32, byte: u32, width: u3, value: u32) void {
        const held = lanes.merge(self.shadow[offset / 4], byte, width, value);
        self.shadow[offset / 4] = held;
        if (self.dozing.global.store(held)) self.global = Mode.fromBits(held);
    }

    fn writeChannelCtr(self: *Unit, offset: u32, byte: u32, width: u3, value: u32) WriteOutcome {
        const held = lanes.merge(self.shadow[offset / 4], byte, width, value);
        self.shadow[offset / 4] = held;
        if (!self.dozing.channel.store(held)) return .{};
        self.channel = Mode.fromBits(held);
        if (self.channel != .reset) return .{};
        const rec = self.err_counters.recoverBusOff();
        if (rec == 0) return .{};
        self.faults.raise(rec);
        return .{ .err_raised = (held & field.err_ie_mask) != 0 };
    }

    fn errorInterruptEnabled(self: *const Unit) bool {
        return (self.shadow[off_cnctr / 4] & field.err_ie_mask) != 0;
    }
};

pub const Canfd = struct {
    units: [regs.unit_count]Unit = @splat(Unit{}),
    raised: bool = false,
    pending_events: Due = .{},
    wakes: u32 = 0,
    bus: ?BusHook = null,

    pub fn init() Canfd {
        return .{};
    }
    pub fn attachBus(self: *Canfd, hook: BusHook) void {
        self.bus = hook;
    }
    pub fn detachBus(self: *Canfd) void {
        self.bus = null;
    }

    pub fn quiet(self: *const Canfd) bool {
        if (self.wakes != 0 or self.pending_events.len != 0) return false;
        for (&self.units) |*unit| {
            if (!unit.quiet()) return false;
        }
        return true;
    }

    fn queueEvent(self: *Canfd, ev: u16) void {
        for (self.pending_events.constSlice()) |existing| {
            if (existing == ev) return;
        }
        if (self.pending_events.len < self.pending_events.buffer.len) self.pending_events.appendAssumeCapacity(ev);
    }

    pub fn injectFrame(self: *Canfd, index: usize, frame: fifo.Frame) bool {
        if (index >= regs.unit_count or !self.units[index].running()) return false;
        if (!self.units[index].deliverRx(frame)) return false;
        if (index == 0) self.raised = true;
        self.queueEvent(if (index == 0) event.can0_rxf else event.can1_rxf);
        return true;
    }

    pub fn injectTxError(self: *Canfd, index: usize, delta: u8) void {
        self.injectError(index, delta, true);
    }

    pub fn injectRxError(self: *Canfd, index: usize, delta: u8) void {
        self.injectError(index, delta, false);
    }

    fn injectError(self: *Canfd, index: usize, delta: u8, is_tx: bool) void {
        if (index >= regs.unit_count) return;
        const u = &self.units[index];
        u.faults.raise(if (is_tx) u.err_counters.recordTxError(delta) else u.err_counters.recordRxError(delta));
        if (u.errorInterruptEnabled() or (is_tx and u.err_counters.bus_off)) {
            self.queueEvent(if (index == 0) event.can0_cherr else event.can1_cherr);
        }
    }

    pub fn dueEvents(self: *Canfd) Due {
        var due = self.pending_events;
        self.pending_events = .{};
        if (self.raised) {
            self.raised = false;
            if (std.mem.indexOfScalar(u16, due.constSlice(), event.can0_rxf) == null) {
                if (due.len < due.buffer.len) due.appendAssumeCapacity(event.can0_rxf);
            }
        }
        if (due.len != 0) self.wakes +%= 1;
        return due;
    }

    pub fn read(self: *Canfd, address: u32, width: u3) u32 {
        const index = unitIndex(address) orelse return 0;
        const offset = address - unitBase(index);
        return lanes.part(self.units[index].readWord(offset & ~@as(u32, 3)), offset % 4, width);
    }

    pub fn write(self: *Canfd, address: u32, width: u3, value: u32) void {
        const index = unitIndex(address) orelse return;
        const offset = address - unitBase(index);
        const loopback = if (self.bus) |hook| hook.loopback else true;
        const res = self.units[index].writeWord(offset & ~@as(u32, 3), offset % 4, width, value, loopback);
        if (res.tx_frame) |*frame| if (self.bus) |hook| hook.transmit(index, frame);
        if (res.rx_delivered and index == 0) {
            self.raised = true;
            self.queueEvent(event.can0_rxf);
        }
        if (res.tx_completed) self.queueEvent(if (index == 0) event.can0_tx else event.can1_tx);
        if (res.err_raised) self.queueEvent(if (index == 0) event.can0_cherr else event.can1_cherr);
    }

    pub fn block(self: *Canfd, index: usize) periph.Block {
        return .{
            .name = if (index == 0) "CANFD0" else "CANFD1",
            .base = unitBase(index),
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

pub fn unitBase(index: usize) u32 {
    return if (index == 0) regs.unit0_base else regs.unit1_base;
}

fn unitIndex(address: u32) ?usize {
    for (0..regs.unit_count) |index| {
        const start = unitBase(index);
        if (address >= start and address - start < win_span) return index;
    }
    return null;
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Canfd = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Canfd = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

test "both machines power up in reset, and the FIFO powers up empty" {
    var model = canfd.Canfd.init();
    // Unit 0 was never started, so it is still asleep beside its reset status.
    try std.testing.expectEqual(
        canfd.field.grststs | chip_self.sleep.status,
        model.read(unit0 + canfd.off_gsts, 4),
    );
    // Power-up: in reset and asleep, the pair the JTAG dump showed.
    try std.testing.expectEqual(
        canfd.field.crststs | chip_self.sleep.status,
        model.read(unit0 + canfd.off_cnsts, 4),
    );
    try std.testing.expectEqual(canfd.field.rfemp, model.read(unit0 + canfd.off_rfsts0, 4));
    // GRAMINIT is clear from power-up: there is no message RAM to initialise.
    const gsts = model.read(unit0 + canfd.off_gsts, 4);
    try std.testing.expectEqual(@as(u32, 0), gsts & canfd.field.graminit);
    try std.testing.expect(model.quiet());
}

test "the mode machines report what was asked of them" {
    var model = canfd.Canfd.init();
    model.write(unit0 + canfd.off_gctr, 4, 2);
    try std.testing.expectEqual(canfd.field.ghltsts, model.read(unit0 + canfd.off_gsts, 4));
    model.write(unit0 + canfd.off_gctr, 4, 0);
    try std.testing.expectEqual(@as(u32, 0), model.read(unit0 + canfd.off_gsts, 4));
    model.write(unit0 + canfd.off_cnctr, 4, 2);
    try std.testing.expectEqual(canfd.field.chltsts, model.read(unit0 + canfd.off_cnsts, 4));
    model.write(unit0 + canfd.off_cnctr, 4, 1);
    // Awake from the halt write above, so the sleep status is down.
    try std.testing.expectEqual(canfd.field.crststs, model.read(unit0 + canfd.off_cnsts, 4));
}

test "a transmit out of operation mode moves nothing" {
    var model = canfd.Canfd.init();
    send(&model, unit0, 0x123, 8, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].refused);
    try std.testing.expectEqual(@as(u32, 0), model.units[0].sent);
    try std.testing.expectEqual(canfd.field.rfemp, model.read(unit0 + canfd.off_rfsts0, 4));
    // The channel alone is not enough either.
    model.write(unit0 + canfd.off_gctr, 4, 0);
    model.write(unit0 + canfd.off_cnctr, 4, 2);
    send(&model, unit0, 0x123, 8, 0);
    try std.testing.expectEqual(@as(u32, 2), model.units[0].refused);
}

test "a frame comes back byte for byte once both machines run" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    send(&model, unit0, 0x123, 8, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].sent);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].received);
    try std.testing.expectEqual(canfd.field.rfif, model.read(unit0 + canfd.off_rfsts0, 4));
    try std.testing.expectEqual(@as(u32, 0x123), model.read(unit0 + canfd.off_rf0, 4));
    const ptr_word = model.read(unit0 + canfd.off_rf0 + 4, 4);
    try std.testing.expectEqual(@as(u32, 8), ptr_word >> fifo.ptr.dlc_shift);
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), model.read(unit0 + canfd.off_rf0 + 12, 4));
}

test "the transmit request clears and the buffer reports completion" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    send(&model, unit0, 0x100, 2, 0);
    const tmc = model.read(unit0 + canfd.off_tmc0, 4);
    try std.testing.expectEqual(@as(u32, 0), tmc & canfd.field.tmtr);
    try std.testing.expectEqual(canfd.field.tmtrf_done, model.read(unit0 + canfd.off_tmsts0, 4));
}

test "a pop empties the FIFO and the window stops answering" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    send(&model, unit0, 0x321, 4, 0xA5A5_A5A5);
    model.write(unit0 + canfd.off_rfpctr0, 4, 0xFF);
    try std.testing.expectEqual(canfd.field.rfemp, model.read(unit0 + canfd.off_rfsts0, 4));
    try std.testing.expectEqual(@as(u32, 0), model.read(unit0 + canfd.off_rf0, 4));
    try std.testing.expectEqual(@as(u32, 0), model.units[0].starved);
}

test "a pop with nothing queued is refused" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    model.write(unit0 + canfd.off_rfpctr0, 4, 0xFF);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].starved);
    try std.testing.expectEqual(canfd.field.rfemp, model.read(unit0 + canfd.off_rfsts0, 4));
}

test "two frames queue, oldest first, instead of overwriting" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    send(&model, unit0, 0x111, 1, 0x1111_1111);
    send(&model, unit0, 0x222, 2, 0x2222_2222);
    try std.testing.expectEqual(@as(u32, 0x111), model.read(unit0 + canfd.off_rf0, 4));
    model.write(unit0 + canfd.off_rfpctr0, 4, 0xFF);
    try std.testing.expectEqual(@as(u32, 0x222), model.read(unit0 + canfd.off_rf0, 4));
    try std.testing.expectEqual(@as(u32, 0x2222_2222), model.read(unit0 + canfd.off_rf0 + 12, 4));
}

test "a delivery with no stage free is counted as lost" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    for (0..fifo.depth) |index| {
        send(&model, unit0, @intCast(index + 1), 0, 0);
    }
    try std.testing.expectEqual(@as(u32, 0), model.units[0].lost);
    send(&model, unit0, 0x7FF, 0, 0);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].lost);
    try std.testing.expectEqual(@as(u32, fifo.depth), model.units[0].received);
    // The frame still left the buffer: five transmits, four received.
    try std.testing.expectEqual(@as(u32, fifo.depth + 1), model.units[0].sent);
    try std.testing.expectEqual(@as(u32, 1), model.read(unit0 + canfd.off_rf0, 4));
}

test "a programmed filter drops the identifier it does not match" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    filter(&model, unit0, 0, 0x100, 0x7FF);
    send(&model, unit0, 0x101, 0, 0);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].filtered);
    try std.testing.expectEqual(@as(u32, 0), model.units[0].received);
    try std.testing.expectEqual(canfd.field.rfemp, model.read(unit0 + canfd.off_rfsts0, 4));
    send(&model, unit0, 0x100, 0, 0);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].received);
    try std.testing.expectEqual(@as(u32, 0x100), model.read(unit0 + canfd.off_rf0, 4));
}

test "an unprogrammed filter is open, as it is on dev" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    send(&model, unit0, 0x7AB, 0, 0);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].received);
    try std.testing.expectEqual(@as(u32, 0), model.units[0].filtered);
}

test "a store into a status register is refused" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    model.write(unit0 + canfd.off_gsts, 4, canfd.field.ghltsts);
    model.write(unit0 + canfd.off_cnsts, 4, canfd.field.chltsts);
    // CFDTMSTS[1..3] now model MB1..3 and reject setting TMTRF via software.
    model.write(unit0 + canfd.off_tmsts0 + 1, 1, canfd.field.tmtrf_done);
    try std.testing.expectEqual(@as(u32, 2), model.units[0].faked);
    try std.testing.expectEqual(@as(u32, 0), model.read(unit0 + canfd.off_gsts, 4));
    try std.testing.expectEqual(@as(u32, 0), model.read(unit0 + canfd.off_tmsts0, 4));
}

test "a store into CFDRFSTS goes to the flag rule rather than the faked count" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    // RFIF is the controller's, so the store is counted as an invented flag
    // by rx_status.zig and the register still reads empty.
    model.write(unit0 + canfd.off_rfsts0, 4, canfd.field.rfif);
    try std.testing.expectEqual(@as(u32, 0), model.units[0].faked);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].rx_sts.invented);
    try std.testing.expectEqual(canfd.field.rfemp, model.read(unit0 + canfd.off_rfsts0, 4));
}

test "a transmit request is dropped while the previous result stands" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    // The first frame goes and leaves TMTRF = 10b behind it.
    model.write(unit0 + canfd.off_tm0, 4, 0x123);
    model.write(unit0 + canfd.off_tmc0, 4, canfd.field.tmtr);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].sent);
    try std.testing.expectEqual(canfd.field.tmtrf_done, model.read(unit0 + canfd.off_tmsts0, 4));
    // A driver that forgets the clear gets nothing out of the next request,
    // which is what ra8_canfd_transmit's own comment describes.
    model.write(unit0 + canfd.off_tmc0, 4, canfd.field.tmtr);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].sent);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].tx.stalled);
    // Clearing the byte frees the mailbox again.
    model.write(unit0 + canfd.off_tmsts0, 1, 0);
    model.write(unit0 + canfd.off_tmc0, 4, canfd.field.tmtr);
    try std.testing.expectEqual(@as(u32, 2), model.units[0].sent);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].tx.stalled);
}

test "software cannot set TMTRF, only clear it" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    model.write(unit0 + canfd.off_tmsts0, 1, canfd.field.tmtrf_done);
    try std.testing.expectEqual(@as(u32, 0), model.read(unit0 + canfd.off_tmsts0, 4));
    // And a frame really does still go: the mailbox is idle.
    send(&model, unit0, 0x123, 8, 0xABCD_1234);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].sent);
}

test "a narrow write keeps the bytes it does not name" {
    var model = canfd.Canfd.init();
    model.write(unit0 + canfd.off_gctr, 4, 0x5A5A_5A00);
    model.write(unit0 + canfd.off_gctr, 1, 2);
    try std.testing.expectEqual(@as(u32, 0x5A5A_5A02), model.read(unit0 + canfd.off_gctr, 4));
    try std.testing.expectEqual(canfd.field.ghltsts, model.read(unit0 + canfd.off_gsts, 4));
    // And a narrow read names only its own byte.
    try std.testing.expectEqual(@as(u32, 0x5A), model.read(unit0 + canfd.off_gctr + 3, 1));
}

test "a byte store to the transmit request leaves the rest of the byte alone" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    model.write(unit0 + canfd.off_tmc0, 4, 0x0000_0080);
    model.write(unit0 + canfd.off_tmc0, 1, 0x81);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].sent);
    try std.testing.expectEqual(@as(u32, 0x80), model.read(unit0 + canfd.off_tmc0, 4));
}

test "the two controllers keep their own state" {
    var model = canfd.Canfd.init();
    test_start(&model, unit1);
    send(&model, unit1, 0x0AA, 3, 0x0BAD_F00D);
    try std.testing.expectEqual(@as(u32, 1), model.units[1].received);
    try std.testing.expectEqual(@as(u32, 0), model.units[0].received);
    try std.testing.expectEqual(canfd.field.rfemp, model.read(unit0 + canfd.off_rfsts0, 4));
    try std.testing.expectEqual(@as(u32, 0x0AA), model.read(unit1 + canfd.off_rf0, 4));
    // Unit 0 was never started, so it is still asleep beside its reset status.
    try std.testing.expectEqual(
        canfd.field.grststs | chip_self.sleep.status,
        model.read(unit0 + canfd.off_gsts, 4),
    );
}

test "only a delivered frame on CANFD0 earns the receive event" {
    var model = canfd.Canfd.init();
    test_start(&model, unit1);
    send(&model, unit1, 0x0AA, 0, 0);
    try std.testing.expectEqual(@as(usize, 0), model.dueEvents().len);
    test_start(&model, unit0);
    filter(&model, unit0, 0, 0x200, 0x7FF);
    send(&model, unit0, 0x201, 0, 0);
    try std.testing.expectEqual(@as(usize, 0), model.dueEvents().len);
    send(&model, unit0, 0x200, 0, 0);
    const due = model.dueEvents();
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expectEqual(canfd.event.can0_rxf, due.constSlice()[0]);
    // Offered once: the line is pending until the firmware clears it.
    try std.testing.expectEqual(@as(usize, 0), model.dueEvents().len);
}

test "the block covers its own window and nothing between them" {
    var model = canfd.Canfd.init();
    const first = model.block(0);
    const second = model.block(1);
    try std.testing.expectEqual(unit0, first.base);
    try std.testing.expectEqual(unit1, second.base);
    try std.testing.expect(first.covers(unit0 + canfd.win_span - 4));
    try std.testing.expect(!first.covers(unit0 + canfd.win_span));
    try std.testing.expect(!second.covers(unit1 - 4));
    try std.testing.expectEqualStrings("CANFD0", first.name);
    try std.testing.expectEqualStrings("CANFD1", second.name);
}

test "an address outside both windows reads zero and writes nothing" {
    var model = canfd.Canfd.init();
    model.write(unit0 + canfd.win_span, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), model.read(unit0 + canfd.win_span, 4));
    try std.testing.expect(model.quiet());
}

test "a frame the filter took is dropped when the FIFO was never enabled" {
    var model = canfd.Canfd.init();
    // Both machines run, but nothing ever wrote CFDRFCC: the driver skipped
    // internal_enable_rx_fifo0.
    model.write(unit0 + canfd.off_gctr, 4, 0);
    model.write(unit0 + canfd.off_cnctr, 4, 0);
    send(&model, unit0, 0x123, 8, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].sent);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].unarmed);
    try std.testing.expectEqual(@as(u32, 0), model.units[0].lost);
    try std.testing.expectEqual(canfd.field.rfemp, model.read(unit0 + canfd.off_rfsts0, 4));
}

test "the enable write in GL_RESET is refused and the frame still drops" {
    var model = canfd.Canfd.init();
    // The order ra8_hal/canfd.zig warns against: RFE asked for before the global
    // machine leaves reset.
    model.write(unit0 + rx_config.off_rfcc0, 4, depth_4 | rx_config.field.rfe);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].rx.refused);
    model.write(unit0 + canfd.off_gctr, 4, 0);
    model.write(unit0 + canfd.off_cnctr, 4, 0);
    send(&model, unit0, 0x123, 8, 0xC0FF_EE00);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].unarmed);
    // The depth survived the refusal, so the retry the driver makes works.
    model.write(unit0 + rx_config.off_rfcc0, 4, depth_4 | rx_config.field.rfe);
    send(&model, unit0, 0x123, 8, 0xC0FF_EE00);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].unarmed);
    try std.testing.expectEqual(@as(u32, 0), model.read(unit0 + canfd.off_rfsts0, 4) & canfd.field.rfemp);
}

test "CFDRFCC reads back what the firmware left in it" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    try std.testing.expectEqual(
        depth_4 | rx_config.field.rfe,
        model.read(unit0 + rx_config.off_rfcc0, 4),
    );
    // And the second unit is untouched by the first.
    try std.testing.expectEqual(@as(u32, 0), model.read(unit1 + rx_config.off_rfcc0, 4));
}

test "TX mailboxes MB0..3 transmit independently and fire TX events when TMIEC set" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    model.write(unit0 + canfd.regs.off_tmiec, 4, 0x0F);
    for (0..4) |mb| {
        const tm_off = canfd.bus_ext.mbOffset(mb);
        model.write(unit0 + tm_off, 4, @as(u32, 0x100) + @as(u32, @intCast(mb)));
        model.write(unit0 + tm_off + 12, 4, @as(u32, 0xAA00) + @as(u32, @intCast(mb)));
        model.write(unit0 + canfd.off_tmc0 + @as(u32, @intCast(mb)), 1, canfd.field.tmtr);
    }
    try std.testing.expectEqual(@as(u32, 4), model.units[0].sent);
    try std.testing.expectEqual(@as(u32, 0x0404_0404), model.read(unit0 + canfd.off_tmsts0, 4));
    const due = model.dueEvents();
    try std.testing.expect(std.mem.indexOfScalar(u16, due.constSlice(), canfd.event.can0_tx) != null);
    try std.testing.expect(std.mem.indexOfScalar(u16, due.constSlice(), canfd.event.can0_rxf) != null);
}

test "external bus hook receives TX frames and injects RX frames into RX FIFO0..7" {
    const Sink = struct {
        count: u32 = 0,
        last_id: u32 = 0,
        fn onTx(ctx: *anyopaque, _: usize, frame: *const canfd.fifo.Frame) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.count += 1;
            s.last_id = frame.id();
        }
    };
    var model = canfd.Canfd.init();
    var sink: Sink = .{};
    model.attachBus(.{ .ctx = &sink, .txFn = Sink.onTx, .loopback = false });
    test_start(&model, unit0);
    model.write(unit0 + canfd.regs.off_rfcc1, 4, depth_4 | rx_config.field.rfe);
    model.units[0].configureRxFifo(7, depth_4 | rx_config.field.rfe);
    filter(&model, unit0, 0, 0x333, 0x7FF);
    model.write(unit0 + canfd.off_afl + 12, 4, (1 << 1) | (1 << 7));
    send(&model, unit0, 0x222, 4, 0x1122_3344);
    try std.testing.expectEqual(@as(u32, 1), sink.count);
    try std.testing.expectEqual(@as(u32, 0x222), sink.last_id);
    try std.testing.expectEqual(@as(u32, 0), model.units[0].received);

    var rx_frame = canfd.fifo.Frame{};
    rx_frame.words[0] = 0x333;
    rx_frame.words[3] = 0xCAFE_BABE;
    try std.testing.expect(model.injectFrame(0, rx_frame));
    try std.testing.expectEqual(@as(u32, 0x333), model.read(unit0 + canfd.regs.off_rf1, 4));
    try std.testing.expectEqual(@as(u32, 0xCAFE_BABE), model.units[0].rxFifoWord(7, 3));
}

test "TEC/REC counters reach bus-off, block TX, and raise error event" {
    var model = canfd.Canfd.init();
    test_start(&model, unit0);
    model.injectTxError(0, 255);
    const cnsts = model.read(unit0 + canfd.off_cnsts, 4);
    try std.testing.expect(cnsts & canfd.field.bosts != 0);
    try std.testing.expectEqual(@as(u32, 255), (cnsts >> canfd.field.tec_shift) & 0xFF);
    const due = model.dueEvents();
    try std.testing.expect(std.mem.indexOfScalar(u16, due.constSlice(), canfd.event.can0_cherr) != null);
    send(&model, unit0, 0x100, 4, 0x1234);
    try std.testing.expectEqual(@as(u32, 0), model.units[0].sent);
    try std.testing.expectEqual(@as(u32, 1), model.units[0].refused);
}

test {
    _ = bus_ext;
    _ = counters;
    _ = error_flags;
    _ = fifo;
    _ = regs;
    _ = rx;
    _ = sleep;
    _ = tx_status;
}

const chip_self = @This();

const canfd = @This();

const rx_config = chip_self.rx.config;

/// CFDRFCC.RFDC = 001b, the four-message depth ra8_hal/canfd.zig programs.
const depth_4: u32 = 1 << 8;

const unit0 = canfd.regs.unit0_base;

const unit1 = canfd.regs.unit1_base;

/// Bring both mode machines of one unit into operation, the way the driver
/// does: global first, then the channel.
fn test_start(model: *canfd.Canfd, base: u32) void {
    // ra8_hal/canfd.zig programs the FIFO depth while the global machine is still
    // in reset, brings both machines up, and only then sets RFE, which does
    // not take in GL_RESET. See src/chip/periph/canfd/rx/config.zig.
    model.write(base + rx_config.off_rfcc0, 4, depth_4);
    model.write(base + canfd.off_gctr, 4, 0);
    model.write(base + canfd.off_cnctr, 4, 0);
    model.write(base + rx_config.off_rfcc0, 4, depth_4 | rx_config.field.rfe);
}

/// Load TX message buffer 0 with an identifier, a length code and one data
/// word, then assert the transmit request.
fn send(model: *canfd.Canfd, base: u32, id: u32, dlc: u32, payload: u32) void {
    // ra8_canfd_transmit clears the previous result first: TMTR is only
    // honoured while TMTRF reads 00b. See src/chip/periph/canfd/tx_status.zig.
    model.write(base + canfd.off_tmsts0, 1, 0);
    model.write(base + canfd.off_tm0, 4, id);
    model.write(base + canfd.off_tm0 + 4, 4, dlc << fifo.ptr.dlc_shift);
    model.write(base + canfd.off_tm0 + 12, 4, payload);
    model.write(base + canfd.off_tmc0, 4, canfd.field.tmtr);
}

/// Program acceptance-filter slot `slot` with an identifier and its mask.
fn filter(model: *canfd.Canfd, base: u32, slot: u32, id: u32, mask: u32) void {
    const entry = canfd.off_afl + slot * canfd.regs.afl.stride;
    model.write(base + entry, 4, id);
    model.write(base + entry + 4, 4, mask);
}
