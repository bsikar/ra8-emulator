//! Attach-time block-to-section mapping and micro-checkpoint capture/restore (Section 2.4).
//!
//! Maps peripheral address windows to snapshot sections. When a slot touches
//! peripheral MMIO, PPB/SCS, or Fabric state, only the touched sections are
//! serialized into a micro-checkpoint. Undo restores pre-state sections. Redo
//! restores pre-state, re-executes the slot, and verifies the Blake3 post-digest.
//!
//! Tracking is zero-cost and allocation-free when the window is disarmed.
const board_api = @import("ra8_board");
const components = @import("ra8_components");

const std = @import("std");

const Allocator = std.mem.Allocator;
const board_snap = @import("ra8_board").snapshot.run;

const file = board_snap.file;
const chip = @import("ra8_chip");

const registry = chip.periph.registry;
const memmap = chip.core.memmap;
const board_bus = chip.core.cpu.board_bus;
const micro_sections = @import("micro_sections.zig");

pub const CompactCapture = micro_sections.CompactCapture;
pub const captureCompact = micro_sections.captureCompact;
pub const diffBoardMask = micro_sections.diffMask;
pub const extractBoardMask = micro_sections.extractMask;
const TouchedHook = board_bus.TouchedHook;

const BlockSectionEntry = struct {
    base: u32,
    size: u32,
    section: file.Kind,
};

pub const max_entries: usize = 192;

pub const BlockSectionTable = struct {
    entries: [max_entries]BlockSectionEntry = undefined,
    count: usize = 0,

    pub fn register(self: *BlockSectionTable, base: u32, size: u32, section: file.Kind) !void {
        if (self.count >= max_entries) return error.TableFull;
        self.entries[self.count] = .{ .base = base, .size = size, .section = section };
        self.count += 1;
    }

    pub fn buildFromBus(self: *BlockSectionTable, bus: *const registry.Bus) void {
        for (bus.blocks[0..bus.count]) |block| {
            const kind = sectionForBlockName(block.name);
            self.register(block.base, block.size, kind) catch return;
        }
    }

    pub fn lookup(self: *const BlockSectionTable, address: u32) file.Kind {
        const canonical = registry.canonicalize(address);
        for (self.entries[0..self.count]) |entry| {
            if (canonical >= entry.base and canonical < @as(u64, entry.base) + entry.size) {
                return entry.section;
            }
        }
        if (board_bus.BoardBus.inWindow(address, 1)) return .registry;
        if (address >= memmap.ppb_base and address < memmap.ppb_base + 0x0010_0000) {
            return classifyPpb(address);
        }
        return .memory;
    }
};

fn classifyPpb(address: u32) file.Kind {
    if ((address >= 0xE000_E010 and address <= 0xE000_E01F) or
        (address >= 0xE002_E010 and address <= 0xE002_E01F))
    {
        return .systick;
    }
    if ((address >= 0xE000_ED90 and address <= 0xE000_EDC7) or
        (address >= 0xE000_EDD0 and address <= 0xE000_EDE0) or
        (address >= 0xE000_ED28 and address <= 0xE000_ED2F) or
        address == 0xE000_EDE4)
    {
        return .security;
    }
    if (address == 0xE000_ED88 or (address >= 0xE000_EF34 and address <= 0xE000_EF3C)) {
        return .cpu;
    }
    return .debug_units;
}

const BlockKindRule = struct {
    kind: file.Kind,
    needles: []const []const u8,
};

const block_kind_rules = [_]BlockKindRule{
    .{ .kind = .timers, .needles = &.{ "AGT", "RTC", "ULPT", "WDT", "IWDT", "PTP", "PWM", "GPT" } },
    .{ .kind = .serial, .needles = &.{ "SCI", "UART" } },
    .{ .kind = .sd, .needles = &.{ "SDHI", "SD" } },
    .{ .kind = .wire, .needles = &.{ "RIIC", "I3C" } },
    .{ .kind = .raster, .needles = &.{ "DRW", "RASTER" } },
    .{ .kind = .display, .needles = &.{ "GLCDC", "DISPLAY" } },
    .{ .kind = .panel, .needles = &.{ "EINK", "PANEL" } },
    .{
        .kind = .clocks,
        .needles = &.{ "SYSC", "SOSC", "LOCO", "CKCR", "CKDIV", "PLL", "MOSC", "VSCR", "LPM", "DPS", "PDCTR" },
    },
    .{ .kind = .security, .needles = &.{ "CPSCU", "PSCU", "IDAU", "SAU", "MPU" } },
    .{ .kind = .controllers, .needles = &.{ "MSTP", "CPU_CTRL", "SDRAM", "MRMS", "GTCLKCR" } },
    .{ .kind = .storage, .needles = &.{ "XSPI", "FLASH", "OCTA", "OPTIONS" } },
    .{
        .kind = .signals,
        .needles = &.{ "PFS", "GPIO", "CRC", "DOC", "CAC", "ACMP", "POEG", "VBATT", "MONITOR", "CAUSE" },
    },
    .{ .kind = .datapath, .needles = &.{ "DMAC", "DMA", "DTC", "ELC", "ICU" } },
    .{ .kind = .media, .needles = &.{ "CEU", "SSIE", "AUDIO", "PDM" } },
    .{ .kind = .wired, .needles = &.{ "SPI", "CAN", "MAILBOX", "ECC" } },
    .{ .kind = .channels, .needles = &.{ "ADC", "DAC" } },
    .{ .kind = .usb, .needles = &.{ "USBFS", "USBHS", "USB" } },
    .{ .kind = .rswitch, .needles = &.{ "ETHA", "RMAC", "GWCA", "COMA", "RSWITCH", "GWARIRM", "ETH" } },
    .{ .kind = .npu, .needles = &.{ "NPU", "ETHOS" } },
    .{ .kind = .c6, .needles = &.{ "C6", "ESP" } },
};

pub fn sectionForBlockName(name: []const u8) file.Kind {
    for (block_kind_rules) |rule| {
        if (containsAny(name, rule.needles)) return rule.kind;
    }
    return .registry;
}

fn containsAny(text: []const u8, needles: []const []const u8) bool {
    for (needles) |n| {
        if (std.mem.indexOf(u8, text, n) != null) return true;
    }
    return false;
}

pub const TouchedTracker = struct {
    armed: bool = false,
    touched_mask: u64 = 0,
    table: *const BlockSectionTable,

    pub fn init(table: *const BlockSectionTable) TouchedTracker {
        return .{ .table = table };
    }

    pub fn arm(self: *TouchedTracker) void {
        self.armed = true;
        self.touched_mask = 0;
    }

    pub fn disarm(self: *TouchedTracker) void {
        self.armed = false;
    }

    pub fn clear(self: *TouchedTracker) void {
        self.touched_mask = 0;
    }

    pub fn touch(self: *TouchedTracker, kind: file.Kind) void {
        if (!self.armed) return;
        const k: u32 = @backingInt(kind);
        if (k < 64) {
            self.touched_mask |= (@as(u64, 1) << @intCast(k));
        }
    }

    pub fn isTouched(self: *const TouchedTracker, kind: file.Kind) bool {
        const k: u32 = @backingInt(kind);
        if (k >= 64) return false;
        return (self.touched_mask & (@as(u64, 1) << @intCast(k))) != 0;
    }

    pub fn hasTouched(self: *const TouchedTracker) bool {
        return self.touched_mask != 0;
    }

    pub fn touchedCount(self: *const TouchedTracker) usize {
        return @popCount(self.touched_mask);
    }

    fn onTouch(ctx: *anyopaque, address: u32, is_write: bool) void {
        _ = is_write;
        const self: *TouchedTracker = @ptrCast(@alignCast(ctx));
        if (!self.armed) return;
        const kind = self.table.lookup(address);
        self.touch(kind);
    }

    pub fn hook(self: *TouchedTracker) TouchedHook {
        return .{
            .context = self,
            .touchFn = onTouch,
        };
    }
};

pub const MicroCheckpoint = struct {
    bytes: []u8,
    touched_mask: u64,

    pub fn deinit(self: *MicroCheckpoint, allocator: Allocator) void {
        if (self.bytes.len > 0) allocator.free(self.bytes);
        self.* = undefined;
    }

    pub fn capture(
        allocator: Allocator,
        board: anytype,
        tracker: *const TouchedTracker,
    ) !MicroCheckpoint {
        if (!tracker.hasTouched()) {
            return .{ .bytes = &.{}, .touched_mask = 0 };
        }
        var stream: std.Io.Writer.Allocating = .init(allocator);
        defer stream.deinit();
        try file.writeHeader(&stream.writer);

        var bit: u7 = 1;
        while (bit < 64) : (bit += 1) {
            if ((tracker.touched_mask & (@as(u64, 1) << @intCast(bit))) != 0) {
                const kind: file.Kind = @fromBackingInt(@intCast(bit));
                try saveBoardSection(board, kind, &stream.writer);
            }
        }
        return .{
            .bytes = try allocator.dupe(u8, stream.written()),
            .touched_mask = tracker.touched_mask,
        };
    }

    pub fn restore(self: MicroCheckpoint, board: anytype) !void {
        return restoreBytes(self.bytes, board);
    }
};

pub fn restoreBytes(bytes: []const u8, board: anytype) !void {
    if (bytes.len == 0) return;
    var reader = try file.Reader.open(bytes);
    while (try reader.next()) |section| {
        try loadBoardSection(board, section.kind, bytes);
    }
}

const board_section_codecs = .{
    .{ .kind = file.Kind.timers, .field = "clock", .mod = chip.snapshot.timers },
    .{ .kind = file.Kind.serial, .field = "serial", .mod = chip.periph.sci.snapshot },
    .{ .kind = file.Kind.sd, .field = "sd", .mod = board_api.snapshot.sd },
    .{ .kind = file.Kind.wire, .field = "wire", .mod = board_api.snapshot.wire },
    .{ .kind = file.Kind.raster, .field = "raster", .mod = chip.periph.drw.snapshot },
    .{ .kind = file.Kind.display, .field = "display", .mod = chip.periph.glcdc.snapshot },
    .{ .kind = file.Kind.panel, .field = "panel", .mod = components.eink.snapshot },
    .{ .kind = file.Kind.clocks, .field = "branches", .mod = chip.snapshot.clocks },
    .{ .kind = file.Kind.security, .field = "attribution", .mod = chip.snapshot.security },
    .{ .kind = file.Kind.controllers, .field = "modules", .mod = chip.snapshot.controllers },
    .{ .kind = file.Kind.storage, .field = "flash", .mod = board_api.snapshot.storage },
    .{ .kind = file.Kind.signals, .field = "pins", .mod = chip.snapshot.signals },
    .{ .kind = file.Kind.datapath, .field = "events", .mod = chip.snapshot.datapath },
    .{ .kind = file.Kind.media, .field = "capture", .mod = chip.snapshot.media },
    .{ .kind = file.Kind.wired, .field = "spi", .mod = board_api.snapshot.wired },
    .{ .kind = file.Kind.channels, .field = "analog", .mod = chip.snapshot.channels },
    .{ .kind = file.Kind.usb, .field = "usb", .mod = board_api.snapshot.usb },
    .{ .kind = file.Kind.rswitch, .field = "rswitch", .mod = board_api.snapshot.rswitch },
    .{ .kind = file.Kind.npu, .field = "npu", .mod = chip.periph.npu.snapshot },
    .{ .kind = file.Kind.c6, .field = "c6", .mod = components.esp_hosted.snapshot },
};

fn saveBoardSection(board: anytype, kind: file.Kind, writer: anytype) !void {
    const B = @TypeOf(board.*);
    if (@hasDecl(B, "saveSection")) return board.saveSection(kind, writer);
    if (kind == .registry) {
        if (@hasField(B, "bus")) {
            var counter: std.Io.Writer.Discarding = .init(&.{});
            try board.bus.saveSnapshot(&counter.writer);
            try file.writeSectionHeader(writer, .registry, counter.fullCount());
            try board.bus.saveSnapshot(writer);
        }
        return;
    }
    inline for (board_section_codecs) |entry| {
        if (kind == entry.kind) {
            if (@hasField(B, entry.field)) try entry.mod.save(board, writer);
            return;
        }
    }
}

fn loadBoardSection(board: anytype, kind: file.Kind, bytes: []const u8) !void {
    const B = @TypeOf(board.*);
    if (@hasDecl(B, "loadSection")) return board.loadSection(kind, bytes);
    if (kind == .registry) {
        if (@hasField(B, "bus")) {
            const sec = try file.Reader.find(bytes, .registry) orelse return error.Missing;
            try board.bus.loadSnapshot(sec.payload);
        }
        return;
    }
    inline for (board_section_codecs) |entry| {
        if (kind == entry.kind) {
            if (@hasField(B, entry.field)) try entry.mod.load(board, bytes);
            return;
        }
    }
}
