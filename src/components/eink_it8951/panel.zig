//! IT8951 SPI word protocol: MSB-first words follow command/data/read preambles.
//! Reads clock a dummy word before their value. Preambles self-frame transactions.
//!
//! SLEEP refuses every command except SYS_RUN. Registers retain writes;
//! LUTAFSR is read-only and reports idle. Loads stop at their declared rectangle,
//! the device-info block stops at twenty words, and stray data words are refused.
//! Each refusal is counted in the panel report.
const std = @import("std");

pub const busy = @import("busy.zig");
const gpio = @import("ra8_chip").periph.gpio;
pub const hrdy = @import("hrdy.zig");
pub const image = @import("image.zig");
pub const mem_burst = @import("mem_burst.zig");
const pixel_load = @import("pixel_load.zig");
const proto = @import("wire.zig");
pub const refresh = @import("refresh.zig");
pub const snapshot = @import("snapshot.zig");
const spi = @import("ra8_chip").periph.spi;
pub const wire = @import("wire.zig");

pub const lut = busy;
pub const line_channel: usize = 0;
pub const register_slots: usize = 64;
/// What the next assembled word means.
const State = enum { preamble, command, data };
const Register = struct {
    address: u16 = 0,
    value: u16 = 0,
};
pub const Panel = struct {
    pub const EventHook = struct { context: *anyopaque, refreshFn: *const fn (*anyopaque, *const Panel) void };
    state: State = .preamble,
    high: ?u8 = null,
    burst: proto.Burst = .{},
    command: ?proto.Command = null,
    data_index: u32 = 0,
    refusing: bool = false,
    awake: bool = true,
    standby: bool = false,
    registers: [register_slots]Register = @splat(Register{}),
    register_count: usize = 0,
    reg_address: u16 = 0,
    vcom_direction: u16 = 0,
    vcom_mv: u16 = proto.vcom.power_on_mv,
    info_index: u16 = 0,

    load_width: u16 = 0,
    load_height: u16 = 0,
    load_x: u16 = 0,
    load_y: u16 = 0,
    load_left: u32 = 0,
    pixels_per_word: u16 = 2,
    load_mode: u16 = 0,
    planes: image.Planes = .{},
    refresh_hook: ?image.RefreshHook = null,
    refresh_log_hook: ?refresh.LogHook = null,
    event_hook: ?EventHook = null,
    loaded_pixels: u32 = 0,
    display_args: [5]u16 = @splat(0),
    display_buf_addr: u32 = proto.info.img_buf_addr,
    mem: mem_burst.MemBurst = .{},
    hrdy_state: hrdy.State = .{},
    hrdy_pins: ?*gpio.Gpio = null,
    hrdy_port: u8 = hrdy.port,
    hrdy_pin: u4 = hrdy.pin,
    film: busy.Lut = .{},
    commands: u32 = 0,
    pixels: u64 = 0,
    refreshes: u32 = 0,
    last_waveform: u16 = 0,
    asleep: u32 = 0,
    overrun: u32 = 0,
    overdrain: u32 = 0,
    stray: u32 = 0,
    read_only: u32 = 0,
    spilled: u32 = 0,

    pub fn init() Panel {
        return .{};
    }

    pub fn deinit(self: *Panel) void {
        self.planes.deinit();
    }

    pub fn attachHrdy(self: *Panel, pins: *gpio.Gpio, pin_port: u8, pin_num: u4) void {
        self.hrdy_pins = pins;
        self.hrdy_port = pin_port;
        self.hrdy_pin = pin_num;
        self.syncHrdy();
    }

    pub fn hrdyReady(self: *const Panel) bool {
        return self.hrdy_state.ready();
    }

    pub fn pollHrdy(self: *Panel) bool {
        const ready = self.hrdy_state.poll();
        self.syncHrdy();
        return ready;
    }

    fn syncHrdy(self: *const Panel) void {
        if (self.hrdy_pins) |pins| self.hrdy_state.sync(pins, self.hrdy_port, self.hrdy_pin);
    }

    pub fn quiet(self: *const Panel) bool {
        return self.commands == 0 and self.stray == 0 and self.asleep == 0 and self.film.quiet();
    }

    pub fn exchange(self: *Panel, tx: u8) u8 {
        if (self.burst.pending()) return self.burst.next();
        const high = self.high orelse {
            self.high = tx;
            return proto.wire.idle_byte;
        };
        self.high = null;
        const word = (@as(u16, high) << proto.wire.byte_bits) | @as(u16, tx);
        self.consumeWord(word);
        return proto.wire.idle_byte;
    }

    pub fn device(self: *Panel) spi.Device {
        return .{ .context = self, .exchangeFn = exchangeThunk };
    }

    fn consumeWord(self: *Panel, word: u16) void {
        switch (self.state) {
            .command => {
                self.state = .preamble;
                self.takeCommand(@fromBackingInt(@intCast(word)));
            },
            .data => {
                self.state = .preamble;
                self.takeData(word);
            },
            .preamble => switch (word) {
                proto.preamble.command => self.state = .command,
                proto.preamble.write => self.state = .data,
                proto.preamble.read => self.burst.stage(self.readValue()),
                else => {},
            },
        }
    }

    fn takeCommand(self: *Panel, command: proto.Command) void {
        self.command = command;
        self.data_index = 0;
        self.refusing = false;
        if (command == .sys_run) {
            self.awake = true;
            self.standby = false;
            self.hrdy_state.forced_busy = false;
            self.commands +%= 1;
            self.syncHrdy();
            return;
        }
        if (!self.awake) {
            if (self.standby and command == .sleep) {
                self.standby = false;
                self.commands +%= 1;
                return;
            }
            self.asleep +%= 1;
            self.refusing = true;
            return;
        }
        _ = self.film.arrive();
        self.commands +%= 1;
        self.hrdy_state.markBusy(1);
        switch (command) {
            .standby => {
                self.awake = false;
                self.standby = true;
            },
            .sleep => {
                self.awake = false;
                self.standby = false;
            },
            .device_info => self.info_index = 0,
            .load_end => self.load_left = 0,
            .mem_bst_rd_s => self.mem.startRead(),
            .mem_bst_end => self.mem.end(),
            else => {},
        }
        self.syncHrdy();
    }

    fn takeData(self: *Panel, word: u16) void {
        const command = self.command orelse {
            self.stray +%= 1;
            return;
        };
        defer self.data_index +%= 1;
        if (self.refusing) return;
        switch (command) {
            .reg_read, .reg_write => self.takeRegisterArg(command, word),
            .mem_bst_rd_t => self.mem.takeArg(self.data_index, word, false),
            .mem_bst_wr => self.mem.takeArg(self.data_index, word, true),
            .vcom => self.takeVcomArg(word),
            .load_img => self.takeFullLoadArg(word),
            .load_area => self.takeLoadArg(word),
            .display_area => self.takeDisplayArg(word, false),
            .display_buf_area => self.takeDisplayArg(word, true),
            else => {},
        }
    }

    fn takeRegisterArg(self: *Panel, command: proto.Command, word: u16) void {
        if (self.data_index == proto.arg.reg_address) {
            self.reg_address = word;
            return;
        }
        if (self.data_index != proto.arg.reg_value or command != .reg_write) return;
        if (self.reg_address == proto.reg.lutafsr) {
            self.read_only +%= 1;
            return;
        }
        self.writeRegister(self.reg_address, word);
    }

    fn takeVcomArg(self: *Panel, word: u16) void {
        if (self.data_index == proto.arg.vcom_direction) {
            self.vcom_direction = word;
            return;
        }
        if (self.data_index == proto.arg.vcom_value and self.vcom_direction == proto.vcom.set) {
            self.vcom_mv = word;
        }
    }

    fn takeFullLoadArg(self: *Panel, word: u16) void {
        if (self.data_index == proto.arg.load_mode) {
            self.load_mode = word;
            self.pixels_per_word = proto.pixelsPerWord(word >> proto.wire.format_shift);
            self.load_x = 0;
            self.load_y = 0;
            self.load_width = self.planes.geometry.width;
            self.load_height = self.planes.geometry.height;
            self.loaded_pixels = 0;
            self.load_left = @as(u32, self.load_width) * @as(u32, self.load_height);
            return;
        }
        pixel_load.takePixels(self, word);
    }

    fn takeLoadArg(self: *Panel, word: u16) void {
        switch (self.data_index) {
            proto.arg.load_mode => {
                self.load_mode = word;
                self.pixels_per_word = proto.pixelsPerWord(word >> proto.wire.format_shift);
                self.loaded_pixels = 0;
                self.load_left = 0;
            },
            proto.arg.load_x => self.load_x = word,
            proto.arg.load_y => self.load_y = word,
            proto.arg.load_width => {
                self.load_width = word;
                self.load_left = 0;
            },
            proto.arg.load_height => {
                self.load_height = word;
                self.load_left = @as(u32, self.load_width) * @as(u32, word);
            },
            else => {
                if (self.data_index >= proto.arg.load_first_pixel) pixel_load.takePixels(self, word);
            },
        }
    }

    fn takeDisplayArg(self: *Panel, word: u16, with_buf_addr: bool) void {
        if (self.data_index < self.display_args.len) self.display_args[self.data_index] = word;
        if (with_buf_addr) {
            if (self.data_index == proto.arg.display_buf_addr_l) {
                self.display_buf_addr = (self.display_buf_addr & 0xFFFF_0000) | word;
                return;
            }
            if (self.data_index != proto.arg.display_buf_addr_h) return;
            self.display_buf_addr = (@as(u32, word) << 16) | (self.display_buf_addr & 0xFFFF);
        } else if (self.data_index != proto.arg.display_waveform) return;
        const mode = self.display_args[proto.arg.display_waveform];
        self.last_waveform = mode;
        if (self.planes.ready()) self.planes.glass.refreshFrom(
            &self.planes.image,
            self.display_args[proto.arg.display_x],
            self.display_args[proto.arg.display_y],
            self.display_args[proto.arg.display_width],
            self.display_args[proto.arg.display_height],
            mode,
        );
        self.refreshes +%= 1;
        self.film.start();
        self.hrdy_state.markBusy(2);
        self.syncHrdy();
        if (self.refresh_hook) |hook| hook.refreshFn(hook.context);
        if (self.event_hook) |hook| hook.refreshFn(hook.context, self);
        refresh.notify(self.refresh_log_hook, self.display_args, mode);
    }
    pub fn latestRefresh(self: *const Panel) refresh.Event {
        return .{
            .x = self.display_args[proto.arg.display_x],
            .y = self.display_args[proto.arg.display_y],
            .width = self.display_args[proto.arg.display_width],
            .height = self.display_args[proto.arg.display_height],
            .waveform = self.last_waveform,
        };
    }
    fn readValue(self: *Panel) u16 {
        const command = self.command orelse return 0;
        if (self.refusing) return 0;
        return switch (command) {
            .reg_read => self.readRegister(self.reg_address),
            .mem_bst_rd_s => self.mem.nextWord(),
            .vcom => self.vcom_mv,
            .device_info => self.nextInfoWord(),
            else => 0,
        };
    }

    fn nextInfoWord(self: *Panel) u16 {
        if (self.info_index >= proto.info.words) {
            self.overdrain +%= 1;
            return 0;
        }
        const value = proto.info.word(self.planes.geometry, self.info_index);
        self.info_index += 1;
        return value;
    }

    pub fn readRegister(self: *Panel, address: u16) u16 {
        if (address == proto.reg.lutafsr) return self.film.poll();
        return self.registerValue(address);
    }

    pub fn registerValue(self: *const Panel, address: u16) u16 {
        if (address == proto.reg.lutafsr) {
            return if (self.film.busy()) busy.status.busy else busy.status.idle;
        }
        for (self.registers[0..self.register_count]) |entry| {
            if (entry.address == address) return entry.value;
        }
        return 0;
    }

    fn writeRegister(self: *Panel, address: u16, value: u16) void {
        for (self.registers[0..self.register_count]) |*entry| {
            if (entry.address == address) {
                entry.value = value;
                return;
            }
        }
        if (self.register_count == self.registers.len) {
            self.spilled +%= 1;
            return;
        }
        self.registers[self.register_count] = .{ .address = address, .value = value };
        self.register_count += 1;
    }
};

fn exchangeThunk(context: *anyopaque, tx: u8) u8 {
    const self: *Panel = @ptrCast(@alignCast(context));
    return self.exchange(tx);
}

test "4 bpp pixels reach a separate glass buffer on refresh" {
    var panel = Panel.init();
    defer panel.deinit();
    sendCommand(&panel, .load_area);
    data(&panel, 0x0020);
    data(&panel, 0);
    data(&panel, 0);
    data(&panel, 2);
    data(&panel, 2);
    data(&panel, 0xF321);

    try std.testing.expectEqual(@as(u8, 17), panel.planes.image.pixel(0, 0));
    try std.testing.expectEqual(@as(u8, 0), panel.planes.glass.pixel(0, 0));
    sendRefresh(&panel, 0, 0, 2, 2);
    const expected = [_]u8{ 17, 34, 51, 255 };
    for (0..2) |y| {
        for (0..2) |x| {
            const got = panel.planes.glass.pixel(@intCast(x), @intCast(y));
            try std.testing.expectEqual(expected[y * 2 + x], got);
        }
    }
}

test "8 bpp pixels reach the glass plane pixel for pixel" {
    var panel = Panel.init();
    defer panel.deinit();
    openLoad(&panel, 2, 2);
    data(&panel, 0x2211);
    data(&panel, 0x4433);
    sendRefresh(&panel, 0, 0, 2, 2);

    const expected = [_]u8{ 0x11, 0x22, 0x33, 0x44 };
    for (0..2) |y| {
        for (0..2) |x| {
            const got = panel.planes.glass.pixel(@intCast(x), @intCast(y));
            try std.testing.expectEqual(expected[y * 2 + x], got);
        }
    }
}

test "big endian rotated pixels map into the declared panel area" {
    var panel = Panel.init();
    defer panel.deinit();
    sendCommand(&panel, .load_area);
    data(&panel, 0x0121); // big endian, 4 bpp, rotate 90 degrees
    data(&panel, 4);
    data(&panel, 5);
    data(&panel, 2);
    data(&panel, 2);
    data(&panel, 0x1234);
    sendRefresh(&panel, 4, 5, 2, 2);

    const expected = [_]u8{ 51, 17, 68, 34 };
    for (0..2) |y| {
        for (0..2) |x| {
            const got = panel.planes.glass.pixel(@intCast(x + 4), @intCast(y + 5));
            try std.testing.expectEqual(expected[y * 2 + x], got);
        }
    }
}

test "a panel nothing touched stays out of the report" {
    var panel = Panel.init();
    try std.testing.expect(panel.quiet());
    try std.testing.expect(panel.awake);
    try std.testing.expectEqual(proto.vcom.power_on_mv, panel.vcom_mv);
}

test "the panel drives the line low while the host clocks a command" {
    var panel = Panel.init();
    try std.testing.expectEqual(@as(u8, 0), panel.exchange(0x60));
    try std.testing.expectEqual(@as(u8, 0), panel.exchange(0x00));
    try std.testing.expectEqual(@as(u8, 0), panel.exchange(0x00));
    try std.testing.expectEqual(@as(u8, 0), panel.exchange(0x01));
    try std.testing.expectEqual(@as(u32, 1), panel.commands);
}

test "a word is assembled MSB first, so a half-clocked word is not one" {
    var panel = Panel.init();
    _ = panel.exchange(0x60);
    try std.testing.expectEqual(@as(u32, 0), panel.commands);
    sendCommand(&panel, .sys_run);
    try std.testing.expectEqual(@as(u32, 0), panel.commands);
}

test "a refresh is counted with the waveform it named" {
    var panel = Panel.init();
    defer panel.deinit();
    sendCommand(&panel, .display_area);
    data(&panel, 0);
    data(&panel, 0);
    data(&panel, 128);
    data(&panel, 128);
    data(&panel, 0x0002);
    try std.testing.expectEqual(@as(u32, 1), panel.refreshes);
    try std.testing.expectEqual(@as(u16, 2), panel.last_waveform);
}

test "a load accounts its pixels at the format the mode word declared" {
    var panel = Panel.init();
    openLoad(&panel, 16, 2);
    data(&panel, 0xAAAA);
    data(&panel, 0x5555);
    try std.testing.expectEqual(@as(u64, 4), panel.pixels);
    try std.testing.expectEqual(@as(u32, 0), panel.overrun);
}

test "a load at 4 bpp puts four pixels in a word, not two" {
    var panel = Panel.init();
    defer panel.deinit();
    sendCommand(&panel, .load_area);
    data(&panel, 0x0020); // 4 bpp
    data(&panel, 0);
    data(&panel, 0);
    data(&panel, 16);
    data(&panel, 2);
    data(&panel, 0xFFFF);
    try std.testing.expectEqual(@as(u64, 4), panel.pixels);
}

// A LOAD IS BOUNDED BY THE RECTANGLE IT DECLARED.

test "a pixel word past the rectangle moves nothing and is counted" {
    var panel = Panel.init();
    openLoad(&panel, 2, 1); // two pixels of room
    data(&panel, 0xFFFF); // takes both
    data(&panel, 0xFFFF); // past the end
    data(&panel, 0xFFFF);
    try std.testing.expectEqual(@as(u64, 2), panel.pixels);
    try std.testing.expectEqual(@as(u32, 2), panel.overrun);
}

test "the last word in a rectangle takes only the pixels left in it" {
    var panel = Panel.init();
    openLoad(&panel, 3, 1); // three pixels, two per word at 8 bpp
    data(&panel, 0xFFFF);
    data(&panel, 0xFFFF);
    try std.testing.expectEqual(@as(u64, 3), panel.pixels);
    try std.testing.expectEqual(@as(u32, 0), panel.overrun);
}

test "an empty rectangle takes no pixels at all" {
    var panel = Panel.init();
    openLoad(&panel, 0, 0);
    data(&panel, 0xFFFF);
    try std.testing.expectEqual(@as(u64, 0), panel.pixels);
    try std.testing.expectEqual(@as(u32, 1), panel.overrun);
}

test "ending the load closes the rectangle" {
    var panel = Panel.init();
    openLoad(&panel, 64, 64);
    data(&panel, 0xFFFF);
    sendCommand(&panel, .load_end);
    openLoad(&panel, 1, 1);
    data(&panel, 0xFFFF);
    data(&panel, 0xFFFF);
    try std.testing.expectEqual(@as(u64, 3), panel.pixels);
    try std.testing.expectEqual(@as(u32, 1), panel.overrun);
}

// A COMMAND NEEDS AN AWAKE PANEL.

test "sleep stops the panel taking commands" {
    var panel = Panel.init();
    defer panel.deinit();
    sendCommand(&panel, .sleep);
    try std.testing.expect(!panel.awake);
    openLoad(&panel, 8, 8);
    data(&panel, 0xFFFF);
    sendCommand(&panel, .display_area);
    data(&panel, 0);
    try std.testing.expectEqual(@as(u64, 0), panel.pixels);
    try std.testing.expectEqual(@as(u32, 0), panel.refreshes);
    try std.testing.expectEqual(@as(u32, 2), panel.asleep);
}

test "sys_run wakes it back up and the next command lands" {
    var panel = Panel.init();
    defer panel.deinit();
    sendCommand(&panel, .sleep);
    sendCommand(&panel, .display_area);
    sendCommand(&panel, .sys_run);
    try std.testing.expect(panel.awake);
    sendCommand(&panel, .display_area);
    data(&panel, 0);
    data(&panel, 0);
    data(&panel, 0);
    data(&panel, 0);
    data(&panel, 0x0003);
    try std.testing.expectEqual(@as(u32, 1), panel.refreshes);
    try std.testing.expectEqual(@as(u32, 1), panel.asleep);
}

test "a read from a sleeping panel answers nothing" {
    var panel = Panel.init();
    sendCommand(&panel, .sleep);
    sendCommand(&panel, .vcom);
    data(&panel, proto.vcom.get);
    try std.testing.expectEqual(@as(u16, 0), read(&panel));
}

test "a refused command's data words are not counted as strays" {
    var panel = Panel.init();
    sendCommand(&panel, .sleep);
    openLoad(&panel, 8, 8);
    try std.testing.expectEqual(@as(u32, 0), panel.stray);
    try std.testing.expectEqual(@as(u32, 1), panel.asleep);
}

// A REGISTER KEEPS WHAT WAS WRITTEN.

test "a written register reads back" {
    var panel = Panel.init();
    sendCommand(&panel, .reg_write);
    data(&panel, 0x1000);
    data(&panel, 0xABCD);
    sendCommand(&panel, .reg_read);
    data(&panel, 0x1000);
    try std.testing.expectEqual(@as(u16, 0xABCD), read(&panel));
}

test "a register nothing wrote reads zero" {
    var panel = Panel.init();
    sendCommand(&panel, .reg_read);
    data(&panel, 0x2000);
    try std.testing.expectEqual(@as(u16, 0), read(&panel));
}

test "LUTAFSR stays the controller's own" {
    var panel = Panel.init();
    sendCommand(&panel, .reg_write);
    data(&panel, proto.reg.lutafsr);
    data(&panel, 0xFFFF);
    try std.testing.expectEqual(@as(u32, 1), panel.read_only);
    sendCommand(&panel, .reg_read);
    data(&panel, proto.reg.lutafsr);
    try std.testing.expectEqual(proto.reg.idle, read(&panel));
}

test "a register write rewrites the slot it already has" {
    var panel = Panel.init();
    sendCommand(&panel, .reg_write);
    data(&panel, 0x1800);
    data(&panel, 1);
    sendCommand(&panel, .reg_write);
    data(&panel, 0x1800);
    data(&panel, 2);
    try std.testing.expectEqual(@as(usize, 1), panel.register_count);
    try std.testing.expectEqual(@as(u16, 2), panel.registerValue(0x1800));
}

test "a table with no room left drops the write and says so" {
    var panel = Panel.init();
    var index: u16 = 0;
    while (index < register_slots + 2) : (index += 1) {
        sendCommand(&panel, .reg_write);
        data(&panel, 0x3000 + index);
        data(&panel, index);
    }
    try std.testing.expectEqual(@as(usize, register_slots), panel.register_count);
    try std.testing.expectEqual(@as(u32, 2), panel.spilled);
}

// THE DEVICE-INFO BLOCK ENDS.

test "the device-info block hands over geometry, img_buf_addr, versions, and then runs out" {
    var panel = Panel.init();
    sendCommand(&panel, .device_info);
    try std.testing.expectEqual(proto.panel.width, read(&panel));
    try std.testing.expectEqual(proto.panel.height, read(&panel));
    const addr_l = read(&panel);
    const addr_h = read(&panel);
    try std.testing.expectEqual(proto.info.img_buf_addr, @as(u32, addr_l) | (@as(u32, addr_h) << 16));
    var index: u16 = 4;
    while (index < proto.info.words) : (index += 1) {
        try std.testing.expectEqual(proto.info.word(proto.panel, index), read(&panel));
    }
    try std.testing.expectEqual(@as(u32, 0), panel.overdrain);
    try std.testing.expectEqual(@as(u16, 0), read(&panel));
    try std.testing.expectEqual(@as(u32, 1), panel.overdrain);
}

test "asking for the block again starts it over" {
    var panel = Panel.init();
    sendCommand(&panel, .device_info);
    _ = read(&panel);
    sendCommand(&panel, .device_info);
    try std.testing.expectEqual(proto.panel.width, read(&panel));
}

// A DATA WORD NEEDS A COMMAND IN FLIGHT.

test "a data word before any command is counted" {
    var panel = Panel.init();
    data(&panel, 0x1234);
    data(&panel, 0x5678);
    try std.testing.expectEqual(@as(u32, 2), panel.stray);
    try std.testing.expectEqual(@as(u32, 0), panel.commands);
}

// VCOM, kept from dev.

test "a vcom set is read back and a get takes no value word" {
    var panel = Panel.init();
    sendCommand(&panel, .vcom);
    data(&panel, proto.vcom.set);
    data(&panel, 2000);
    try std.testing.expectEqual(@as(u16, 2000), panel.vcom_mv);
    sendCommand(&panel, .vcom);
    data(&panel, proto.vcom.get);
    data(&panel, 9999);
    try std.testing.expectEqual(@as(u16, 2000), panel.vcom_mv);
    try std.testing.expectEqual(@as(u16, 2000), read(&panel));
}

test "an unknown preamble word leaves the framing where it was" {
    var panel = Panel.init();
    sendWord(&panel, 0x4242);
    sendCommand(&panel, .sys_run);
    try std.testing.expectEqual(@as(u32, 1), panel.commands);
    try std.testing.expectEqual(@as(u32, 0), panel.stray);
}

test "the panel answers through the SPI device seam" {
    var panel = Panel.init();
    const on_line = panel.device();
    _ = on_line.exchange(0x60);
    _ = on_line.exchange(0x00);
    _ = on_line.exchange(0x00);
    _ = on_line.exchange(0x01);
    try std.testing.expectEqual(@as(u32, 1), panel.commands);
}

test "the panel sits on SPI_B channel 0, where the epaper app drives it" {
    try std.testing.expectEqual(@as(usize, 0), line_channel);
}

test "a resized panel reports its own geometry in the device-info block" {
    var panel = Panel.init();
    panel.planes.resize(.{ .width = 1872, .height = 1404 });
    sendCommand(&panel, .device_info);
    try std.testing.expectEqual(@as(u16, 1872), read(&panel));
    try std.testing.expectEqual(@as(u16, 1404), read(&panel));
}

test "one 8 bpp load fills the full panel without wrapping its data cursor" {
    const width: u16 = 1072;
    const height: u16 = 1448;
    const pixel_count = @as(usize, width) * height;
    var panel = Panel.init();
    defer panel.deinit();
    panel.planes.allocator = std.testing.allocator;
    panel.planes.resize(.{ .width = width, .height = height });

    sendCommand(&panel, .load_area);
    data(&panel, 0x0030);
    data(&panel, 0);
    data(&panel, 0);
    data(&panel, width);
    data(&panel, height);
    for (0..pixel_count / 2) |pair| {
        const first: u8 = @truncate(pair * 2 *% 37 +% 11);
        const second: u8 = @truncate((pair * 2 + 1) *% 37 +% 11);
        data(&panel, @as(u16, second) << 8 | first);
    }

    for (0..pixel_count) |index| {
        const expected: u8 = @truncate(index *% 37 +% 11);
        try std.testing.expectEqual(expected, panel.planes.image.pixels[index]);
    }
    try std.testing.expectEqual(@as(u32, 0), panel.overrun);
    try std.testing.expectEqual(@as(u32, 0), panel.stray);
    try std.testing.expectEqual(@as(u32, 0), panel.asleep);
}

test {
    _ = busy;
    _ = hrdy;
    _ = image;
    _ = mem_burst;
    _ = refresh;
    _ = snapshot;
    _ = wire;
}

/// Clock one 16-bit word at the panel, MSB first, discarding what it drives.
fn sendWord(panel: *Panel, value: u16) void {
    _ = panel.exchange(@intCast(value >> 8));
    _ = panel.exchange(@intCast(value & 0xFF));
}

/// A command word behind its preamble.
fn sendCommand(panel: *Panel, code: proto.Command) void {
    sendWord(panel, proto.preamble.command);
    sendWord(panel, @backingInt(code));
}

/// A data word behind its preamble.
fn data(panel: *Panel, value: u16) void {
    sendWord(panel, proto.preamble.write);
    sendWord(panel, value);
}

/// A read burst: the preamble, the dummy word, then the value.
fn read(panel: *Panel) u16 {
    sendWord(panel, proto.preamble.read);
    _ = panel.exchange(0);
    _ = panel.exchange(0);
    const high = panel.exchange(0);
    const low = panel.exchange(0);
    return (@as(u16, high) << 8) | @as(u16, low);
}

/// The load a well-behaved image performs: one rectangle at 8 bpp.
fn openLoad(panel: *Panel, width: u16, height: u16) void {
    sendCommand(panel, .load_area);
    data(panel, 0x0030); // 8 bpp in the format field
    data(panel, 0); // x
    data(panel, 0); // y
    data(panel, width);
    data(panel, height);
}

fn sendRefresh(panel: *Panel, x: u16, y: u16, width: u16, height: u16) void {
    sendCommand(panel, .display_area);
    data(panel, x);
    data(panel, y);
    data(panel, width);
    data(panel, height);
    data(panel, 0x0002);
}

test "setting load_width to zero resets load_left and avoids divide by zero" {
    var p = Panel.init();
    defer p.deinit();
    openLoad(&p, 4, 4);
    sendCommand(&p, .load_area);
    data(&p, 0x0030);
    data(&p, 0);
    data(&p, 0);
    data(&p, 0); // load_width = 0
    data(&p, 0x1234); // load_height omitted -> must not divide by zero
    try std.testing.expectEqual(@as(u32, 0), p.load_left);
}

test "STANDBY, LD_IMG, DPY_BUF_AREA, memory burst commands, and dynamic HRDY work end to end" {
    var panel = Panel.init();
    defer panel.deinit();
    panel.planes.allocator = std.testing.allocator;
    panel.planes.resize(.{ .width = 4, .height = 2 });
    var pins = gpio.Gpio.init();
    panel.attachHrdy(&pins, hrdy.port, hrdy.pin);
    try std.testing.expect(pins.pinLevel(hrdy.port, hrdy.pin));

    sendCommand(&panel, .standby);
    try std.testing.expect(!panel.awake);
    try std.testing.expect(panel.standby);
    sendCommand(&panel, .sys_run);
    try std.testing.expect(panel.awake);
    try std.testing.expect(!panel.standby);

    sendCommand(&panel, .load_img);
    data(&panel, 0x0030);
    data(&panel, 0x2211);
    data(&panel, 0x4433);
    data(&panel, 0x6655);
    data(&panel, 0x8877);
    sendCommand(&panel, .load_end);
    try std.testing.expectEqual(@as(u8, 0x11), panel.planes.image.pixel(0, 0));
    try std.testing.expectEqual(@as(u8, 0x88), panel.planes.image.pixel(3, 1));

    sendCommand(&panel, .display_buf_area);
    data(&panel, 0);
    data(&panel, 0);
    data(&panel, 4);
    data(&panel, 2);
    data(&panel, proto.waveform.gc16);
    data(&panel, 0x4000);
    data(&panel, 0x0020);
    try std.testing.expectEqual(@as(u32, 0x0020_4000), panel.display_buf_addr);
    try std.testing.expectEqual(@as(u32, 1), panel.refreshes);
    try std.testing.expectEqual(@as(u8, 0x88), panel.planes.glass.pixel(3, 1));
    try std.testing.expect(!panel.hrdyReady());
    try std.testing.expect(!pins.pinLevel(hrdy.port, hrdy.pin));
    while (!panel.pollHrdy()) {}
    try std.testing.expect(pins.pinLevel(hrdy.port, hrdy.pin));

    sendCommand(&panel, .mem_bst_wr);
    data(&panel, 0x0100);
    data(&panel, 0x0012);
    data(&panel, 2);
    data(&panel, 0);
    data(&panel, 0xCAFE);
    data(&panel, 0xBABE);
    sendCommand(&panel, .mem_bst_end);

    sendCommand(&panel, .mem_bst_rd_t);
    data(&panel, 0x0100);
    data(&panel, 0x0012);
    data(&panel, 2);
    data(&panel, 0);
    sendCommand(&panel, .mem_bst_rd_s);
    try std.testing.expectEqual(@as(u16, 0xCAFE), read(&panel));
    try std.testing.expectEqual(@as(u16, 0xBABE), read(&panel));
    sendCommand(&panel, .mem_bst_end);
}
