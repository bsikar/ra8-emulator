//! Wiring: the order the blocks go onto the peripheral bus.
//!
//! board.zig owns the blocks themselves, what each one is and how it is
//! built. This file owns the one thing that is not about any single block:
//! the sequence they are added in, which is load-bearing. The module-stop
//! shadow goes on first and then becomes the gate the rest of the bus is
//! filtered through; PORT follows it because PORT has no module-stop bit on
//! this part and has to answer regardless of MSTPCRx; and the blocks that
//! paint into or read out of RAM need guest memory handed to them as they go
//! on. Keeping it here leaves board.zig as the list of what the board is.

const cpuid = @import("ra8_chip").periph.cpuid;
const dwt = @import("ra8_chip").periph.dwt;
const fpb = @import("ra8_chip").periph.fpb;
const Guest = @import("ra8_chip").core.cpu.memory.guest.Guest;
const memmap = @import("ra8_chip").core.memmap;
const mpu = @import("ra8_chip").periph.mpu;
const periph = @import("ra8_chip").periph.registry;
const reboot = @import("ra8_chip").core.reboot;
const sau = @import("ra8_chip").periph.sau;
const tsn_cal = @import("ra8_chip").periph.adc.tsn_cal;

const Board = @import("board.zig").Board;
const board_hx6538 = @import("vendor/himax/grove_vision_ai_v2.zig");
const boundary = @import("boundary.zig");
const construct = @import("construct.zig");
const elc_dispatch = @import("elc_dispatch.zig");
const fpb_ra8e1 = @import("vendor/renesas/fpb_ra8e1.zig");
const plug = @import("plug.zig");
const second_wiring = @import("ra8_chip").core.second.wiring;

const bkup = @import("ra8_chip").periph.bkup;
const bus_line = @import("ra8_components").sd_card.bus_line;
const ckcr = @import("ra8_chip").periph.ckcr;
const ckdiv = @import("ra8_chip").periph.ckdiv;
const cpscu = @import("ra8_chip").periph.cpscu;
const dmac = @import("ra8_chip").periph.dmac;
const drw = @import("ra8_chip").periph.drw;
const dtc = @import("ra8_chip").periph.dtc;
const eink = @import("ra8_components").eink;
const fpb_ra4t1 = @import("vendor/renesas/fpb_ra4t1.zig");
const gtclkcr = @import("ra8_chip").periph.gtclkcr;
const lpm = @import("ra8_chip").periph.lpm;
const modem = @import("ra8_components").modem_at;
const octaclk = @import("ra8_chip").periph.octaclk;
const oscsf = @import("ra8_chip").periph.oscsf;
const pdctr = @import("ra8_chip").periph.pdctr;
const pll = @import("ra8_chip").periph.pll;
const rsip = @import("ra8_chip").periph.rsip;
const sd_card = @import("ra8_components").sd_card;
const subclock = @import("ra8_chip").periph.subclock;
const sysclk = @import("ra8_chip").periph.sysclk;
const voltage_hazard = @import("ra8_chip").periph.voltage_hazard;
const vscr = @import("ra8_chip").periph.vscr;

/// The module-stop shadow, the attribution words that decide which of its
/// bits a Secure store may move, and the gate the rest of the bus hangs off.
/// These three go on together because none of them is any use alone.
pub fn attachGate(self: *Board) !void {
    try self.bus.add(self.modules.block());
    self.modules.attribution = &self.attribution;
    self.modules.bus = &self.bus;
    try self.bus.add(self.attribution.block());
    self.bus.gate = self.modules.gate();
}

/// The ADC, TSN control register, and TSN factory calibration words (adc/tsn_cal.zig).
fn attachAdc(self: *Board, core: Guest) !void {
    try self.bus.add(self.adc.block());
    try self.bus.add(self.adc.tsnBlock());
    _ = tsn_cal.map(core) catch false;
}

/// The CEU, with the memory its frames land in and the virtual time its
/// camera source reads at each arm (RA8EMU-540).
fn attachCapture(self: *Board, memory: Guest) !void {
    self.capture.memory = memory.asInitiator(.ceu);
    self.capture.clock = &self.time.base;
    try self.bus.add(self.capture.block());
}

/// The I2C lines with their fitted parts, then the run's `--attach` asks,
/// so a clash with a fitted part is reported against the ask.
/// The run's panel_vsync config arms the frame clock a capture attaches to.
/// The attach rebuilt the output stage, so the arm waits until it is done.
fn armPanelClock(self: *Board) void {
    if (self.panel_vsync) |vsync| self.display.armFrameClock(vsync.phase_ns, vsync.period_ns);
}

fn attachWire(self: *Board) !void {
    if (self.custom_part != null) try self.wire.attachControllersOnly(&self.bus) else try self.wire.attach(&self.bus);
    self.wire.clock(&self.time.base);
    try plug.all(self);
}

/// Every block onto the bus, in the order that works. The blocks that
/// paint or read RAM get `memory`: the Zig core's store, whose own PPB
/// windows `primeWindows` seeds.
pub fn attachBlocks(self: *Board, memory: Guest) !void {
    const mem_desc = self.desc().memory;
    self.bus.windows = mem_desc.mmio;
    self.bus.unknown = mem_desc.unknown_mmio;
    construct.seed(self, memory);
    switch (mem_desc.resolvedPeripherals()) {
        .none => {},
        .ra8_dual => try attachRa8Blocks(self, memory),
        .ra8e1 => try fpb_ra8e1.attach(self, memory),
        .ra4t1 => try fpb_ra4t1.attachBlocks(self, memory),
        .hx6538 => {
            self.trace.memory = memory;
            try board_hx6538.attachBlocks(&self.hx, &self.npu, memory, &self.bus);
        },
    }
    try construct.mountCustomPart(self);
}

/// Peripherals shared between dual-core RA8D2/RA8P1 and single-core RA8E1.
pub fn attachSharedPeripherals(self: *Board, memory: Guest) !void {
    try attachCapture(self, memory);
    try attachTransfers(self);
    self.dma = dmac.Dmac.init(&self.dma_module);
    self.dma.memory = memory.asInitiator(.dmac);
    memory.store.sram_ecc = self.ecc.memoryHook();
    inline for (.{
        self.checksum.block(),     self.dataops.block(),    self.accuracy.block(),
        self.comparators.block(),  self.analog.block(),     self.shutoff.block(),
        self.spi.block(),          self.ecc.block(),        self.tcm.block(),
        self.audio.block(),        self.clock.block(),      self.can.block(0),
        self.can.block(1),         self.lowpower.block(),   self.interval.block(),
        boundary.linksBlock(self), self.dma_module.block(), self.dma.block(),
        self.watchdog.block(),     self.heartbeat.block(),  self.causes.statusBlock(),
        self.causes.causeBlock(),
    }) |b| {
        try self.bus.add(b);
    }
    inline for (.{
        self.monitors.statusBlock(),
        self.monitors.controlBlock(),
        self.monitors.filterBlock(),
    }) |b| {
        try self.bus.add(boundary.monitorsBlock(self, b));
    }
}

fn attachRa8Blocks(self: *Board, memory: Guest) !void {
    if (self.desc().part == .ra8p1) self.modules.resetRa8p1();
    try attachGate(self);
    try self.bus.add(self.pins.block());
    try self.bus.add(self.pinfunc.block());
    try attachAdc(self, memory);
    try self.bus.add(self.protection.block());
    try self.bus.add(self.debug_auth.block());
    try attachSharedProtected(self, true);
    try attachDualOnlyBlocks(self, memory);
    try attachSharedPeripherals(self, memory);
    try attachEvents(self);
}

fn attachDualOnlyBlocks(self: *Board, memory: Guest) !void {
    // The panel is scanned out of the same RAM the core paints into.
    try self.display.attach(&self.bus, &self.domains.graphics, memory.asInitiator(.glcdc));
    armPanelClock(self);
    self.raster = drw.Drw.init(&self.domains.graphics);
    self.raster.memory = memory.asInitiator(.drw);
    try self.bus.add(self.raster.block());
    try self.bus.add(self.link.block());
    try self.bus.add(self.receiver.block());
    try self.bus.add(self.host.block());
    try self.bus.add(self.serial.block());
    try elc_dispatch.attachPwm(self);
    // EK-RA8D2 default off-chip peripherals (Pmod2 SD on SCI0, IT8951 on SPI0,
    // AT modem on SCI7). CustomPart boards start clean and own every channel.
    if (self.custom_part == null) {
        self.sd_line = sd_card.line.Line.init(&self.sd);
        self.serial.attachDevice(sd_card.line.line_channel, self.sd_line.device());
        self.spi.attachDevice(eink.line_channel, self.panel.device());
        self.pins.setInput(eink.hrdy.port, eink.hrdy.pin, true);
        self.serial.attachDevice(modem.line_channel, self.modem.device());
    }
    try attachWire(self);
    try self.rswitch.attach(&self.bus, memory.asInitiator(.eth), &self.domains.eswm);
    try self.usb.attach(&self.bus);
    self.trace.memory = memory;
    try self.bus.add(self.flash.block());
    try self.bus.add(self.cipher.block());
    try self.rsip.attach(&self.bus);
    try self.options.attach(&self.bus, memory);
    if (self.desc().hasSecond()) try self.bus.add(self.second_core.block());
    try self.bus.add(self.memory_rates.block());
    try self.memory_ecc.attach(&self.bus);
    try self.sdram.attach(&self.bus);
    self.card.card = bus_line.line(&self.host_card);
    try self.bus.add(self.card.block());
    try self.bus.add(self.card.block1());
    try self.bus.add(self.microphone.block());
    try self.bus.add(self.mailbox.block());
    if (self.desc().hasNpu()) {
        self.npu.memory = memory.asInitiator(.ethos_u55);
        try self.bus.add(self.npu.block());
    }
    try self.bus.add(self.ptp.block());
    try self.ext.attach(&self.bus, &self.protection, &self.octa, self.nor.nor(), memory, self.desc().hasSecond());
}

/// DTC0 and DTC1 share one window, served by whichever core is on the bus;
/// DTC1 starts on the DTCE bits of CPU1's ICU table.
fn attachTransfers(self: *Board) !void {
    if (self.desc().hasSecond()) {
        self.transfers1.table = .cpu1;
        self.transfers.twin = &self.transfers1;
    }
    self.transfers.issuer = &self.bus.issuer;
    try self.bus.add(self.transfers.block());
    self.transfer_attribution = dtc.attribution.Unit.init(&self.protection);
    try self.bus.add(self.transfer_attribution.block());
}

/// CPU0's windows: the board's own SAU, MPU tables, guard, AIRCR and
/// fault clears. A `--cpu zig` run primes them into its own store.
pub fn cpu0Windows(self: *Board) CoreWindows {
    const primary = self.desc().primary();
    return .{
        .partitions = &self.partitions,
        .regions = &self.regions,
        .regions_ns = if (primary.security) &self.regions_ns else null,
        .guard = &self.guard,
        .identity = primary.cpuid,
        .security = primary.security,
        .systicks = primary.systicks,
        .scs = primary.scs,
        .control = &self.control,
        .clears = &self.clears,
    };
}

/// The windows a core keeps to itself, declared by the chip (RA8EMU-1012).
pub const CoreWindows = @import("ra8_chip").core.windows.CoreWindows;

/// The wiring CPU1's bring-up takes from this board (RA8EMU-1012). The chip
/// owns bring-up; the board supplies its bus, divider, reboot latch,
/// release page and event slot, and primes and resets on CPU1's behalf.
pub fn cpu1(self: *Board) second_wiring.Wiring {
    const machine = self.desc();
    var wiring: second_wiring.Wiring = .{
        .bus = &self.bus,
        .dividers = &self.tree.divcr2,
        .reboot = &self.reboot,
        .release = &self.second_core,
        .cpu1 = &self.cpu1,
        .core = machine.core(.cpu1),
        .context = self,
        .primeFn = primeThunk,
        .resetFn = resetThunk,
    };
    if (machine.memory.resolvedPeripherals() == .hx6538) self.hx.wireCpu1(machine, &wiring);
    return wiring;
}

fn primeThunk(context: *anyopaque, memory: Guest, windows: CoreWindows) anyerror!void {
    const self: *Board = @ptrCast(@alignCast(context));
    return primeWindows(self, memory, windows);
}

fn resetThunk(context: *anyopaque) void {
    const self: *Board = @ptrCast(@alignCast(context));
    self.requestResetFrom(.software, .cpu1);
}

/// The core's own PPB windows are per-core RAM (not bus blocks), so SAU and
/// MPU tables stay separate per core and are seeded with hardware reset values
/// (RA8EMU-550) before execution.
pub fn primeWindows(self: *Board, memory: Guest, windows: CoreWindows) !void {
    windows.regions.setRegions(windows.scs.mpu_regions_s);
    if (windows.regions_ns) |ns| ns.setRegions(if (windows.security) windows.scs.mpu_regions_ns else 0);
    windows.partitions.setRegions(windows.scs.effectiveSau(windows.security));
    try cpuid.prime(memory, windows.identity);
    const numcomp = windows.scs.dwt_comparators orelse dwt.numcompOf(windows.identity);
    try memory.writeWord(dwt.base, dwt.ctrlValue(numcomp));
    try memory.writeWord(fpb.base, fpb.ctrlReset(windows.scs.fpb_code));
    try windows.control.prime(memory);
    const part_no: u12 = @truncate((windows.identity >> 4) & 0xFFF);
    const is_m85 = part_no == cpuid.partno.cortex_m85;
    const has_l1_cache = is_m85 or part_no == cpuid.partno.cortex_m55;
    const pset = self.desc().memory.resolvedPeripherals();
    if (has_l1_cache and pset != .ra4t1) try self.caches.prime(memory);
    if (is_m85 and (pset == .ra8_dual or pset == .ra8e1)) {
        try self.tcm.prime(memory);
        try self.tcm.syncBacking(memory.store);
    }
    try windows.regions.prime(memory);
    if (windows.scs.init_vtor) |vtor| try memory.writeWord(memmap.scb.vtor, vtor);
    if (windows.systicks >= 1 and windows.scs.syst_calib != 0) {
        try memory.writeWord(memmap.syst.calib, windows.scs.syst_calib);
    }
    if (windows.security) {
        try mpu.ns.prime(memory, mpu.geometry.typeValueFor(windows.scs.mpu_regions_ns));
        try windows.partitions.prime(memory);
        if (windows.systicks >= 2 and windows.scs.syst_calib != 0) {
            try memory.writeWord(memmap.syst.calib + 0x0002_0000, windows.scs.syst_calib);
        }
    }
}

/// The blocks that ask PRCR before they accept a store. Each needs a pointer
/// to the protection model this board owns, not a copy of one, so none of
/// them can be built in the struct literal.
/// Shared PRCR-protected system blocks (`dual_only` attaches PDCTR, IPC, and SAMON).
pub fn attachSharedProtected(self: *Board, dual_only: bool) !void {
    self.backup = bkup.Bkup.init(&self.protection);
    try self.bus.add(self.backup.block());
    self.battery_switch = bkup.pcr1.Pcr1.init(&self.protection);
    try self.bus.add(self.battery_switch.block());
    try attachProtectedClocks(self, dual_only);
    // The low-power bytes ask PRCR before a store, so they go on after it.
    self.low_power = lpm.Unit.init(&self.protection);
    for (0..lpm.slots.len) |which| {
        try self.bus.add(self.low_power.block(which));
    }
    try self.bus.add(self.standby_cancel.block());
    if (dual_only) {
        self.domains = pdctr.Domains.init(&self.protection);
        try self.bus.add(self.domains.graphics.block());
        try self.bus.add(self.domains.eswm.block());
    }
    // SYRSTMSK0/1/2 is PRC5-protected, and its two watchdog mask bits freeze
    // while their watchdog runs (HUM Ch 6.2.6 p 263), so it reads both
    // watchdogs' armed flags live rather than a copy.
    self.causes.watchWatchdogs(
        &self.protection,
        &self.watchdog.armed,
        &self.heartbeat.armed,
    );
    try self.bus.add(self.causes.maskBlock());
    if (dual_only) {
        // IPCSAR / IPCPAR are PRC4-gated and sit in CPSCU, nowhere near the
        // mailbox window, so the mailbox offers them as a block of their own.
        self.mailbox.protect(&self.protection);
        try self.bus.add(self.mailbox.attributionBlock());
    }
    // The rest of the CPSCU attribution the boot writes in the same scope:
    // the bus initiators, the bus-initiator MPUs and the second CPU, behind PRC4 too.
    self.chip_attribution = cpscu.Unit.init(&self.protection);
    try self.bus.add(self.chip_attribution.block());
    for (self.sram_attribution.blocks()) |window| {
        try self.bus.add(window);
    }
    self.idau = sau.idau.Map.forPart(&self.sram_attribution, self.desc().part == .ra8p1);
    self.idau.custom = self.desc().memory.idau;
    if (dual_only) {
        for (self.memory_monitors.blocks()) |window| {
            try self.bus.add(window);
        }
        try self.bus.add(self.memory_monitors.dlmBlock());
        if (self.memory_monitors.cms) |area| self.idau.code_secure = sau.idau.cmsBytes(area);
    }
}

fn attachEvents(self: *Board) !void {
    self.events.issuer = &self.bus.issuer;
    try self.bus.add(self.events.block());
    try self.bus.add(self.events.pinsBlock());
    for (self.events.sideBlocks()) |block| {
        try self.bus.add(block);
    }
}

fn attachProtectedClocks(self: *Board, dual_only: bool) !void {
    self.oscillators = oscsf.Oscillators.init(&self.protection);
    try self.bus.add(self.oscillators.block());
    self.subclk = subclock.Unit.init(&self.protection);
    try self.bus.add(self.subclk.block());
    self.loco = subclock.loco.Unit.init(&self.protection);
    try self.bus.add(self.loco.block());
    // The tree asks the oscillators whether the source it was told to select
    // had stabilised, so it goes on after them.
    // The core voltage range is step 2 of the same protected bring-up, and it
    // has to exist before the tree: the tree tells the brown-out watch about
    // every clock select, and the watch reads this range live.
    self.voltage = vscr.Unit.initWithCaches(&self.protection, &self.caches);
    try self.bus.add(self.voltage.block());
    self.brownout = voltage_hazard.Watch.init(&self.voltage);
    self.tree = sysclk.Tree.init(&self.protection, &self.oscillators, &self.brownout);
    try self.bus.add(self.tree.block());
    self.branches = ckcr.Ckcr.init(&self.protection);
    for (0..ckcr.windows.len) |which| {
        try self.bus.add(self.branches.block(which));
    }
    if (dual_only) {
        // MSTPB16/B17 may only be released once OCTACKCR has handshaken (HUM
        // Ch 11.2.7 Note 3), so the watch reads the selects live and both the
        // module-stop window and the command engine it uncovers consult it.
        self.octa = octaclk.Octa.init(&self.branches);
        self.modules.octa = &self.octa;
        self.flash.octa = &self.octa;
        self.flash.part = self.nor.nor();
    }
    // The dividers ask the selects whether the branch is gated, so they go
    // on after the selects they are paired with.
    self.ratios = ckdiv.Ckdiv.init(&self.protection, &self.branches);
    for (0..ckdiv.windows.len) |which| {
        try self.bus.add(self.ratios.block(which));
    }
    // PLL1's configuration asks PRCR before a store, as the clock tree does.
    self.plls = pll.Unit.init(&self.protection, &self.oscillators);
    // GTCLKCR is the GPT bank's clock domain, and only the module-stop
    // model can say whether the window to change it is still open.
    self.gpt_clock = gtclkcr.Unit.init(&self.modules);
    try self.bus.add(self.gpt_clock.block());
    try self.bus.add(self.pwm_delay.block());
    for (0..pll.slots.len) |which| {
        try self.bus.add(self.plls.block(which));
    }
}

test "an RA8P1 board attaches under the registry limit" {
    const count = try testAttachedBlocks(.ra8p1);
    try std.testing.expect(count > 0);
    try std.testing.expect(count < periph.max_blocks);
}

test "an RA8D2 board attaches under the registry limit" {
    const count = try testAttachedBlocks(.ra8d2);
    try std.testing.expect(count > 0);
    try std.testing.expect(count < periph.max_blocks);
}

test "CPU0's PPB windows are seeded into a store with no engine open" {
    var store = try Store.init(null);
    defer store.deinit();
    const memory: Guest = .{ .store = &store };
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    try primeWindows(&board, memory, .{
        .partitions = &board.partitions,
        .regions = &board.regions,
        .regions_ns = &board.regions_ns,
        .guard = &board.guard,
        .identity = cpuid.cpu0,
        .control = &board.control,
        .clears = &board.clears,
    });
    try std.testing.expectEqual(cpuid.cpu0, try memory.readWord(cpuid.address));
    try std.testing.expectEqual(mpu.geometry.type_value, try memory.readWord(memmap.mpu.type_));
    try std.testing.expectEqual(sau.geometry.type_value, try memory.readWord(memmap.sau.type_));
}

test "the run's panel_vsync config arms the clock after the display attaches" {
    var store = try Store.init(null);
    defer store.deinit();
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    board.panel_vsync = .{ .phase_ns = 4_000_000, .period_ns = 16_666_667 };
    try attachBlocks(&board, .{ .store = &store });
    if (board.display.output.vsync) |*clock| {
        try std.testing.expectEqual(@as(u64, 16_666_667), clock.period_ns);
        try std.testing.expectEqual(@as(u64, 4_000_000), clock.next_ns);
    } else return error.TestUnexpectedResult;
}

test "a board with no panel_vsync config leaves the clock unarmed" {
    var store = try Store.init(null);
    defer store.deinit();
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    try attachBlocks(&board, .{ .store = &store });
    try std.testing.expect(board.display.output.vsync == null);
}

test "primeWindows seeds custom MPU, SAU, DWT, FPB, VTOR and SYST_CALIB capabilities" {
    var store = try Store.init(null);
    defer store.deinit();
    const memory: Guest = .{ .store = &store };
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    try primeWindows(&board, memory, .{
        .partitions = &board.partitions,
        .regions = &board.regions,
        .regions_ns = &board.regions_ns,
        .guard = &board.guard,
        .identity = cpuid.cpu1,
        .security = true,
        .systicks = 2,
        .scs = .{
            .sau_regions = 0,
            .mpu_regions_s = 12,
            .mpu_regions_ns = 4,
            .dwt_comparators = 2,
            .fpb_code = 6,
            .init_vtor = 0x0800_0000,
            .syst_calib = 0x4001_869F,
        },
        .control = &board.control,
        .clears = &board.clears,
    });
    try std.testing.expectEqual(@as(u32, 12 << 8), try memory.readWord(memmap.mpu.type_));
    try std.testing.expectEqual(@as(u32, 4 << 8), try memory.readWord(memmap.mpu.type_ + 0x20000));
    try std.testing.expectEqual(@as(u32, 0), try memory.readWord(memmap.sau.type_));
    try std.testing.expectEqual(@as(u32, 2 << 28), try memory.readWord(dwt.base));
    try std.testing.expectEqual(fpb.ctrlReset(6), try memory.readWord(fpb.base));
    try std.testing.expectEqual(@as(u32, 0x0800_0000), try memory.readWord(memmap.scb.vtor));
    try std.testing.expectEqual(@as(u32, 0x4001_869F), try memory.readWord(memmap.syst.calib));
    try std.testing.expectEqual(@as(u32, 0x4001_869F), try memory.readWord(memmap.syst.calib + 0x20000));
}

test "Board irq_override routes raise, tick repend, and reset latch clear on bare machine" {
    const regions = [_]machine_mod.memory.Region{
        .{ .name = "FLASH", .base = 0x0000_0000, .size = 0x1_0000, .perms = .{ .write = false }, .role = .flash },
        .{ .name = "SRAM", .base = 0x2000_0000, .size = 0x1_0000, .role = .sram },
        .{ .name = "PPB", .base = 0xE000_0000, .size = 0x10_0000, .perms = .{ .exec = false }, .role = .ppb },
    };
    const bare_map: machine_mod.MemoryMap = .{ .regions = &regions, .attach_ra8_blocks = false };
    const bare_machine: machine_mod.Machine = .{
        .name = "bare-m33",
        .label = "Bare M33",
        .cores = .{ .primary = machine_mod.core.cortexM33(.{
            .security = false,
            .fpu = .single,
            .systicks = 1,
            .scs = .{ .irq_lines = 40, .prio_bits = 3 },
        }) },
        .memory = &bare_map,
        .part = .ra8d2,
    };
    var store = try Store.initFor(null, &bare_map);
    defer store.deinit();
    const guest: Guest = .{ .store = &store };
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    board.machine = &bare_machine;
    try attachBlocks(&board, guest);

    var direct: irq_source.DirectLines = .{};
    direct.setLevelTriggered(12, true);
    board.irq_override[0] = direct.irqSource();
    var pending_reboot: reboot.Reboot = .{};
    board.reboot = &pending_reboot;

    try board.raise(guest, 12);
    try std.testing.expect(board.irqSource(.cpu0).asserted(12));
    try std.testing.expectEqual(@as(u32, 1 << 12), try guest.readWord(memmap.nvic.ispr));

    try guest.writeWord(memmap.nvic.ispr, 0);
    try board.tick(guest, 10);
    try std.testing.expectEqual(@as(u64, 1), direct.repends);
    try std.testing.expectEqual(@as(u32, 1 << 12), try guest.readWord(memmap.nvic.ispr));

    board.requestReset(.software);
    try std.testing.expect(!board.irqSource(.cpu0).asserted(12));
    try std.testing.expect(pending_reboot.requested);
}

test "RA8D2 and RA8P1 boards initialize silicon MSTPCRA defaults and gate RA8P1 NPU on MSTPA16" {
    const npu = @import("ra8_chip").periph.npu;

    // RA8D2: MSTPCRA = 0xFF3F_FFF0 (SRAM0..3 + DMAC0/DTC0 + DMAC1/DTC1 active).
    {
        var store = try Store.init(null);
        defer store.deinit();
        var board = Board.init(std.testing.allocator);
        defer board.deinit();
        board.part = .ra8d2;
        try attachBlocks(&board, .{ .store = &store });
        try std.testing.expectEqual(@as(u32, 0xFF3F_FFF0), board.bus.read(mstp.win_base, 4));
    }

    // RA8P1: MSTPCRA = 0xFF3F_FFFC and NPU (0x4014_0000) gated by MSTPA16.
    {
        var store = try Store.initFor(null, @import("ra8_chip").core.machine.catalog.ra8p1.memory);
        defer store.deinit();
        var board = Board.init(std.testing.allocator);
        defer board.deinit();
        board.machine = &@import("ra8_chip").core.machine.catalog.ra8p1;
        try attachBlocks(&board, .{ .store = &store });

        try std.testing.expectEqual(@as(u32, 0xFF3F_FFFC), board.bus.read(mstp.win_base, 4));
        // NPU reads zero while MSTPA16 == 1.
        try std.testing.expectEqual(@as(u32, 0), board.bus.read(npu.win_base + npu.off.id, 4));
        try std.testing.expectEqual(@as(u32, 1), board.modules.gated_reads);
        try std.testing.expectEqualStrings("NPU", board.modules.last_gated);

        // Ungate MSTPA16 and verify NPU answers with its identity register.
        board.bus.write(mstp.win_base, 4, mstp.reset_a_ra8p1 & ~(@as(u32, 1) << 16));
        try std.testing.expectEqual(npu.identity, board.bus.read(npu.win_base + npu.off.id, 4));
        try std.testing.expectEqual(@as(u32, 1), board.modules.gated_reads);
    }
}

test "the SDHI1 window is on the bus and reaches the card" {
    var store = try Store.init(null);
    defer store.deinit();
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    try attachBlocks(&board, .{ .store = &store });
    // Both SDHI windows sit behind MSTPCRC (MSTPC12 = SDHI0, MSTPC11 = SDHI1).
    const gate_bits = (@as(u32, 1) << 12) | (@as(u32, 1) << 11);
    board.bus.write(mstp.win_base + 8, 4, mstp.reset_rest & ~gate_bits);
    // Firmware moved its SDHI demos to instance 1 (RA8FW-337), so the bus
    // carries its window next to SDHI0's and the two expose one controller.
    const unit = board.bus.blockFor(sdhi.sdhi1_base).?;
    try std.testing.expectEqual(sdhi.sdhi1_base, unit.base);
    board.bus.write(sdhi.address1(sdhi.off.sd_option), 2, sdhi.option.width_8bit);
    try std.testing.expectEqual(sdhi.option.width_8bit, board.bus.read(sdhi.address(sdhi.off.sd_option), 4));
}

test "PSCU.DLMMON and CPU_DBG answer on the bus across Secure and NS views" {
    var store = try Store.init(null);
    defer store.deinit();
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    try attachBlocks(&board, .{ .store = &store });
    const samon = pscu.samon;
    const ns = periph.ns_offset;

    try std.testing.expectEqual(@as(u32, 0x4), board.bus.read(samon.dlm_address, 4));
    try std.testing.expectEqual(@as(u32, 0x4), board.bus.read(samon.dlm_address + ns, 4));
    board.bus.write(cpu_dbg.win_base + cpu_dbg.regs.dbgauth0, 4, 0);
    try std.testing.expectEqual(
        cpu_dbg.dbgauth0_bits.swdbg,
        board.bus.read(cpu_dbg.win_base + cpu_dbg.regs.dbgauth0 + ns, 4),
    );
}

test "RSIP aperture enforces observable contract on RA8D2 and RA8P1 across Secure and NS views" {
    const ns = periph.ns_offset;

    for ([_]Part{ .ra8d2, .ra8p1 }) |which| {
        var store = try Store.init(null);
        defer store.deinit();
        var board = Board.init(std.testing.allocator);
        defer board.deinit();
        board.part = which;
        try attachBlocks(&board, .{ .store = &store });

        // Clear MSTPCRC bit 31 (RSIP clock gate) to verify the aperture stays
        // reserved even when software attempts to ungate the peripheral.
        board.bus.write(mstp.win_base + 8, 4, mstp.reset_rest & ~(@as(u32, 1) << 31));

        const blk = board.bus.blockFor(rsip.win_base) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings("RSIP", blk.name);
        try std.testing.expectEqual(rsip.win_base, blk.base);
        try std.testing.expectEqual(rsip.win_span, blk.size);

        var cpu_bus: BoardBus = .{
            .memory = .{ .store = .{ .store = &store } },
            .periph = &board.bus,
        };
        const view = cpu_bus.view();

        for ([_]u32{ 0x000, 0x004, 0x010, 0x100, 0xFFC }) |offset| {
            const s_addr = rsip.win_base + offset;
            const ns_addr = s_addr + ns;
            try std.testing.expect(!view.allowsExec(s_addr, 2));
            try std.testing.expect(!view.allowsExec(ns_addr, 2));

            // Repeated reads never alternate to 0xFFFF_FFFF.
            try std.testing.expectEqual(@as(u32, 0), try view.readWord(s_addr));
            try std.testing.expectEqual(@as(u32, 0), try view.readWord(s_addr));
            try std.testing.expectEqual(@as(u32, 0), try view.readWord(ns_addr));
            try std.testing.expectEqual(@as(u32, 0), try view.readWord(ns_addr));

            // Writes through CPU load/store do not stick in either view.
            try view.writeWord(s_addr, 0xCAFE_BABE);
            try std.testing.expectEqual(@as(u32, 0), try view.readWord(s_addr));
            try std.testing.expectEqual(@as(u32, 0), try view.readWord(ns_addr));

            try view.writeWord(ns_addr, 0x1234_5678);
            try std.testing.expectEqual(@as(u32, 0), try view.readWord(s_addr));
            try std.testing.expectEqual(@as(u32, 0), try view.readWord(ns_addr));
        }

        // No synthetic shadow cells or false modelled counts may appear on the bus.
        try std.testing.expectEqual(@as(usize, 0), board.bus.unmodelledAddresses());
        try std.testing.expect(board.rsip.contractViolation());
        try std.testing.expectEqual(@as(u64, 40), board.rsip.reads);
        try std.testing.expectEqual(@as(u64, 10), board.rsip.writes);
        try std.testing.expectEqual(@as(u64, 20), board.rsip.ns_reads);
        try std.testing.expectEqual(@as(u64, 5), board.rsip.ns_writes);
        try std.testing.expectEqual(@as(u64, 5), board.rsip.distinctOffsets());
        try std.testing.expectEqual(@as(u64, 0), board.rsip.faulted_reads);
        try std.testing.expectEqual(@as(u64, 0), board.rsip.faulted_writes);

        // Opting into strict mode raises bus faults while keeping telemetry.
        board.rsip.strict = true;
        try std.testing.expectError(error.Unmapped, view.readWord(rsip.win_base));
        try std.testing.expectError(error.Unmapped, view.writeWord(rsip.win_base + ns, 0xDEAD_BEEF));
        try std.testing.expectEqual(@as(u64, 1), board.rsip.faulted_reads);
        try std.testing.expectEqual(@as(u64, 1), board.rsip.faulted_writes);
        try std.testing.expectEqual(@as(u64, 6), board.rsip.ns_writes);
    }
}

test "Cortex-M85 software crypto arithmetic remains decoupled from reserved RSIP aperture" {
    var store = try Store.init(null);
    defer store.deinit();
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    try attachBlocks(&board, .{ .store = &store });

    // Program in SRAM: write to RSIP 0x403B0000, read it back into r2 (must be 0),
    // then run a software SHA-256 Sigma0-style mixing step on r0 (r0 ^ ror(r0, 7) + r1):
    //   str r0, [r3, #0]        (0x6018)
    //   ldr r2, [r3, #0]        (0x681A)
    //   ror.w r4, r0, #7        (0xEA4F, 0x14F0)
    //   eors r0, r4             (0x4060)
    //   adds r0, r0, r1         (0x1840)
    //   adds r0, r0, r2         (0x1880)
    const code = [_]u16{ 0x6018, 0x681A, 0xEA4F, 0x14F0, 0x4060, 0x1840, 0x1880 };
    const code_base = memmap.sram_base + 0x100;
    for (code, 0..) |hw, i| {
        var bytes: [2]u8 = undefined;
        std.mem.writeInt(u16, &bytes, hw, .little);
        try store.write(.none, code_base + @as(u32, @intCast(i * 2)), &bytes);
    }

    var cpu_bus: BoardBus = .{
        .memory = .{ .store = .{ .store = &store } },
        .periph = &board.bus,
    };
    var cpu: Cpu = .{ .bus = cpu_bus.view() };
    cpu.regs.pc = code_base;
    cpu.regs.xpsr = 1 << 24;
    cpu.regs.low[0] = 0x6A09_E667;
    cpu.regs.low[1] = 0x428A_2F98;
    cpu.regs.low[3] = rsip.win_base;

    for (0..6) |_| {
        try std.testing.expect(cpu.step() == null);
    }

    const expected = (0x6A09_E667 ^ std.math.rotr(u32, 0x6A09_E667, 7)) +% 0x428A_2F98;
    try std.testing.expectEqual(@as(u32, 0), cpu.regs.low[2]);
    try std.testing.expectEqual(expected, cpu.regs.low[0]);
    try std.testing.expectEqual(@as(usize, 0), board.bus.unmodelledAddresses());
    try std.testing.expectEqual(@as(u64, 1), board.rsip.writes);
    try std.testing.expectEqual(@as(u64, 1), board.rsip.reads);
    try std.testing.expectEqual(@as(u32, 0x6A09_E667), board.rsip.last_write_value);
}

const std = @import("std");

const BoardBus = @import("ra8_chip").core.cpu.board_bus.BoardBus;
const Cpu = @import("ra8_chip").core.cpu.cpu.Cpu;
const cpu_dbg = @import("ra8_chip").periph.cpu_dbg;
const irq_source = @import("ra8_chip").periph.irq_source;
const machine_mod = @import("ra8_chip").core.machine;
const mstp = @import("ra8_chip").periph.mstp;
const Part = @import("ra8_chip").core.part.Part;
const pscu = @import("ra8_chip").periph.pscu;
const sdhi = @import("ra8_chip").periph.sdhi;
const Store = @import("ra8_chip").core.cpu.memory.store.Store;

/// The blocks a board of this part puts on the bus, over the Zig core's
/// store with no engine open: how a `--cpu zig` run attaches them.
fn testAttachedBlocks(which: Part) !usize {
    var store = try Store.init(null);
    defer store.deinit();
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    board.part = which;
    try attachBlocks(&board, .{ .store = &store });
    return board.bus.count;
}

test "RA8D2 integration: CCSIDR walk, quiesce->VSCR->restore, unsafe VSCR detection, and TCM controller" {
    const cache_mod = @import("ra8_chip").periph.cache;
    const prcr_mod = @import("ra8_chip").periph.prcr;
    const tcm_mod = @import("ra8_chip").periph.tcm;

    var store = try Store.init(null);
    defer store.deinit();
    const memory: Guest = .{ .store = &store };
    var board = Board.init(std.testing.allocator);
    defer board.deinit();
    try attachBlocks(&board, memory);
    try primeWindows(&board, memory, cpu0Windows(&board));

    var cpu_bus: BoardBus = .{
        .memory = .{ .store = .{ .store = &store } },
        .periph = &board.bus,
        .scs = .{
            .caches = &board.caches,
            .tcm = &board.tcm,
        },
    };
    const bus_view = cpu_bus.view();

    // 1. Primed reset state: 32B CTR, 16 KiB L1 D-cache CCSIDR, MSCR = 0x3000, ITCMCR = 0x41, DTCMCR = 0x41.
    try std.testing.expectEqual(@as(u32, 32), cache_mod.geometry.lineBytes(try bus_view.readWord(memmap.cache.ctr)));
    try std.testing.expectEqual(cache_mod.geometry.ccsidr.dcache, try bus_view.readWord(memmap.cache.ccsidr));
    try std.testing.expectEqual(cache_mod.geometry.mscr.reset, try bus_view.readWord(memmap.memsysctl.mscr));
    try std.testing.expectEqual(@as(u32, 0x41), try bus_view.readWord(memmap.memsysctl.itcmcr));
    try std.testing.expectEqual(@as(u32, 0x41), try bus_view.readWord(memmap.memsysctl.dtcmcr));

    // 2. Dynamic CSSELR -> CCSIDR switching and full L1 D-cache set/way walk (512 stores).
    try bus_view.writeWord(memmap.cache.csselr, cache_mod.geometry.csselr.icache_l1);
    try std.testing.expectEqual(cache_mod.geometry.ccsidr.icache, try bus_view.readWord(memmap.cache.ccsidr));
    try bus_view.writeWord(memmap.cache.csselr, cache_mod.geometry.csselr.dcache_l1);
    const id = try bus_view.readWord(memmap.cache.ccsidr);
    try std.testing.expectEqual(cache_mod.geometry.ccsidr.dcache, id);
    const line_shift: u5 = @intCast((id & 0x7) + 4);
    const max_way: u32 = (id >> 3) & 0x3FF;
    const way_shift: u5 = @intCast(@clz(max_way));
    var sets_rem: u32 = (id >> 13) & 0x7FFF;
    var walk_stores: u32 = 0;
    while (true) {
        var ways_rem: u32 = max_way;
        while (true) {
            try bus_view.writeWord(memmap.cache.dcisw, (sets_rem << line_shift) | (ways_rem << way_shift));
            walk_stores += 1;
            if (ways_rem == 0) break;
            ways_rem -= 1;
        }
        if (sets_rem == 0) break;
        sets_rem -= 1;
    }
    try std.testing.expectEqual(@as(u32, 512), walk_stores);

    // Enable both L1 caches.
    try bus_view.writeWord(memmap.scb.ccr, cache_mod.geometry.ccr.both);
    try std.testing.expect(board.caches.icacheOn());
    try std.testing.expect(board.caches.dcacheOn());

    // Unlock PRCR.PRC0 for VSCR.
    var unlock_bytes: [2]u8 = undefined;
    std.mem.writeInt(u16, &unlock_bytes, prcr_mod.unlockWord(vscr.guard), .little);
    try bus_view.write(prcr_mod.win_base, &unlock_bytes);

    // 3. Safe sequence: quiesceForVoltageScaling -> VSCR -> poll VSCMTSF -> restoreAfterVoltageScaling.
    board.voltage.strict_cache_hazard = true;
    const saved_mscr = (try bus_view.readWord(memmap.memsysctl.mscr)) & cache_mod.geometry.mscr.cache_active_mask;
    try bus_view.writeWord(memmap.scb.ccr, 0);
    try bus_view.writeWord(memmap.cache.dccisw, 0);
    try bus_view.writeWord(memmap.cache.iciallu, 0);
    try bus_view.writeWord(memmap.memsysctl.mscr, (try bus_view.readWord(memmap.memsysctl.mscr)) & ~cache_mod.geometry.mscr.cache_active_mask);

    try bus_view.writeWord(vscr.win_base, vscr.bit.vscm);
    try std.testing.expectEqual(vscr.bit.vscm | vscr.bit.vscmtsf, try bus_view.readWord(vscr.win_base));
    try std.testing.expectEqual(vscr.bit.vscm, try bus_view.readWord(vscr.win_base));
    try std.testing.expectEqual(@as(u32, 0), board.voltage.cache_hazards);
    try std.testing.expectEqual(@as(u32, 0), board.brownout.cacheHazards());

    // Restore MSCR active gates and L1 caches.
    try bus_view.writeWord(memmap.memsysctl.mscr, (try bus_view.readWord(memmap.memsysctl.mscr)) | saved_mscr);
    try bus_view.writeWord(memmap.scb.ccr, cache_mod.geometry.ccr.both);

    // 4. Unsafe VSCR write while caches/MSCR are active faults in strict mode and increments hazard counter.
    try std.testing.expectError(error.Unmapped, bus_view.writeWord(vscr.win_base, 0));
    try std.testing.expectEqual(@as(u32, 1), board.voltage.cache_hazards);
    try std.testing.expectEqual(@as(u32, 1), board.brownout.cacheHazards());
    try std.testing.expectEqual(cache_mod.geometry.ccr.both, board.voltage.last_hazard_ccr);
    try std.testing.expectEqual(cache_mod.geometry.mscr.cache_active_mask, board.voltage.last_hazard_mscr);

    // 5. TCM controller (0x4001_C800) key 0x78 protection + ITCMCR 128 KiB backing.
    try bus_view.write(tcm_mod.win_base + tcm_mod.off.tcmwtcr, &.{2});
    try std.testing.expectEqual(@as(u32, 0), try bus_view.readWord(tcm_mod.win_base + tcm_mod.off.tcmwtcr));
    try bus_view.write(tcm_mod.win_base + tcm_mod.off.tcmprcr, &.{tcm_mod.prcr.unlock});
    try bus_view.write(tcm_mod.win_base + tcm_mod.off.tcmwtcr, &.{2});
    try bus_view.write(tcm_mod.win_base + tcm_mod.off.tcmprcr, &.{tcm_mod.prcr.lock});
    try std.testing.expectEqual(@as(u32, 2), try bus_view.readWord(tcm_mod.win_base + tcm_mod.off.tcmwtcr));

    // ITCM and full 128 KiB DTCM are enabled and backed out of reset on RA8D2/RA8P1.
    try bus_view.writeWord(memmap.itcm_base, 0x1234_5678);
    try std.testing.expectEqual(@as(u32, 0x1234_5678), try bus_view.readWord(memmap.itcm_base));
    try bus_view.writeWord(memmap.itcm_base + 128 * 1024 - 4, 0xCAFE_BABE);
    try std.testing.expectEqual(@as(u32, 0xCAFE_BABE), try bus_view.readWord(memmap.itcm_base + 128 * 1024 - 4));
    try bus_view.writeWord(memmap.dtcm_base + 128 * 1024 - 4, 0xA55A_3CC3);
    try std.testing.expectEqual(@as(u32, 0xA55A_3CC3), try bus_view.readWord(memmap.dtcm_base + 128 * 1024 - 4));

    // Disabling ITCMCR.EN faults accesses at 0x0; re-enabling restores the preserved contents.
    try bus_view.writeWord(memmap.memsysctl.itcmcr, 0);
    try std.testing.expectEqual(@as(u32, 0x40), try bus_view.readWord(memmap.memsysctl.itcmcr));
    try std.testing.expectError(error.Unmapped, bus_view.readWord(memmap.itcm_base));
    try bus_view.writeWord(memmap.memsysctl.itcmcr, tcm_mod.cr.en);
    try std.testing.expectEqual(@as(u32, 0x41), try bus_view.readWord(memmap.memsysctl.itcmcr));
    try std.testing.expectEqual(@as(u32, 0x1234_5678), try bus_view.readWord(memmap.itcm_base));
    try std.testing.expectEqual(@as(u32, 0xCAFE_BABE), try bus_view.readWord(memmap.itcm_base + 128 * 1024 - 4));
}
