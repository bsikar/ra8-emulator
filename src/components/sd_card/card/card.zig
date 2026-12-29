//! SPI-mode SD card state machine attached to one SPI channel (self-framed on
//! `01xxxxxx` lead bits; no CS pin modelled).
//!
//! - CMD17/CMD24 require prior CMD0/CMD8/CMD55+ACMD41 init (else idle R1, counted).
//! - Out-of-bounds blocks return parameter-error R1 and error token (counted).
//! - CMD59 toggles write CRC16 checking (off at reset; unchecked writes counted).
//!   Reads always emit a valid CRC16.
//! - CMD38 erase requires both CMD32 and CMD33 bounds latched first.
//!
//! Command CRC7, CMD6, SD status, card detect, and write protect are not
//! modelled.
const std = @import("std");

pub const bus_card = @import("../bus/card.zig");
pub const bus_line = @import("../bus/line.zig");
pub const command = @import("../command.zig");
pub const crc = @import("../crc.zig");
pub const dirent = @import("../dirent.zig");
pub const disk_card = @import("../disk_card.zig");
pub const dump = @import("../dump.zig");
pub const fat = @import("../fat.zig");
pub const fat_bpb = @import("../fat_bpb.zig");
pub const fat_dir = @import("../fat_dir.zig");
pub const fat_writer = @import("../fat_writer.zig");
pub const format = @import("../format/format.zig");
pub const format_advice = @import("../format/advice.zig");
pub const image = @import("../image.zig");
pub const line = @import("line.zig");
pub const mkimage = @import("../mkimage.zig");
pub const reply = @import("../reply.zig");
const sd_command = @import("../command.zig");
const sd_reply = @import("../reply.zig");
const sd_trace = @import("../trace.zig");
const sd_write = @import("../write.zig");
pub const snapshot = @import("../snapshot.zig");
const spi = @import("ra8_chip").periph.spi;
pub const trace = @import("../trace.zig");
pub const write = @import("../write.zig");

/// Which SPI_B channel the card is wired to. The model's own rule; see the
/// header.
pub const line_channel: usize = 0;

/// A command frame, as it arrives on the line.
pub const frame = struct {
    pub const length: usize = 6;
    /// The lead bits that open a command: 01xxxxxx.
    const start_bits: u8 = 0x40;
    pub const start_mask: u8 = 0xC0;
    /// The command index in the lead byte.
    pub const index_mask: u8 = 0x3F;
};

/// The wire bytes and the staged reply both live next door, so a caller
/// reaches them through one name rather than two.
pub const Command = sd_command.Command;
pub const token = sd_reply.token;
pub const r1 = sd_reply.r1;

pub const csd = @import("../csd.zig");

pub const Card = struct {
    img: image.Image,
    /// Mid command frame.
    collecting: bool = false,
    cmd: [frame.length]u8 = @splat(0),
    cmd_len: usize = 0,
    /// The last command was CMD55, so the next one is an ACMD.
    app_cmd: bool = false,
    /// ACMD41 has completed: the card is out of idle.
    ready: bool = false,
    /// CMD59: a card in SPI mode starts with data-block CRC checking off.
    crc_checks: bool = false,
    /// The reply the host is part way through clocking out.
    reply: sd_reply.Reply = .{},
    /// An open CMD18 stream, and the block it hands over next.
    stream: bool = false,
    stream_eof: bool = false,
    stream_block: u32 = 0,
    write: sd_write.Write = .{},
    /// The bounds CMD32 and CMD33 latch. Null until one is latched, which is
    /// the whole of the erase divergence.
    erase_lo: ?u32 = null,
    erase_hi: ?u32 = null,
    /// Blocks handed out, blocks taken, and blocks an erase gave back.
    reads: u32 = 0,
    writes: u32 = 0,
    erased: u32 = 0,
    /// Command frames the card completed.
    commands: u32 = 0,
    /// Transfer commands refused because the card was never brought up.
    uninit: u32 = 0,
    /// Blocks addressed past the end of the card.
    past_end: u32 = 0,
    /// Write payloads whose checksum did not match.
    crc_rejects: u32 = 0,
    /// Blocks taken whose checksum did not match, with checking switched off.
    crc_unchecked: u32 = 0,
    /// CMD38 with no range latched.
    erase_seq: u32 = 0,
    /// Write one line per command to stderr. Off unless --trace-sd asked.
    trace: bool = false,

    pub fn init(allocator: std.mem.Allocator) Card {
        return .{ .img = image.Image.init(allocator) };
    }

    pub fn deinit(self: *Card) void {
        self.img.deinit();
    }

    pub fn quiet(self: *const Card) bool {
        return self.commands == 0 and self.reads == 0 and self.writes == 0 and
            self.crc_unchecked == 0;
    }

    /// One byte out, one byte back: the whole of the card's side of the wire.
    pub fn exchange(self: *Card, tx: u8) u8 {
        if (self.reply.pending()) return self.reply.next();
        if (self.write.active()) return self.writeByte(tx);
        if (self.collecting) return self.collect(tx);
        if (tx & frame.start_mask == frame.start_bits) {
            self.collecting = true;
            self.cmd[0] = tx;
            self.cmd_len = 1;
            return token.idle;
        }
        // An open stream: the host clocking idle is asking for the next
        // block. The lead-bit check stays ahead of this so a CMD12 frame
        // interrupts the stream instead of being swallowed as clocking.
        if (self.stream) return self.streamNext();
        return token.idle;
    }

    /// The seam the SPI channel drives the card through.
    pub fn device(self: *Card) spi.Device {
        return .{ .context = self, .exchangeFn = exchangeThunk };
    }

    fn collect(self: *Card, tx: u8) u8 {
        self.cmd[self.cmd_len] = tx;
        self.cmd_len += 1;
        if (self.cmd_len >= frame.length) {
            self.collecting = false;
            self.process();
        }
        return token.idle;
    }

    fn process(self: *Card) void {
        const index: u8 = self.cmd[0] & frame.index_mask;
        const arg = std.mem.readInt(u32, self.cmd[1..5], .big);
        const was_app = self.app_cmd;
        const status: u8 = if (self.ready) r1.ready else r1.idle;
        self.app_cmd = false;
        self.commands +%= 1;
        const cmd: Command = @fromBackingInt(@intCast(index));
        if (self.trace) {
            var buf: sd_trace.Buffer = undefined;
            std.debug.print("{s}\n", .{sd_trace.line(&buf, index, arg, was_app)});
        }
        if (cmd == .app_op_cond and was_app) {
            self.ready = true;
            self.reply.one(r1.ready);
            return;
        }
        if (self.dispatchIdent(cmd, arg, status)) return;
        self.dispatchData(cmd, arg, status);
    }

    /// Bring-up and configuration: the commands that say who the card is.
    fn dispatchIdent(self: *Card, cmd: Command, arg: u32, status: u8) bool {
        switch (cmd) {
            .go_idle => {
                self.ready = false;
                self.stream = false;
                self.stream_eof = false;
                self.erase_lo = null;
                self.erase_hi = null;
                self.reply.one(r1.idle);
            },
            // R7: R1 then the accepted VHS voltage field and echoed check pattern.
            .send_if_cond => {
                const vhs: u8 = @intCast((arg >> 8) & 0x0F);
                const check: u8 = @intCast(arg & 0xFF);
                self.reply.tail(status, .{ 0, 0, if (vhs == 1) 1 else 0, check });
            },
            .app_cmd => {
                self.app_cmd = true;
                self.reply.one(status);
            },
            // R3: R1 then OCR, power-up done with CCS set for a high-capacity
            // card and the 3.3V window.
            .read_ocr => self.reply.tail(status, .{ 0xC0, 0x00, 0x80, 0 }),
            .set_blocklen => self.reply.one(r1.ready),
            // CMD59: bit 0 of the argument switches data-block CRC
            // checking on. Nothing else in the argument is defined.
            .crc_on_off => {
                self.crc_checks = (arg & 1) != 0;
                self.reply.one(r1.ready);
            },
            else => return false,
        }
        return true;
    }

    /// Transfers and erases: the commands that move or lose data.
    fn dispatchData(self: *Card, cmd: Command, arg: u32, status: u8) void {
        switch (cmd) {
            .send_csd => self.sendCsd(),
            .send_cid => self.sendCid(),
            .send_status => self.reply.two(status, 0x00),
            .read_single, .read_multi => self.beginRead(cmd == .read_multi, arg),
            .stop => self.stopRead(status),
            .write_single, .write_multi => self.beginWrite(cmd == .write_multi, arg, status),
            .erase_start => {
                self.erase_lo = arg;
                self.reply.one(status);
            },
            .erase_end => {
                self.erase_hi = arg;
                self.reply.one(status);
            },
            .erase => self.eraseRange(status),
            else => self.reply.one(status),
        }
    }

    fn beginRead(self: *Card, multi: bool, block: u32) void {
        self.stream = false;
        self.stream_eof = false;
        if (!self.ready) {
            self.uninit +%= 1;
            self.reply.one(r1.idle);
            return;
        }
        var payload: image.Block = undefined;
        if (!self.img.read(block, &payload)) {
            self.past_end +%= 1;
            self.reply.two(r1.parameter, token.read_error);
            return;
        }
        self.reply.block(&payload);
        self.reads +%= 1;
        self.stream = multi;
        if (std.math.add(u32, block, 1)) |next| {
            self.stream_block = next;
        } else |_| {
            self.stream_eof = true;
        }
    }

    /// The next block of an open CMD18 stream. Mid-stream blocks carry no R1:
    /// the card just sends the next data token.
    fn streamNext(self: *Card) u8 {
        var payload: image.Block = undefined;
        if (self.stream_eof or !self.img.read(self.stream_block, &payload)) {
            self.past_end +%= 1;
            self.stream = false;
            self.stream_eof = false;
            self.reply.one(token.read_error);
            return self.reply.next();
        }
        self.reply.block(&payload);
        self.reads +%= 1;
        if (std.math.add(u32, self.stream_block, 1)) |next| {
            self.stream_block = next;
        } else |_| {
            self.stream_eof = true;
        }
        // A block mid-stream carries no status byte.
        self.reply.skipStatus();
        return self.reply.next();
    }

    /// CMD12 closes a stream: a stuff byte the driver discards, R1, then one
    /// busy byte, which is how long a card holds the line after a stop.
    fn stopRead(self: *Card, status: u8) void {
        self.stream = false;
        self.stream_eof = false;
        self.reply.tail(token.idle, .{ status, token.busy, token.idle, token.idle });
        self.reply.len = 4;
    }

    fn beginWrite(self: *Card, multi: bool, block: u32, status: u8) void {
        self.stream = false;
        self.stream_eof = false;
        if (!self.ready) {
            self.uninit +%= 1;
            self.reply.one(r1.idle);
            return;
        }
        self.reply.one(status);
        self.write.begin(block, multi);
    }

    fn writeByte(self: *Card, tx: u8) u8 {
        switch (self.write.feed(tx)) {
            .none => {},
            .stopped => {
                // Program time, then the line comes back up.
                self.reply.two(token.busy, token.idle);
            },
            .commit => |done| self.commit(done),
        }
        return token.idle;
    }

    fn commit(self: *Card, done: sd_write.Commit) void {
        if (!done.crc_ok) {
            if (self.crc_checks) {
                self.crc_rejects +%= 1;
                self.reply.dataResponse(token.crc_error);
                return;
            }
            self.crc_unchecked +%= 1;
        }
        if (!self.img.write(done.block, &self.write.buf)) {
            self.past_end +%= 1;
            self.reply.dataResponse(token.write_error);
            return;
        }
        self.writes +%= 1;
        self.reply.dataResponse(token.accepted);
    }

    fn eraseRange(self: *Card, status: u8) void {
        if (!self.ready) {
            self.uninit +%= 1;
            self.reply.one(r1.idle);
            return;
        }
        const lo = self.erase_lo orelse {
            self.erase_seq +%= 1;
            self.reply.one(r1.parameter);
            return;
        };
        const hi = self.erase_hi orelse {
            self.erase_seq +%= 1;
            self.reply.one(r1.parameter);
            return;
        };
        self.erase_lo = null;
        self.erase_hi = null;
        if (hi < lo) {
            self.reply.one(status);
            return;
        }
        if (!self.img.inRange(lo)) {
            self.past_end +%= 1;
            self.reply.one(r1.parameter);
            return;
        }
        const last = @min(hi, self.img.capacity_blocks - 1);
        self.erased +%= self.img.zero(lo, last);
        self.reply.one(status);
    }

    /// CMD9: a CSD v2.0 register whose capacity field is the image's own, so
    /// a driver sizing the card sees the card it actually gets.
    fn sendCsd(self: *Card) void {
        var block: [csd.length]u8 = @splat(0);
        block[0] = csd.version;
        const size = self.img.csize();
        block[csd.csize_high] = @intCast((size >> 16) & csd.high_mask);
        block[csd.csize_mid] = @intCast((size >> 8) & 0xFF);
        block[csd.csize_low] = @intCast(size & 0xFF);
        self.reply.block(&block);
    }

    fn sendCid(self: *Card) void {
        const cid = [16]u8{
            0x03, 'R',  'A',  'R',  'A',  '8',  'S',  'D',
            0x10, 0x12, 0x34, 0x56, 0x78, 0x01, 0x91, 0x01,
        };
        self.reply.block(&cid);
    }
};

fn exchangeThunk(context: *anyopaque, tx: u8) u8 {
    const self: *Card = @ptrCast(@alignCast(context));
    return self.exchange(tx);
}

test "a card nobody has talked to is quiet" {
    var card = unit();
    defer card.deinit();
    try std.testing.expect(card.quiet());
    try std.testing.expectEqual(token.idle, card.exchange(token.idle));
}

test "the bring-up sequence takes the card out of idle" {
    var card = unit();
    defer card.deinit();
    try bringUp(&card);
    try std.testing.expect(!card.quiet());
}

test "CMD8 echoes the check pattern back" {
    var card = unit();
    defer card.deinit();
    try std.testing.expectEqual(r1.idle, sendCommand(&card, 8, 0x1AA));
    try std.testing.expectEqual(@as(u8, 0), card.exchange(token.idle));
    try std.testing.expectEqual(@as(u8, 0), card.exchange(token.idle));
    try std.testing.expectEqual(@as(u8, 1), card.exchange(token.idle));
    try std.testing.expectEqual(@as(u8, 0xAA), card.exchange(token.idle));
}

test "CMD58 reports a high-capacity card once it is up" {
    var card = unit();
    defer card.deinit();
    try bringUp(&card);
    try std.testing.expectEqual(r1.ready, sendCommand(&card, 58, 0));
    try std.testing.expectEqual(@as(u8, 0xC0), card.exchange(token.idle));
    drain(&card, 3);
}

test "ACMD41 without the CMD55 ahead of it does not bring the card up" {
    var card = unit();
    defer card.deinit();
    try std.testing.expectEqual(r1.idle, sendCommand(&card, 41, 0));
    try std.testing.expect(!card.ready);
}

test "a read before the card is up is refused, which dev serves" {
    var card = unit();
    defer card.deinit();
    try std.testing.expectEqual(r1.idle, sendCommand(&card, 17, 0));
    try std.testing.expectEqual(token.idle, card.exchange(token.idle));
    try std.testing.expectEqual(@as(u32, 1), card.uninit);
    try std.testing.expectEqual(@as(u32, 0), card.reads);
}

test "a write before the card is up is refused too" {
    var card = unit();
    defer card.deinit();
    try std.testing.expectEqual(r1.idle, sendCommand(&card, 24, 0));
    try std.testing.expectEqual(@as(u32, 1), card.uninit);
    try std.testing.expect(!card.write.active());
}

test "CMD17 hands over a block and its checksum" {
    var card = unit();
    defer card.deinit();
    try bringUp(&card);
    try std.testing.expectEqual(r1.ready, sendCommand(&card, 17, 2));
    var payload: [block_bytes]u8 = undefined;
    try takeBlock(&card, &payload);
    for (payload) |byte| {
        try std.testing.expectEqual(@as(u8, 0), byte);
    }
    try std.testing.expectEqual(@as(u32, 1), card.reads);
}

test "a block written by CMD24 reads back through CMD17" {
    var card = unit();
    defer card.deinit();
    try bringUp(&card);
    try std.testing.expectEqual(r1.ready, sendCommand(&card, 24, 9));
    const filled: [block_bytes]u8 = @splat(0x5A);
    try std.testing.expectEqual(token.accepted, sendBlock(&card, 0x5A, crc.crc16(&filled)));
    drain(&card, 2);
    try std.testing.expectEqual(@as(u32, 1), card.writes);
    try std.testing.expectEqual(r1.ready, sendCommand(&card, 17, 9));
    var payload: [block_bytes]u8 = undefined;
    try takeBlock(&card, &payload);
    try std.testing.expectEqualSlices(u8, &filled, &payload);
}

test "a write payload whose checksum is wrong is refused once CMD59 turns checking on" {
    var card = unit();
    defer card.deinit();
    try bringUp(&card);
    try std.testing.expectEqual(r1.ready, sendCommand(&card, 59, 1));
    try std.testing.expect(card.crc_checks);
    _ = sendCommand(&card, 24, 4);
    try std.testing.expectEqual(token.crc_error, sendBlock(&card, 0x11, 0));
    try std.testing.expectEqual(@as(u32, 1), card.crc_rejects);
    try std.testing.expectEqual(@as(u32, 0), card.writes);
    try std.testing.expectEqual(@as(usize, 0), card.img.held());
}

test "a card in SPI mode comes up with CRC checking off" {
    var card = unit();
    defer card.deinit();
    try bringUp(&card);
    try std.testing.expect(!card.crc_checks);
}

test "a wrong checksum is taken while checking is off, the way ra8_sdmmc_spi writes" {
    var card = unit();
    defer card.deinit();
    try bringUp(&card);
    _ = sendCommand(&card, 24, 4);
    // ra8_sdmmc_spi clocks two idle bytes where the checksum goes.
    try std.testing.expectEqual(token.accepted, sendBlock(&card, 0x11, 0xFFFF));
    try std.testing.expectEqual(@as(u32, 1), card.writes);
    try std.testing.expectEqual(@as(u32, 1), card.crc_unchecked);
    try std.testing.expectEqual(@as(u32, 0), card.crc_rejects);
    try std.testing.expectEqual(@as(usize, 1), card.img.held());
}

test "a right checksum is not counted as unchecked" {
    var card = unit();
    defer card.deinit();
    try bringUp(&card);
    _ = sendCommand(&card, 24, 4);
    const filled: [block_bytes]u8 = @splat(0x11);
    try std.testing.expectEqual(token.accepted, sendBlock(&card, 0x11, crc.crc16(&filled)));
    try std.testing.expectEqual(@as(u32, 1), card.writes);
    try std.testing.expectEqual(@as(u32, 0), card.crc_unchecked);
}

test "CMD59 with bit zero clear switches checking back off" {
    var card = unit();
    defer card.deinit();
    try bringUp(&card);
    _ = sendCommand(&card, 59, 1);
    try std.testing.expect(card.crc_checks);
    try std.testing.expectEqual(r1.ready, sendCommand(&card, 59, 0));
    try std.testing.expect(!card.crc_checks);
    _ = sendCommand(&card, 24, 4);
    try std.testing.expectEqual(token.accepted, sendBlock(&card, 0x11, 0xFFFF));
}

test "a block taken with an unchecked checksum is not a quiet card" {
    var card = unit();
    defer card.deinit();
    try bringUp(&card);
    _ = sendCommand(&card, 24, 4);
    _ = sendBlock(&card, 0x11, 0xFFFF);
    try std.testing.expect(!card.quiet());
    try std.testing.expectEqual(@as(u32, 1), card.crc_unchecked);
}

test "a block past the end of the card is a read error, not zeros" {
    var card = unit();
    defer card.deinit();
    try bringUp(&card);
    const past = image.geometry.default_capacity_blocks;
    try std.testing.expectEqual(r1.parameter, sendCommand(&card, 17, past));
    try std.testing.expectEqual(token.read_error, card.exchange(token.idle));
    try std.testing.expectEqual(@as(u32, 1), card.past_end);
}

test "a write past the end of the card is not stored" {
    var card = unit();
    defer card.deinit();
    try bringUp(&card);
    const past = image.geometry.default_capacity_blocks;
    _ = sendCommand(&card, 24, past);
    const filled: [block_bytes]u8 = @splat(7);
    try std.testing.expectEqual(token.write_error, sendBlock(&card, 7, crc.crc16(&filled)));
    try std.testing.expectEqual(@as(u32, 1), card.past_end);
    try std.testing.expectEqual(@as(usize, 0), card.img.held());
}

test "CMD18 keeps streaming blocks until CMD12 stops it" {
    var card = unit();
    defer card.deinit();
    try bringUp(&card);
    try std.testing.expectEqual(r1.ready, sendCommand(&card, 18, 0));
    var payload: [block_bytes]u8 = undefined;
    try takeBlock(&card, &payload);
    // Idle clocking fetches the next block, with no R1 in front of it.
    try takeBlock(&card, &payload);
    try std.testing.expectEqual(@as(u32, 2), card.stream_block);
    _ = sendCommand(&card, 12, 0);
    try std.testing.expect(!card.stream);
    try std.testing.expectEqual(@as(u32, 2), card.reads);
}

test "an erase with no range latched is refused, which dev runs on block zero" {
    var card = unit();
    defer card.deinit();
    try bringUp(&card);
    const filled: [block_bytes]u8 = @splat(0xEE);
    _ = sendCommand(&card, 24, 0);
    _ = sendBlock(&card, 0xEE, crc.crc16(&filled));
    drain(&card, 2);
    try std.testing.expectEqual(r1.parameter, sendCommand(&card, 38, 0));
    try std.testing.expectEqual(@as(u32, 1), card.erase_seq);
    try std.testing.expectEqual(@as(usize, 1), card.img.held());
}

test "CMD32 and CMD33 latch a range CMD38 then erases" {
    var card = unit();
    defer card.deinit();
    try bringUp(&card);
    const filled: [block_bytes]u8 = @splat(0xEE);
    _ = sendCommand(&card, 24, 6);
    _ = sendBlock(&card, 0xEE, crc.crc16(&filled));
    drain(&card, 2);
    try std.testing.expectEqual(r1.ready, sendCommand(&card, 32, 6));
    try std.testing.expectEqual(r1.ready, sendCommand(&card, 33, 7));
    try std.testing.expectEqual(r1.ready, sendCommand(&card, 38, 0));
    try std.testing.expectEqual(@as(u32, 1), card.erased);
    try std.testing.expectEqual(@as(usize, 0), card.img.held());
}

test "the range is spent once it is erased" {
    var card = unit();
    defer card.deinit();
    try bringUp(&card);
    _ = sendCommand(&card, 32, 0);
    _ = sendCommand(&card, 33, 1);
    _ = sendCommand(&card, 38, 0);
    try std.testing.expectEqual(r1.parameter, sendCommand(&card, 38, 0));
    try std.testing.expectEqual(@as(u32, 1), card.erase_seq);
}

test "CMD9 sizes the card the image actually gives" {
    var card = unit();
    defer card.deinit();
    try bringUp(&card);
    try std.testing.expectEqual(r1.ready, sendCommand(&card, 9, 0));
    var csd_bytes: [16]u8 = undefined;
    try takeBlock(&card, &csd_bytes);
    const csize = (@as(u32, csd_bytes[7] & 0x3F) << 16) | (@as(u32, csd_bytes[8]) << 8) | csd_bytes[9];
    try std.testing.expectEqual(card.img.csize(), csize);
    try std.testing.expectEqual(@as(u8, 0x40), csd_bytes[0]);
}

test "a multi-block write takes the blocks in order and stop-tran ends it" {
    var card = unit();
    defer card.deinit();
    try bringUp(&card);
    _ = sendCommand(&card, 25, 30);
    const first: [block_bytes]u8 = @splat(1);
    _ = card.exchange(sd_write.host_token.multi);
    var index: usize = 0;
    while (index < block_bytes) : (index += 1) {
        _ = card.exchange(1);
    }
    const sum = crc.crc16(&first);
    _ = card.exchange(@intCast(sum >> 8));
    _ = card.exchange(@intCast(sum & 0xFF));
    try std.testing.expectEqual(token.accepted, card.exchange(token.idle));
    drain(&card, 2);
    _ = card.exchange(sd_write.host_token.stop);
    try std.testing.expect(!card.write.active());
    try std.testing.expectEqual(@as(u32, 1), card.writes);
}

test "a command frame interrupts an open stream instead of being read as clocking" {
    var card = unit();
    defer card.deinit();
    try bringUp(&card);
    _ = sendCommand(&card, 18, 0);
    var payload: [block_bytes]u8 = undefined;
    try takeBlock(&card, &payload);
    try std.testing.expect(card.stream);
    try std.testing.expectEqual(token.idle, sendCommand(&card, 12, 0));
    try std.testing.expectEqual(r1.ready, card.exchange(token.idle));
    try std.testing.expect(!card.stream);
}

test "a byte that is not a command lead leaves the card idle" {
    var card = unit();
    defer card.deinit();
    try std.testing.expectEqual(token.idle, card.exchange(0x00));
    try std.testing.expectEqual(token.idle, card.exchange(0xFF));
    try std.testing.expect(!card.collecting);
    try std.testing.expectEqual(@as(u32, 0), card.commands);
}

test "CMD0 returns a ready card to idle and clears open stream and erase bounds" {
    var card = unit();
    defer card.deinit();
    try bringUp(&card);
    _ = sendCommand(&card, 32, 0);
    _ = sendCommand(&card, 33, 1);
    _ = sendCommand(&card, 18, 0);
    var payload: [block_bytes]u8 = undefined;
    try takeBlock(&card, &payload);
    try std.testing.expectEqual(r1.idle, sendCommand(&card, 0, 0));
    try std.testing.expect(!card.ready);
    try std.testing.expect(!card.stream);
    try std.testing.expect(card.erase_lo == null);
    try std.testing.expect(card.erase_hi == null);
}

test "CMD38 before bring-up is refused as uninit without erasing" {
    var card = unit();
    defer card.deinit();
    try bringUp(&card);
    const filled: [block_bytes]u8 = @splat(0xCC);
    _ = sendCommand(&card, 24, 0);
    _ = sendBlock(&card, 0xCC, crc.crc16(&filled));
    drain(&card, 2);
    _ = sendCommand(&card, 0, 0);
    _ = sendCommand(&card, 32, 0);
    _ = sendCommand(&card, 33, 0);
    try std.testing.expectEqual(r1.idle, sendCommand(&card, 38, 0));
    try std.testing.expectEqual(@as(u32, 1), card.uninit);
    try std.testing.expectEqual(@as(usize, 1), card.img.held());
}

test "CMD24 clears any previously open CMD18 read stream" {
    var card = unit();
    defer card.deinit();
    try bringUp(&card);
    _ = sendCommand(&card, 18, 0);
    var payload: [block_bytes]u8 = undefined;
    try takeBlock(&card, &payload);
    try std.testing.expect(card.stream);
    try std.testing.expectEqual(r1.ready, sendCommand(&card, 24, 1));
    try std.testing.expect(!card.stream);
}

test "CMD18 stream does not wrap around u32 max back to block zero" {
    var card = unit();
    defer card.deinit();
    try bringUp(&card);
    card.stream = true;
    card.stream_eof = true;
    try std.testing.expectEqual(token.read_error, card.exchange(token.idle));
    try std.testing.expect(!card.stream);
    try std.testing.expectEqual(@as(u32, 1), card.past_end);
}

test {
    _ = bus_card;
    _ = bus_line;
    _ = command;
    _ = crc;
    _ = csd;
    _ = dirent;
    _ = disk_card;
    _ = fat_bpb;
    _ = fat_dir;
    _ = fat_writer;
    _ = dump;
    _ = fat;
    _ = format;
    _ = format_advice;
    _ = image;
    _ = line;
    _ = mkimage;
    _ = reply;
    _ = snapshot;
    _ = trace;
    _ = write;
}

const block_bytes = image.geometry.block_bytes;

fn unit() Card {
    return Card.init(std.testing.allocator);
}

/// Clock a six-byte command frame and hand back the first reply byte, which
/// is R1 for everything that answers with one.
fn sendCommand(card: *Card, index: u8, arg: u32) u8 {
    var cmd_frame: [6]u8 = @splat(0);
    cmd_frame[0] = frame.start_bits | index;
    std.mem.writeInt(u32, cmd_frame[1..5], arg, .big);
    cmd_frame[5] = 0x01;
    for (cmd_frame) |byte| {
        _ = card.exchange(byte);
    }
    return card.exchange(token.idle);
}

/// Take the rest of a staged reply, the way a driver reads a whole response
/// before sending the next command.
fn drain(card: *Card, count: usize) void {
    var index: usize = 0;
    while (index < count) : (index += 1) {
        _ = card.exchange(token.idle);
    }
}

/// The bring-up the driver does: idle, interface condition, then CMD55 and
/// ACMD41 until the card says it is ready.
fn bringUp(card: *Card) !void {
    try std.testing.expectEqual(r1.idle, sendCommand(card, 0, 0));
    try std.testing.expectEqual(r1.idle, sendCommand(card, 8, 0x1AA));
    drain(card, 4);
    try std.testing.expectEqual(r1.idle, sendCommand(card, 55, 0));
    try std.testing.expectEqual(r1.ready, sendCommand(card, 41, 0));
    try std.testing.expect(card.ready);
}

/// Drain a staged block reply: the data token, the payload, and the CRC.
fn takeBlock(card: *Card, payload: []u8) !void {
    try std.testing.expectEqual(token.data, card.exchange(token.idle));
    for (payload) |*slot| {
        slot.* = card.exchange(token.idle);
    }
    const high = card.exchange(token.idle);
    const low = card.exchange(token.idle);
    const sent = (@as(u16, high) << 8) | low;
    try std.testing.expectEqual(crc.crc16(payload), sent);
}

/// Send a block down the write path: token, payload, checksum.
fn sendBlock(card: *Card, fill: u8, crc16: u16) u8 {
    _ = card.exchange(sd_write.host_token.data);
    var index: usize = 0;
    while (index < block_bytes) : (index += 1) {
        _ = card.exchange(fill);
    }
    _ = card.exchange(@intCast(crc16 >> 8));
    _ = card.exchange(@intCast(crc16 & 0xFF));
    return card.exchange(token.idle);
}

test "CMD55 returns idle before bring-up and ready once initialized" {
    var card = unit();
    defer card.deinit();
    try std.testing.expectEqual(r1.idle, sendCommand(&card, 55, 0));
    try bringUp(&card);
    try std.testing.expectEqual(r1.ready, sendCommand(&card, 55, 0));
}

test "CMD8 echoes caller check pattern and rejects unsupported voltage range" {
    var card = unit();
    defer card.deinit();
    try std.testing.expectEqual(r1.idle, sendCommand(&card, 8, 0x15A));
    try std.testing.expectEqual(@as(u8, 0), card.exchange(token.idle));
    try std.testing.expectEqual(@as(u8, 0), card.exchange(token.idle));
    try std.testing.expectEqual(@as(u8, 1), card.exchange(token.idle));
    try std.testing.expectEqual(@as(u8, 0x5A), card.exchange(token.idle));

    try std.testing.expectEqual(r1.idle, sendCommand(&card, 8, 0x2C3));
    _ = card.exchange(token.idle);
    _ = card.exchange(token.idle);
    try std.testing.expectEqual(@as(u8, 0), card.exchange(token.idle));
    try std.testing.expectEqual(@as(u8, 0xC3), card.exchange(token.idle));
}

test "CMD10 returns 16-byte CID with CRC16 and CMD13 returns R2 status" {
    var card = unit();
    defer card.deinit();
    try bringUp(&card);
    try std.testing.expectEqual(r1.ready, sendCommand(&card, 10, 0));
    var cid_bytes: [16]u8 = undefined;
    try takeBlock(&card, &cid_bytes);
    try std.testing.expectEqual(@as(u8, 0x03), cid_bytes[0]);
    try std.testing.expectEqualStrings("RA8SD", cid_bytes[3..8]);

    try std.testing.expectEqual(r1.ready, sendCommand(&card, 13, 0));
    try std.testing.expectEqual(@as(u8, 0x00), card.exchange(token.idle));
}
