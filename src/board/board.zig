//! The board: the peripheral bus and every block that answers on it.
//!
//! This is the part of the machine that is not the CPU. main.zig wires a run,
//! the engine owns the CPU, and everything behind an address in the peripheral
//! window lives here so neither knows the list. report.zig narrates a run.

const components = @import("ra8_components");
const event_sink_api = @import("event_sink.zig");
const memory = @import("external/memory.zig");
const run_hook_api = @import("run_hook.zig");

const acmphs = @import("ra8_chip").periph.acmphs;
const adc = @import("ra8_chip").periph.adc;
const agt = @import("ra8_chip").periph.agt;
const bkup = @import("ra8_chip").periph.bkup;
const board_hx6538 = @import("vendor/himax/grove_vision_ai_v2.zig");
const boundary = @import("boundary.zig");
const bus_card = @import("ra8_components").sd_card.bus_card;
const cac = @import("ra8_chip").periph.cac;
const cache = @import("ra8_chip").periph.cache;
const canfd = @import("ra8_chip").periph.canfd;
const ceu = @import("ra8_chip").periph.ceu;
const ckcr = @import("ra8_chip").periph.ckcr;
const ckdiv = @import("ra8_chip").periph.ckdiv;
const clocks = @import("ra8_chip").periph.clocks;
const construct = @import("construct.zig");
const cpscu = @import("ra8_chip").periph.cpscu;
const cpu_ctrl = @import("ra8_chip").periph.cpu_ctrl;
const cpu_dbg = @import("ra8_chip").periph.cpu_dbg;
const crc = @import("ra8_chip").periph.crc;
const custom_part_mod = @import("custom_part.zig");
const dac = @import("ra8_chip").periph.dac;
const dma_bank = @import("ra8_chip").periph.dma_bank;
const dmac = @import("ra8_chip").periph.dmac;
const doc = @import("ra8_chip").periph.doc;
const dotf = @import("ra8_chip").periph.dotf;
const drw = @import("ra8_chip").periph.drw;
const dtc = @import("ra8_chip").periph.dtc;
const eink = @import("ra8_components").eink;
const elc = @import("ra8_chip").periph.elc;
const esp_hosted = @import("ra8_components").esp_hosted;
const fault_clear = @import("ra8_chip").periph.fault.clear;
const fcache = @import("ra8_chip").vendor.renesas.ra8e1.fcache;
const frame_tap = @import("frame_tap.zig");
const glcdc = @import("ra8_chip").periph.glcdc;
const gpio = @import("ra8_chip").periph.gpio;
const gpt = @import("ra8_chip").periph.gpt;
const gptp = @import("ra8_chip").periph.gptp;
const gt911 = @import("ra8_components").gt911;
const gtclkcr = @import("ra8_chip").periph.gtclkcr;
const Guest = @import("ra8_chip").core.cpu.memory.guest.Guest;
const i2c = @import("i2c.zig");
const icu = @import("ra8_chip").periph.icu;
const ipc = @import("ra8_chip").periph.ipc;
const irq_source = @import("ra8_chip").periph.irq_source;
const iwdt = @import("ra8_chip").periph.iwdt;
const lpm = @import("ra8_chip").periph.lpm;
const lvd = @import("ra8_chip").periph.lvd;
const machine_mod = @import("ra8_chip").core.machine;
const mipi_csi = @import("ra8_chip").periph.mipi.csi;
const mipi_dsi = @import("ra8_chip").periph.mipi.dsi;
const mipi_phy = @import("ra8_chip").periph.mipi.phy;
const modem = @import("ra8_components").modem_at;
const mpu = @import("ra8_chip").periph.mpu;
const mpu_guard = @import("ra8_chip").core.mpu_guard;
const mram = @import("ra8_chip").periph.mram;
const mrms = @import("ra8_chip").periph.mrms;
const mstp = @import("ra8_chip").periph.mstp;
const net = @import("net.zig");
const nor_flash = @import("ra8_components").nor_flash;
const npu = @import("ra8_chip").periph.npu;
const octaclk = @import("ra8_chip").periph.octaclk;
const oscsf = @import("ra8_chip").periph.oscsf;
const part = @import("ra8_chip").core.part;
const pdctr = @import("ra8_chip").periph.pdctr;
const pdm = @import("ra8_chip").periph.pdm;
const periph = @import("ra8_chip").periph.registry;
const periph_ext = @import("periph_ext.zig");
const pfs = @import("ra8_chip").periph.pfs;
const pll = @import("ra8_chip").periph.pll;
const poeg = @import("ra8_chip").periph.poeg;
const prcr = @import("ra8_chip").periph.prcr;
const pscu = @import("ra8_chip").periph.pscu;
const ra4t1_periph = @import("ra8_chip").vendor.renesas.ra4t1;
const reboot = @import("ra8_chip").core.reboot;
const reset = @import("ra8_chip").periph.reset;
const rsip = @import("ra8_chip").periph.rsip;
const rtc = @import("ra8_chip").periph.rtc;
const rtt = @import("ra8_chip").periph.rtt;
const sau = @import("ra8_chip").periph.sau;
const scb = @import("ra8_chip").periph.scb;
const sci = @import("ra8_chip").periph.sci;
const sci_input = @import("ra8_chip").periph.sci.input;
const sd_card = @import("ra8_components").sd_card;
const sd_format = @import("ra8_components").sd_card.format;
const sdhi = @import("ra8_chip").periph.sdhi;
const sdramc = @import("ra8_chip").periph.sdramc;
const spi = @import("ra8_chip").periph.spi;
const sram = @import("ra8_chip").periph.sram;
const ssie = @import("ra8_chip").periph.ssie;
const subclock = @import("ra8_chip").periph.subclock;
const sysclk = @import("ra8_chip").periph.sysclk;
const tcm = @import("ra8_chip").periph.tcm;
const Tick = @import("ra8_chip").core.tick.Tick;
const ulpt = @import("ra8_chip").periph.ulpt;
const usb = @import("usb/usb.zig");
const voltage_hazard = @import("ra8_chip").periph.voltage_hazard;
const vscr = @import("ra8_chip").periph.vscr;
const wdt = @import("ra8_chip").periph.wdt;
const xspi = @import("ra8_chip").periph.xspi;

pub const Board = struct {
    /// Where a catalog model's device goes on this board.
    pub const plug = @import("plug.zig");

    bus: periph.Bus,
    modules: mstp.Mstp = .{},
    attribution: pscu.Unit = .{},
    /// GTCLKCR, the GPT bank's clock domain, writable only while stopped.
    gpt_clock: gtclkcr.Unit,
    time: clocks.Time = .{}, // virtual time and its event queue
    run_hook: ?run_hook_api.RunHook = null, // pacing and soak, session-held
    events: icu.Icu,
    /// The event link controller: where a source event drives a peripheral
    /// rather than an NVIC line, and the only way firmware raises an event.
    links: elc.Elc,
    /// The data transfer controller: the other consumer of an event, which
    /// moves bytes on an interrupt instead of letting the CPU take it.
    transfers: dtc.Dtc,
    /// DTC1, CPU1's own transfer controller at DTC0's address.
    transfers1: dtc.Dtc,
    /// DTCSAR: which of DTC0 and DTC1 the boot handed to Non-secure.
    transfer_attribution: dtc.attribution.Unit,
    /// The DMA module gate and its eight channels, both built in attach():
    /// the channels need a pointer to this board's own bank and memory.
    dma: dmac.Dmac,
    dma_module: dma_bank.Bank = .{},
    pins: gpio.Gpio,
    /// The pin function array and the write protect in front of it.
    pinfunc: pfs.Pfs,
    checksum: crc.Crc,
    dataops: doc.Doc,
    accuracy: cac.Cac,
    comparators: acmphs.Acmphs,
    /// The parallel-camera capture engine. No sensor behind it, so the
    /// observable is whether a frame landed in the buffer CDAYR points at.
    capture: ceu.Ceu,
    /// The two 12-bit D/A channels. No result readback on this part, so the
    /// code stream and DACR0.DACEN are the whole observable.
    analog: dac.Dac,
    /// The 16-bit A/D converter. No analog core behind it, so the
    /// observable is which scans ran and what they put in the registers.
    adc: adc.Adc,
    /// Safe shutoff: the request flags that force the GPT outputs of a group
    /// into high impedance, and the state bit firmware reads back to prove it.
    shutoff: poeg.Poeg,
    protection: prcr.Prcr,
    /// Flash cache and wait-cycle control (`FCACHE` @ `0x4001_C100`).
    fcache: fcache.Fcache,
    backup: bkup.Bkup,
    /// VBTBPCR1: the battery power-supply switch stop.
    battery_switch: bkup.pcr1.Pcr1,
    /// The peripheral clock source selects, built in attach() for the same
    /// reason the two below are: each needs this board's own protection.
    branches: ckcr.Ckcr,
    /// The chip-level security attribution: which bus initiators, bus-initiator MPU
    /// windows and CPUs the Secure boot gave away. Built in attach(): every
    /// store is PRC4-gated, so it needs this board's own protection.
    chip_attribution: cpscu.Unit,
    /// SRAMSAR, SRAMSABAR0..3 and SRAMESAR.
    sram_attribution: cpscu.sram.Unit = .{},
    /// CMSAMON/SFSAMON, the code MRAM and SiP flash split the OEM programmed.
    /// An unset CMS keeps the IDAU's bit-28 answer for code.
    memory_monitors: pscu.samon.Unit = .{},
    /// OSPI/SDRAM geometry and timing from the board profile.
    external_memory: memory.Config = .{},
    /// The IDAU over those words and address bit 28. Pointed
    /// at sram_attribution in attach(), where the board's address is final.
    idau: sau.idau.Map = .{},
    /// The handshake CPU0 uses to take the second core out of reset. Keyed,
    /// so nothing lands here without the key the driver writes.
    second_core: cpu_ctrl.CpuCtrl = .{},
    debug_auth: cpu_dbg.Unit = .{},
    /// CPU0's guest memory handle, set when the board attaches to its store.
    cpu0: ?Guest = null,
    /// CPU1's memory, so an event INTSELR hands to CPU1 pends CPU1's NVIC
    /// words in CPU1's own store. Null on a single-core run.
    cpu1: ?Guest = null,
    /// The code-MRAM frequency latches and the prefetch buffer. Keyed
    /// registers, so nothing lands here without the key the driver writes.
    memory_rates: mrms.Mrms = .{},
    /// The MRAM ECC controls and program speed (src/chip/periph/mrms/ecc.zig).
    memory_ecc: mrms.ecc.Ecc = .{},
    /// The SDRAM controller and SDCKOCR (src/chip/periph/sdramc.zig).
    sdram: sdramc.Sdramc = .{},
    ratios: ckdiv.Ckdiv,

    /// The four clock sources and the stabilisation flags that follow their
    /// stop bits. Built in attach(): every store is PRC0-gated, so it needs
    /// a pointer to this board's own protection rather than a copy.
    oscillators: oscsf.Oscillators,
    subclk: subclock.Unit,
    /// LOCOCR: the low-speed oscillator's stop bit.
    loco: subclock.loco.Unit,
    /// The system clock tree: the source CKSEL picks and the dividers under
    /// it. Built in attach(): every store is PRC0-gated and a select is
    /// checked against the stabilisation flags, so it needs pointers to this
    /// board's own protection and oscillators rather than copies.
    tree: sysclk.Tree,
    /// SBYCR / DPSBYCR / LPSCR, behind PRCR.PRC1.
    low_power: lpm.Unit,
    /// DPSIER/DPSIFR/DPSIEGR: which sources may end deep standby.
    standby_cancel: lpm.dps.Dps = .{},
    /// PLLCCR / PLLCCR2 / MOSCWTCR, behind PRCR.PRC0.
    plls: pll.Unit,
    /// VSCR, the core voltage range, behind PRCR.PRC0.
    voltage: vscr.Unit,
    brownout: voltage_hazard.Watch,
    /// The switchable power domains, both gated off at reset: the graphics one
    /// the display blocks live in, and the ESWM one the Ethernet cluster does.
    /// Built in attach(), which is where the PRCR they ask already exists.
    domains: pdctr.Domains,
    display: glcdc.Glcdc,
    /// The run's `panel_vsync` config (RA8EMU R9), stored by the plain run's
    /// fit and a session's options. The wiring applies it once the display has
    /// attached, so the armed clock survives the output stage the attach
    /// builds.
    panel_vsync: ?glcdc.vsync.Config = null,
    /// The 2D drawing engine, in the same domain and drawing into the same
    /// framebuffer the display controller scans out.
    raster: drw.Drw,
    serial: sci.Sci,
    /// The ESP32-C6 on SCI2 Simple-SPI and the Pmod1 sideband pins.
    c6: esp_hosted.C6 = .{},
    /// Host stdin is sampled at each board boundary when --console is set.
    console_input: sci_input.Input = .{},
    /// Host touches sampled at each board boundary under `--touch @PATH`.
    touch_input: gt911.host.Input = .{},
    input_script: components.input_script.Script = .{},
    /// The input landing observer (slice 16), set by the session when it
    /// records history; the boundary passes it into every script dispatch.
    input_landing: ?*const components.input_script.Script.Landing = null,
    /// The system I2C bus: the RIIC controller and the port expander and
    /// camera on it. Populated in attach(), the way the SPI line is.
    wire: i2c.Wire = .{},
    /// The run's `--attach` asks, plugged by wiring after the fitted parts.
    asks: plug.Asks = .{},
    rswitch: net.Rswitch = .{},
    usb: usb.Usb = .{},
    /// The two SPI_B channels. No pin here, so the observable is the frames
    /// a channel actually clocked and the ones a disabled channel only wrote
    /// down.
    spi: spi.Spi,
    /// The e-paper panel, the other thing on the SPI line. Attached in
    /// attach(), which is also where its ready line is driven, because a
    /// firmware HRDY poll reads the pin rather than the panel.
    panel: eink.Panel = .{},
    /// The AT modem on the MikroBUS UART. Attached in attach(), the same
    /// way the card and the panel go on the SPI line: it is a device on
    /// SCI7's line, not a block of its own.
    modem: modem.Modem = .{},
    /// The debug probe draining the firmware's SEGGER RTT ring out of RAM.
    /// It owns no register window at all, so it is not on the bus: attach()
    /// only hands it the machine whose memory it reads.
    trace: rtt.Rtt = .{},
    /// The SD card on the Pmod2 line, the other way an image reaches
    /// storage. Built in attach(): it holds only the blocks something wrote,
    /// so it needs the board's allocator and attach() is where it sits.
    sd: sd_card.Card,
    /// The card as something on SCI0's line. Built in attach(), which is
    /// also where it is handed the card it speaks for: it holds a pointer,
    /// so it cannot be built before the board it points into.
    sd_line: sd_card.line.Line = undefined,
    /// The volume a `--sd-new` format put on that card, for the report. Null
    /// when the card came up blank, which is every run that did not ask.
    sd_volume: ?sd_format.Volume = null,
    /// The extra-MRAM controller: the option-setting memory the MACI
    /// sequencer programs, and the commands it refuses. Built in attach():
    /// the cells are sparse and need the board's allocator, and a program
    /// that lands is written through to the engine's memory.
    options: mram.Mram,
    /// XSPI0's command engine and the sparse octal NOR part behind it.
    flash: xspi.Xspi,
    nor: nor_flash.Flash,
    /// Whether the OSPI was uncovered on a stable OCTACLK. Built in attach():
    /// it reads the clock-select model live, so it cannot exist before it.
    octa: octaclk.Octa,
    /// Decryption-on-the-fly stage ahead of each xSPI controller (no AES core;
    /// tracks control word and conversion area programming).
    cipher: dotf.Dotf,
    /// Observable unmodelled RSIP-E50D crypto/TRNG aperture (0x403B_0000..0x403B_0FFF).
    rsip: rsip.Rsip = .{},
    /// The SD host controller, and the card in its slot (plugged in attach()).
    card: sdhi.Sdhi,
    host_card: bus_card.Card,
    /// SRAM controller ECC side (decoder self-test latches; banks are host memory).
    ecc: sram.Sram,
    /// The two I2S channels. No audio clock in the model, so the observable
    /// is the transmit handshake and the sample stream behind it.
    audio: ssie.Ssie,
    /// The three digital-microphone channels. No mic behind them, so the
    /// observable is whether the FIFO a capture loop drains was ever filled.
    microphone: pdm.Pdm,
    /// The calendar. It keeps its own time and raises the alarm and
    /// periodic events an image would otherwise wait on forever.
    clock: rtc.Rtc,
    /// The two CAN-FD controllers. No bus and no other node here, so the
    /// observable is the internal loopback: which frames actually left a
    /// running channel, and which of those a receive stage took.
    can: canfd.Canfd,
    /// The cross-core mailbox. Only the primary core runs in this build, so
    /// the observable is which pokes were for it and which messages the four
    /// stages actually carried.
    mailbox: ipc.Ipc,
    /// The Ethos-U55 micro-NPU. Only the RA8P1 carries one, so `machine`
    /// decides whether attach() puts it on the bus at all; on the RA8D2 the
    /// window falls through to the sparse bus exactly as it does on dev.
    npu: npu.Npu,
    /// The low-power timer, which keeps counting through Software Standby
    /// and is how a sleeping part wakes itself back up.
    lowpower: ulpt.Ulpt,
    /// The interval timers: ten reloading down-counters, the block an image
    /// asks for a periodic tick from.
    interval: agt.Agt,
    /// The PWM timers: fourteen saw up-counters. No output pin in the model,
    /// so the observable is the count itself and the wrap past the period.
    pwm: gpt.Gpt,
    /// The PDG delay lines in front of GPT channels 0..3.
    pwm_delay: gpt.pdg.Pdg,

    /// The Ethernet PTP timers: two free-running counters an image puts on
    /// network time and then reads back through a latched view.
    ptp: gptp.Gptp,
    monitors: lvd.Lvd,
    watchdog: wdt.Wdt,
    /// The independent watchdog: OFS0 starts it, software cannot stop it,
    /// and only the two-byte IWDTRR sequence keeps it fed.
    heartbeat: iwdt.Iwdt,
    /// The MIPI D-PHY under both display and camera: the LDO and PLL flags
    /// the bring-up sequence waits on before either link is worth starting.
    link: mipi_phy.MipiPhy,
    receiver: mipi_csi.MipiCsi,
    host: mipi_dsi.MipiDsi,
    causes: reset.Reset,
    control: scb.Scb,
    /// CPU0's owed CFSR/HFSR clears: src/chip/periph/fault/clear.zig.
    clears: fault_clear.Clears,
    /// The Arm cache window in the PPB: the geometry the firmware reads out
    /// of CTR before every by-address maintenance call, and the maintenance
    /// it then asks for. Primed and polled like AIRCR beside it.
    caches: cache.Cache,
    /// TCM controller (`0x4001_C800`) and Cortex-M85 ITCMCR/DTCMCR state.
    tcm: tcm.Tcm,
    /// The MPU window, beside the cache one and primed the same way: TYPE is
    /// hardwired, so nothing would have put the region count there.
    regions: mpu.Mpu,
    /// The Non-secure MPU the Zig core banks into.
    regions_ns: mpu.Mpu,
    /// MPU enforcement: the traps kept over the read-only regions while
    /// CTRL.ENABLE stands, and what they caught. Beside the table because
    /// one is what the firmware programmed, the other what the engine does.
    guard: mpu_guard.Guard,
    partitions: sau.Sau,
    ra4t1: ra4t1_periph.State = .{},
    ext: periph_ext.Ext = .{},
    reboot: ?*reboot.Reboot = null,
    event_sink: ?event_sink_api.EventSink = null,
    frame_tap: ?*frame_tap.Tap = null,
    frame_taps: frame_tap.FanOut = .{},
    part: part.Part = .ra8d2,
    /// Explicit machine description; null uses the catalog entry for `part`.
    machine: ?*const machine_mod.Machine = null,
    irq_override: [2]?irq_source.IrqSource = .{ null, null },
    hx: board_hx6538.State = .{},
    custom_part: ?custom_part_mod.Mounted = null,
    pub fn desc(self: *const Board) *const machine_mod.Machine {
        return self.machine orelse machine_mod.catalog.ofPart(self.part);
    }
    pub fn addFrameTap(self: *Board, tap: *frame_tap.Tap) void {
        _ = self.frame_taps.add(tap);
        self.frame_tap = self.frame_taps.first();
    }

    pub fn removeFrameTap(self: *Board, tap: *frame_tap.Tap) void {
        self.frame_taps.remove(tap);
        self.frame_tap = self.frame_taps.first();
    }
    pub const init = construct.build;
    pub const deinit = construct.destroy;
    pub const setCustomPart = construct.setCustomPart;
    pub const tick = boundary.tick;
    pub const tickFrom = boundary.tickFrom;
    pub const raise = boundary.raise;
    pub const irqSource = boundary.irqSource;
    pub const clearIrqLatches = boundary.clearIrqLatches;
    pub const takeResetRequests = boundary.takeResetRequests;
    pub const requestReset = boundary.resetFor;
    pub const requestResetFrom = boundary.resetForFrom;
    pub fn ticker(self: *Board) Tick {
        return .{ .context = self, .tickFn = boundary.tickThunk, .dueFn = boundary.cyclesToDue };
    }
};

test "board shutdown closes its active camera source" {
    var unit = testBoard();
    var probe: TestCloseProbe = .{};
    unit.capture.source = .{ .context = &probe, .vtable = &TestCloseProbe.vtable };
    unit.deinit();
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
}

/// The PPB words the boundary reads, standing in for the engine. AIRCR is
/// the one this file is about; the Arm cache window is read at the same
/// boundary, so the rest of the addresses are plain RAM here, which is what
/// the real mapping gives them.
const TestPpb = struct {
    word: u32 = scb.key.status,
    slots: [16]Slot = @splat(Slot{}),

    const Slot = struct { at: u32 = 0, value: u32 = 0, used: bool = false };

    pub fn readWord(self: *TestPpb, address: u32) !u32 {
        if (address == memmap.scb.aircr) return self.word;
        for (&self.slots) |*slot| {
            if (slot.used and slot.at == address) return slot.value;
        }
        return 0;
    }

    pub fn writeWord(self: *TestPpb, address: u32, value: u32) !void {
        if (address == memmap.scb.aircr) {
            self.word = value;
            return;
        }
        for (&self.slots) |*slot| {
            if (slot.used and slot.at == address) {
                slot.value = value;
                return;
            }
        }
        for (&self.slots) |*slot| {
            if (slot.used) continue;
            slot.* = .{ .at = address, .value = value, .used = true };
            return;
        }
        return error.TooManyWords;
    }

    /// The store `ra8_reset_software_reset` makes.
    fn requestReset(self: *TestPpb) void {
        self.word = (scb.key.write << scb.key.shift) | scb.field.sysresetreq;
    }
};

test "a fresh board reads back a power-on reset" {
    var unit = testBoard();
    defer unit.deinit();
    try std.testing.expect(unit.causes.rstsr0 & reset.cause.porf != 0);
    try std.testing.expect(unit.causes.quiet());
}

test "a watchdog that asked for a reset hands it to the reset block" {
    var unit = testBoard();
    defer unit.deinit();
    var ppb = TestPpb{};
    unit.watchdog.reset_requested = true;
    try unit.takeResetRequests(&ppb);
    try std.testing.expect(unit.causes.latched(reset.cause.wdtrf));
    try std.testing.expect(unit.causes.rstsr0 & reset.cause.porf == 0);
    try std.testing.expectEqual(@as(u32, 1), unit.causes.requests);
    // Taken once: the request is cleared, so the next boundary does not
    // latch a second reboot for the same underflow.
    try std.testing.expect(!unit.watchdog.reset_requested);
    try unit.takeResetRequests(&ppb);
    try std.testing.expectEqual(@as(u32, 1), unit.causes.requests);
}

test "a watchdog that never fired leaves the boot cause alone" {
    var unit = testBoard();
    defer unit.deinit();
    var ppb = TestPpb{};
    try unit.takeResetRequests(&ppb);
    try std.testing.expect(unit.causes.quiet());
    try std.testing.expectEqual(@as(u32, 0), unit.causes.requests);
}

test "an underflow with RSTIRQS set reaches the reset block through the board" {
    var unit = testBoard();
    defer unit.deinit();
    var ppb = TestPpb{};
    // Arm the counter the way the refresh sequence does, ask for a reset on
    // underflow, then run it dry a watchdog count at a time.
    unit.watchdog.wdtrcr = wdt.reset_control.rstirqs;
    unit.watchdog.armed = true;
    unit.watchdog.counter = 1;
    unit.watchdog.count();
    try unit.takeResetRequests(&ppb);
    try std.testing.expect(unit.causes.quiet());
    unit.watchdog.count();
    try unit.takeResetRequests(&ppb);
    try std.testing.expectEqual(@as(u32, 1), unit.watchdog.underflows);
    try std.testing.expect(unit.causes.latched(reset.cause.wdtrf));
}

test "a keyed SYSRESETREQ latches a software cause and asks for the reboot" {
    var unit = testBoard();
    defer unit.deinit();
    var ppb = TestPpb{};
    var pending = reboot.Reboot{ .vector_base = 0x0200_0000 };
    unit.reboot = &pending;
    ppb.requestReset();
    try unit.takeResetRequests(&ppb);
    try std.testing.expect(unit.causes.latched(reset.cause.swrf));
    try std.testing.expect(pending.requested);
    try std.testing.expectEqual(@as(u32, 1), unit.control.requests);
}

test "a watchdog reset asks for the reboot, not only the cause" {
    var unit = testBoard();
    defer unit.deinit();
    var ppb = TestPpb{};
    var pending = reboot.Reboot{ .vector_base = 0x0200_0000 };
    unit.reboot = &pending;
    unit.watchdog.reset_requested = true;
    try unit.takeResetRequests(&ppb);
    try std.testing.expect(unit.causes.latched(reset.cause.wdtrf));
    try std.testing.expect(pending.requested);
}

test "an IWDT reset asks for the reboot too" {
    var unit = testBoard();
    defer unit.deinit();
    var ppb = TestPpb{};
    var pending = reboot.Reboot{ .vector_base = 0x0200_0000 };
    unit.reboot = &pending;
    unit.heartbeat.reset_requested = true;
    try unit.takeResetRequests(&ppb);
    try std.testing.expect(unit.causes.latched(reset.cause.iwdtrf));
    try std.testing.expect(pending.requested);
}

test "a watchdog reset takes the interrupt latches down" {
    var unit = testBoard();
    defer unit.deinit();
    var ppb = TestPpb{};
    var pending = reboot.Reboot{ .vector_base = 0x0200_0000 };
    unit.reboot = &pending;
    unit.events.links[3] = icu.field.ir | 7;
    unit.watchdog.reset_requested = true;
    try unit.takeResetRequests(&ppb);
    try std.testing.expect(!unit.events.latched(3));
}

test "a keyless SYSRESETREQ reboots nothing" {
    var unit = testBoard();
    defer unit.deinit();
    var ppb = TestPpb{};
    var pending = reboot.Reboot{ .vector_base = 0x0200_0000 };
    unit.reboot = &pending;
    ppb.word = scb.field.sysresetreq;
    try unit.takeResetRequests(&ppb);
    try std.testing.expect(!unit.causes.latched(reset.cause.swrf));
    try std.testing.expect(!pending.requested);
    try std.testing.expectEqual(@as(u32, 1), unit.control.rejected);
}

test "a software reset takes the interrupt latches down" {
    var unit = testBoard();
    defer unit.deinit();
    var ppb = TestPpb{};
    unit.events.links[3] = icu.field.ir | 7;
    try std.testing.expect(unit.events.latched(3));
    ppb.requestReset();
    try unit.takeResetRequests(&ppb);
    try std.testing.expect(!unit.events.latched(3));
    // The link itself survives: this tree keeps peripheral state across a
    // reboot, and only the flag would have re-pended into a bare firmware.
    try std.testing.expectEqual(@as(u32, 7), unit.events.links[3] & icu.field.iels);
}

test "an AGT underflow is raised on the boundary that closes at its due time" {
    var store = try Store.init(null);
    defer store.deinit();
    const guest_mem: Guest = .{ .store = &store };
    var unit = testBoard();
    defer unit.deinit();
    try wiring.attachBlocks(&unit, guest_mem);
    const sched = agt.clock.sched;
    // 0x1100 counts at the AGT's PCLKB lands a few thousand ns past the
    // second whole boundary, wide enough that the floor does not round it.
    unit.interval.channels[0] = .{ .counter = 0x1100, .reload = 0xFFFF, .cr = agt.control.tstart };
    try sched.arm(&unit.interval, &unit.time.queue, 0);
    var steps: usize = 0;
    while (unit.interval.channels[0].underflows == 0) : (steps += 1) {
        try std.testing.expect(steps < 8);
        const due = unit.time.queue.next().?;
        try unit.tick(guest_mem, testToDue(unit.ticker(), 50_000));
        // Nothing before the due time underflows, and the boundary that
        // does is the one whose end is that time, not the next whole one.
        // The count rather than `pending`: the boundary hands that to the
        // event path before it returns.
        if (unit.interval.channels[0].underflows != 0) try std.testing.expectEqual(due, unit.time.base.now());
        if (unit.interval.channels[0].underflows == 0) try std.testing.expect(unit.time.base.now() < due);
    }
    try std.testing.expectEqual(@as(usize, 3), steps);
    try std.testing.expect(unit.time.base.now() % 50_000 != 0);
}

test "a WDT underflow lands on the boundary that closes at its due time, carry included" {
    var store = try Store.init(null);
    defer store.deinit();
    const guest_mem: Guest = .{ .store = &store };
    var unit = testBoard();
    defer unit.deinit();
    try wiring.attachBlocks(&unit, guest_mem);
    // Three ticks from underflow, 20000 ns already carried toward the
    // first: due at 130000 ns, off the 50000 grid.
    unit.watchdog.wdtcr = wdt.controlWord(0, 0x1, 3, 3);
    unit.watchdog.wdtrcr = 0;
    unit.watchdog.armed = true;
    unit.watchdog.counter = 0;
    unit.watchdog.pace = wdt.clock.ticksPerCount(0x1) - 3;
    unit.watchdog.carry_ns = 20_000;
    try unit.watchdog.arm(&unit.time.queue, 0);
    try std.testing.expectEqual(@as(?u64, 130_000), unit.time.queue.next());
    var steps: usize = 0;
    while (unit.watchdog.underflows == 0) : (steps += 1) {
        try std.testing.expect(steps < 8);
        try unit.tick(guest_mem, testToDue(unit.ticker(), 50_000));
        if (unit.watchdog.underflows == 0) try std.testing.expect(unit.time.base.now() < 130_000);
    }
    try std.testing.expectEqual(@as(usize, 3), steps);
    try std.testing.expectEqual(@as(u64, 130_000), unit.time.base.now());
}

/// `width`, narrowed to end on the board's next queued event when that is
/// closer, as the run loop sizes a stretch.
fn testToDue(tick: Tick, width: u32) u32 {
    const cycles = tick.cyclesToDue();
    if (cycles == 0 or cycles > std.math.maxInt(u32)) return width;
    const configured: cadence.Cadence = .{ .per_boundary = width };
    return configured.narrowedTo(@intCast(cycles)).per_boundary;
}

/// A bare board with its blocks attached, ready for one boundary.
fn testAttached(unit: *Board, guest_mem: Guest) !void {
    try wiring.attachBlocks(unit, guest_mem);
}

test "a boundary retunes the time base to CPU0's clock from the tree" {
    var store = try Store.init(null);
    defer store.deinit();
    const guest_mem: Guest = .{ .store = &store };
    var unit = testBoard();
    defer unit.deinit();
    try testAttached(&unit, guest_mem);
    // The EK-RA8D2 quickstart: PLL1 at 1 GHz, CPU0 /2 and CPU1 /4.
    unit.plls.pll1 = .{ .ccr = 0xFA02, .ccr2 = 0x451 };
    unit.tree.cksel = @backingInt(sysclk.Source.pll1);
    unit.tree.divcr2 = 0x2021;
    unit.tree.selects = 1;
    try unit.tick(guest_mem, 1_000);
    try std.testing.expectEqual(@as(u64, 500_000_000), unit.time.base.hz);
}

test "an untouched tree and one the rate table cannot price leave the time base alone" {
    var store = try Store.init(null);
    defer store.deinit();
    const guest_mem: Guest = .{ .store = &store };
    var unit = testBoard();
    defer unit.deinit();
    try testAttached(&unit, guest_mem);
    try unit.tick(guest_mem, 1_000);
    try std.testing.expectEqual(clocks.timebase.default_hz, unit.time.base.hz);
    unit.tree.cksel = @backingInt(sysclk.Source.loco);
    unit.tree.selects = 1;
    try unit.tick(guest_mem, 1_000);
    try std.testing.expectEqual(clocks.timebase.default_hz, unit.time.base.hz);
}

const std = @import("std");

const cadence = @import("ra8_chip").core.cadence;
const frame_source = @import("ra8_chip").periph.frame_source;
const memmap = @import("ra8_chip").core.memmap;
const Store = @import("ra8_chip").core.cpu.memory.store.Store;
const wiring = @import("wiring.zig");

const TestCloseProbe = struct {
    calls: usize = 0,

    fn close(context: *anyopaque) void {
        const self: *TestCloseProbe = @ptrCast(@alignCast(context));
        self.calls += 1;
    }

    fn frame(_: *anyopaque, _: u64, _: frame_source.Shape) void {}
    fn fill(_: *anyopaque, _: u32, _: u32, _: []u8) void {}

    const vtable: frame_source.FrameSource.VTable = .{ .frame = frame, .fill = fill, .close = close };
};

/// A board with a bus but no CPU behind it. attach() needs an engine, so the
/// tests that only ask about the peripheral state build the board directly.
fn testBoard() Board {
    return Board.init(std.testing.allocator);
}
