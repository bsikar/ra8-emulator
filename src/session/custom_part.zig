//! Session integration for external `CustomPart` plugins and `BoardRegistry`
//! (`ra8.session.openWithCustomPart`, `ra8.session.openWithRegistry`, RA8EMU-1512).
//!
//! Surfaces custom-part metadata, display/audio/telemetry snapshots, and
//! unsafe-state fault reports for EIL harnesses, `session_info`, and
//! `fault_report`, plus canonical registry-aware entrypoint signatures for
//! `mcp.runWithRegistry` and `serve.serveWithRegistry`.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const BoardRegistry = @import("ra8_board").registry.BoardRegistry;
const chip = @import("ra8_chip");
const custom_part = @import("ra8_board").custom_part;
const harness = @import("harness/harness.zig");

const CustomPart = custom_part.CustomPart;

pub const OpenError = error{
    UnknownPart,
    UnknownBaseMcu,
};

/// Canonical signature for registry-aware `mcp.runWithRegistry` and
/// `serve.serveWithRegistry` entrypoints.
pub const RunnerFn = *const fn (
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    registry: *const BoardRegistry,
) anyerror!void;

pub const RegistryRunners = struct {
    mcp: ?RunnerFn = null,
    serve: ?RunnerFn = null,
};

pub const FaultReport = struct {
    part_name: []const u8,
    base_mcu: []const u8,
    custom_mounted: bool,
    faults: custom_part.FaultSink,

    pub fn hasAny(self: *const FaultReport) bool {
        return self.faults.hasAny();
    }

    pub fn hasCritical(self: *const FaultReport) bool {
        return self.faults.hasCritical();
    }
};

pub const SessionInfo = struct {
    part_name: []const u8,
    part_label: []const u8,
    base_mcu: []const u8,
    is_custom: bool,
    panel_dims: ?custom_part.PanelDims,
    display: ?custom_part.DisplaySnapshot,
    audio: ?custom_part.AudioSnapshot,
    telemetry: custom_part.TelemetrySink,
    faults: custom_part.FaultSink,
};

/// Open a session with an explicit external `CustomPart` layered on its base MCU.
pub fn openWithCustomPart(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: harness.Options,
    part: *const CustomPart,
) !harness.Harness {
    const base_machine = part.resolveBaseMachine() orelse return OpenError.UnknownBaseMcu;
    var adjusted = options;
    adjusted.machine = base_machine;
    adjusted.device = base_machine.part;
    adjusted.custom_part = part;
    return harness.open(allocator, io, adjusted);
}

/// Open a session by resolving `part_name` against `reg` (falling back to built-in MCUs).
pub fn openWithRegistry(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: harness.Options,
    reg: *const BoardRegistry,
    part_name: []const u8,
) !harness.Harness {
    const resolved = reg.resolve(part_name) orelse return OpenError.UnknownPart;
    return switch (resolved) {
        .builtin => |machine| blk: {
            var adjusted = options;
            adjusted.machine = machine;
            adjusted.device = machine.part;
            adjusted.custom_part = null;
            break :blk harness.open(allocator, io, adjusted);
        },
        .custom => |entry| openWithCustomPart(allocator, io, options, entry.part),
    };
}

/// Collect unsafe-state / fault entries reported by the active custom part (empty for built-ins).
pub fn faultReport(board: *const Board) FaultReport {
    const base_name = board.desc().name;
    if (board.custom_part) |*cp| {
        return .{
            .part_name = cp.spec.name,
            .base_mcu = cp.spec.base_mcu,
            .custom_mounted = cp.isMounted(),
            .faults = cp.collectFaults(),
        };
    }
    return .{
        .part_name = base_name,
        .base_mcu = base_name,
        .custom_mounted = false,
        .faults = .{},
    };
}

/// Collect structured session metadata, display/audio/telemetry snapshots, and faults.
pub fn sessionInfo(board: *const Board) SessionInfo {
    const desc = board.desc();
    if (board.custom_part) |*cp| {
        return .{
            .part_name = cp.spec.name,
            .part_label = cp.spec.label,
            .base_mcu = cp.spec.base_mcu,
            .is_custom = true,
            .panel_dims = cp.spec.panel_dims,
            .display = cp.displaySnapshot(),
            .audio = cp.audioSnapshot(),
            .telemetry = cp.collectTelemetry(),
            .faults = cp.collectFaults(),
        };
    }
    return .{
        .part_name = desc.name,
        .part_label = desc.label,
        .base_mcu = desc.name,
        .is_custom = false,
        .panel_dims = null,
        .display = null,
        .audio = null,
        .telemetry = .{},
        .faults = .{},
    };
}

/// Serialize `FaultReport` as compact JSON for RPC/MCP `fault_report` responses.
pub fn writeFaultReportJson(report: *const FaultReport, writer: anytype) !void {
    try writer.writeAll("{\"part\":\"");
    try writeJsonEscaped(writer, report.part_name);
    try writer.writeAll("\",\"base_mcu\":\"");
    try writeJsonEscaped(writer, report.base_mcu);
    try writer.print("\",\"custom_mounted\":{},\"has_critical\":{},\"faults\":[", .{
        report.custom_mounted,
        report.hasCritical(),
    });
    for (report.faults.items(), 0..) |fault, idx| {
        if (idx > 0) try writer.writeByte(',');
        try writeFaultJson(writer, fault);
    }
    try writer.writeAll("]}");
}

/// Serialize `SessionInfo` as compact JSON for RPC/MCP `session_info` responses.
pub fn writeSessionInfoJson(info: *const SessionInfo, writer: anytype) !void {
    try writer.writeAll("{\"part\":\"");
    try writeJsonEscaped(writer, info.part_name);
    try writer.writeAll("\",\"label\":\"");
    try writeJsonEscaped(writer, info.part_label);
    try writer.writeAll("\",\"base_mcu\":\"");
    try writeJsonEscaped(writer, info.base_mcu);
    try writer.print("\",\"is_custom\":{}", .{info.is_custom});
    if (info.panel_dims) |dims| {
        try writer.print(",\"panel\":{{\"width\":{d},\"height\":{d},\"ppi\":{d},\"gray_levels\":{d}}}", .{
            dims.width, dims.height, dims.ppi, dims.gray_levels,
        });
    }
    try writeTelemetryArrayJson(writer, info.telemetry.items());
    try writer.writeAll(",\"faults\":[");
    for (info.faults.items(), 0..) |fault, idx| {
        if (idx > 0) try writer.writeByte(',');
        try writeFaultJson(writer, fault);
    }
    try writer.writeAll("]}");
}

fn writeFaultJson(writer: anytype, fault: custom_part.CustomFault) !void {
    try writer.writeAll("{\"code\":\"");
    try writeJsonEscaped(writer, fault.code);
    try writer.writeAll("\",\"subsystem\":\"");
    try writeJsonEscaped(writer, fault.subsystem);
    try writer.print("\",\"severity\":\"{s}\",\"message\":\"", .{@tagName(fault.severity)});
    try writeJsonEscaped(writer, fault.message);
    try writer.print("\",\"timestamp_ns\":{d},\"latched\":{}}}", .{ fault.timestamp_ns, fault.latched });
}

fn writeTelemetryArrayJson(writer: anytype, items: []const custom_part.TelemetryEntry) !void {
    try writer.writeAll(",\"telemetry\":[");
    for (items, 0..) |entry, idx| {
        if (idx > 0) try writer.writeByte(',');
        try writer.writeAll("{\"subsystem\":\"");
        try writeJsonEscaped(writer, entry.subsystem);
        try writer.writeAll("\",\"key\":\"");
        try writeJsonEscaped(writer, entry.key);
        try writer.writeAll("\",\"value\":");
        try writeTelemetryValueJson(writer, entry.value);
        try writer.writeAll(",\"unit\":\"");
        try writeJsonEscaped(writer, entry.unit);
        try writer.writeAll("\"}");
    }
    try writer.writeByte(']');
}

fn writeTelemetryValueJson(writer: anytype, value: custom_part.TelemetryValue) !void {
    switch (value) {
        .int => |v| try writer.print("{d}", .{v}),
        .uint => |v| try writer.print("{d}", .{v}),
        .milli => |v| try writer.print("{d}", .{v}),
        .boolean => |v| try writer.print("{}", .{v}),
        .text => |s| {
            try writer.writeByte('"');
            try writeJsonEscaped(writer, s);
            try writer.writeByte('"');
        },
    }
}

fn writeJsonEscaped(writer: anytype, text: []const u8) !void {
    for (text) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => try writer.writeByte(c),
        }
    }
}

test "openWithRegistry mounts external CustomPart, runs I2C/UART/display/telemetry, and reports faults" {
    var reg = try BoardRegistry.fromSlice(&.{&SampleBoard.part_spec});
    const elf_bytes = buildMinimalArmElf();

    var opened = try openWithRegistry(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_bytes = &elf_bytes },
        &reg,
        "sample-twin",
    );
    defer opened.deinit();

    const board = opened.board();
    try std.testing.expect(board.desc().hasNpu());
    try std.testing.expect(board.pins.pinLevel(5, 0));

    // EK-RA8D2 soldered parts are absent on custom board; custom 0x68 IC answers on RIIC.
    try std.testing.expect(board.wire.controller.devices.find(0x43) == null);
    const dev = board.wire.controller.devices.find(0x68).?;
    dev.write(0x12);
    var rx: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), dev.read(&rx));
    try std.testing.expectEqual(@as(u8, 0x12 ^ 0x5A), rx[0]);
    dev.stop();

    // Custom UART device on SCI5 answers AT CR with OK\r\n.
    const uart = board.serial.channels[5].device.?;
    try std.testing.expectEqualStrings("OK\r\n", uart.feed('\r'));

    // Display, touch injection, and control knobs work via Mounted handle.
    const mounted = &board.custom_part.?;
    try std.testing.expect(mounted.injectTouch(.{ .x = 500, .y = 700 }));
    try std.testing.expect(!mounted.injectTouch(.{ .x = 2000, .y = 700 }));
    var ctl_out: [32]u8 = undefined;
    try std.testing.expectEqualStrings("9000", try mounted.control("pd.contract_mv", "9000", &ctl_out));
    try std.testing.expectEqualStrings("fault_armed", try mounted.control("trigger_hot_switch", "", &ctl_out));

    // Tick the board boundary so the custom part captures the virtual timestamp.
    try board.tick(opened.guest(), 64);

    // Fault report and session info surface custom metadata, telemetry, and critical fault.
    const frep = faultReport(board);
    try std.testing.expect(frep.custom_mounted);
    try std.testing.expect(frep.hasCritical());
    try std.testing.expectEqualStrings("AUDIO_RELAY_HOT_SWITCH", frep.faults.items()[0].code);

    const sinfo = sessionInfo(board);
    try std.testing.expect(sinfo.is_custom);
    try std.testing.expectEqualStrings("sample-ext", sinfo.part_name);
    try std.testing.expectEqual(@as(u16, 1072), sinfo.display.?.width);
    try std.testing.expect(!sinfo.audio.?.relays_safe);
    try std.testing.expectEqual(@as(i64, 9000), sinfo.telemetry.find("pd", "contract_mv").?.value.milli);

    var json_buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer json_buf.deinit();
    try writeFaultReportJson(&frep, &json_buf.writer);
    try std.testing.expect(std.mem.indexOf(u8, json_buf.written(), "AUDIO_RELAY_HOT_SWITCH") != null);

    json_buf.clearRetainingCapacity();
    try writeSessionInfoJson(&sinfo, &json_buf.writer);
    try std.testing.expect(std.mem.indexOf(u8, json_buf.written(), "\"width\":1072") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_buf.written(), "\"contract_mv\"") != null);
}

test "openWithRegistry falls back to built-in MCU and refuses unknown names" {
    const reg = BoardRegistry.init();
    const elf_bytes = buildMinimalArmElf();

    try std.testing.expectError(
        OpenError.UnknownPart,
        openWithRegistry(std.testing.allocator, std.testing.io, .{ .elf_bytes = &elf_bytes }, &reg, "nope"),
    );

    var opened = try openWithRegistry(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_bytes = &elf_bytes },
        &reg,
        "ra8p1",
    );
    defer opened.deinit();
    const sinfo = sessionInfo(opened.board());
    try std.testing.expect(!sinfo.is_custom);
    try std.testing.expectEqualStrings("ra8p1", sinfo.part_name);
    try std.testing.expect(!faultReport(opened.board()).hasAny());
}

test "openWithRegistry supports default history_frames > 0 stepping without UnsupportedAttachment" {
    var reg = try BoardRegistry.fromSlice(&.{&SampleBoard.part_spec});
    const elf_bytes = buildMinimalArmElf();
    var opened = try openWithRegistry(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_bytes = &elf_bytes, .history_frames = 8 },
        &reg,
        "sample-ext",
    );
    defer opened.deinit();

    _ = try opened.session().step(.cpu0);
    _ = try opened.session().step(.cpu0);
    try std.testing.expect(opened.board().wire.controller.devices.find(0x68) != null);
    try std.testing.expect(opened.board().serial.channels[5].device != null);
}

test "CustomPart MountHost and TickHost expose SDHI, CEU, SSIE, per-channel RIIC, and pin-edge IRQs" {
    const FullPart = struct {
        cam_closed: bool = false,
        cam_fill_value: u8 = 0x5C,
        audio_meter: custom_part.AudioTapMeter = .{ .data_bits = 16, .channels = 2, .right_justified = true },
        rx_seq: u32 = 0x0102_0304,
        last_sd_cap: u32 = 0,
        last_ceu_frames: u32 = 0,
        last_ssie_tx: u32 = 0,
        pulsed_irq: bool = false,

        fn camFrame(_: *anyopaque, _: u64, _: chip.periph.ceu.camera.frame_source.Shape) void {}
        fn camFill(ctx: *anyopaque, _: u32, _: u32, out: []u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            @memset(out, self.cam_fill_value);
        }
        fn camClose(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.cam_closed = true;
        }
        const cam_vt: chip.periph.ceu.camera.frame_source.FrameSource.VTable = .{
            .frame = camFrame,
            .fill = camFill,
            .close = camClose,
        };
        fn rxNext(ctx: *anyopaque) u32 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const v = self.rx_seq;
            self.rx_seq +%= 1;
            return v;
        }
        fn i2cW(_: *anyopaque, _: u8) void {}
        fn i2cR0(_: *anyopaque, out: []u8) usize {
            if (out.len == 0) return 0;
            out[0] = 0x10;
            return 1;
        }
        fn i2cR1(_: *anyopaque, out: []u8) usize {
            if (out.len == 0) return 0;
            out[0] = 0x21;
            return 1;
        }
        fn i2cS(_: *anyopaque) void {}

        fn mount(_: ?*anyopaque, alloc: std.mem.Allocator, host: *custom_part.MountHost) anyerror!*anyopaque {
            const self = try alloc.create(@This());
            self.* = .{};
            try host.attachI2cChannel(0, .{
                .address = 0x48,
                .context = self,
                .writeFn = i2cW,
                .readFn = i2cR0,
                .stopFn = i2cS,
            });
            try host.attachI2cChannel(1, .{
                .address = 0x48,
                .context = self,
                .writeFn = i2cW,
                .readFn = i2cR1,
                .stopFn = i2cS,
            });
            try host.attachHostSdCard();
            try host.attachCameraSource(.{ .context = self, .vtable = &cam_vt, .label = "custom-cam" });
            try host.attachAudioTap(1, self.audio_meter.tap());
            try host.attachAudioRx(1, .{ .context = self, .nextFn = rxNext });
            host.pullUpPin(0, 9);
            return self;
        }
        fn unmount(inst: *anyopaque, alloc: std.mem.Allocator) void {
            const self: *@This() = @ptrCast(@alignCast(inst));
            // Board.destroy must have already closed capture.source before unmounting!
            std.debug.assert(self.cam_closed);
            alloc.destroy(self);
        }
        fn tick(inst: *anyopaque, host: *custom_part.TickHost) void {
            const self: *@This() = @ptrCast(@alignCast(inst));
            if (host.sdhiStats()) |s| self.last_sd_cap = s.capacity_blocks else |_| {}
            if (host.ceuStats()) |c| self.last_ceu_frames = c.frames else |_| {}
            if (host.ssieStats(1)) |a| self.last_ssie_tx = a.transmitted else |_| {}
            if (!self.pulsed_irq) {
                self.pulsed_irq = true;
                host.setPinInputWithIrq(0, 9, false);
            }
        }
        const vt: custom_part.VTable = .{ .mountFn = mount, .unmountFn = unmount, .tickFn = tick };
        const spec: CustomPart = .{
            .name = "full-hw-board",
            .label = "Full HW Board",
            .base_mcu = "ra8p1",
            .stateless_snapshot = true,
            .vtable = &vt,
        };
    };

    var reg = try BoardRegistry.fromSlice(&.{&FullPart.spec});
    const elf_bytes = buildMinimalArmElf();
    var opened = try openWithRegistry(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_bytes = &elf_bytes, .history_frames = 4 },
        &reg,
        "full-hw-board",
    );
    defer opened.deinit();

    const board = opened.board();
    // Clean SCI0/SPI0/SCI7 on custom board (no phantom EK-RA8D2 parts).
    try std.testing.expect(board.serial.channels[0].device == null);
    try std.testing.expect(board.spi.channels[0].device == null);
    try std.testing.expect(board.serial.channels[7].device == null);

    // Per-channel RIIC0/RIIC1 isolation at identical 0x48 address.
    var b0: [1]u8 = undefined;
    var b1: [1]u8 = undefined;
    _ = board.wire.controller.registryFor(0).find(0x48).?.read(&b0);
    _ = board.wire.controller.registryFor(1).find(0x48).?.read(&b1);
    try std.testing.expectEqual(@as(u8, 0x10), b0[0]);
    try std.testing.expectEqual(@as(u8, 0x21), b1[0]);

    // Real CEU capture uses the custom part's FrameSource.
    const fb: u32 = chip.core.memmap.sram_base + 0x4000;
    board.capture.write(chip.periph.ceu.win_base + chip.periph.ceu.off.capwr, 4, 4 | (@as(u32, 2) << 16));
    board.capture.write(chip.periph.ceu.win_base + chip.periph.ceu.off.cdwdr, 4, 4);
    board.capture.write(chip.periph.ceu.win_base + chip.periph.ceu.off.cdayr, 4, fb);
    board.capture.write(chip.periph.ceu.win_base + chip.periph.ceu.off.capsr, 4, chip.periph.ceu.field.capture_enable);
    var px: [4]u8 = undefined;
    try opened.guest().read(fb, &px);
    try std.testing.expectEqualSlices(u8, &.{ 0x5C, 0x5C, 0x5C, 0x5C }, &px);

    // Real SSIE1 TX tap + RX source.
    const ssie1 = chip.periph.ssie.channelAddress(1);
    board.audio.write(ssie1 + chip.periph.ssie.off_ssicr, 4, chip.periph.ssie.field.ten | 1 | (1 << chip.periph.ssie.tap.dwl_shift) | chip.periph.ssie.tap.pdta);
    board.audio.write(ssie1 + chip.periph.ssie.off_ssiftdr, 4, 8192);
    board.audio.write(ssie1 + chip.periph.ssie.off_ssiftdr, 4, @as(u16, @bitCast(@as(i16, -8192))));
    try std.testing.expectEqual(@as(u32, 0x0102_0304), board.audio.read(ssie1 + 0x1C, 4));

    // Arm P009 (IRQ13) falling-edge IRQ and tick -> verify real ICU event fires!
    const pfs_idx = chip.periph.pfs.Pfs.indexOf(0, 9);
    board.pinfunc.entries[pfs_idx] = chip.periph.pfs.capabilities.field.isel;
    board.events.pins.pins[13] = chip.periph.icu.pin_irq.sense.falling;
    board.events.links[2] = chip.periph.icu.pin_irq.eventOf(.{ .channel = 13, .port = 0, .pin = 9, .falling = true });
    try board.tick(opened.guest(), 64);

    const inst: *FullPart = @ptrCast(@alignCast(board.custom_part.?.instance.?));
    try std.testing.expectEqual(board.host_card.capacity(), inst.last_sd_cap);
    try std.testing.expectEqual(@as(u32, 1), inst.last_ceu_frames);
    try std.testing.expectEqual(@as(u32, 2), inst.last_ssie_tx);
    try std.testing.expectEqual(@as(u64, 1), inst.audio_meter.frames);
    try std.testing.expect(board.events.latched(2));
}

const SampleBoard = struct {
    ticks: u32 = 0,
    i2c_writes: u32 = 0,
    last_i2c_reg: u8 = 0,
    uart_rx_count: u32 = 0,
    touch_count: u32 = 0,
    refreshes: u32 = 1,
    hot_switch_fault: bool = false,
    fault_ts_ns: u64 = 0,
    pd_mv: i64 = 15_000,
    reply_buf: [4]u8 = .{ 'O', 'K', '\r', '\n' },

    fn i2cWrite(ctx: *anyopaque, byte: u8) void {
        const self: *SampleBoard = @ptrCast(@alignCast(ctx));
        self.last_i2c_reg = byte;
        self.i2c_writes += 1;
    }

    fn i2cRead(ctx: *anyopaque, into: []u8) usize {
        const self: *SampleBoard = @ptrCast(@alignCast(ctx));
        if (into.len == 0) return 0;
        into[0] = self.last_i2c_reg ^ 0x5A;
        return 1;
    }

    fn i2cStop(_: *anyopaque) void {}

    fn uartFeed(ctx: *anyopaque, byte: u8) []const u8 {
        const self: *SampleBoard = @ptrCast(@alignCast(ctx));
        self.uart_rx_count += 1;
        return if (byte == '\r') self.reply_buf[0..] else &.{};
    }

    fn mount(_: ?*anyopaque, allocator: std.mem.Allocator, host: *custom_part.MountHost) anyerror!*anyopaque {
        const self = try allocator.create(SampleBoard);
        self.* = .{};
        try host.attachI2c(.riic, .{
            .address = 0x68,
            .context = self,
            .writeFn = i2cWrite,
            .readFn = i2cRead,
            .stopFn = i2cStop,
        });
        try host.attachUart(5, .{
            .context = self,
            .feedFn = uartFeed,
            .spi_only = false,
        });
        host.setPinInput(5, 0, true);
        return self;
    }

    fn unmount(inst: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *SampleBoard = @ptrCast(@alignCast(inst));
        allocator.destroy(self);
    }

    fn tick(inst: *anyopaque, host: *custom_part.TickHost) void {
        const self: *SampleBoard = @ptrCast(@alignCast(inst));
        self.ticks += 1;
        if (self.hot_switch_fault and self.fault_ts_ns == 0) {
            self.fault_ts_ns = host.now_ns;
        }
    }

    fn displaySnap(inst: *anyopaque) custom_part.DisplaySnapshot {
        const self: *SampleBoard = @ptrCast(@alignCast(inst));
        return .{
            .width = 1072,
            .height = 1448,
            .gray_levels = 16,
            .refreshes = self.refreshes,
            .frontlight = .{ .cool_level = 128, .warm_level = 64, .enabled = true },
        };
    }

    fn injectTouch(inst: *anyopaque, point: custom_part.TouchPoint) bool {
        const self: *SampleBoard = @ptrCast(@alignCast(inst));
        if (point.x >= 1072 or point.y >= 1448) return false;
        self.touch_count += 1;
        return true;
    }

    fn audioSnap(inst: *anyopaque) custom_part.AudioSnapshot {
        const self: *SampleBoard = @ptrCast(@alignCast(inst));
        return .{
            .sample_rate_hz = 192_000,
            .bit_depth = 32,
            .volume_half_db = -20,
            .muted = false,
            .route = "4.4mm_bal",
            .amp_mode = "desktop",
            .filter = "minimum_phase",
            .relays_safe = !self.hot_switch_fault,
        };
    }

    fn telemetry(inst: *anyopaque, sink: *custom_part.TelemetrySink) void {
        const self: *SampleBoard = @ptrCast(@alignCast(inst));
        sink.emit(.{ .subsystem = "pd", .key = "contract_mv", .value = .{ .milli = self.pd_mv }, .unit = "mV" });
        sink.emit(.{ .subsystem = "touch", .key = "events", .value = .{ .uint = self.touch_count } });
    }

    fn faults(inst: *anyopaque, sink: *custom_part.FaultSink) void {
        const self: *SampleBoard = @ptrCast(@alignCast(inst));
        if (self.hot_switch_fault) {
            sink.report(.{
                .code = "AUDIO_RELAY_HOT_SWITCH",
                .subsystem = "audio_relays",
                .severity = .critical,
                .message = "relay toggled while output unmuted",
                .timestamp_ns = self.fault_ts_ns,
            });
        }
    }

    fn control(inst: *anyopaque, cmd: []const u8, arg: []const u8, out_buf: []u8) anyerror![]const u8 {
        const self: *SampleBoard = @ptrCast(@alignCast(inst));
        if (std.mem.eql(u8, cmd, "trigger_hot_switch")) {
            self.hot_switch_fault = true;
            return std.fmt.bufPrint(out_buf, "fault_armed", .{});
        }
        if (std.mem.eql(u8, cmd, "pd.contract_mv")) {
            self.pd_mv = try std.fmt.parseInt(i64, arg, 10);
            return std.fmt.bufPrint(out_buf, "{d}", .{self.pd_mv});
        }
        return error.UnknownCommand;
    }

    const vtable: custom_part.VTable = .{
        .mountFn = mount,
        .unmountFn = unmount,
        .tickFn = tick,
        .display = .{ .snapshotFn = displaySnap, .injectTouchFn = injectTouch },
        .audio = .{ .snapshotFn = audioSnap },
        .telemetryFn = telemetry,
        .faultReportFn = faults,
        .controlFn = control,
    };

    const part_spec: CustomPart = .{
        .name = "sample-ext",
        .aliases = &.{"sample-twin"},
        .label = "Sample External Board",
        .base_mcu = "ra8p1",
        .panel_dims = .{ .width = 1072, .height = 1448, .ppi = 300, .gray_levels = 16 },
        .stateless_snapshot = true,
        .vtable = &vtable,
    };
};

fn buildMinimalArmElf() [256]u8 {
    var buf: [256]u8 = @splat(0);
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 1; // ELFCLASS32
    buf[5] = 1; // ELFDATA2LSB
    buf[6] = 1; // EV_CURRENT
    std.mem.writeInt(u16, buf[16..18], 2, .little); // ET_EXEC
    std.mem.writeInt(u16, buf[18..20], 40, .little); // EM_ARM
    std.mem.writeInt(u32, buf[20..24], 1, .little); // EV_CURRENT
    std.mem.writeInt(u32, buf[24..28], 0x0200_0041, .little); // e_entry (Thumb)
    std.mem.writeInt(u32, buf[28..32], 52, .little); // e_phoff
    std.mem.writeInt(u16, buf[40..42], 52, .little); // e_ehsize
    std.mem.writeInt(u16, buf[42..44], 32, .little); // e_phentsize
    std.mem.writeInt(u16, buf[44..46], 1, .little); // e_phnum
    // Program header at offset 52
    std.mem.writeInt(u32, buf[52..56], 1, .little); // PT_LOAD
    std.mem.writeInt(u32, buf[56..60], 0x80, .little); // p_offset
    std.mem.writeInt(u32, buf[60..64], 0x0200_0000, .little); // p_vaddr
    std.mem.writeInt(u32, buf[64..68], 0x0200_0000, .little); // p_paddr
    std.mem.writeInt(u32, buf[68..72], 0x80, .little); // p_filesz
    std.mem.writeInt(u32, buf[72..76], 0x80, .little); // p_memsz
    std.mem.writeInt(u32, buf[76..80], 5, .little); // PF_R | PF_X
    // Vector table at 0x80 -> 0x0200_0000
    std.mem.writeInt(u32, buf[0x80..0x84], 0x2201_0000, .little); // Initial SP
    std.mem.writeInt(u32, buf[0x84..0x88], 0x0200_0041, .little); // Reset handler
    // At 0x80 + 0x40 = 0xC0 -> 0x0200_0040: `b .` (0xE7FE)
    std.mem.writeInt(u16, buf[0xC0..0xC2], 0xE7FE, .little);
    return buf;
}

fn buildWfiIrq0Elf() [256]u8 {
    var buf = buildMinimalArmElf();
    // Reset handler at 0x0200_0061, IRQ0 (vector 16, offset 0x40) at 0x0200_0071.
    std.mem.writeInt(u32, buf[0x84..0x88], 0x0200_0061, .little);
    std.mem.writeInt(u32, buf[0x80 + 0x40 ..][0..4], 0x0200_0071, .little);
    // 0x0200_0060 (file 0xE0): cpsie i (0xB662), wfi (0xBF30), b . (0xE7FE)
    std.mem.writeInt(u16, buf[0xE0..0xE2], 0xB662, .little);
    std.mem.writeInt(u16, buf[0xE2..0xE4], 0xBF30, .little);
    std.mem.writeInt(u16, buf[0xE4..0xE6], 0xE7FE, .little);
    // 0x0200_0070 (file 0xF0): movs r7, #0x42 (0x2742), bx lr (0x4770)
    std.mem.writeInt(u16, buf[0xF0..0xF2], 0x2742, .little);
    std.mem.writeInt(u16, buf[0xF2..0xF4], 0x4770, .little);
    return buf;
}

test "WFI wakes on a CustomPart-scheduled pin-IRQ event with idle_skip enabled" {
    const icu_mod = test_icu_mod;
    const memmap = test_memmap;
    const pfs_mod = test_pfs_mod;

    const WakePart = struct {
        fired: bool = false,
        due_ns: u64 = 25_000,

        fn mount(ctx: ?*anyopaque, _: std.mem.Allocator, host: *custom_part.MountHost) anyerror!*anyopaque {
            host.pullUpPin(0, 9);
            return ctx.?;
        }
        fn tick(inst: *anyopaque, host: *custom_part.TickHost) void {
            const self: *@This() = @ptrCast(@alignCast(inst));
            if (!self.fired and host.now_ns >= self.due_ns) {
                self.fired = true;
                host.setPinInputWithIrq(0, 9, false);
            }
        }
        fn nextDue(inst: *const anyopaque, _: u64) ?u64 {
            const self: *const @This() = @ptrCast(@alignCast(inst));
            return if (self.fired) null else self.due_ns;
        }
    };

    const elf = buildWfiIrq0Elf();
    for ([_]bool{ false, true }) |with_due| {
        var wake: WakePart = .{};
        const vt: custom_part.VTable = .{
            .mountFn = WakePart.mount,
            .tickFn = WakePart.tick,
            .nextDueNsFn = if (with_due) WakePart.nextDue else null,
        };
        const spec: CustomPart = .{
            .name = "wfi-wake-part",
            .label = "WFI Wake Part",
            .base_mcu = "ra8p1",
            .context = &wake,
            .vtable = &vt,
        };

        var opened = try openWithCustomPart(
            std.testing.allocator,
            std.testing.io,
            .{ .elf_bytes = &elf, .idle_skip = true, .history_frames = 0 },
            &spec,
        );
        defer opened.deinit();

        const board = opened.board();
        // Enable P009 ISEL (IRQ13, falling edge) -> IELSR0 -> NVIC IRQ0.
        board.pinfunc.entries[pfs_mod.Pfs.indexOf(0, 9)] = pfs_mod.capabilities.field.isel;
        board.events.pins.pins[13] = icu_mod.pin_irq.sense.falling;
        board.events.links[0] = icu_mod.pin_irq.eventOf(.{ .channel = 13, .port = 0, .pin = 9, .falling = true });
        try opened.guest().writeWord(memmap.nvic.iser, 1);

        // Run past `cpsie i` + `wfi` until IRQ0 handler sets r7 = 0x42.
        try opened.session().setRunBudget(.cpu0, 4_000);
        var rounds: usize = 0;
        while (opened.primaryCpu().regs.low[7] != 0x42 and rounds < 32) : (rounds += 1) {
            _ = try opened.session().run(.cpu0, .cont);
        }
        try std.testing.expect(wake.fired);
        try std.testing.expectEqual(@as(u32, 0x42), opened.primaryCpu().regs.low[7]);
    }
}

const test_icu_mod = @import("ra8_chip").periph.icu;
const test_memmap = @import("ra8_chip").core.memmap;
const test_pfs_mod = @import("ra8_chip").periph.pfs;
