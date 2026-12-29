//! The Zig core: a register file, the bus it fetches through, and the
//! fetch-decode-execute step.

const hint = @import("ops/hint.zig");
const StackPointers = @import("stack_pointers.zig").StackPointers;

const block_cache = @import("block/cache.zig");
const block_run = @import("block/run.zig");
const bus = @import("bus.zig");
const cond = @import("cond.zig");
const decode = @import("decode/decode.zig");
const decode_cache = @import("decode/cache.zig");
const divide = @import("ops/divide.zig");
const it_state = @import("it_state.zig");
const regs_mod = @import("regs.zig");
const reset_mod = @import("reset.zig");

/// What step() does with a nonzero EPSR.ECI (RA8EMU-453).
const banked_mod = @import("../banked.zig");
const count_mod = @import("count.zig");
pub const counted = @import("counted/counted.zig");
pub const eci_gate = @import("eci_gate.zig");
const exception = @import("exception/all.zig");
pub const fixed_trip = @import("fixed_trip.zig");
const fp_state = @import("fpu/state.zig");
const Instr = @import("instr.zig").Instr;
const memory_store = @import("memory/store.zig");
const memory_tlb = @import("memory/tlb.zig");
const mpu_check = @import("mpu_check.zig");
const op_mod = @import("op.zig");
const sysreg = @import("sysreg.zig");
pub const trip_decode = @import("trip_decode.zig");
const Until = @import("../until.zig").Until;

/// Public so its tests reach it without a root export.
pub const attribution = @import("attribution.zig");
pub const bti = @import("bti.zig");
pub const data_gate = @import("data_gate.zig");
pub const sau_source = @import("sau_source.zig");
pub const systick_cut = @import("systick_cut.zig");
pub const tt_mpu = @import("tt_mpu.zig");

/// Why `run` or `step` stopped.
pub const Stop = union(enum) {
    /// Ran every instruction it was asked to.
    count,
    /// No group in the decode table knows this encoding; PC stays on it.
    unknown: Instr,
    /// EPSR.T is clear and the INVSTATE UsageFault locked up or failed to stack.
    invalid_state: u32,
    /// Fetch or data access reached unmapped memory; PC stays on it.
    bus_fault: u32,
    /// Illegal EXC_RETURN or contradictory frame whose INVPC UsageFault locked up.
    invalid_return: u32,
    /// Unaligned access whose UNALIGNED UsageFault locked up; PC stays on it.
    unaligned: u32,
    /// BKPT halted for debugger (DHCSR.C_DEBUGEN) or escalated HardFault locked up.
    breakpoint: u32,
    /// Instruction crossed MSPLIM/PSPLIM and STKOF UsageFault locked up.
    stack_overflow: u32,
};

/// Asked before each instruction: src/chip/core/cpu/fetch_guard.zig.
pub const FetchGuard = @import("fetch_guard.zig").FetchGuard;

/// A listener called once for each instruction that retires.
pub const RetireListener = struct {
    context: *anyopaque,
    instructionFn: *const fn (context: *anyopaque, address: u32) void,

    pub fn instruction(self: RetireListener, address: u32) void {
        self.instructionFn(self.context, address);
    }
};

pub const Cpu = struct {
    regs: regs_mod.Regs = .{},
    bus: bus.Bus,
    fp: fp_state.State = .{},
    retired: u64 = 0,
    slots: u64 = 0,
    idle_cycles: u64 = 0,
    metrics_epoch: u64 = 0,
    sync_entries: u64 = 0,
    retire_listener: ?RetireListener = null,
    fetch_guard: ?FetchGuard = null,
    /// Vector table base from reset, used when nothing answers at VTOR.
    vtor: u32 = 0,
    /// Exception raised by the current instruction (SVC), taken on retire.
    raised: ?exception.entry.Number = null,
    /// The exceptions the core is inside.
    active: exception.active.Active = .{},
    /// Pending exception source polled before each step; null means none.
    source: ?exception.source.Source = null,
    /// Board poll shortcut stirred at each `run` start.
    quiet: ?*exception.quiet_source.QuietSource = null,
    /// Latched when a store arms SysTick to end the stretch (RA8EMU-464).
    cut: ?*systick_cut.Cut = null,
    until: ?*Until = null,
    decoded: ?*decode_cache.DecodeCache = null,
    /// Formed blocks (RA8EMU-405, RA8EMU-1418); null decodes every step.
    blocks: ?*block_cache.BlockCache = null,
    exclusive: ?u32 = null,
    /// Other Security state's banked registers for _NS MRS/MSR.
    banked: banked_mod.Banked = .{},
    /// Set while taking Non-secure SysTick or PendSV (RA8EMU-438).
    entering_non_secure: bool = false,
    attribution: ?attribution.Attribution = null,
    secure_faults: u32 = 0,
    /// MPU check armed around each instruction's accesses; null checks nothing.
    mpu: ?*mpu_check.Check = null,
    /// Event register for WFE/SEV and exception entry/return.
    event: bool = false,
    event_sender: ?hint.EventSender = null,
    /// True after first reset; subsequent resets perform a warm reboot.
    booted: bool = false,
    waiting: ?exception.sleep.Wait = null,
    /// Architecture profile implemented by this core (RA8EMU-233).
    profile: decode.profile.Profile = decode.profile.Profile.m85,
    trip: fixed_trip.Watch = .{},

    pub fn reset(self: *Cpu, vtor: u32) bus.Error!void {
        try reset_mod.cpu(self, vtor);
    }

    /// Attach a fast-path TLB wrapper for aligned unguarded DTCM/SRAM/MRAM.
    pub fn attachFastTlb(
        self: *Cpu,
        fast: *memory_tlb.FastBus,
        store: *memory_store.Store,
        watch_active: ?*const bool,
    ) void {
        const mpu_armed = if (self.mpu) |m| &m.armed else null;
        fast.* = memory_tlb.FastBus.init(self.bus, store, .cpu0, mpu_armed, watch_active);
        self.bus = fast.view();
    }

    pub fn detachFastTlb(self: *Cpu, fast: *const memory_tlb.FastBus) void {
        self.bus = fast.inner;
    }

    inline fn fetchDecoded(self: *Cpu, address: u32) bus.Error!Fetched {
        if (self.blocks) |cache| if (cache.next(self.bus, self.profile, address)) |kept| {
            return .{ .instr = kept.instr, .found = kept.hit, .is_divide = kept.is_divide };
        };
        return self.fetchSlow(address);
    }

    fn fetchSlow(self: *Cpu, address: u32) bus.Error!Fetched {
        const instr = try Instr.fetch(self.bus, address);
        const found = if (self.decoded) |cache|
            cache.findFor(self.profile, instr)
        else
            decode.decodeFor(self.profile, instr);
        const is_div = instr.size == 4 and divide.group.decode(instr) != null;
        return .{ .instr = instr, .found = found, .is_divide = is_div };
    }

    pub fn step(self: *Cpu) ?Stop {
        const before = self.retired;
        if (self.execute()) |stopped| return stopped;
        self.slots += 1;
        if (self.retired == before) self.sync_entries += 1;
        return null;
    }

    fn execute(self: *Cpu) ?Stop {
        const address = self.regs.pc;
        if (self.regs.xpsr & regs_mod.xpsr_bits.thumb == 0) {
            return self.usageFault(.invstate, address, .{ .invalid_state = address });
        }
        if (self.fetchBlocked(address)) return self.fetchRefused(address);
        const fetched = self.fetchDecoded(address) catch return self.fetchBusFault(address);
        const instr = fetched.instr;
        if (instr.size == 4 and self.fetchBlocked(address +% 2)) return self.fetchRefused(address);
        if (self.checkAttribution(address, instr)) |stopped| return stopped;
        const it = it_state.get(self.regs.xpsr);
        const runs = isBkpt(instr) or it == 0 or !it_state.active(it) or
            cond.passed(it_state.condition(it), self.regs.xpsr);
        if (self.preExecFault(address, instr, it, runs, fetched)) |stopped| return stopped;
        self.regs.pc = address +% instr.size;
        if (self.runIfActive(runs, address, instr, fetched.found)) |stopped| return stopped;
        if (it != 0 and it_state.active(it)) self.regs.xpsr = it_state.put(self.regs.xpsr, it_state.advance(it));
        if (self.finishIfPending(address)) |stopped| return stopped;
        self.retired += 1;
        if (self.retire_listener) |listener| listener.instruction(address);
        return null;
    }

    inline fn isBkpt(instr: Instr) bool {
        return instr.size == 2 and instr.hw1 & 0xFF00 == 0xBE00;
    }
    inline fn fetchBlocked(self: *const Cpu, address: u32) bool {
        const m = self.mpu orelse return false;
        return m.activeOn() and m.refusesFetch(address, sysreg.privileged(&self.regs), self.boosted());
    }

    inline fn checkAttribution(self: *Cpu, address: u32, instr: Instr) ??Stop {
        return if (self.attribution == null) null else self.checkAttributionSlow(address, instr);
    }

    fn checkAttributionSlow(self: *Cpu, address: u32, instr: Instr) ??Stop {
        if (self.banked.current == .non_secure and attribution.refusesEntry(self.attribution, instr)) {
            return self.secureFault(.invep, address, 0, .{ .invalid_state = address });
        }
        if (self.banked.current == .secure and attribution.refusesTransitionInstr(self.attribution, instr)) {
            return self.secureFault(.invtran, address, 0, .{ .invalid_state = address });
        }
        return null;
    }

    inline fn preExecFault(self: *Cpu, address: u32, instr: Instr, it: u8, runs: bool, fetched: Fetched) ??Stop {
        if (runs and self.btiRefuses(instr)) return self.usageFault(.invstate, address, .{ .invalid_state = address });
        const found = fetched.found;
        if (found == null and runs) return self.unknownEncoding(address, instr);
        if (it != 0 and found != null) if (self.applyEci(address, it, found.?.eci)) |done| return done;
        if (runs and fetched.is_divide and divide.traps(self, instr)) {
            return self.usageFault(.divbyzero, address, .{ .unknown = instr });
        }
        return null;
    }

    inline fn btiRefuses(self: *const Cpu, instr: Instr) bool {
        return self.regs.xpsr & regs_mod.xpsr_bits.bti != 0 and
            bti.enabled(&self.regs, self.profile.pacbti) and !bti.allowed(instr);
    }

    fn unknownEncoding(self: *Cpu, address: u32, instr: Instr) ?Stop {
        if (decode.refused(self.profile, instr)) return self.usageFault(.undefinstr, address, .{ .unknown = instr });
        return .{ .unknown = instr };
    }

    fn applyEci(self: *Cpu, address: u32, it: u8, eci: op_mod.Eci) ??Stop {
        return switch (eci_gate.action(it, eci)) {
            .run => null,
            .fault => self.usageFault(.invstate, address, .{ .invalid_state = address }),
            .restart => blk: {
                self.regs.xpsr = it_state.put(self.regs.xpsr, 0);
                break :blk null;
            },
        };
    }

    inline fn runIfActive(self: *Cpu, runs: bool, address: u32, instr: Instr, hit: ?decode.Hit) ??Stop {
        if (!runs) return null;
        const lim = (self.regs.msplim | self.regs.psplim | self.banked.other.msplim | self.banked.other.psplim) != 0;
        const before = if (lim) StackPointers.read(self) else undefined;
        const armed_mpu = self.armMpu();
        self.armGate(true);
        const ran = hit.?.exec(self, instr);
        self.armGate(false);
        if (armed_mpu) self.mpu.?.disarm();
        ran catch |err| {
            self.regs.pc = address;
            return self.executionFault(err, address, instr);
        };
        if (lim and before.overrun(self)) {
            before.restore(self);
            self.regs.pc = address;
            return self.usageFault(.stkof, address, .{ .stack_overflow = address });
        }
        return null;
    }

    inline fn armMpu(self: *Cpu) bool {
        const m = self.mpu orelse return false;
        if (!m.activeOn()) return false;
        m.arm(sysreg.privileged(&self.regs), self.boosted());
        return true;
    }

    pub inline fn finishIfPending(self: *Cpu, address: u32) ?Stop {
        const idle = self.regs.exc_return == null and self.regs.fnc_return == null and self.raised == null;
        return if (idle) null else self.finish(address);
    }

    /// Restore fault dispatch after an instruction fails; the caller has restored PC.
    fn executionFault(self: *Cpu, err: anyerror, address: u32, instr: Instr) ?Stop {
        return switch (err) {
            error.Unaligned => self.usageFault(.unaligned, address, .{ .unaligned = address }),
            error.Undefined => self.usageFault(.undefinstr, address, .{ .unknown = instr }),
            error.Breakpoint => self.breakpoint(address),
            error.StackOverflow => self.usageFault(.stkof, address, .{ .stack_overflow = address }),
            error.InvalidState => self.usageFault(.invstate, address, .{ .invalid_state = address }),
            error.InvalidEntry => self.secureFault(.invep, address, 0, .{ .invalid_state = address }),
            error.NoCoprocessor => self.usageFault(.nocp, address, .{ .unknown = instr }),
            error.LazyStateError => self.secureFault(.lserr, address, 0, .{ .invalid_state = address }),
            error.LazyMemManage, error.LazyBusFault => |e| exception.lazy_fault.orStop(self, e, address),
            error.LazyPreserveError => self.secureFault(.lsperr, address, self.fp.context.fpcar, .{
                .invalid_state = address,
            }),
            error.SecurityViolation => self.secureFault(.auviol, address, self.bus.gate.?.refused, .{
                .bus_fault = address,
            }),
            else => self.refusedOr(address),
        };
    }

    /// Post-retire exception return or raised exception (SVC).
    fn finish(self: *Cpu, address: u32) ?Stop {
        if (self.regs.exc_return) |value| {
            self.regs.exc_return = null;
            if (self.finishExcReturn(value, address)) |stopped| return stopped;
        }
        if (self.regs.fnc_return) |_| {
            self.regs.fnc_return = null;
            if (self.finishFncReturn(address)) |stopped| return stopped;
        }
        if (self.raised) |number| {
            self.raised = null;
            exception.dispatch.supervisorCall(self, number, self.regs.pc) catch return .{ .bus_fault = address };
        }
        return null;
    }
    fn finishExcReturn(self: *Cpu, value: u32, address: u32) ?Stop {
        exception.ret.from(self, value) catch |err| return switch (err) {
            error.InvalidReturn => {
                exception.fault.invalidReturn(self, value) catch return .{ .invalid_return = address };
                return null;
            },
            error.Integrity => self.chainedSecure(exception.secure.invalidIntegrity, value, address),
            error.SecureReturn => self.chainedSecure(exception.secure.invalidReturn, value, address),
            error.MemManageUnstack => self.derivedUnstack(.munstkerr, value, address),
            error.BusUnstack => self.derivedUnstack(.unstkerr, value, address),
            else => .{ .bus_fault = address },
        };
        exception.dispatch.left(self) catch return .{ .bus_fault = address };
        return null;
    }
    fn finishFncReturn(self: *Cpu, address: u32) ?Stop {
        exception.fnc_return.from(self) catch |err| return switch (err) {
            error.InconsistentFrame => self.usageFault(.invpc, address, .{ .invalid_return = address }),
            else => .{ .bus_fault = address },
        };
        return null;
    }
    fn derivedUnstack(self: *Cpu, cause: exception.fault.Cause, value: u32, address: u32) ?Stop {
        exception.fault.unstack(self, cause, value) catch return .{ .bus_fault = address };
        return null;
    }
    fn usageFault(self: *Cpu, cause: exception.fault.Cause, address: u32, otherwise: Stop) ?Stop {
        exception.fault.usage(self, cause, address) catch return otherwise;
        return null;
    }
    fn refusedOr(self: *Cpu, address: u32) ?Stop {
        exception.bus_fault.refused(self, address) catch return .{ .bus_fault = address };
        return null;
    }
    fn fetchBusFault(self: *Cpu, address: u32) ?Stop {
        return exception.bus_fault.instructionOrStop(self, address);
    }
    fn fetchRefused(self: *Cpu, address: u32) ?Stop {
        exception.mem_manage.instruction(self, address) catch return .{ .bus_fault = address };
        return null;
    }
    pub fn boosted(self: *const Cpu) bool {
        return self.regs.faultmask != 0 or exception.fault.inHardFaultOrNmi(self);
    }
    fn secureFault(self: *Cpu, cause: exception.secure.Cause, address: u32, sfar: u32, otherwise: Stop) ?Stop {
        exception.secure.raise(self, cause, address, sfar) catch return otherwise;
        self.secure_faults +%= 1;
        return null;
    }
    const SecureChain = *const fn (*Cpu, u32) exception.secure.Error!void;
    fn chainedSecure(self: *Cpu, chain: SecureChain, value: u32, address: u32) ?Stop {
        chain(self, value) catch return .{ .invalid_return = address };
        self.secure_faults +%= 1;
        return null;
    }
    fn armGate(self: *Cpu, on: bool) void {
        if (self.bus.gate) |gate| gate.armed = on;
    }

    fn breakpoint(self: *Cpu, address: u32) ?Stop {
        const taken = exception.debug_event.breakpoint(self, address) catch return .{ .breakpoint = address };
        return if (taken) null else .{ .breakpoint = address };
    }

    pub fn takeDivideFault(self: *Cpu, address: u32, instr: Instr) ?Stop {
        return self.usageFault(.divbyzero, address, .{ .unknown = instr });
    }
    pub fn takeExecFault(self: *Cpu, err: anyerror, address: u32, instr: Instr) ?Stop {
        return self.executionFault(err, address, instr);
    }
    pub fn takeStackFault(self: *Cpu, address: u32) ?Stop {
        return self.usageFault(.stkof, address, .{ .stack_overflow = address });
    }
    pub fn run(self: *Cpu, count: u64) Stop {
        if (block_run.canRun(self)) return block_run.run(self, count, null);
        return count_mod.run(self, count, null);
    }

    pub fn runToCount(self: *Cpu, count: u64, target: u64) Stop {
        if (self.slots < target and block_run.canRun(self)) return block_run.run(self, count, target);
        return count_mod.run(self, count, target);
    }
};

const Fetched = struct { instr: Instr, found: ?decode.Hit, is_divide: bool = false };

test "a run goes through the nops and stops on the first unknown encoding" {
    var image: Image = .{ .bytes = &boots_to_udf };
    var cpu: Cpu = .{ .bus = image.view() };
    try cpu.reset(0);
    const stopped = cpu.run(100);
    try std.testing.expectEqual(@as(u32, 0x0E), stopped.unknown.address);
    try std.testing.expectEqual(@as(u16, 0xBA80), stopped.unknown.hw1);
    try std.testing.expectEqual(@as(u32, 0x0E), cpu.regs.pc);
    try std.testing.expectEqual(@as(u64, 2), cpu.retired);
}

test "a run stops after the count it was given" {
    var image: Image = .{ .bytes = &boots_to_udf };
    var cpu: Cpu = .{ .bus = image.view() };
    try cpu.reset(0);
    try std.testing.expectEqual(.count, std.meta.activeTag(cpu.run(1)));
    try std.testing.expectEqual(@as(u32, 0x0A), cpu.regs.pc);
}

test "a clear T bit stops before the fetch" {
    var image: Image = .{ .bytes = &boots_to_udf };
    var cpu: Cpu = .{ .bus = image.view() };
    try cpu.reset(0);
    cpu.regs.xpsr = 0;
    try std.testing.expectEqual(@as(u32, 0x08), cpu.run(1).invalid_state);
}

test "running off the end of memory is a bus fault on the fetch" {
    var image: Image = .{ .bytes = &boots_to_udf };
    var cpu: Cpu = .{ .bus = image.view() };
    cpu.regs.xpsr = test_regs.xpsr_bits.thumb;
    cpu.regs.pc = 0x10;
    try std.testing.expectEqual(@as(u32, 0x10), cpu.run(1).bus_fault);
}

fn programWord(ram: chip_root.core.cpu.memory.guest.Guest, address: u32, value: u32) !void {
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, value, .little);
    try ram.program(address, &buf);
}

fn programHalf(ram: chip_root.core.cpu.memory.guest.Guest, address: u32, value: u16) !void {
    var buf: [2]u8 = undefined;
    std.mem.writeInt(u16, &buf, value, .little);
    try ram.program(address, &buf);
}

test "Cortex-M55 core executes Armv8.1-M/PAC hints, reads M55 IDs, and faults PACG" {
    const BoardBus = chip_root.core.cpu.board_bus.BoardBus;
    const Guest = chip_root.core.cpu.memory.guest.Guest;
    const GuestBus = chip_root.core.cpu.memory.guest.bus.GuestBus;
    const Store = chip_root.core.cpu.memory.store.Store;
    const core_mod = chip_root.core.machine.core;
    const cpuid = chip_root.periph.cpuid;
    const id_regs = chip_root.periph.id_regs;
    const memmap = chip_root.core.memmap;
    const registry = chip_root.periph.registry;

    const m55 = core_mod.cortexM55(.{ .security = true, .fpu = .double, .systicks = 2 });
    var store = try Store.init(null);
    defer store.deinit();
    const ram: Guest = .{ .store = &store };
    try cpuid.prime(ram.asInitiator(.none), m55.cpuid);
    var periph = registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var board: BoardBus = .{
        .memory = GuestBus.of(&ram, false),
        .periph = &periph,
        .scs = .{
            .config = m55.scs,
            .systicks = m55.systicks,
            .has_security = m55.security,
            .dwt_numcomp = m55.dwtComparators(),
            .fpb_wired = true,
            .id = m55.idBank(),
        },
    };
    const base = memmap.mram_base;
    try programWord(ram, base + 0x00, memmap.sram_base + 0x1000);
    try programWord(ram, base + 0x04, base + 0x81);
    try programWord(ram, base + 0x18, base + 0x101); // UsageFault handler
    try board.view().writeWord(0xE000_EDF0, 1); // DHCSR.C_DEBUGEN so BKPT halts
    try board.view().writeWord(memmap.scb.shcsr, 1 << 18); // USGFAULTENA
    // base+0x80: pac, pacbti, aut, bti, csel r1, r0, r2, eq, pacg r2, r1, r3 (UsageFault)
    const code = [_]u16{
        0xF3AF, 0x801D, 0xF3AF, 0x800D, 0xF3AF, 0x802D, 0xF3AF, 0x800F,
        0xEA50, 0x8102, 0xFB61, 0xF203,
    };
    for (code, 0..) |hw, i| {
        try programHalf(ram, base + 0x80 + @as(u32, @intCast(i * 2)), hw);
    }
    try programHalf(ram, base + 0x100, 0xBE00); // BKPT in UsageFault

    var cpu: Cpu = .{ .bus = board.view(), .profile = m55.profile };
    try cpu.reset(base);
    cpu.regs.set(0, 10);
    cpu.regs.set(1, 20);
    cpu.regs.set(2, 30);
    cpu.regs.set(12, 0x5555_6666);
    _ = cpu.run(6); // pac..bti NOPs, csel, then pacg -> UsageFault -> BKPT
    try std.testing.expectEqual(@as(u32, 0x5555_6666), cpu.regs.get(12));
    try std.testing.expectEqual(@as(u32, 30), cpu.regs.get(1)); // EQ was false so r1 = r2 (CSEL)
    try std.testing.expectEqual(base + 0x100, cpu.regs.pc);
    try std.testing.expect(try board.view().readWord(memmap.scb.cfsr) & (1 << 16) != 0);
    try std.testing.expectEqual(@as(u32, 0x411F_D221), try board.view().readWord(cpuid.address));
    try std.testing.expectEqual(@as(u32, 0), try board.view().readWord(id_regs.addr.id_isar5));
    try std.testing.expectEqual(@as(u32, 0x1011_0221), try board.view().readWord(id_regs.addr.mvfr0));
    try std.testing.expectEqual(@as(u32, 0x1210_0211), try board.view().readWord(id_regs.addr.mvfr1));
    try std.testing.expectEqual(@as(u32, 0x4000_0000), try board.view().readWord(memmap.dwt.ctrl));

    // Soft reset clears CONTROL and preserves architectural M55 ID registers.
    try cpu.reset(base);
    try std.testing.expectEqual(@as(u32, 0), try board.view().readWord(id_regs.addr.id_isar5));
    try std.testing.expectEqual(@as(u32, 0x411F_D221), try board.view().readWord(cpuid.address));
}

test "Cortex-M55 runs LOB and MVE integer while checking FPB/DWT/PRIO config" {
    const BoardBus = chip_root.core.cpu.board_bus.BoardBus;
    const Guest = chip_root.core.cpu.memory.guest.Guest;
    const GuestBus = chip_root.core.cpu.memory.guest.bus.GuestBus;
    const Store = chip_root.core.cpu.memory.store.Store;
    const core_mod = chip_root.core.machine.core;
    const dwt = chip_root.periph.dwt;
    const fpb = chip_root.periph.fpb;
    const memmap = chip_root.core.memmap;
    const registry = chip_root.periph.registry;

    const hx_core = core_mod.cortexM55(.{
        .security = true,
        .fpu = .single,
        .fp16 = true,
        .mve = true,
        .mve_fp = true,
        .lob = true,
        .systicks = 2,
        .scs = .{ .prio_bits = 3, .dwt_comparators = 4, .fpb_code = 8 },
    });
    var store = try Store.init(null);
    defer store.deinit();
    const ram: Guest = .{ .store = &store };
    var periph = registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var board: BoardBus = .{
        .memory = GuestBus.of(&ram, false),
        .periph = &periph,
        .scs = .{
            .config = hx_core.scs,
            .systicks = hx_core.systicks,
            .has_security = hx_core.security,
            .dwt_numcomp = hx_core.dwtComparators(),
            .fpb_wired = true,
            .id = hx_core.idBank(),
        },
    };
    const base = memmap.mram_base;
    try programWord(ram, base + 0x00, memmap.sram_base + 0x1000);
    try programWord(ram, base + 0x04, base + 0x81);
    try board.view().writeWord(0xE000_EDF0, 1); // DHCSR.C_DEBUGEN
    // base+0x80: dls lr, r0 (0xF040 0xE001); 0x84: adds r1, #1 (0x3101);
    // base+0x86: le lr, base+0x84 (0xF00F 0xC803 -> end=0x8A, -6=0x84);
    // base+0x8A: vadd.i32 q0, q1, q2 (0xEF22 0x0844); 0x8E: bkpt (0xBE00)
    const code = [_]u16{ 0xF040, 0xE001, 0x3101, 0xF00F, 0xC803, 0xEF22, 0x0844, 0xBE00 };
    for (code, 0..) |hw, i| {
        try programHalf(ram, base + 0x80 + @as(u32, @intCast(i * 2)), hw);
    }

    var cpu: Cpu = .{ .bus = board.view(), .profile = hx_core.profile };
    try cpu.reset(base);
    cpu.fp.cpacr = 0x00F0_0000;
    cpu.regs.set(0, 3);
    cpu.regs.set(1, 0);
    cpu.fp.bank.writeS(4, 10);
    cpu.fp.bank.writeS(8, 32);
    try std.testing.expectEqual(.breakpoint, std.meta.activeTag(cpu.run(12)));
    try std.testing.expectEqual(@as(u32, 3), cpu.regs.get(1));
    try std.testing.expectEqual(@as(u32, 42), cpu.fp.bank.readS(0));
    try std.testing.expectEqual(fpb.ctrlReset(hx_core.scs.fpb_code), try board.view().readWord(fpb.base));
    try std.testing.expectEqual(@as(u32, 0x4000_0000), try board.view().readWord(dwt.base));
    try std.testing.expectEqual(@as(u32, 0x1011_0021), try board.view().readWord(chip_root.periph.id_regs.addr.mvfr0));
}

test "Cpu with attachFastTlb and BlockCache executes DTCM/SRAM workload cleanly" {
    const BlockCache = chip_root.core.cpu.block_cache.BlockCache;
    const BoardBus = chip_root.core.cpu.board_bus.BoardBus;
    const Guest = chip_root.core.cpu.memory.guest.Guest;
    const GuestBus = chip_root.core.cpu.memory.guest.bus.GuestBus;
    const memmap = chip_root.core.memmap;
    const registry = chip_root.periph.registry;

    var store = try memory_store.Store.init(null);
    defer store.deinit();
    const ram: Guest = .{ .store = &store };
    var periph = registry.Bus.init(std.testing.allocator);
    defer periph.deinit();
    var board: BoardBus = .{ .memory = GuestBus.of(&ram, false), .periph = &periph };

    const cache = try std.testing.allocator.create(BlockCache);
    defer std.testing.allocator.destroy(cache);
    cache.init();
    try store.fanMut().attach(&cache.lines);
    defer store.fanMut().detach(&cache.lines);

    const base = memmap.mram_base;
    try programWord(ram, base + 0x00, memmap.dtcm_base + 0x2000);
    try programWord(ram, base + 0x04, base + 0x81);
    try board.view().writeWord(0xE000_EDF0, 1); // DHCSR.C_DEBUGEN
    // str r0, [r1, #0]; ldr r2, [r1, #0]; str r2, [r3, #0]; bkpt #0
    const code = [_]u16{ 0x6008, 0x680A, 0x601A, 0xBE00 };
    for (code, 0..) |hw, i| {
        try programHalf(ram, base + 0x80 + @as(u32, @intCast(i * 2)), hw);
    }

    var cpu: Cpu = .{ .bus = board.view(), .blocks = cache };
    var fast_bus: memory_tlb.FastBus = undefined;
    cpu.attachFastTlb(&fast_bus, &store, null);
    defer cpu.detachFastTlb(&fast_bus);
    try cpu.reset(base);
    cpu.regs.set(0, 0x1357_2468);
    cpu.regs.set(1, memmap.dtcm_base + 0x100);
    cpu.regs.set(3, memmap.sram_base + 0x100);
    try std.testing.expectEqual(.breakpoint, std.meta.activeTag(cpu.run(8)));
    try std.testing.expectEqual(@as(u32, 0x1357_2468), try ram.readWord(memmap.dtcm_base + 0x100));
    try std.testing.expectEqual(@as(u32, 0x1357_2468), try ram.readWord(memmap.sram_base + 0x100));
    try std.testing.expect(fast_bus.tlb.hits > 0);
}

test {
    _ = attribution;
    _ = block_run;
    _ = bti;
    _ = count_mod;
    _ = counted;
    _ = data_gate;
    _ = decode_cache;
    _ = divide;
    _ = eci_gate;
    _ = fixed_trip;
    _ = fp_state;
    _ = hint;
    _ = systick_cut;
    _ = trip_decode;
    _ = tt_mpu;
}

const std = @import("std");

const chip_root = @import("../../root.zig");

const test_bus = chip_root.core.cpu.bus;

const test_regs = chip_root.core.cpu.regs;

/// A little image at address 0: a vector table, then code at 0x08.
const Image = struct {
    bytes: []const u8,

    fn view(self: *Image) test_bus.Bus {
        return .{ .ctx = self, .vtable = &.{ .read = read, .write = write } };
    }

    fn read(ctx: *anyopaque, address: u32, into: []u8) test_bus.Error!void {
        const self: *Image = @ptrCast(@alignCast(ctx));
        if (address + into.len > self.bytes.len) return test_bus.Error.Unmapped;
        @memcpy(into, self.bytes[address..][0..into.len]);
    }

    fn write(ctx: *anyopaque, address: u32, from: []const u8) test_bus.Error!void {
        _ = .{ ctx, address, from };
        return test_bus.Error.Unmapped;
    }
};

// sp 0x20001000, reset 0x09 ; bf00 nop ; f3af 8000 nop.w ; ba80 (unallocated)
const boots_to_udf = [_]u8{
    0x00, 0x10, 0x00, 0x20, 0x09, 0x00, 0x00, 0x00,
    0x00, 0xBF, 0xAF, 0xF3, 0x00, 0x80, 0x80, 0xBA,
};

test "BKPT executes unconditionally even inside a false IT block" {
    // sp 0x20001000, reset 0x09 ; bf18 (IT NE) ; be00 (BKPT #0) ; bf00 (NOP)
    const bytes = [_]u8{
        0x00, 0x10, 0x00, 0x20, 0x09, 0x00, 0x00, 0x00,
        0x18, 0xBF, 0x00, 0xBE, 0x00, 0xBF,
    };
    var image: Image = .{ .bytes = &bytes };
    var cpu: Cpu = .{ .bus = image.view() };
    try cpu.reset(0);
    cpu.regs.xpsr |= 1 << 30; // Z = 1, so NE is false
    try std.testing.expectEqual(@as(?Stop, null), cpu.step()); // IT NE
    try std.testing.expectEqual(@as(?Stop, .{ .breakpoint = 0x0A }), cpu.step()); // BKPT #0
}
