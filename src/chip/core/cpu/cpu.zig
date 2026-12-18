//! The Zig core: a register file, the bus it fetches through, and the
//! fetch-decode-execute step.

const hint = @import("ops/hint.zig");
const StackPointers = @import("stack_pointers.zig").StackPointers;

const block_cache = @import("block/cache.zig");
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
const mpu_check = @import("mpu_check.zig");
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
    /// No group in the decode table knows this encoding. The PC is left on
    /// it and nothing has changed.
    unknown: Instr,
    /// EPSR.T is clear at this address and the INVSTATE UsageFault it raises
    /// locked up or could not be stacked.
    invalid_state: u32,
    /// The fetch at this address, or an access the instruction there made,
    /// reached memory nothing answers for. The PC is left on it.
    bus_fault: u32,
    /// The instruction at this address branched to an EXC_RETURN value the
    /// core cannot honour, or to one whose stacked frame contradicts it, and
    /// the INVPC UsageFault it raises locked up or could not be taken.
    invalid_return: u32,
    /// The instruction at this address made an unaligned access and the
    /// UNALIGNED UsageFault it raises locked up or could not be stacked. The
    /// PC is left on it.
    unaligned: u32,
    /// A BKPT at this address halted the core for an attached debugger
    /// (DHCSR.C_DEBUGEN), or the HardFault it escalated to locked up. The PC
    /// is left on it.
    breakpoint: u32,
    /// The instruction crossed MSPLIM or PSPLIM and its STKOF UsageFault
    /// locked up or could not be stacked.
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
    /// S0-S31/D0-D15 and FPSCR, for the FPU groups (RA8EMU-26).
    fp: fp_state.State = .{},
    /// Cumulative instruction retirements; warm reset preserves them.
    retired: u64 = 0,
    /// Architectural slots, including synchronous entries, across warm reset.
    slots: u64 = 0,
    /// Virtual cycles spent asleep without executing an architectural slot.
    idle_cycles: u64 = 0,
    metrics_epoch: u64 = 0,
    /// Slots which entered a synchronous exception without retiring.
    sync_entries: u64 = 0,
    /// Optional observer for each retired instruction (profiling/debugging).
    retire_listener: ?RetireListener = null,
    /// Optional check before each instruction; a held one ends the stretch.
    fetch_guard: ?FetchGuard = null,
    /// The vector table the core reset from, for exception entry while
    /// nothing answers at VTOR.
    vtor: u32 = 0,
    /// An exception the instruction just executed raises (SVC), taken once
    /// it retires.
    raised: ?exception.entry.Number = null,
    /// The exceptions the core is inside.
    active: exception.active.Active = .{},
    /// What is pending, asked before each instruction `run` executes. Null
    /// runs with no asynchronous exceptions, as a lockstep step does.
    source: ?exception.source.Source = null,
    /// The poll shortcut `source` and `bus` go through on the board, stirred
    /// as each `run` starts because the board moves between stretches.
    quiet: ?*exception.quiet_source.QuietSource = null,
    /// Latched by a store that arms SysTick; `run` ends the stretch after
    /// the instruction that made it (RA8EMU-464). Null never cuts.
    cut: ?*systick_cut.Cut = null,
    /// Stops after the instruction that completes a requested console line.
    until: ?*Until = null,
    /// Decodes kept per address on the board; null decodes every step.
    decoded: ?*decode_cache.DecodeCache = null,
    /// Formed blocks, under `--blocks` (RA8EMU-405); null fetches and
    /// decodes every step.
    blocks: ?*block_cache.BlockCache = null,
    /// The local exclusive monitor: the address a load-exclusive tagged.
    exclusive: ?u32 = null,
    /// The other Security state's banked registers, which Secure code reaches
    /// through the _NS forms of MRS and MSR.
    banked: banked_mod.Banked = .{},
    /// Set while a SysTick or PendSV from the Non-secure copy is being
    /// taken, so it goes to Non-secure state (RA8EMU-438).
    entering_non_secure: bool = false,
    /// Which security state an address belongs to; null means all Secure.
    attribution: ?attribution.Attribution = null,
    /// How many SecureFaults this core has taken.
    secure_faults: u32 = 0,
    /// The MPU check the board bus asks during an instruction's own accesses;
    /// null checks nothing.
    mpu: ?*mpu_check.Check = null,
    /// The event register WFE waits on: set by SEV and by exception entry
    /// and return, cleared by a WFE that finds it set.
    event: bool = false,
    /// Embedding wiring for SEV broadcast; excluded from architectural state.
    event_sender: ?hint.EventSender = null,
    /// Whether reset has run. The first one keeps the SCS configuration the
    /// board seeded; every later one is a warm reboot that clears it.
    booted: bool = false,
    /// What a WFI or WFE left the core waiting for, or null while it runs.
    waiting: ?exception.sleep.Wait = null,
    /// Which encodings this core implements: an M85's unless the board
    /// says otherwise (src/chip/core/part/part.zig, RA8EMU-233).
    profile: decode.profile.Profile = decode.profile.Profile.m85,
    /// One trip of a calm loop under watch (RA8EMU-463).
    trip: fixed_trip.Watch = .{},

    pub fn reset(self: *Cpu, vtor: u32) bus.Error!void {
        try reset_mod.cpu(self, vtor);
    }

    /// The instruction at `address` and its decode: from the block cache
    /// when there is one and it answers, else fetched and decoded here.
    fn fetchDecoded(self: *Cpu, address: u32) bus.Error!Fetched {
        if (self.blocks) |cache| if (cache.next(self.bus, self.profile, address)) |kept| {
            return .{ .instr = kept.instr, .found = kept.hit };
        };
        const instr = try Instr.fetch(self.bus, address);
        const found = if (self.decoded) |cache|
            cache.findFor(self.profile, instr)
        else
            decode.decodeFor(self.profile, instr);
        return .{ .instr = instr, .found = found };
    }

    /// One instruction, or the reason there was none.
    pub fn step(self: *Cpu) ?Stop {
        const before = self.retired;
        if (self.execute()) |stopped| return stopped;
        self.slots += 1;
        if (self.retired == before) self.sync_entries += 1;
        return null;
    }

    fn execute(self: *Cpu) ?Stop {
        const address = self.regs.pc;
        if (self.regs.xpsr & regs_mod.xpsr_bits.thumb == 0) return self.usageFault(
            .invstate,
            address,
            .{ .invalid_state = address },
        );
        if (self.mpu) |m| if (m.unit.on() and m.refusesFetch(address, sysreg.privileged(&self.regs), self.boosted())) {
            return self.fetchRefused(address);
        };
        const fetched = self.fetchDecoded(address) catch return self.fetchBusFault(address);
        const instr = fetched.instr;
        if (self.banked.current == .non_secure and attribution.refusesEntry(self.attribution, instr)) {
            return self.secureFault(.invep, address, 0, .{ .invalid_state = address });
        }
        if (self.banked.current == .secure and attribution.refusesTransition(self.attribution, address)) {
            return self.secureFault(.invtran, address, 0, .{ .invalid_state = address });
        }
        const it = it_state.get(self.regs.xpsr);
        const runs = !it_state.active(it) or cond.passed(it_state.condition(it), self.regs.xpsr);
        if (runs and
            self.regs.xpsr & regs_mod.xpsr_bits.bti != 0 and
            bti.enabled(&self.regs, self.profile.pacbti) and
            !bti.allowed(instr))
        {
            return self.usageFault(.invstate, address, .{ .invalid_state = address });
        }
        const found = fetched.found;
        // An encoding whose IT condition failed never runs, so it is skipped
        // whether or not any group knows it.
        if (found == null and runs) {
            if (decode.refused(
                self.profile,
                instr,
            )) return self.usageFault(
                .undefinstr,
                address,
                .{
                    .unknown = instr,
                },
            );
            return .{ .unknown = instr };
        }
        if (found) |hit| switch (eci_gate.action(it, hit.eci)) {
            .run => {},
            .fault => return self.usageFault(.invstate, address, .{ .invalid_state = address }),
            .restart => self.regs.xpsr = it_state.put(self.regs.xpsr, 0),
        };
        if (runs and divide.group.decode(instr) != null and divide.traps(self, instr)) {
            return self.usageFault(.divbyzero, address, .{ .unknown = instr });
        }
        self.regs.pc = address +% instr.size;
        if (runs) {
            const before = StackPointers.read(self);
            if (self.mpu) |m| if (m.unit.on()) m.arm(sysreg.privileged(&self.regs), self.boosted());
            self.armGate(true);
            const ran = found.?.exec(self, instr);
            self.armGate(false);
            if (self.mpu) |m| m.disarm();
            ran catch |err| {
                self.regs.pc = address;
                return self.executionFault(err, address, instr);
            };
            if (before.overrun(self)) {
                before.restore(self);
                self.regs.pc = address;
                return self.usageFault(.stkof, address, .{ .stack_overflow = address });
            }
        }
        // An instruction an IT block governs moves the block on whether it
        // ran or not. IT itself leaves the state it just wrote.
        if (it_state.active(it)) self.regs.xpsr = it_state.put(self.regs.xpsr, it_state.advance(it));
        if (self.finish(address)) |stopped| return stopped;
        self.retired += 1;
        if (self.retire_listener) |listener| listener.instruction(address);
        return null;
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
            error.LazyPreserveError => self.secureFault(
                .lsperr,
                address,
                self.fp.context.fpcar,
                .{ .invalid_state = address },
            ),
            error.SecurityViolation => self.secureFault(
                .auviol,
                address,
                self.bus.gate.?.refused,
                .{ .bus_fault = address },
            ),
            else => self.refusedOr(address),
        };
    }

    /// What an instruction leaves for after it retires and its IT state has
    /// moved on: an exception return, or an exception it raised.
    fn finish(self: *Cpu, address: u32) ?Stop {
        if (self.regs.exc_return) |value| {
            self.regs.exc_return = null;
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
        }
        if (self.regs.fnc_return) |_| {
            self.regs.fnc_return = null;
            exception.fnc_return.from(self) catch |err| return switch (err) {
                error.InconsistentFrame => self.usageFault(.invpc, address, .{ .invalid_return = address }),
                else => .{ .bus_fault = address },
            };
        }
        if (self.raised) |number| {
            self.raised = null;
            exception.dispatch.supervisorCall(self, number, self.regs.pc) catch return .{ .bus_fault = address };
        }
        return null;
    }
    fn derivedUnstack(self: *Cpu, cause: exception.fault.Cause, value: u32, address: u32) ?Stop {
        exception.fault.unstack(self, cause, value) catch return .{ .bus_fault = address };
        return null;
    }
    /// Take a UsageFault caused by the current instruction, or stop.
    fn usageFault(self: *Cpu, cause: exception.fault.Cause, address: u32, otherwise: Stop) ?Stop {
        exception.fault.usage(self, cause, address) catch return otherwise;
        return null;
    }

    /// Take MemManage or BusFault for a refused data access, or stop.
    fn refusedOr(self: *Cpu, address: u32) ?Stop {
        exception.bus_fault.refused(self, address) catch return .{ .bus_fault = address };
        return null;
    }

    /// Take BusFault for a refused fetch when the run records it.
    fn fetchBusFault(self: *Cpu, address: u32) ?Stop {
        return exception.bus_fault.instructionOrStop(self, address);
    }

    /// Take MemManage for an MPU-refused fetch, or stop.
    fn fetchRefused(self: *Cpu, address: u32) ?Stop {
        exception.mem_manage.instruction(self, address) catch return .{ .bus_fault = address };
        return null;
    }

    /// A negative execution priority: HardFault, NMI, or FAULTMASK set.
    pub fn boosted(self: *const Cpu) bool {
        return self.regs.faultmask != 0 or exception.fault.inHardFaultOrNmi(self);
    }

    /// Take a SecureFault the instruction at `address` caused, or stop.
    /// `sfar` is the address AUVIOL reports; the other causes ignore it.
    fn secureFault(self: *Cpu, cause: exception.secure.Cause, address: u32, sfar: u32, otherwise: Stop) ?Stop {
        exception.secure.raise(self, cause, address, sfar) catch return otherwise;
        self.secure_faults +%= 1;
        return null;
    }

    /// Chain the SecureFault a refused exception return of `value` owes
    /// over the frame it left, or stop when that locks up.
    fn chainedSecure(
        self: *Cpu,
        chain: *const fn (
            *Cpu,
            u32,
        ) exception.secure.Error!void,
        value: u32,
        address: u32,
    ) ?Stop {
        chain(self, value) catch return .{ .invalid_return = address };
        self.secure_faults +%= 1;
        return null;
    }

    /// Arm the data gate for the instruction executing, or disarm it after.
    fn armGate(self: *Cpu, on: bool) void {
        if (self.bus.gate) |gate| gate.armed = on;
    }

    /// Take the debug event a BKPT at `address` raises, or stop on it for an
    /// attached debugger or when the HardFault it escalates to locks up.
    fn breakpoint(self: *Cpu, address: u32) ?Stop {
        const taken = exception.debug_event.breakpoint(self, address) catch return .{ .breakpoint = address };
        return if (taken) null else .{ .breakpoint = address };
    }

    pub fn run(self: *Cpu, count: u64) Stop {
        return count_mod.run(self, count, null);
    }

    /// Stop at the first awake polled gap at or after absolute `target`.
    /// Exhausting this phase's budget leaves its last gap unpolled.
    pub fn runToCount(self: *Cpu, count: u64, target: u64) Stop {
        return count_mod.run(self, count, target);
    }
};

const Fetched = struct { instr: Instr, found: ?decode.Hit };
// --- tests ---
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

test {
    _ = attribution;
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
