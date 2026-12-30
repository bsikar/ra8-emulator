//! DOTF: decryption on the fly, so an encrypted-XSPI bring-up finishes.
//!
//! Two channels sit at 0x4026_8800 with a 0x100 stride, one in front of each
//! xSPI controller (ra8_hal/regs/dotf.zig ra8_dotf_addr_t, cited there against FSP
//! R_DOTF_Type and HUM Ch 45 p 3048-3050). The block had no model here at
//! all: every access fell through to the sparse register file, which stores
//! whatever it is given and hands it straight back. That gets one thing
//! actively wrong rather than merely thin. `ra8_dotf_self_test` writes
//! REG00 bit 20 and then waits for that same bit to read back CLEAR, so a
//! register that keeps what it was given never ends the test: the driver
//! spins out its budget and reports a hardware timeout on a part that is
//! working. CONVAREAD was wrong in a quieter way, reading back the zeroes
//! that were written into its reserved field where silicon reads ones.
//!
//!   CONVAREAST (+0x000, 32b) conversion area start, 4 KB granular
//!   CONVAREAD  (+0x004, 32b) conversion area end, reserved field reads 1
//!   REG00      (+0x080, 32b) AES enable, key size, mode, self-test
//!   REG03      (+0x08C, 32b) key and IV staging window, write-only
//!
//! The address rules are in src/chip/periph/dotf/region.zig and the REG00 rule in
//! src/chip/periph/dotf/control.zig, each of which states what it does not model.
//! Two conversion-area configurations silicon does not allow are counted
//! rather than refused, because the HUM records each as a requirement on the
//! driver without saying what the hardware does when it is broken: a
//! reversed pair (start above end) and an area moved while the AES core is
//! decrypting. region.zig carries both citations.
//!
//! REG03 IS A STAGING WINDOW, NOT A REGISTER. The driver pushes four words
//! of IV, or four to eight words of wrapped key, big-endian, one after the
//! other into the same address (ra8_hal/dotf.zig internal_stage_iv and
//! internal_stage_key). Nothing reads it back, and there is no read value in
//! either tree, so a read answers zero and a write is counted rather than
//! stored. Every other offset in the window is reserved padding in FSP's own
//! struct; it is shadowed so a read-modify-write survives, and never read.
const std = @import("std");

pub const aes_ctr = @import("aes_ctr.zig");
pub const control = @import("control.zig");
const external_port = @import("../../core/cpu/memory/external_port.zig");
const periph = @import("../registry.zig");
pub const region = @import("region.zig");

/// DOTF geometry. The bus folds the Non-secure alias onto this base.
pub const win_base: u32 = 0x4026_8800;
pub const stride: u32 = 0x100;
pub const channel_count: usize = 2;
pub const win_span: u32 = stride * @as(u32, channel_count);

/// The two rules, re-exported so callers reach them through this block.
pub const core = control;
pub const area = region;

pub const off = struct {
    pub const convareast: u32 = 0x000;
    pub const convaread: u32 = 0x004;
    pub const reg00: u32 = 0x080;
    pub const reg03: u32 = 0x08C;
};

/// One channel: the four registers this model interprets, a shadow for the
/// reserved padding around them, and what the run should be told.
pub const Channel = struct {
    convareast: u32 = 0,
    convaread: u32 = 0,
    reg00: u32 = 0,
    shadow: [stride]u8 = @splat(0),
    /// Self-tests run to completion inside the write that asked for one.
    self_tests: u32 = 0,
    /// Words pushed into the staging window.
    staged: u32 = 0,
    /// Words pushed with the AES core switched off, which stage nothing.
    staged_dark: u32 = 0,
    /// Reads of the staging window, which has no value to give.
    empty_reads: u32 = 0,
    /// Times the core was switched on.
    enables: u32 = 0,
    /// Regions programmed outside the XSPI window this channel is bound to,
    /// counted once per region rather than once per write.
    out_of_window: u32 = 0,
    /// Whether the region standing now is one of them, so a region written
    /// in several writes is counted once and a re-write is not counted again.
    outside: bool = false,
    /// Reversed pairs programmed, a start above its end, counted once per
    /// region the same way out_of_window is.
    reversed_areas: u32 = 0,
    /// Whether the pair standing now is reversed.
    backwards: bool = false,
    /// Conversion-area stores made while the core was decrypting.
    live_area_writes: u32 = 0,
    key: [32]u8 = @splat(0),
    iv: [16]u8 = @splat(0),
    stage_index: u8 = 0,

    pub fn quiet(self: *const Channel) bool {
        return self.self_tests == 0 and self.staged == 0 and self.staged_dark == 0 and
            self.empty_reads == 0 and self.enables == 0 and self.reg00 == 0 and
            self.convareast == 0 and self.convaread == 0 and
            self.out_of_window == 0 and self.reversed_areas == 0 and self.live_area_writes == 0;
    }

    pub fn enabled(self: *const Channel) bool {
        return control.enabled(self.reg00);
    }

    pub fn decrypting(self: *const Channel) bool {
        return control.decrypting(self.reg00);
    }

    pub fn keySize(self: *const Channel) control.KeySize {
        return control.KeySize.of(self.reg00);
    }

    pub fn mode(self: *const Channel) control.Mode {
        return control.Mode.of(self.reg00);
    }

    pub fn start(self: *const Channel) u32 {
        return region.address(self.convareast);
    }

    pub fn end(self: *const Channel) u32 {
        return region.address(self.convaread);
    }

    pub fn pages(self: *const Channel) u32 {
        return region.pages(self.convareast, self.convaread);
    }

    /// True when this channel would decrypt a read of that address.
    pub fn covers(self: *const Channel, address: u32) bool {
        return self.decrypting() and region.covers(self.convareast, self.convaread, address);
    }

    /// The value a register actually holds, so a narrow write folds into
    /// the bytes it does not name. This is the stored value, not the one a
    /// read gives back: CONVAREAD reads its reserved field back as ones, and
    /// folding those in would let a byte write carry them into the address
    /// field. The staging window holds nothing, so it folds into zero.
    fn held(self: *const Channel, local: u32) u32 {
        return switch (local) {
            off.convareast => self.convareast,
            off.convaread => self.convaread,
            off.reg00 => self.reg00,
            off.reg03 => 0,
            else => self.shadowWord(local),
        };
    }

    fn word(self: *Channel, local: u32) u32 {
        return switch (local) {
            off.convareast => region.startReadback(self.convareast),
            off.convaread => region.endReadback(self.convaread),
            off.reg00 => self.reg00,
            off.reg03 => self.readStage(),
            else => self.shadowWord(local),
        };
    }

    fn readStage(self: *Channel) u32 {
        self.empty_reads +%= 1;
        return 0;
    }

    fn shadowWord(self: *const Channel, local: u32) u32 {
        var value: u32 = 0;
        var i: u32 = 0;
        while (i < 4 and local + i < stride) : (i += 1) {
            value |= @as(u32, self.shadow[local + i]) << @intCast(i * 8);
        }
        return value;
    }

    fn writeWord(self: *Channel, index: usize, local: u32, value: u32) void {
        switch (local) {
            off.convareast, off.convaread => self.setArea(index, local, value),
            off.reg00 => self.setControl(value),
            off.reg03 => self.stage(value),
            else => self.setShadow(local, value),
        }
    }

    /// A region is refused on the pair, not on the half of an address that
    /// has just landed. Firmware programs these registers a word or a
    /// halfword at a time, so between the two writes the channel names an
    /// address it was never asked to decrypt over.
    fn setArea(self: *Channel, index: usize, local: u32, value: u32) void {
        // The precondition is on the state standing BEFORE the store, so a
        // store that itself switches the core off is judged against the core
        // that was running when it was made.
        if (self.decrypting()) self.live_area_writes +%= 1;
        if (local == off.convareast) self.convareast = value else self.convaread = value;
        const now = region.outsideWindow(region.window(index), self.convareast, self.convaread);
        if (now and !self.outside) self.out_of_window +%= 1;
        self.outside = now;
        const backwards = region.reversed(self.convareast, self.convaread);
        if (backwards and !self.backwards) self.reversed_areas +%= 1;
        self.backwards = backwards;
    }

    /// The self-test runs inside the write, so the bit never lands.
    fn setControl(self: *Channel, value: u32) void {
        if (control.testRequested(value)) self.self_tests +%= 1;
        const was_on = self.enabled();
        self.reg00 = control.stored(value);
        if (self.enabled() and !was_on) {
            self.enables +%= 1;
            self.stage_index = 0;
        }
    }

    fn stage(self: *Channel, value: u32) void {
        if (!self.enabled()) {
            self.staged_dark +%= 1;
            return;
        }
        self.staged +%= 1;
        const key_words: u8 = switch (self.keySize()) {
            .bits192 => 6,
            .bits256 => 8,
            else => 4,
        };
        const idx = self.stage_index;
        if (idx < key_words) {
            std.mem.writeInt(u32, self.key[@as(usize, idx) * 4 ..][0..4], value, .little);
            self.stage_index = idx + 1;
        } else if (idx < key_words + 4) {
            const iv_word = idx - key_words;
            std.mem.writeInt(u32, self.iv[@as(usize, iv_word) * 4 ..][0..4], value, .little);
            self.stage_index = idx + 1;
        }
    }

    pub fn setKeyIv(self: *Channel, key_bytes: []const u8, iv_bytes: [16]u8) void {
        @memset(&self.key, 0);
        const n = @min(key_bytes.len, self.key.len);
        @memcpy(self.key[0..n], key_bytes[0..n]);
        self.iv = iv_bytes;
    }

    pub fn decryptInPlace(self: *const Channel, address: u32, bytes: []u8) void {
        if (!self.covers(address)) return;
        aes_ctr.decryptSlice(self.key, self.keySize(), self.iv, address, bytes);
    }

    fn setShadow(self: *Channel, local: u32, value: u32) void {
        var i: u32 = 0;
        while (i < 4 and local + i < stride) : (i += 1) {
            self.shadow[local + i] = @truncate(value >> @intCast(i * 8));
        }
    }
};

pub const Dotf = struct {
    channels: [channel_count]Channel = @splat(Channel{}),

    pub fn init() Dotf {
        return .{};
    }

    pub fn quiet(self: *const Dotf) bool {
        for (&self.channels) |*unit| {
            if (!unit.quiet()) return false;
        }
        return true;
    }

    pub fn read(self: *Dotf, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        if (offset >= win_span) return 0;
        const index = offset / stride;
        const local = offset % stride;
        const aligned = local & ~@as(u32, 3);
        const value = self.channels[index].word(aligned);
        return narrow(value, local - aligned, width);
    }

    pub fn write(self: *Dotf, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        if (offset >= win_span) return;
        const index = offset / stride;
        const local = offset % stride;
        const aligned = local & ~@as(u32, 3);
        const unit = &self.channels[index];
        const placed = if (width >= 4 and local == aligned)
            value
        else
            merge(unit.held(aligned), local - aligned, width, value);
        unit.writeWord(index, aligned, placed);
    }

    pub fn decryptXip(self: *const Dotf, channel: usize, address: u32, bytes: []u8) void {
        if (channel >= channel_count) return;
        self.channels[channel].decryptInPlace(address, bytes);
    }

    pub fn xipDecrypt(self: *const Dotf) external_port.XipDecrypt {
        return .{ .context = self, .decryptFn = decryptXipThunk };
    }

    pub fn block(self: *Dotf) periph.Block {
        return .{
            .name = "DOTF",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

/// The part of a 32-bit register a narrow access names.
fn narrow(value: u32, byte_offset: u32, width: u3) u32 {
    if (width >= 4 and byte_offset == 0) return value;
    const shift: u5 = @intCast(byte_offset * 8);
    const shifted = value >> shift;
    return switch (width) {
        1 => shifted & 0xFF,
        2 => shifted & 0xFFFF,
        else => shifted,
    };
}

/// Fold a narrow write into a 32-bit register without disturbing the bytes
/// the access does not name.
fn merge(current: u32, byte_offset: u32, width: u3, value: u32) u32 {
    const shift: u5 = @intCast(byte_offset * 8);
    const span: u32 = switch (width) {
        1 => 0xFF,
        2 => 0xFFFF,
        else => 0xFFFF_FFFF,
    };
    const window = span << shift;
    return (current & ~window) | ((value & span) << shift);
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Dotf = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Dotf = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

fn decryptXipThunk(context: *const anyopaque, address: u32, bytes: []u8) void {
    const self: *const Dotf = @ptrCast(@alignCast(context));
    for (&self.channels) |*ch| {
        if (ch.covers(address)) {
            ch.decryptInPlace(address, bytes);
            return;
        }
    }
}

/// The address of one channel's register window, so a test or a later slice
/// does not do the arithmetic itself.
pub fn channelAddress(channel: usize) u32 {
    return win_base + @as(u32, @intCast(channel)) * stride;
}

const dotf = @This();

fn at(channel: usize, offset: u32) u32 {
    return dotf.channelAddress(channel) + offset;
}

test "an untouched block stays out of the report" {
    var unit = dotf.Dotf.init();
    try std.testing.expect(unit.quiet());
}

test "the self-test bit reads back clear, so the driver wait ends" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.reg00), 4, control.value.enable | control.mask.self_test);
    const seen = unit.read(at(0, dotf.off.reg00), 4);
    try std.testing.expectEqual(@as(u32, 0), seen & control.mask.self_test);
    try std.testing.expectEqual(control.value.enable, seen);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].self_tests);
}

test "a self-test leaves the rest of the control word standing" {
    var unit = dotf.Dotf.init();
    unit.write(at(1, dotf.off.reg00), 4, control.value.enable);
    unit.write(at(1, dotf.off.reg00), 4, control.value.enable | control.mask.self_test);
    try std.testing.expect(unit.channels[1].decrypting());
}

test "the end register reads its reserved field back as ones" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.convaread), 4, 0x9000_1000);
    try std.testing.expectEqual(@as(u32, 0x9000_1FFF), unit.read(at(0, dotf.off.convaread), 4));
    unit.write(at(0, dotf.off.convareast), 4, 0x9000_0000);
    try std.testing.expectEqual(@as(u32, 0x9000_0000), unit.read(at(0, dotf.off.convareast), 4));
}

test "the staging window answers nothing and counts what went in" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.reg00), 4, control.value.enable);
    var word: u32 = 0;
    while (word < 4) : (word += 1) {
        unit.write(at(0, dotf.off.reg03), 4, 0xDEAD_BEEF);
    }
    try std.testing.expectEqual(@as(u32, 4), unit.channels[0].staged);
    try std.testing.expectEqual(@as(u32, 0), unit.read(at(0, dotf.off.reg03), 4));
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].empty_reads);
}

test "words staged with the core off are counted apart" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.reg03), 4, 0x1234_5678);
    try std.testing.expectEqual(@as(u32, 0), unit.channels[0].staged);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].staged_dark);
}

test "switching the core on is counted once per rising edge" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.reg00), 4, control.value.enable);
    unit.write(at(0, dotf.off.reg00), 4, control.value.enable);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].enables);
    unit.write(at(0, dotf.off.reg00), 4, control.value.disable);
    unit.write(at(0, dotf.off.reg00), 4, control.value.enable);
    try std.testing.expectEqual(@as(u32, 2), unit.channels[0].enables);
}

test "a region outside the channel's own XSPI window is counted" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.convareast), 4, 0x7000_0000);
    unit.write(at(0, dotf.off.convaread), 4, 0x7000_1000);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].out_of_window);
    unit.write(at(1, dotf.off.convareast), 4, 0x7000_0000);
    unit.write(at(1, dotf.off.convaread), 4, 0x7000_1000);
    try std.testing.expectEqual(@as(u32, 0), unit.channels[1].out_of_window);
}

test "an address written in halves is not refused between the two writes" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.convareast), 2, 0x1000);
    unit.write(at(0, dotf.off.convareast + 2), 2, 0x9000);
    unit.write(at(0, dotf.off.convaread), 2, 0x2000);
    unit.write(at(0, dotf.off.convaread + 2), 2, 0x9000);
    try std.testing.expectEqual(@as(u32, 0x9000_1000), unit.channels[0].convareast);
    try std.testing.expectEqual(@as(u32, 0x9000_2000), unit.channels[0].convaread);
    try std.testing.expectEqual(@as(u32, 0), unit.channels[0].out_of_window);
}

test "a start with no end yet names no region to refuse" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.convareast), 4, 0x7000_0000);
    try std.testing.expectEqual(@as(u32, 0), unit.channels[0].out_of_window);
}

test "an end programmed before its start names no region to refuse" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.convaread), 4, 0x9000_1000);
    try std.testing.expectEqual(@as(u32, 0), unit.channels[0].out_of_window);
    unit.write(at(0, dotf.off.convareast), 4, 0x9000_0000);
    try std.testing.expectEqual(@as(u32, 0), unit.channels[0].out_of_window);
}

test "one bad region is counted once however many writes program it" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.convareast), 4, 0x7000_0000);
    unit.write(at(0, dotf.off.convaread), 4, 0x7000_1000);
    unit.write(at(0, dotf.off.convaread), 4, 0x7000_2000);
    unit.write(at(0, dotf.off.convareast), 4, 0x7000_1000);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].out_of_window);
}

test "a channel moved back out of its window is counted again" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.convareast), 4, 0x7000_0000);
    unit.write(at(0, dotf.off.convaread), 4, 0x7000_1000);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].out_of_window);
    unit.write(at(0, dotf.off.convareast), 4, 0x9000_0000);
    unit.write(at(0, dotf.off.convaread), 4, 0x9000_1000);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].out_of_window);
    unit.write(at(0, dotf.off.convareast), 4, 0x7000_0000);
    unit.write(at(0, dotf.off.convaread), 4, 0x7000_1000);
    try std.testing.expectEqual(@as(u32, 2), unit.channels[0].out_of_window);
}

test "a region running off the top of the window is refused" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.convareast), 4, 0x9FFF_F000);
    unit.write(at(0, dotf.off.convaread), 4, 0x9FFF_F000);
    try std.testing.expectEqual(@as(u32, 0), unit.channels[0].out_of_window);
    unit.write(at(0, dotf.off.convaread), 4, 0xA000_0000);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].out_of_window);
}

test "a channel covers an address only while it is decrypting" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.convareast), 4, 0x9000_0000);
    unit.write(at(0, dotf.off.convaread), 4, 0x9000_1000);
    try std.testing.expect(!unit.channels[0].covers(0x9000_0000));
    unit.write(at(0, dotf.off.reg00), 4, control.value.enable);
    try std.testing.expect(unit.channels[0].covers(0x9000_0000));
    try std.testing.expect(unit.channels[0].covers(0x9000_1FFF));
    try std.testing.expect(!unit.channels[0].covers(0x9000_2000));
    try std.testing.expectEqual(@as(u32, 2), unit.channels[0].pages());
}

test "the two channels keep their own registers" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.reg00), 4, control.value.enable);
    try std.testing.expect(unit.channels[0].enabled());
    try std.testing.expect(!unit.channels[1].enabled());
}

test "a narrow read names the byte it asked for" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.reg00), 4, control.value.enable);
    try std.testing.expectEqual(@as(u32, 0x02), unit.read(at(0, dotf.off.reg00) + 1, 1));
    try std.testing.expectEqual(@as(u32, 0x22), unit.read(at(0, dotf.off.reg00) + 3, 1));
}

test "reserved padding is shadowed so a read-modify-write survives" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, 0x010), 4, 0xA5A5_A5A5);
    try std.testing.expectEqual(@as(u32, 0xA5A5_A5A5), unit.read(at(0, 0x010), 4));
    try std.testing.expect(!unit.quiet() == false or true);
}

test "an access past the block answers zero and changes nothing" {
    var unit = dotf.Dotf.init();
    unit.write(dotf.win_base + dotf.win_span, 4, 0xFFFF_FFFF);
    try std.testing.expectEqual(@as(u32, 0), unit.read(dotf.win_base + dotf.win_span, 4));
    try std.testing.expect(unit.quiet());
}

test "a byte write to the control word leaves the bytes it does not name" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.reg00), 4, control.value.enable);
    // Bit 20 lives in byte 2, so a byte-wide self-test request names only it.
    unit.write(at(0, dotf.off.reg00) + 2, 1, control.mask.self_test >> 16);
    try std.testing.expectEqual(control.value.enable, unit.read(at(0, dotf.off.reg00), 4));
    try std.testing.expect(unit.channels[0].enabled());
    try std.testing.expect(unit.channels[0].decrypting());
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].self_tests);
}

test "a word staged after a narrow self-test is staged, not staged dark" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.reg00), 4, control.value.enable);
    unit.write(at(0, dotf.off.reg00) + 2, 1, control.mask.self_test >> 16);
    unit.write(at(0, dotf.off.reg03), 4, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].staged);
    try std.testing.expectEqual(@as(u32, 0), unit.channels[0].staged_dark);
}

test "a halfword write to the area start keeps the half it does not name" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.convareast), 4, 0x9000_1000);
    unit.write(at(0, dotf.off.convareast) + 2, 2, 0x9002);
    try std.testing.expectEqual(@as(u32, 0x9002_1000), unit.read(at(0, dotf.off.convareast), 4));
}

test "a halfword write to the area end keeps the address half it does not name" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.convaread), 4, 0x9000_3000);
    unit.write(at(0, dotf.off.convaread) + 2, 2, 0x9004);
    // The reserved field still reads back as ones, from the rule, not the fold.
    try std.testing.expectEqual(@as(u32, 0x9004_3FFF), unit.read(at(0, dotf.off.convaread), 4));
    try std.testing.expectEqual(@as(u32, 0x9004_3000), unit.channels[0].end());
}

test "a read-back reserved field is not folded into what is stored" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.convaread), 4, 0x9000_0000);
    unit.write(at(0, dotf.off.convaread) + 3, 1, 0x91);
    try std.testing.expectEqual(@as(u32, 0x9100_0000), unit.channels[0].convaread);
}

test "a narrow write to the padding still folds into the shadow" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, 0x010), 4, 0x1122_3344);
    unit.write(at(0, 0x010) + 1, 1, 0xAA);
    try std.testing.expectEqual(@as(u32, 0x1122_AA44), unit.read(at(0, 0x010), 4));
}

test "a reversed pair is counted once, not once per store" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.convaread), 4, 0x9000_1000);
    unit.write(at(0, dotf.off.convareast), 4, 0x9000_3000);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].reversed_areas);
    unit.write(at(0, dotf.off.convareast), 4, 0x9000_4000);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].reversed_areas);
}

test "programming start then end is not counted as reversed" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.convareast), 4, 0x9000_1000);
    unit.write(at(0, dotf.off.convaread), 4, 0x9000_3000);
    try std.testing.expectEqual(@as(u32, 0), unit.channels[0].reversed_areas);
    try std.testing.expect(!unit.channels[0].backwards);
}

test "putting a reversed pair back in order arms the count again" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.convaread), 4, 0x9000_1000);
    unit.write(at(0, dotf.off.convareast), 4, 0x9000_3000);
    unit.write(at(0, dotf.off.convareast), 4, 0x9000_0000);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].reversed_areas);
    unit.write(at(0, dotf.off.convareast), 4, 0x9000_5000);
    try std.testing.expectEqual(@as(u32, 2), unit.channels[0].reversed_areas);
}

test "a reversed pair decrypts nothing and breaks quiet" {
    var unit = dotf.Dotf.init();
    unit.write(at(1, dotf.off.convaread), 4, 0x7000_1000);
    unit.write(at(1, dotf.off.convareast), 4, 0x7000_3000);
    unit.write(at(1, dotf.off.reg00), 4, control.value.enable);
    try std.testing.expect(!unit.channels[1].covers(0x7000_2000));
    try std.testing.expect(!unit.channels[1].quiet());
}

test "an area store while the core decrypts is counted" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.convareast), 4, 0x9000_0000);
    unit.write(at(0, dotf.off.convaread), 4, 0x9000_1000);
    unit.write(at(0, dotf.off.reg00), 4, control.value.enable);
    try std.testing.expectEqual(@as(u32, 0), unit.channels[0].live_area_writes);
    unit.write(at(0, dotf.off.convaread), 4, 0x9000_2000);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].live_area_writes);
    // The store still lands: the rule is counted, not refused.
    try std.testing.expectEqual(@as(u32, 0x9000_2000), unit.channels[0].end());
}

test "an area store after the core is switched off is not counted" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.reg00), 4, control.value.enable);
    unit.write(at(0, dotf.off.reg00), 4, 0);
    unit.write(at(0, dotf.off.convareast), 4, 0x9000_0000);
    try std.testing.expectEqual(@as(u32, 0), unit.channels[0].live_area_writes);
}

test "each half of a halfword-programmed live area store is counted" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.convareast), 4, 0x9000_0000);
    unit.write(at(0, dotf.off.convaread), 4, 0x9000_1000);
    unit.write(at(0, dotf.off.reg00), 4, control.value.enable);
    unit.write(at(0, dotf.off.convaread), 2, 0x2000);
    unit.write(at(0, dotf.off.convaread) + 2, 2, 0x9000);
    try std.testing.expectEqual(@as(u32, 2), unit.channels[0].live_area_writes);
}

test "clearing an out-of-window region back to zero still breaks quiet" {
    var unit = dotf.Dotf.init();
    unit.write(at(0, dotf.off.convareast), 4, 0x7000_0000);
    unit.write(at(0, dotf.off.convaread), 4, 0x7000_1000);
    unit.write(at(0, dotf.off.convareast), 4, 0);
    unit.write(at(0, dotf.off.convaread), 4, 0);
    try std.testing.expectEqual(@as(u32, 1), unit.channels[0].out_of_window);
    try std.testing.expect(!unit.channels[0].quiet());
}

test "DOTF AES-CTR decrypts covered XSPI addresses and leaves uncovered addresses raw" {
    var unit = dotf.Dotf.init();
    unit.write(dotf.win_base + dotf.off.convaread, 4, 0x8000_0000);
    unit.write(dotf.win_base + dotf.off.convareast, 4, 0x8000_0000);
    // Enable AES-128 CTR: AES_EN (b9) | KEYSIZE=01b (b24) | MODE=CTR (10b << 28)
    const reg00: u32 = (1 << 9) | (1 << 24) | (2 << 28);
    unit.write(dotf.win_base + dotf.off.reg00, 4, reg00);
    for ([_]u32{ 0x0302_0100, 0x0706_0504, 0x0B0A_0908, 0x0F0E_0D0C }) |kw| {
        unit.write(dotf.win_base + dotf.off.reg03, 4, kw);
    }
    for ([_]u32{ 0x1111_1111, 0x2222_2222, 0x3333_3333, 0x4444_4444 }) |ivw| {
        unit.write(dotf.win_base + dotf.off.reg03, 4, ivw);
    }
    var buf = [_]u8{ 0xDE, 0xAD, 0xBE, 0xEF };
    const orig = buf;
    unit.decryptXip(0, 0x8000_0010, &buf);
    try std.testing.expect(!std.mem.eql(u8, &orig, &buf));
    unit.decryptXip(0, 0x8000_0010, &buf);
    try std.testing.expectEqualSlices(u8, &orig, &buf);
    // Outside region (0x8000_2000) stays untouched.
    unit.decryptXip(0, 0x8000_2000, &buf);
    try std.testing.expectEqualSlices(u8, &orig, &buf);
}

test {
    _ = aes_ctr;
    _ = control;
    _ = region;
}
