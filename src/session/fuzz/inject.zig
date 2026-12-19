//! Programmable fuzz input injection into guest RAM or peripherals
//! (RA8EMU-1439).
//!
//! Supports direct guest RAM buffers (with optional pointer/length register
//! setup for AAPCS fuzz targets), SCI UART RX rings, USBFS setup/bulk OUT
//! pipes, R-Switch Ethernet inbound RX frames, SDHI/SPI SD card blocks, and
//! external NOR flash programming. Uses only public memory/peripheral APIs.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const Cpu = @import("ra8_chip").core.cpu.cpu.Cpu;
const eth_desc = @import("ra8_chip").periph.eth.desc;
const sd_image = @import("ra8_components").sd_card.image;
const Store = @import("ra8_chip").core.cpu.memory.store.Store;

pub const Error = error{
    BadTargetSpec,
    UnsupportedRegister,
    InjectionFailed,
};

pub const RamTarget = struct {
    address: u32,
    max_len: u32 = 256,
    len_address: ?u32 = null,
    ptr_reg: ?u4 = null,
    len_reg: ?u4 = null,
};

pub const UartTarget = struct {
    channel: u8 = 8,
};

pub const UsbTarget = struct {
    pipe: u4 = 1,
    control_setup: bool = false,
};

pub const EthTarget = struct {
    pad_min_frame: bool = false,
};

pub const SdTarget = struct {
    lba: u32 = 0,
    use_sdhi: bool = true,
};

pub const FlashTarget = struct {
    offset: u32 = 0,
};

/// Where mutated fuzz bytes are delivered into the emulated machine.
pub const Target = union(enum) {
    ram: RamTarget,
    uart_rx: UartTarget,
    usb_rx: UsbTarget,
    eth_rx: EthTarget,
    sd_block: SdTarget,
    flash_nor: FlashTarget,

    pub fn kindCode(self: Target) u16 {
        return switch (self) {
            .ram => 1,
            .uart_rx => 2,
            .usb_rx => 3,
            .eth_rx => 4,
            .sd_block => 5,
            .flash_nor => 6,
        };
    }

    pub fn primaryAddress(self: Target) u32 {
        return switch (self) {
            .ram => |r| r.address,
            .uart_rx => |u| u.channel,
            .usb_rx => |u| u.pipe,
            .eth_rx => 0,
            .sd_block => |s| s.lba,
            .flash_nor => |f| f.offset,
        };
    }
};

/// Parse a CLI target specification:
///   ram:ADDR:MAXLEN[:PREG,LREG]
///   uart[:CHANNEL]
///   usb[:PIPE|setup]
///   eth[:pad]
///   sd[:LBA] | sdhi[:LBA] | sdspi[:LBA]
///   flash[:OFFSET]
pub fn parseTarget(spec: []const u8) Error!Target {
    var parts = std.mem.splitScalar(u8, spec, ':');
    const kind = parts.next() orelse return Error.BadTargetSpec;
    if (std.mem.eql(u8, kind, "ram")) return parseRam(&parts);
    if (std.mem.eql(u8, kind, "uart")) return parseUart(&parts);
    if (std.mem.eql(u8, kind, "usb")) return parseUsb(&parts);
    if (std.mem.eql(u8, kind, "eth")) return parseEth(&parts);
    if (std.mem.eql(u8, kind, "sd") or std.mem.eql(u8, kind, "sdhi")) return parseSd(&parts, true);
    if (std.mem.eql(u8, kind, "sdspi")) return parseSd(&parts, false);
    if (std.mem.eql(u8, kind, "flash")) return parseFlash(&parts);
    return Error.BadTargetSpec;
}

fn parseRam(parts: *std.mem.SplitIterator(u8, .scalar)) Error!Target {
    const addr_str = parts.next() orelse return Error.BadTargetSpec;
    const address = parseU32(addr_str) catch return Error.BadTargetSpec;
    var max_len: u32 = 256;
    if (parts.next()) |len_str| {
        max_len = parseU32(len_str) catch return Error.BadTargetSpec;
        if (max_len == 0) return Error.BadTargetSpec;
    }
    var ptr_reg: ?u4 = null;
    var len_reg: ?u4 = null;
    if (parts.next()) |regs_str| {
        var regs = std.mem.splitScalar(u8, regs_str, ',');
        const p_str = regs.next() orelse return Error.BadTargetSpec;
        ptr_reg = parseReg(p_str) orelse return Error.UnsupportedRegister;
        if (regs.next()) |l_str| {
            len_reg = parseReg(l_str) orelse return Error.UnsupportedRegister;
        }
    }
    return .{ .ram = .{
        .address = address,
        .max_len = max_len,
        .ptr_reg = ptr_reg,
        .len_reg = len_reg,
    } };
}

fn parseUart(parts: *std.mem.SplitIterator(u8, .scalar)) Error!Target {
    const ch_str = parts.next() orelse return .{ .uart_rx = .{} };
    const ch = std.fmt.parseInt(u8, ch_str, 0) catch return Error.BadTargetSpec;
    return .{ .uart_rx = .{ .channel = ch } };
}

fn parseUsb(parts: *std.mem.SplitIterator(u8, .scalar)) Error!Target {
    const arg = parts.next() orelse return .{ .usb_rx = .{} };
    if (std.mem.eql(u8, arg, "setup")) {
        return .{ .usb_rx = .{ .pipe = 0, .control_setup = true } };
    }
    const pipe = std.fmt.parseInt(u4, arg, 0) catch return Error.BadTargetSpec;
    return .{ .usb_rx = .{ .pipe = pipe, .control_setup = false } };
}

fn parseEth(parts: *std.mem.SplitIterator(u8, .scalar)) Error!Target {
    const arg = parts.next() orelse return .{ .eth_rx = .{} };
    if (std.mem.eql(u8, arg, "pad")) return .{ .eth_rx = .{ .pad_min_frame = true } };
    return Error.BadTargetSpec;
}

fn parseSd(parts: *std.mem.SplitIterator(u8, .scalar), use_sdhi: bool) Error!Target {
    const lba_str = parts.next() orelse return .{ .sd_block = .{ .use_sdhi = use_sdhi } };
    const lba = parseU32(lba_str) catch return Error.BadTargetSpec;
    return .{ .sd_block = .{ .lba = lba, .use_sdhi = use_sdhi } };
}

fn parseFlash(parts: *std.mem.SplitIterator(u8, .scalar)) Error!Target {
    const off_str = parts.next() orelse return .{ .flash_nor = .{} };
    const off = parseU32(off_str) catch return Error.BadTargetSpec;
    return .{ .flash_nor = .{ .offset = off } };
}

fn parseU32(text: []const u8) !u32 {
    return std.fmt.parseInt(u32, text, 0);
}

fn parseReg(text: []const u8) ?u4 {
    if (text.len < 2 or (text[0] != 'r' and text[0] != 'R')) return null;
    const n = std.fmt.parseInt(u4, text[1..], 10) catch return null;
    return if (n <= 12) n else null;
}

/// Inject `data` into the target guest RAM or peripheral buffer.
/// Returns the number of bytes accepted by the target.
pub fn apply(
    target: Target,
    cpu: *Cpu,
    store: *Store,
    board: *Board,
    data: []const u8,
) anyerror!usize {
    return switch (target) {
        .ram => |ram| applyRam(ram, cpu, store, data),
        .uart_rx => |uart| applyUart(uart, board, data),
        .usb_rx => |usb| applyUsb(usb, board, data),
        .eth_rx => |eth| applyEth(eth, board, data),
        .sd_block => |sd| applySd(sd, board, data),
        .flash_nor => |fl| applyFlash(fl, board, data),
    };
}

fn applyRam(ram: RamTarget, cpu: *Cpu, store: *Store, data: []const u8) anyerror!usize {
    const n = @min(data.len, ram.max_len);
    if (n > 0) {
        try store.write(.none, ram.address, data[0..n]);
    }
    if (ram.len_address) |len_addr| {
        var len_bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &len_bytes, @intCast(n), .little);
        try store.write(.none, len_addr, &len_bytes);
    }
    if (ram.ptr_reg) |r| cpu.regs.set(r, ram.address);
    if (ram.len_reg) |r| cpu.regs.set(r, @intCast(n));
    return n;
}

fn applyUart(uart: UartTarget, board: *Board, data: []const u8) usize {
    if (data.len == 0) return 0;
    board.serial.feed(uart.channel, data);
    return data.len;
}

fn applyUsb(usb: UsbTarget, board: *Board, data: []const u8) usize {
    if (data.len == 0) return 0;
    if (usb.control_setup) {
        var packet: [8]u8 = @splat(0);
        const n = @min(data.len, 8);
        @memcpy(packet[0..n], data[0..n]);
        board.usb.device.setup(packet);
        return n;
    }
    const ok = board.usb.device.endpoints.hostOut(&board.usb.device.pipes, usb.pipe, data);
    return if (ok) data.len else 0;
}

fn applyEth(eth: EthTarget, board: *Board, data: []const u8) usize {
    if (data.len == 0) return 0;
    const max_len = eth_desc.limits.frame_max;
    const n = @min(data.len, max_len);
    if (eth.pad_min_frame and n < 60) {
        var padded: [60]u8 = @splat(0);
        @memcpy(padded[0..n], data[0..n]);
        return if (board.rswitch.peer.offer(&padded)) 60 else 0;
    }
    return if (board.rswitch.peer.offer(data[0..n])) n else 0;
}

fn applySd(sd: SdTarget, board: *Board, data: []const u8) usize {
    if (data.len == 0) return 0;
    const img: *sd_image.Image = if (sd.use_sdhi) &board.host_card.img else &board.sd.img;
    var written: usize = 0;
    var block_idx: u32 = sd.lba;
    while (written < data.len) : (block_idx +%= 1) {
        var block: sd_image.Block = @splat(0);
        const chunk = @min(data.len - written, block.len);
        @memcpy(block[0..chunk], data[written..][0..chunk]);
        if (!img.write(block_idx, &block)) break;
        written += chunk;
    }
    return written;
}

fn applyFlash(fl: FlashTarget, board: *Board, data: []const u8) anyerror!usize {
    if (data.len == 0) return 0;
    if (try board.nor.writeMapped(fl.offset, data)) return data.len;
    var count: usize = 0;
    for (data, 0..) |byte, i| {
        const addr = std.math.add(u32, fl.offset, @as(u32, @intCast(i))) catch break;
        if (!board.nor.holds(addr, 1)) break;
        try board.nor.program(addr, byte);
        count += 1;
    }
    return count;
}

// --- tests ---

test "parseTarget parses all supported injection target forms" {
    const ram = try parseTarget("ram:0x22000000:128:r0,r1");
    try std.testing.expectEqual(@as(u32, 0x2200_0000), ram.ram.address);
    try std.testing.expectEqual(@as(u32, 128), ram.ram.max_len);
    try std.testing.expectEqual(@as(?u4, 0), ram.ram.ptr_reg);
    try std.testing.expectEqual(@as(?u4, 1), ram.ram.len_reg);

    const uart = try parseTarget("uart:3");
    try std.testing.expectEqual(@as(u8, 3), uart.uart_rx.channel);

    const usb_setup = try parseTarget("usb:setup");
    try std.testing.expect(usb_setup.usb_rx.control_setup);

    const eth = try parseTarget("eth:pad");
    try std.testing.expect(eth.eth_rx.pad_min_frame);

    const sd = try parseTarget("sdspi:4");
    try std.testing.expectEqual(@as(u32, 4), sd.sd_block.lba);
    try std.testing.expect(!sd.sd_block.use_sdhi);

    const fl = try parseTarget("flash:0x1000");
    try std.testing.expectEqual(@as(u32, 0x1000), fl.flash_nor.offset);

    try std.testing.expectError(Error.BadTargetSpec, parseTarget("unknown:1"));
}
