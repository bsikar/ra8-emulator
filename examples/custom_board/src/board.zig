//! Minimal external `CustomPart` template exercising I2C, SPI, UART, PWM, ADC,
//! telemetry, fault reporting, and control knobs (`RA8EMU-1517`).
const std = @import("std");

const ra8 = @import("ra8");

const custom_part = ra8.board.custom_part;
const hooks = custom_part.hooks;

pub const DemoBoard = struct {
    i2c_reg: u8 = 0,
    spi_bytes: u32 = 0,
    spi_cs: hooks.SpiCsTracker = .{ .port = 4, .pin = 2 },
    uart_bridge: hooks.UartLineBridge = undefined,
    pwm_cool_permille: u16 = 0,
    pwm_warm_permille: u16 = 0,
    sensor_mv: u32 = 1650,
    temp_mc: i64 = 32_000,
    overtemp_fault: bool = false,
    fault_ts_ns: u64 = 0,
    urc_sent: bool = false,

    fn i2cWrite(ctx: *anyopaque, byte: u8) void {
        const self: *DemoBoard = @ptrCast(@alignCast(ctx));
        self.i2c_reg = byte;
    }

    fn i2cRead(ctx: *anyopaque, into: []u8) usize {
        const self: *DemoBoard = @ptrCast(@alignCast(ctx));
        if (into.len == 0) return 0;
        into[0] = if (self.i2c_reg == 0x00) @intCast(@divTrunc(self.temp_mc, 1000)) else 0xA5;
        return 1;
    }

    fn i2cStop(_: *anyopaque) void {}

    fn spiExchange(ctx: *anyopaque, byte: u8) u8 {
        const self: *DemoBoard = @ptrCast(@alignCast(ctx));
        self.spi_bytes +|= 1;
        return byte ^ 0xFF;
    }

    fn uartLine(_: *anyopaque, line: []const u8, reply_buf: []u8) []const u8 {
        if (std.mem.eql(u8, line, "AT")) return std.fmt.bufPrint(reply_buf, "OK\r\n", .{}) catch "";
        if (std.mem.eql(u8, line, "AT+VER")) return std.fmt.bufPrint(reply_buf, "+VER=2.0\r\n", .{}) catch "";
        return std.fmt.bufPrint(reply_buf, "ERROR\r\n", .{}) catch "";
    }

    fn mount(_: ?*anyopaque, allocator: std.mem.Allocator, host: *custom_part.MountHost) anyerror!*anyopaque {
        const self = try allocator.create(DemoBoard);
        self.* = .{};
        self.uart_bridge = hooks.UartLineBridge.init(self, uartLine);
        try host.attachI2c(.riic, .{
            .address = 0x49,
            .context = self,
            .writeFn = i2cWrite,
            .readFn = i2cRead,
            .stopFn = i2cStop,
        });
        try host.attachSpi(0, .{ .context = self, .exchangeFn = spiExchange });
        try host.attachUart(5, self.uart_bridge.device());
        host.pullUpPin(4, 2);
        _ = try host.injectAdcMillivolts(3, self.sensor_mv, 3300, 12);
        return self;
    }

    fn unmount(inst: *anyopaque, allocator: std.mem.Allocator) void {
        const self: *DemoBoard = @ptrCast(@alignCast(inst));
        allocator.destroy(self);
    }

    fn tick(inst: *anyopaque, host: *custom_part.TickHost) void {
        const self: *DemoBoard = @ptrCast(@alignCast(inst));
        _ = self.spi_cs.poll(host.pins);
        if (host.readPwm(10)) |pwm| {
            self.pwm_cool_permille = pwm.duty_a_permille;
            self.pwm_warm_permille = pwm.duty_b_permille;
        } else |_| {}
        _ = host.injectAdcMillivolts(3, self.sensor_mv, 3300, 12) catch {};
        if (!self.urc_sent) {
            host.injectUartRx(5, "+READY\r\n") catch {};
            self.urc_sent = true;
        }
        if (self.temp_mc >= 75_000) {
            if (!self.overtemp_fault) self.fault_ts_ns = host.now_ns;
            self.overtemp_fault = true;
        }
    }

    fn displaySnap(inst: *anyopaque) custom_part.DisplaySnapshot {
        const self: *DemoBoard = @ptrCast(@alignCast(inst));
        return .{
            .width = 1072,
            .height = 1448,
            .gray_levels = 16,
            .frontlight = .{
                .cool_level = self.pwm_cool_permille,
                .warm_level = self.pwm_warm_permille,
                .max_level = 1000,
                .enabled = self.pwm_cool_permille > 0 or self.pwm_warm_permille > 0,
            },
        };
    }

    fn telemetry(inst: *anyopaque, sink: *custom_part.TelemetrySink) void {
        const self: *DemoBoard = @ptrCast(@alignCast(inst));
        sink.emit(.{ .subsystem = "thermal", .key = "temp_mc", .value = .{ .milli = self.temp_mc }, .unit = "mC" });
        sink.emit(.{ .subsystem = "adc", .key = "sensor_mv", .value = .{ .uint = self.sensor_mv }, .unit = "mV" });
        sink.emit(.{ .subsystem = "spi", .key = "bytes", .value = .{ .uint = self.spi_bytes } });
    }

    fn faults(inst: *anyopaque, sink: *custom_part.FaultSink) void {
        const self: *DemoBoard = @ptrCast(@alignCast(inst));
        if (self.overtemp_fault) {
            sink.report(.{
                .code = "BOARD_OVERTEMP",
                .subsystem = "thermal",
                .severity = .critical,
                .message = "board thermal threshold exceeded",
                .timestamp_ns = self.fault_ts_ns,
            });
        }
    }

    fn control(inst: *anyopaque, cmd: []const u8, arg: []const u8, out_buf: []u8) anyerror![]const u8 {
        const self: *DemoBoard = @ptrCast(@alignCast(inst));
        if (std.mem.eql(u8, cmd, "thermal.temp_mc")) {
            self.temp_mc = try std.fmt.parseInt(i64, arg, 10);
            return std.fmt.bufPrint(out_buf, "{d}", .{self.temp_mc});
        }
        if (std.mem.eql(u8, cmd, "adc.sensor_mv")) {
            self.sensor_mv = try std.fmt.parseInt(u32, arg, 10);
            return std.fmt.bufPrint(out_buf, "{d}", .{self.sensor_mv});
        }
        return error.UnknownCommand;
    }

    pub const vtable: custom_part.VTable = .{
        .mountFn = mount,
        .unmountFn = unmount,
        .tickFn = tick,
        .display = .{ .snapshotFn = displaySnap },
        .telemetryFn = telemetry,
        .faultReportFn = faults,
        .controlFn = control,
    };

    pub const part: custom_part.CustomPart = .{
        .name = "demo-sensor-board",
        .aliases = &.{"demo-board"},
        .label = "Demo Custom Sensor Board",
        .description = "External CustomPart SDK v2 template on RA8P1",
        .base_mcu = "ra8p1",
        .panel_dims = .{ .width = 1072, .height = 1448, .ppi = 300, .gray_levels = 16 },
        .vtable = &vtable,
    };
};

pub fn minimalArmElf() [256]u8 {
    var buf: [256]u8 = @splat(0);
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 1;
    buf[5] = 1;
    buf[6] = 1;
    std.mem.writeInt(u16, buf[16..18], 2, .little);
    std.mem.writeInt(u16, buf[18..20], 40, .little);
    std.mem.writeInt(u32, buf[20..24], 1, .little);
    std.mem.writeInt(u32, buf[24..28], 0x0200_0041, .little);
    std.mem.writeInt(u32, buf[28..32], 52, .little);
    std.mem.writeInt(u16, buf[40..42], 52, .little);
    std.mem.writeInt(u16, buf[42..44], 32, .little);
    std.mem.writeInt(u16, buf[44..46], 1, .little);
    std.mem.writeInt(u32, buf[52..56], 1, .little);
    std.mem.writeInt(u32, buf[56..60], 0x80, .little);
    std.mem.writeInt(u32, buf[60..64], 0x0200_0000, .little);
    std.mem.writeInt(u32, buf[64..68], 0x0200_0000, .little);
    std.mem.writeInt(u32, buf[68..72], 0x80, .little);
    std.mem.writeInt(u32, buf[72..76], 0x80, .little);
    std.mem.writeInt(u32, buf[76..80], 5, .little);
    std.mem.writeInt(u32, buf[0x80..0x84], 0x2201_0000, .little);
    std.mem.writeInt(u32, buf[0x84..0x88], 0x0200_0041, .little);
    std.mem.writeInt(u16, buf[0xC0..0xC2], 0xE7FE, .little);
    return buf;
}

test "DemoBoard mounts via BoardRegistry and exercises I2C, SPI, UART, PWM, ADC, and faults" {
    var reg = try ra8.board.BoardRegistry.fromSlice(&.{&DemoBoard.part});
    const elf = minimalArmElf();
    var opened = try ra8.session.openWithRegistry(
        std.testing.allocator,
        std.testing.io,
        .{ .elf_bytes = &elf },
        &reg,
        "demo-board",
    );
    defer opened.deinit();

    const board = opened.board();

    // Configure GPT10 PWM before ticking so TickHost.readPwm samples live duty permille.
    board.pwm.channels[10].period.live = 1000;
    board.pwm.channels[10].compares.a = 400;
    board.pwm.channels[10].compares.b = 200;
    board.pwm.channels[10].cr |= ra8.chip.periph.gpt.control.cst;

    // Exercise SPI0 and UART SCI5 line bridge directly.
    const spi_dev = board.spi.channels[0].device.?;
    try std.testing.expectEqual(@as(u8, 0xA5), spi_dev.exchange(0x5A));
    const uart_dev = board.serial.channels[5].device.?;
    for ("AT+VER") |b| _ = uart_dev.feed(b);
    try std.testing.expectEqualStrings("+VER=2.0\r\n", uart_dev.feed('\r'));

    // Trigger overtemp via control knob and tick the boundary.
    var ctl_buf: [32]u8 = undefined;
    _ = try board.custom_part.?.control("thermal.temp_mc", "82000", &ctl_buf);
    try board.tick(opened.guest(), 100);

    // Async URC landed in SCI5 RX ring (readable once firmware enables CCR0.RE).
    const sci_mod = ra8.chip.periph.sci;
    board.serial.write(sci_mod.regAddress(5, sci_mod.off_ccr0), 4, sci_mod.ccr0.re);
    try std.testing.expect(board.serial.channels[5].readable());
    try std.testing.expectEqual(@as(u16, 2048), try hooks.readAdcCodeOn(&board.adc, 3));

    const info = ra8.session.custom_part.sessionInfo(board);
    try std.testing.expectEqual(@as(u16, 400), info.display.?.frontlight.cool_level);
    try std.testing.expectEqual(@as(u16, 200), info.display.?.frontlight.warm_level);
    try std.testing.expect(info.faults.hasCritical());
    try std.testing.expectEqualStrings("BOARD_OVERTEMP", info.faults.items()[0].code);
}

test "DemoBoard passes CustomPart contract self-test validator (board + history rewind)" {
    const rep = try ra8.session.custom_part_selftest.validateSessionContract(
        std.testing.allocator,
        std.testing.io,
        &DemoBoard.part,
        null,
    );
    try std.testing.expectEqual(@as(usize, 1), rep.board.i2c_riic_count);
    try std.testing.expectEqual(@as(usize, 1), rep.board.spi_count);
    try std.testing.expect(rep.board.uart_count >= 1);
    try std.testing.expect(rep.history_frames_captured >= 2);
}

test "parts.toml manifest parses cleanly against ra8.board.parts_manifest" {
    const manifest = try ra8.board.parts_manifest.parse(@embedFile("parts_toml"));
    try std.testing.expectEqualStrings(DemoBoard.part.name, manifest.board_name);
    try std.testing.expectEqualStrings(DemoBoard.part.base_mcu, manifest.base_mcu);
    try std.testing.expect(!manifest.sd_writable);
    try std.testing.expectEqual(@as(usize, 2), manifest.partItems().len);
    try std.testing.expectEqual(@as(usize, 1), manifest.attachItems().len);
    try std.testing.expectEqualStrings("max17048", manifest.attachItems()[0].name);
}
