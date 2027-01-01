//! Arm Ethos-U55 micro-NPU register window, stand-in stream, and Vela dispatch.
//!
//! Model invariants:
//! - Unknown opcodes raise a parse fault without moving bytes.
//! - Faults raise NPU_IRQ just like job completions; NPU_CMD reads back zero.
//! - Writes to NPU_ID/NPU_STATUS/CONFIG/PROT/QREAD are refused and counted.
//! - Narrow accesses preserve untouched lanes; guest addresses are 32-bit.
const peek = @import("peek.zig");

const std = @import("std");

const Bounded = @import("../../core/bounded.zig").Bounded;

pub const cmd = @import("cmd.zig");
const Guest = @import("../../core/cpu/memory/guest/guest.zig").Guest;
const lanes = @import("../lanes.zig");
pub const metrics_mod = @import("metrics.zig");
const periph = @import("../registry.zig");
pub const snapshot = @import("snapshot.zig");
pub const timing = @import("timing.zig");
pub const vela = @import("vela/vela.zig");

pub const macsPerCycle = timing.macsPerCycle;
pub const Metrics = metrics_mod.Metrics;
pub const PowerGate = timing.PowerGate;

/// The window, from ra8_hal/regs/npu.zig on dev.
pub const win_base: u32 = 0x4014_0000;
pub const win_span: u32 = 0x1000;

/// Interpreted registers; other offsets in the window are shadowed.
pub const off = struct {
    pub const id: u32 = 0x0000;
    pub const status: u32 = 0x0004;
    pub const command: u32 = 0x0008;
    pub const reset: u32 = 0x000C;
    pub const qbase: u32 = 0x0010;
    pub const qread: u32 = 0x0018;
    pub const qsize: u32 = 0x0020;
    pub const prot: u32 = 0x0024;
    pub const config: u32 = 0x0028;
    pub const basep0: u32 = 0x0080;
};

pub const geometry = struct {
    pub const hi_offset: u32 = 4;
    pub const basep_stride: u32 = 8;
};

pub const field = struct {
    pub const cmd_run: u32 = 1 << 0;
    pub const cmd_clear_irq: u32 = 1 << 1;
    pub const status_state: u32 = 1 << 0;
    pub const status_irq: u32 = 1 << 1;
    pub const status_bus_error: u32 = 1 << 2;
    pub const status_reset: u32 = 1 << 3;
    pub const status_parse: u32 = 1 << 4;
    pub const status_cmd_end: u32 = 1 << 5;
};

/// NPU_ID: arch 1.0.6, product major 0 for the U55.
pub const identity: u32 = 0x1006_0000;
/// NPU_CONFIG for RA8P1's Ethos-U55-256: macs_per_cc=8 (256 MACs/cc),
/// cmd_stream_version=0, shram_size=48 KiB, product=0 (U55).
/// By contrast, HX6538's Ethos-U55-64 reports 0x0000_1006 (64 MACs/cc, 16 KiB SHRAM).
pub const config_u55_256: u32 = 0x0000_3008;
pub const config_u55_64: u32 = 0x0000_1006;

/// The NPU_IRQ event, from the RA8P1 ELC table.
pub const event = struct {
    pub const irq: u16 = 0x067;
};

pub const Due = Bounded(u16, 1);

const words: usize = win_span / 4;

/// What a copy actually moved. `short` means an arena refused an access and
/// the job ended there; the bytes counted are in the destination already.
const Moved = struct {
    bytes: u32 = 0,
    check: u32 = 0,
    short: bool = false,
};

pub const Npu = struct {
    reg: [words]u32 = @splat(0),
    /// STATUS as this model computes it, held rather than shadowed.
    state: u32 = 0,
    /// Base address of this instance's 4 KiB MMIO aperture.
    base: u32 = win_base,
    /// Value reported by `NPU_CONFIG` (RA8P1 U55-256 by default).
    config: u32 = config_u55_256,
    /// Guest memory arenas; null refuses kicks.
    memory: ?Guest = null,
    power_gate: ?PowerGate = null,
    async_state: timing.AsyncState = .{},

    jobs: u32 = 0,
    /// Bytes the completed jobs moved.
    moved: u32 = 0,
    last_op: ?cmd.Op = null,
    last_bytes: u32 = 0,
    last_check: u32 = 0,
    /// Streams carrying our marker and an opcode this model does not run.
    unknown_ops: u32 = 0,
    /// Streams that are too short, lack a marker, or name a bad count/region.
    malformed: u32 = 0,
    /// Kicks where the stream or an arena could not be reached.
    unreachable_memory: u32 = 0,
    /// Kicks naming an unprogrammed or >32-bit BASEPn region.
    unmapped_region: u32 = 0,
    /// Kicks an arena refused partway, after some bytes had already landed.
    short_jobs: u32 = 0,
    /// Bytes those kicks left in the destination arena before the refusal.
    short_bytes: u32 = 0,
    /// Completed jobs whose source and destination were the same region.
    in_place: u32 = 0,
    /// Stores to NPU_ID or NPU_STATUS: firmware cannot write its own result.
    faked: u32 = 0,
    /// Kicks whose stream had no stand-in marker, run as Vela programs.
    vela: vela.hook.Counters = .{},
    npu_active_cycles: u64 = 0,
    npu_stall_cycles: u64 = 0,
    reads: u32 = 0,
    writes: u32 = 0,
    due_irq: bool = false,

    pub fn init() Npu {
        return .{};
    }

    pub fn initAt(base: u32, config: u32) Npu {
        return .{ .base = base, .config = config };
    }

    pub fn isPowered(self: *const Npu) bool {
        return if (self.power_gate) |gate| gate.enabled() else true;
    }

    pub fn tick(self: *Npu, cycles: u64) void {
        const done = self.async_state.advance(cycles) orelse return;
        self.state = done.status;
        self.due_irq = done.irq;
    }

    pub fn publishCompletion(self: *Npu, final_status: u32, cycles: u64) void {
        if (self.async_state.arm(cycles, final_status, true)) {
            self.state = field.status_state;
            self.due_irq = false;
            return;
        }
        self.state = final_status;
        self.due_irq = true;
    }

    pub fn metrics(self: *const Npu) Metrics {
        return .{ .npu_active_cycles = self.npu_active_cycles, .npu_stall_cycles = self.npu_stall_cycles };
    }

    pub fn quiet(self: *const Npu) bool {
        return self.jobs == 0 and self.faults() == 0 and self.faked == 0 and
            self.reads == 0 and self.writes == 0;
    }

    /// Every kick that ended in a fault rather than a job.
    pub fn faults(self: *const Npu) u32 {
        return self.unknown_ops + self.malformed + self.unreachable_memory +
            self.unmapped_region;
    }

    /// The interrupt this boundary earned, offered once. A fault raises it
    /// too: the status bit and the line are the same thing on silicon.
    pub fn dueEvents(self: *Npu) Due {
        var due = Due{};
        if (self.due_irq) {
            self.due_irq = false;
            due.appendAssumeCapacity(event.irq);
        }
        return due;
    }

    pub fn read(self: *Npu, address: u32, width: u3) u32 {
        const offset = address -% self.base;
        if (offset >= win_span) return 0;
        self.reads +%= 1;
        const aligned = offset & ~@as(u32, 3);
        const value = switch (aligned) {
            off.id => identity,
            off.status => if (self.isPowered()) self.state else field.status_reset,
            off.config => self.config,
            else => self.reg[offset / 4],
        };
        return lanes.part(value, offset % 4, width);
    }

    pub fn write(self: *Npu, address: u32, width: u3, value: u32) void {
        const offset = address -% self.base;
        if (offset >= win_span) return;
        self.writes +%= 1;
        const aligned = offset & ~@as(u32, 3);
        if (aligned == off.id or aligned == off.status or aligned == off.config or
            aligned == off.prot or aligned == off.qread)
        {
            self.faked +%= 1;
            return;
        }
        const merged = lanes.merge(self.reg[offset / 4], offset % 4, width, value);
        if (aligned == off.command) {
            // Spent, not kept: the run bit is a command, not a setting.
            self.onCommand(merged);
            return;
        }
        self.reg[offset / 4] = merged;
        if (aligned == off.qbase or aligned == off.qsize) self.reg[off.qread / 4] = 0;
        if (aligned == off.reset) self.onReset(merged);
    }

    /// A CMD write. The acknowledge lands before the kick, so a write that
    /// carries both leaves the interrupt the new job raises standing.
    fn onCommand(self: *Npu, value: u32) void {
        if (!self.isPowered()) return;
        if (value & field.cmd_clear_irq != 0) self.state &= ~field.status_irq;
        self.state &= ~(value & 0xFFFF_0000);
        if (value & field.cmd_run != 0) self.execute();
    }

    /// NPU_RESET discards the job state and latches pending CPL/CSL into PROT.
    fn onReset(self: *Npu, value: u32) void {
        self.state = 0;
        self.due_irq = false;
        self.async_state.reset();
        self.reg[off.qread / 4] = 0;
        self.reg[off.prot / 4] = value & 0x3;
    }

    /// One kick: read the stream, decode it, move the bytes, latch the
    /// result. Every exit that is not a completed job is a fault, and every
    /// fault raises the interrupt.
    fn execute(self: *Npu) void {
        const memory = self.memory orelse return self.fault(field.status_bus_error, &self.unreachable_memory);
        const head = self.readHead(memory) orelse return self.fault(field.status_bus_error, &self.unreachable_memory);
        if (head & cmd.header.magic_mask != cmd.header.magic) return vela.hook.kick(self, memory);
        const qsize = self.reg[off.qsize / 4];
        if (qsize < cmd.header.bytes) return self.fault(field.status_parse, &self.malformed);
        const stream = self.readStream(memory) orelse
            return self.fault(field.status_bus_error, &self.unreachable_memory);
        const program = cmd.decode(qsize, stream) catch |why| {
            const counter = if (why == cmd.Reject.UnknownOpcode) &self.unknown_ops else &self.malformed;
            return self.fault(field.status_parse, counter);
        };
        const source = self.regionBase(program.source) orelse
            return self.fault(field.status_parse, &self.unmapped_region);
        const destination = self.regionBase(program.destination) orelse
            return self.fault(field.status_parse, &self.unmapped_region);
        const moved = transfer(memory, program, source, destination);
        if (moved.short) return self.cutShort(moved);
        self.complete(program, moved.check);
    }

    fn readHead(self: *const Npu, memory: Guest) ?u32 {
        const base = self.reg64(off.qbase);
        if (base > std.math.maxInt(u32)) return null;
        return memory.readWord(@intCast(base)) catch null;
    }

    /// The five header words at QBASE, or null if guest memory refused one.
    fn readStream(self: *const Npu, memory: Guest) ?[cmd.header.words]u32 {
        const base = self.reg64(off.qbase);
        if (base > std.math.maxInt(u32)) return null;
        var stream: [cmd.header.words]u32 = undefined;
        for (&stream, 0..) |*word, index| {
            const at = base + index * 4;
            if (at > std.math.maxInt(u32)) return null;
            word.* = memory.readWord(@intCast(at)) catch return null;
        }
        return stream;
    }

    /// Move bytes in bounded chunks, folding the checkword until completion or refusal.
    fn transfer(
        memory: Guest,
        program: cmd.Command,
        source: u32,
        destination: u32,
    ) Moved {
        var buffer: [cmd.limits.chunk_bytes]u8 = undefined;
        var check = cmd.Check{};
        var done: u32 = 0;
        while (done < program.count) {
            const left = program.count - done;
            const take = @min(left, @as(u32, cmd.limits.chunk_bytes));
            const slice = buffer[0..take];
            const src_addr = std.math.add(u32, source, done) catch return cut(done, check);
            memory.read(src_addr, slice) catch return cut(done, check);
            for (slice) |*byte| {
                byte.* = program.transform(byte.*);
            }
            const dst_addr = std.math.add(u32, destination, done) catch return cut(done, check);
            memory.write(dst_addr, slice) catch return cut(done, check);
            check.fold(slice);
            done += take;
        }
        return .{ .bytes = done, .check = check.value };
    }

    /// The AXI base programmed into BASEPn. Null when it was never
    /// programmed, or when it names an address this 32-bit guest cannot hold.
    fn regionBase(self: *const Npu, index: u32) ?u32 {
        const base = self.reg64(off.basep0 + index * geometry.basep_stride);
        if (base == 0 or base > std.math.maxInt(u32)) return null;
        return @intCast(base);
    }

    /// A 64-bit register, low word then high word.
    fn reg64(self: *const Npu, low: u32) u64 {
        const lo = self.reg[low / 4];
        const hi = self.reg[(low + geometry.hi_offset) / 4];
        return @as(u64, lo) | (@as(u64, hi) << 32);
    }

    fn complete(self: *Npu, program: cmd.Command, check: u32) void {
        self.jobs +%= 1;
        self.moved +%= program.count;
        self.last_op = program.op;
        self.last_bytes = program.count;
        self.last_check = check;
        if (program.inPlace()) self.in_place +%= 1;
        const active = metrics_mod.standInActive(program.count);
        self.npu_active_cycles += active;
        self.npu_stall_cycles += metrics_mod.standInStall(program.count, program.inPlace(), false);
        self.publishCompletion(field.status_cmd_end | field.status_irq, active);
    }

    /// A kick an arena refused partway: partial bytes stay booked and cmd_end stays clear.
    fn cutShort(self: *Npu, moved: Moved) void {
        self.short_jobs +%= 1;
        self.short_bytes +%= moved.bytes;
        self.npu_active_cycles += metrics_mod.standInActive(moved.bytes);
        self.npu_stall_cycles += metrics_mod.standInStall(moved.bytes, false, true);
        self.state = field.status_bus_error | field.status_irq;
        self.unreachable_memory +%= 1;
        self.due_irq = true;
    }

    /// A kick that produced no job: latch fault + IRQ without cmd_end.
    fn fault(self: *Npu, bit: u32, counter: *u32) void {
        self.state = bit | field.status_irq;
        counter.* +%= 1;
        self.npu_stall_cycles += 1;
        self.due_irq = true;
    }

    pub fn block(self: *Npu) periph.Block {
        return .{
            .name = "NPU",
            .base = self.base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = peek.thunk,
        };
    }
};

/// A copy that stopped at a refused access, carrying what got through.
fn cut(done: u32, check: cmd.Check) Moved {
    return .{ .bytes = done, .check = check.value, .short = true };
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Npu = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Npu = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

/// The address of one region's base-pointer pair, so a test or a later slice
/// does not do the arithmetic itself.
pub fn fromBlock(blk: periph.Block) ?*const Npu {
    if (blk.readFn != readThunk) return null;
    return @ptrCast(@alignCast(blk.context));
}

pub fn regionAddress(index: usize) u32 {
    return win_base + off.basep0 + @as(u32, @intCast(index)) * geometry.basep_stride;
}

test "initAt relocates MMIO base and reports the configured U55 variant" {
    const hx_base: u32 = 0x5302_0000;
    var unit = npu.Npu.initAt(hx_base, npu.config_u55_64);
    try std.testing.expectEqual(hx_base, unit.block().base);
    try std.testing.expectEqual(npu.identity, unit.read(hx_base + npu.off.id, 4));
    try std.testing.expectEqual(npu.config_u55_64, unit.read(hx_base + npu.off.config, 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(npu.win_base + npu.off.id, 4));
    unit.write(hx_base + npu.off.qbase, 4, 0x2400_1000);
    try std.testing.expectEqual(@as(u32, 0x2400_1000), peek.peek(&unit, hx_base + npu.off.qbase, 4));
    try std.testing.expectEqual(npu.config_u55_64, peek.peek(&unit, hx_base + npu.off.config, 4));
}

test "a fresh block is quiet and answers with its identity" {
    var unit = npu.Npu.init();
    try std.testing.expect(unit.quiet());
    try std.testing.expectEqual(npu.identity, test_peek(&unit, npu.off.id));
    try std.testing.expectEqual(@as(u32, 0), test_peek(&unit, npu.off.status));
    try std.testing.expect(!unit.quiet());
}

test "firmware cannot write its own identity or its own status" {
    var unit = npu.Npu.init();
    poke(&unit, npu.off.id, 0xDEAD_BEEF);
    poke(&unit, npu.off.status, npu.field.status_cmd_end);
    try std.testing.expectEqual(@as(u32, 2), unit.faked);
    try std.testing.expectEqual(npu.identity, test_peek(&unit, npu.off.id));
    try std.testing.expectEqual(@as(u32, 0), test_peek(&unit, npu.off.status));
}

test "CMD is a command, not a setting: it reads back zero" {
    var unit = npu.Npu.init();
    poke(&unit, npu.off.command, npu.field.cmd_run);
    try std.testing.expectEqual(@as(u32, 0), test_peek(&unit, npu.off.command));
}

test "a kick with no memory behind the block faults instead of completing" {
    var unit = npu.Npu.init();
    poke(&unit, npu.off.command, npu.field.cmd_run);
    try std.testing.expectEqual(@as(u32, 1), unit.unreachable_memory);
    try std.testing.expectEqual(@as(u32, 0), unit.jobs);
    try std.testing.expect(test_peek(&unit, npu.off.status) & npu.field.status_bus_error != 0);
    // No completion for a poll to collect.
    try std.testing.expect(test_peek(&unit, npu.off.status) & npu.field.status_cmd_end == 0);
}

test "a fault raises the interrupt, the way the status bit does on silicon" {
    var unit = npu.Npu.init();
    poke(&unit, npu.off.command, npu.field.cmd_run);
    try std.testing.expect(test_peek(&unit, npu.off.status) & npu.field.status_irq != 0);
    const due = unit.dueEvents();
    try std.testing.expectEqual(@as(usize, 1), due.len);
    try std.testing.expectEqual(npu.event.irq, due.constSlice()[0]);
    // Offered once: the next boundary has nothing to raise.
    try std.testing.expectEqual(@as(usize, 0), unit.dueEvents().len);
}

test "a copy job moves the bytes and latches a completion" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();

    try bench.core.write(source_at, "ra8-emulator!");
    try bench.submit(.{ .op = .copy, .source = 0, .destination = 1, .count = 13, .addend = 0 });
    bench.kick();

    try std.testing.expectEqual(@as(u32, 1), bench.unit.jobs);
    try std.testing.expectEqual(@as(u32, 13), bench.unit.moved);
    try std.testing.expectEqual(cmd.Op.copy, bench.unit.last_op.?);
    try std.testing.expectEqual(@as(u32, 0), bench.unit.faults());
    var read_back: [13]u8 = undefined;
    try bench.core.read(destination_at, &read_back);
    try std.testing.expectEqualStrings("ra8-emulator!", &read_back);
    const status = test_peek(&bench.unit, npu.off.status);
    try std.testing.expect(status & npu.field.status_cmd_end != 0);
    try std.testing.expect(status & npu.field.status_irq != 0);
    // Execution is instantaneous here, so the job is never caught running.
    try std.testing.expect(status & npu.field.status_state == 0);
}

test "add-constant writes the transformed bytes, not the source ones" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();

    try bench.core.write(source_at, &[_]u8{ 0x01, 0xFF, 0x7F });
    try bench.submit(.{ .op = .add_constant, .source = 0, .destination = 1, .count = 3, .addend = 2 });
    bench.kick();

    var read_back: [3]u8 = undefined;
    try bench.core.read(destination_at, &read_back);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x03, 0x01, 0x81 }, &read_back);
    try std.testing.expectEqual(@as(u32, 1), bench.unit.jobs);
}

test "a job longer than one chunk still moves every byte" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();

    const count: u32 = cmd.limits.chunk_bytes * 2 + 7;
    var payload: [cmd.limits.chunk_bytes * 2 + 7]u8 = undefined;
    for (&payload, 0..) |*byte, index| {
        byte.* = @truncate(index);
    }
    try bench.core.write(source_at, &payload);
    try bench.submit(.{ .op = .copy, .source = 0, .destination = 1, .count = count, .addend = 0 });
    bench.kick();

    var read_back: [cmd.limits.chunk_bytes * 2 + 7]u8 = undefined;
    try bench.core.read(destination_at, &read_back);
    try std.testing.expectEqualSlices(u8, &payload, &read_back);
    try std.testing.expectEqual(count, bench.unit.moved);
}

test "an opcode this model does not run moves nothing, where dev copies" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();

    try bench.core.write(source_at, "abcd");
    try bench.submit(.{ .op = .copy, .source = 0, .destination = 1, .count = 4, .addend = 0 });
    // Overwrite the opcode with one outside the two implemented ones.
    try bench.core.writeWord(stream_at, cmd.header.magic | 7);
    bench.kick();

    try std.testing.expectEqual(@as(u32, 1), bench.unit.unknown_ops);
    try std.testing.expectEqual(@as(u32, 0), bench.unit.jobs);
    var read_back: [4]u8 = undefined;
    try bench.core.read(destination_at, &read_back);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 0 }, &read_back);
    const status = test_peek(&bench.unit, npu.off.status);
    try std.testing.expect(status & npu.field.status_parse != 0);
    try std.testing.expect(status & npu.field.status_cmd_end == 0);
}

test "a stream with no stand-in marker runs as Vela, counted apart" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();

    // NPU_OP_IRQ, then the stand-in's source word (region 0) reads as STOP.
    try bench.submit(.{ .op = .copy, .source = 0, .destination = 1, .count = 4, .addend = 0 });
    try bench.core.writeWord(stream_at, 0x0000_0001);
    bench.kick();

    try std.testing.expectEqual(@as(u32, 1), bench.unit.vela.jobs);
    try std.testing.expectEqual(@as(u32, 0), bench.unit.malformed);
    try std.testing.expectEqual(@as(u32, 0), bench.unit.unknown_ops);
    try std.testing.expectEqual(@as(u32, 0), bench.unit.jobs);
    try std.testing.expect(test_peek(&bench.unit, npu.off.status) & npu.field.status_cmd_end != 0);
}

test "a region with no base programmed is not an address" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();

    try bench.submit(.{ .op = .copy, .source = 0, .destination = 1, .count = 4, .addend = 0 });
    // Region 1 loses its base: a zero BASEPn was never programmed.
    bench.unit.write(npu.regionAddress(1), 4, 0);
    bench.kick();

    try std.testing.expectEqual(@as(u32, 1), bench.unit.unmapped_region);
    try std.testing.expectEqual(@as(u32, 0), bench.unit.jobs);
}

test "a region above the 32-bit guest space is refused, not truncated" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();

    try bench.submit(.{ .op = .copy, .source = 0, .destination = 1, .count = 4, .addend = 0 });
    bench.unit.write(npu.regionAddress(1) + npu.geometry.hi_offset, 4, 1);
    bench.kick();

    try std.testing.expectEqual(@as(u32, 1), bench.unit.unmapped_region);
    try std.testing.expectEqual(@as(u32, 0), bench.unit.jobs);
}

test "an arena the guest cannot reach faults rather than half-moving" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();

    try bench.submit(.{ .op = .copy, .source = 0, .destination = 1, .count = 16, .addend = 0 });
    // Nothing is mapped here, so the destination write cannot land.
    bench.unit.write(npu.regionAddress(1), 4, 0x7000_0000);
    bench.kick();

    try std.testing.expectEqual(@as(u32, 1), bench.unit.unreachable_memory);
    try std.testing.expectEqual(@as(u32, 0), bench.unit.jobs);
    // The first chunk was the refused one, so the job is short of nothing.
    try std.testing.expectEqual(@as(u32, 1), bench.unit.short_jobs);
    try std.testing.expectEqual(@as(u32, 0), bench.unit.short_bytes);
}

test "a destination that walks off mapped memory ends the job where it stands" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();

    // One chunk fits below the top of the arena, the next one does not.
    const edge = arena_base + arena_size - cmd.limits.chunk_bytes;
    const count: u32 = cmd.limits.chunk_bytes * 2;
    try bench.submit(.{ .op = .copy, .source = 0, .destination = 1, .count = count, .addend = 0 });
    bench.unit.write(npu.regionAddress(1), 4, edge);
    bench.kick();

    try std.testing.expectEqual(@as(u32, 1), bench.unit.short_jobs);
    try std.testing.expectEqual(@as(u32, cmd.limits.chunk_bytes), bench.unit.short_bytes);
    try std.testing.expectEqual(@as(u32, 1), bench.unit.unreachable_memory);
    try std.testing.expectEqual(@as(u32, 0), bench.unit.jobs);
    // The job did not finish, so a driver polling for completion sees none.
    const status = test_peek(&bench.unit, npu.off.status);
    try std.testing.expect(status & npu.field.status_bus_error != 0);
    try std.testing.expect(status & npu.field.status_cmd_end == 0);
}

test "the bytes a short job moved are in the destination arena" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();

    var payload: [cmd.limits.chunk_bytes]u8 = undefined;
    for (&payload, 0..) |*byte, index| {
        byte.* = @truncate(index);
    }
    try bench.core.write(source_at, &payload);

    const edge = arena_base + arena_size - cmd.limits.chunk_bytes;
    const count: u32 = cmd.limits.chunk_bytes * 2;
    try bench.submit(.{ .op = .add_constant, .source = 0, .destination = 1, .count = count, .addend = 1 });
    bench.unit.write(npu.regionAddress(1), 4, edge);
    bench.kick();

    var read_back: [cmd.limits.chunk_bytes]u8 = undefined;
    try bench.core.read(edge, &read_back);
    for (read_back, payload) |got, want| {
        try std.testing.expectEqual(want +% 1, got);
    }
    try std.testing.expectEqual(@as(u32, cmd.limits.chunk_bytes), bench.unit.short_bytes);
}

test "a source that walks off the arena is short at the same boundary" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();

    const edge = arena_base + arena_size - cmd.limits.chunk_bytes;
    const count: u32 = cmd.limits.chunk_bytes * 2;
    try bench.submit(.{ .op = .copy, .source = 0, .destination = 1, .count = count, .addend = 0 });
    bench.unit.write(npu.regionAddress(0), 4, edge);
    bench.kick();

    try std.testing.expectEqual(@as(u32, 1), bench.unit.short_jobs);
    try std.testing.expectEqual(@as(u32, cmd.limits.chunk_bytes), bench.unit.short_bytes);
}

test "a short job leaves the last completed job's result alone" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();

    try bench.core.write(source_at, "ra8");
    try bench.submit(.{ .op = .copy, .source = 0, .destination = 1, .count = 3, .addend = 0 });
    bench.kick();
    const check = bench.unit.last_check;
    try std.testing.expectEqual(@as(u32, 3), bench.unit.moved);

    const edge = arena_base + arena_size - cmd.limits.chunk_bytes;
    try bench.submit(.{
        .op = .copy,
        .source = 0,
        .destination = 1,
        .count = cmd.limits.chunk_bytes * 2,
        .addend = 0,
    });
    bench.unit.write(npu.regionAddress(1), 4, edge);
    bench.kick();

    try std.testing.expectEqual(@as(u32, 1), bench.unit.jobs);
    try std.testing.expectEqual(@as(u32, 3), bench.unit.moved);
    try std.testing.expectEqual(check, bench.unit.last_check);
    try std.testing.expectEqual(@as(u32, 3), bench.unit.last_bytes);
}

test "a job that runs a region onto itself is counted as the no-op it is" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();

    try bench.core.write(source_at, "same");
    try bench.submit(.{ .op = .copy, .source = 0, .destination = 0, .count = 4, .addend = 0 });
    bench.kick();

    try std.testing.expectEqual(@as(u32, 1), bench.unit.jobs);
    try std.testing.expectEqual(@as(u32, 1), bench.unit.in_place);
}

test "the acknowledge clears the interrupt, and the kick beside it keeps one" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();

    try bench.submit(.{ .op = .copy, .source = 0, .destination = 1, .count = 4, .addend = 0 });
    bench.kick();
    _ = bench.unit.dueEvents();
    poke(&bench.unit, npu.off.command, npu.field.cmd_clear_irq);
    try std.testing.expect(test_peek(&bench.unit, npu.off.status) & npu.field.status_irq == 0);

    // Acknowledge and run in one write: the new job's interrupt stands.
    poke(&bench.unit, npu.off.command, npu.field.cmd_clear_irq | npu.field.cmd_run);
    try std.testing.expectEqual(@as(u32, 2), bench.unit.jobs);
    try std.testing.expect(test_peek(&bench.unit, npu.off.status) & npu.field.status_irq != 0);
}

test "reset discards the job state and the interrupt it left standing" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();

    try bench.submit(.{ .op = .copy, .source = 0, .destination = 1, .count = 4, .addend = 0 });
    bench.kick();
    poke(&bench.unit, npu.off.reset, 1);
    try std.testing.expectEqual(@as(u32, 0), test_peek(&bench.unit, npu.off.status));
    try std.testing.expectEqual(@as(usize, 0), bench.unit.dueEvents().len);
}

test "a narrow store keeps the bytes it does not name" {
    var unit = npu.Npu.init();
    poke(&unit, npu.off.qbase, 0x1234_5678);
    unit.write(test_at(npu.off.qbase), 2, 0xBEEF);
    try std.testing.expectEqual(@as(u32, 0x1234_BEEF), test_peek(&unit, npu.off.qbase));
    try std.testing.expectEqual(@as(u32, 0xBEEF), unit.read(test_at(npu.off.qbase), 2));
    try std.testing.expectEqual(@as(u32, 0x1234), unit.read(test_at(npu.off.qbase) + 2, 2));
    try std.testing.expectEqual(@as(u32, 0xEF), unit.read(test_at(npu.off.qbase), 1));
}

test "the window answers only inside itself" {
    var unit = npu.Npu.init();
    unit.write(npu.win_base + npu.win_span, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), unit.read(npu.win_base + npu.win_span, 4));
    try std.testing.expect(unit.quiet());
}

test "the block describes itself to the bus" {
    var unit = npu.Npu.init();
    const block = unit.block();
    try std.testing.expectEqualStrings("NPU", block.name);
    try std.testing.expectEqual(npu.win_base, block.base);
    try std.testing.expectEqual(npu.win_span, block.size);
}

test {
    _ = cmd;
    _ = snapshot;
    _ = timing;
    _ = vela;
}

test "NPU tracks npu_active_cycles and npu_stall_cycles for stand-in jobs, faults, and fromBlock" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    var unit = npu.Npu.init();
    unit.memory = core;

    try std.testing.expectEqual(@as(u64, 0), unit.npu_active_cycles);
    try std.testing.expectEqual(@as(u64, 0), unit.npu_stall_cycles);
    try std.testing.expectEqual(&unit, npu.fromBlock(unit.block()).?);

    // Run a 64-byte stand-in copy job (4 AXI beats active, 2 AXI stall cycles).
    const program = npu.cmd.Command{ .op = .copy, .source = 0, .destination = 1, .count = 64, .addend = 0 };
    const encoded = npu.cmd.encode(program);
    for (encoded, 0..) |w, i| {
        try core.writeWord(stream_at + @as(u32, @intCast(i)) * 4, w);
    }
    unit.write(npu.win_base + npu.off.qbase, 4, stream_at);
    unit.write(npu.win_base + npu.off.qsize, 4, npu.cmd.header.bytes);
    unit.write(npu.win_base + npu.regionAddress(0) - npu.win_base, 4, source_at);
    unit.write(npu.win_base + npu.regionAddress(1) - npu.win_base, 4, source_at + 0x200);
    unit.write(npu.win_base + npu.off.command, 4, npu.field.cmd_run);

    const m = unit.metrics();
    try std.testing.expectEqual(@as(u64, 4), m.npu_active_cycles);
    try std.testing.expectEqual(@as(u64, 2), m.npu_stall_cycles);
}

test {
    _ = metrics_mod;
}

const chip_root = @import("../../root.zig");
const store_memory = @import("../test_store_memory.zig");

const npu = @This();

const test_Guest = store_memory.Guest;

/// The arenas and command stream sit in the top 16 KiB of DTCM, so a walk
/// off the arena's end reaches memory nothing backs.
const arena_base: u32 = chip_root.core.memmap.dtcm_end - arena_size;

const arena_size: u32 = 0x4000;

const stream_at: u32 = arena_base;

const source_at: u32 = arena_base + 0x100;

const destination_at: u32 = arena_base + 0x200;

fn test_at(offset: u32) u32 {
    return npu.win_base + offset;
}

fn poke(unit: *npu.Npu, offset: u32, value: u32) void {
    unit.write(test_at(offset), 4, value);
}

fn test_peek(unit: *npu.Npu, offset: u32) u32 {
    return unit.read(test_at(offset), 4);
}

/// The NPU with guest memory behind it, the way attach() wires it on an
/// RA8P1 run.
const Bench = struct {
    core: test_Guest,
    unit: npu.Npu,

    fn open(self: *Bench) !void {
        self.core = try store_memory.open();
        self.unit = npu.Npu.init();
        self.unit.memory = self.core;
    }

    fn close(self: *Bench) void {
        store_memory.close(self.core);
    }

    /// Point the queue at a stream and give it the two regions it names.
    fn submit(self: *Bench, program: cmd.Command) !void {
        const t_words = cmd.encode(program);
        for (t_words, 0..) |word, index| {
            try self.core.writeWord(stream_at + @as(u32, @intCast(index)) * 4, word);
        }
        poke(&self.unit, npu.off.qbase, stream_at);
        poke(&self.unit, npu.off.qsize, cmd.header.bytes);
        self.unit.write(npu.regionAddress(program.source), 4, source_at);
        self.unit.write(npu.regionAddress(program.destination), 4, destination_at);
    }

    fn kick(self: *Bench) void {
        poke(&self.unit, npu.off.command, npu.field.cmd_run);
    }
};

test "a short 4-byte Vela STOP at the very end of the arena runs without bus fault" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();

    const end_word = arena_base + arena_size - 4;
    try bench.core.writeWord(end_word, 0xFFFF_0000); // NPU_OP_STOP
    poke(&bench.unit, npu.off.qbase, end_word);
    poke(&bench.unit, npu.off.qbase + npu.geometry.hi_offset, 0);
    poke(&bench.unit, npu.off.qsize, 4);
    bench.kick();

    try std.testing.expectEqual(@as(u32, 1), bench.unit.vela.jobs);
    try std.testing.expectEqual(@as(u32, 0), bench.unit.unreachable_memory);
    try std.testing.expect(test_peek(&bench.unit, npu.off.status) & npu.field.status_cmd_end != 0);
}

test {
    _ = peek;
}

test "async_timing exposes STATUS.state busy until tick advances past job cycles" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();
    bench.unit.async_state.enabled = true;

    try bench.core.write(source_at, "async-npu-test!!");
    try bench.submit(.{ .op = .copy, .source = 0, .destination = 1, .count = 16, .addend = 0 });
    bench.kick();

    try std.testing.expectEqual(npu.field.status_state, test_peek(&bench.unit, npu.off.status));
    try std.testing.expectEqual(@as(usize, 0), bench.unit.dueEvents().len);

    bench.unit.tick(1);
    const done_status = test_peek(&bench.unit, npu.off.status);
    try std.testing.expectEqual(@as(u32, 0), done_status & npu.field.status_state);
    try std.testing.expect(done_status & npu.field.status_cmd_end != 0);
    try std.testing.expect(done_status & npu.field.status_irq != 0);
    try std.testing.expectEqual(@as(usize, 1), bench.unit.dueEvents().len);
}

test "power_gate holds NPU in status_reset and blocks execution while disabled" {
    const Gate = struct {
        on: bool = false,
        fn enabled(ctx: *const anyopaque) bool {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            return self.on;
        }
    };
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();
    var gate: Gate = .{ .on = false };
    bench.unit.power_gate = .{ .context = &gate, .enabledFn = Gate.enabled };

    try bench.core.write(source_at, "gate");
    try bench.submit(.{ .op = .copy, .source = 0, .destination = 1, .count = 4, .addend = 0 });
    try std.testing.expectEqual(npu.field.status_reset, test_peek(&bench.unit, npu.off.status));
    bench.kick();
    try std.testing.expectEqual(@as(u32, 0), bench.unit.jobs);

    gate.on = true;
    bench.kick();
    try std.testing.expectEqual(@as(u32, 1), bench.unit.jobs);
    try std.testing.expect(test_peek(&bench.unit, npu.off.status) & npu.field.status_cmd_end != 0);
}
