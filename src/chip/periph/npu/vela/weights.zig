//! The Ethos-U55 weight stream: the compressed weights a convolution reads,
//! decoded back to the signed 9-bit values Vela packed.
//!
//! WHAT: a port of the decoder in Vela 3.12.0's mlw_codec (mlw_decode.c).
//! A stream is a run of slices. Each slice has a header, an optional
//! palette, then chunks of Golomb-Rice coded weight indices interleaved with
//! zero-run lengths. A 0b111 slice header pads to the next byte.
//! WHY: the U55 TRM does not spell the format out; Vela's codec is the
//! reference both the compiler and the hardware agree on.
const std = @import("std");

pub const Error = error{ Underrun, BadHeader, TooLarge, OutOfMemory };

const zdiv_disable = 6;
const zdiv_eos = 7;
const wdiv_uncompressed = 7;
const max_symbols = 12;
/// The widest weight index the hardware takes: 9 bits.
const index_limit = 512;
/// Default ceiling on decoded weights (16M i16 = 32 MiB) for untrusted streams.
pub const default_max_weights: usize = 16 * 1024 * 1024;

/// Decode a whole weight stream up to `default_max_weights`. Caller owns the returned slice.
pub fn decode(gpa: std.mem.Allocator, stream: []const u8) Error![]i16 {
    return decodeBounded(gpa, stream, default_max_weights);
}

/// Decode a whole weight stream, failing with `error.TooLarge` if output exceeds `max_weights`.
pub fn decodeBounded(gpa: std.mem.Allocator, stream: []const u8, max_weights: usize) Error![]i16 {
    var d = Decoder{ .gpa = gpa, .bits = .{ .buf = stream }, .out = .empty, .max_weights = max_weights };
    errdefer d.out.deinit(gpa);
    defer d.w_scratch.deinit(gpa);
    defer d.z_scratch.deinit(gpa);
    while (try d.nextSlice()) {}
    return d.out.toOwnedSlice(gpa);
}

/// The stream read least-significant bit first.
const Bits = struct {
    buf: []const u8,
    pos: usize = 0,

    fn get(self: *Bits, len: u5) Error!u32 {
        if (len == 0) return 0;
        const byte = self.pos >> 3;
        const shift: u6 = @intCast(self.pos & 7);
        if (byte >= self.buf.len) return error.Underrun;
        const rem_bytes = self.buf.len - byte;
        if (rem_bytes < 5 and @as(usize, shift) + len > rem_bytes * 8) return error.Underrun;
        const end = std.math.add(usize, self.pos, len) catch return error.Underrun;
        const mask: u64 = (@as(u64, 1) << len) - 1;
        self.pos = end;
        if (byte + 8 <= self.buf.len) {
            const word = std.mem.readInt(u64, self.buf[byte..][0..8], .little);
            return @intCast((word >> shift) & mask);
        }
        var word: u64 = 0;
        for (self.buf[byte..], 0..) |b, idx| {
            word |= @as(u64, b) << @intCast(idx * 8);
        }
        return @intCast((word >> shift) & mask);
    }

    fn alignByte(self: *Bits) void {
        self.pos = (self.pos + 7) & ~@as(usize, 7);
    }

    fn atEnd(self: *const Bits) bool {
        return (self.pos >> 3) >= self.buf.len;
    }
};

/// Indices below `size` look a value up; the rest are offset directly.
/// Values are sign-magnitude with the sign in bit 0.
const Palette = struct {
    entries: [32]u16 = @splat(0),
    size: u32 = 0,
    bits: u5 = 2,
    direct_offset: u32 = 0,

    fn weight(self: *const Palette, index: u32) Error!i16 {
        if (index >= index_limit) return error.TooLarge;
        const val: u32 = if (index < self.size)
            self.entries[index]
        else
            index - self.size + self.direct_offset;
        const mag: i16 = @intCast(val >> 1);
        return if (val & 1 == 1) -mag else mag;
    }

    fn uncompressedBits(self: *const Palette) u5 {
        if (self.size == 0) return self.bits;
        var b: u5 = 0;
        while ((@as(u32, 1) << b) < self.size) {
            b += 1;
        }
        return b;
    }
};

const Header = struct {
    zdiv: u32,
    nvalues: u32,
    wdiv: u5,
    trunc: bool,
    new_palette: bool,
    uncompressed: bool,

    fn zeroRun(self: Header) bool {
        return self.zdiv != zdiv_disable;
    }
};

/// One of the two interleaved symbol streams: weights or zero runs.
/// Each chunk reads this chunk's unary parts and the last chunk's
/// remainders, so the previous chunk's quotients are kept.
const Side = struct {
    pos: u32 = 0,
    prev_pos: u32 = 0,
    q: [max_symbols]u32 = @splat(0),
    nsymbols: u32 = 0,
    carry: u32 = 0,
    enable: bool = false,
    prev_q: [max_symbols]u32 = @splat(0),
    prev_nsymbols: u32 = 0,
    prev_enable: bool = false,

    fn zeroUnary(self: *Side, bits: *Bits, len: u5) Error!void {
        const unary = try bits.get(len);
        var cnt = self.carry;
        self.nsymbols = 0;
        var i: u5 = 0;
        while (i < len) : (i += 1) {
            if ((unary >> i) & 1 == 1) {
                cnt = std.math.add(u32, cnt, 1) catch return error.TooLarge;
            } else {
                self.push(cnt);
                cnt = 0;
            }
        }
        self.carry = cnt;
        self.pos += self.nsymbols;
    }

    fn weightUnary(self: *Side, bits: *Bits, unary0: u32, max: u5, trunc: bool) Error!void {
        const mask = (@as(u32, 1) << max) - 1;
        var unary1 = try bits.get(@intCast(@popCount(unary0 & mask)));
        var cnt = self.carry;
        self.nsymbols = 0;
        var i: u5 = 0;
        while (i < max) : (i += 1) {
            var code: u32 = 0;
            if ((unary0 >> i) & 1 == 1) {
                code += 1;
                if (unary1 & 1 == 1) code += 1;
                unary1 >>= 1;
            }
            cnt = std.math.add(u32, cnt, code) catch return error.TooLarge;
            if (code < 2 or trunc) {
                self.push(cnt);
                cnt = 0;
            }
        }
        self.carry = cnt;
        self.pos += self.nsymbols;
    }

    fn push(self: *Side, quotient: u32) void {
        self.q[self.nsymbols] = quotient;
        self.nsymbols += 1;
    }

    fn remainders(self: *Side, bits: *Bits, div: u5, values: []u32) Error!void {
        var i: u32 = 0;
        while (i < self.prev_nsymbols and self.prev_pos < values.len) : (i += 1) {
            const remain = try bits.get(div);
            const high = std.math.shlExact(u32, self.prev_q[i], div) catch return error.TooLarge;
            values[self.prev_pos] = std.math.add(u32, high, remain) catch return error.TooLarge;
            self.prev_pos += 1;
        }
    }

    fn shift(self: *Side) void {
        self.prev_enable = self.enable;
        self.prev_nsymbols = self.nsymbols;
        self.prev_q = self.q;
    }
};

const Decoder = struct {
    gpa: std.mem.Allocator,
    bits: Bits,
    out: std.ArrayList(i16),
    max_weights: usize = default_max_weights,
    w_scratch: std.ArrayList(u32) = .empty,
    z_scratch: std.ArrayList(u32) = .empty,
    palette: Palette = .{},
    first: bool = true,
    prev_zdiv: u32 = 0,

    fn nextSlice(self: *Decoder) Error!bool {
        var zdiv = try self.bits.get(3);
        while (zdiv == zdiv_eos) {
            self.bits.alignByte();
            self.first = true;
            if (self.bits.atEnd()) break;
            zdiv = try self.bits.get(3);
        }
        if (self.bits.atEnd()) return false;
        const header = try self.readHeader(zdiv);
        try self.decodeSlice(header);
        return true;
    }

    fn readHeader(self: *Decoder, zdiv: u32) Error!Header {
        if (zdiv >= 4 and zdiv != zdiv_disable) return error.BadHeader;
        const nvalues = try self.bits.get(15) + 1;
        const wdiv = try self.bits.get(3);
        const trunc = try self.bits.get(1) == 1;
        const new_palette = try self.bits.get(1) == 1;
        if (self.first and !new_palette) return error.BadHeader;
        self.first = false;
        const same_mode = (zdiv == zdiv_disable) == (self.prev_zdiv == zdiv_disable);
        if (!new_palette and !same_mode) return error.BadHeader;
        self.prev_zdiv = zdiv;
        if (new_palette) try self.readPalette();
        const uncompressed = wdiv == wdiv_uncompressed;
        if (!uncompressed and wdiv >= 6) return error.BadHeader;
        return .{
            .zdiv = zdiv,
            .nvalues = nvalues,
            .wdiv = if (uncompressed) self.palette.uncompressedBits() else @intCast(wdiv),
            .trunc = trunc,
            .new_palette = new_palette,
            .uncompressed = uncompressed,
        };
    }

    fn readPalette(self: *Decoder) Error!void {
        const p = &self.palette;
        p.direct_offset = try self.bits.get(5);
        const size = try self.bits.get(5);
        p.size = if (size > 0) size + 1 else 0;
        p.bits = @intCast(try self.bits.get(3) + 2);
        for (p.entries[0..p.size]) |*entry| {
            entry.* = @intCast(try self.bits.get(p.bits));
        }
    }

    fn decodeSlice(self: *Decoder, h: Header) Error!void {
        if (h.nvalues > self.max_weights or self.out.items.len > self.max_weights - h.nvalues) {
            return error.TooLarge;
        }
        const gpa = self.gpa;
        const z_len = h.nvalues + @intFromBool(h.new_palette);
        try self.w_scratch.resize(gpa, h.nvalues);
        try self.z_scratch.resize(gpa, z_len);
        const w_values = self.w_scratch.items;
        const z_values = self.z_scratch.items;
        @memset(w_values, 0);
        @memset(z_values, 0);
        try self.runChunks(h, w_values, z_values);
        try self.interleave(h, w_values, z_values);
    }

    fn runChunks(self: *Decoder, h: Header, w_values: []u32, z_values: []u32) Error!void {
        var w = Side{};
        var z = Side{};
        const zero_run = h.zeroRun();
        const z_len: u5 = if (h.zdiv < 3) 12 else 8;
        const z_div: u5 = if (zero_run) @intCast(h.zdiv) else 0;
        const w_max: u5 = if (h.uncompressed and h.wdiv > 5) 8 else 12;
        while (try self.stepChunk(h, &w, &z, w_values, z_values, zero_run, z_len, z_div, w_max)) {}
    }

    fn stepChunk(
        self: *Decoder,
        h: Header,
        w: *Side,
        z: *Side,
        w_values: []u32,
        z_values: []u32,
        zero_run: bool,
        z_len: u5,
        z_div: u5,
        w_max: u5,
    ) Error!bool {
        const balance: i64 = if (zero_run) @as(i64, w.pos) - @as(i64, z.pos) else 0;
        w.enable = (balance < 8 or !zero_run) and w.pos < w_values.len;
        z.enable = balance >= 0 and zero_run and z.pos < z_values.len;
        const unary0: u32 = if (w.enable and !h.uncompressed) try self.bits.get(12) else 0;
        if (z.enable) try z.zeroUnary(&self.bits, z_len);
        if (w.enable) try w.weightUnary(&self.bits, unary0, w_max, h.trunc);
        if (w.prev_enable) try w.remainders(&self.bits, h.wdiv, w_values);
        if (z.prev_enable) try z.remainders(&self.bits, z_div, z_values);
        w.shift();
        z.shift();
        return w.prev_enable or z.prev_enable;
    }

    fn interleave(self: *Decoder, h: Header, w_values: []const u32, z_values: []const u32) Error!void {
        const zero_run = h.zeroRun();
        const lead = @intFromBool(h.new_palette);
        const room = self.max_weights - self.out.items.len;
        var needed: usize = w_values.len;
        if (needed > room) return error.TooLarge;
        if (zero_run) {
            for (z_values) |z| {
                if (@as(usize, z) > room - needed) return error.TooLarge;
                needed += z;
            }
        }
        try self.out.ensureUnusedCapacity(self.gpa, needed);
        if (h.new_palette and zero_run) self.out.appendNTimesAssumeCapacity(0, z_values[0]);
        for (w_values, 0..) |index, i| {
            self.out.appendAssumeCapacity(try self.palette.weight(index));
            if (zero_run) self.out.appendNTimesAssumeCapacity(0, z_values[i + lead]);
        }
    }
};

const weights = @This();

fn expectDecode(comptime hex: []const u8, expected: []const i16) !void {
    var stream: [hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&stream, hex);
    const got = try weights.decode(std.testing.allocator, &stream);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualSlices(i16, expected, got);
}

test "uncompressed indices with no zero runs" {
    try expectDecode("4e005c7004af563482bb1ca0fcffffff", &.{ 0, 1, -1, 2, -2, 3, 0, 0, 5, -7 });
}

test "zero runs around a pair of weights" {
    const zeros = @as([20]i16, @splat(0)) ++ [_]i16{ 4, -4 } ++ @as([5]i16, @splat(0));
    try expectDecode("03005c149438900800e00c80ffffffff", &zeros);
}

test "a four-entry palette" {
    try expectDecode("ee00dc35bca0944c5ba35c4085e60e40ffffffffffffffffffffffffffffffff", &.{
        37, 37, 90,   -5,   -100, -100, -5, 90,   37, 37, -5, -5, -5, 37, 37,
        37, -5, -100, -100, 37,   -100, 90, -100, 90, -5, -5, -5, -5, -5, 37,
    });
}

test "Golomb-Rice coded wide weights, truncated" {
    try expectDecode("be00ec72ef7d7b67c275d95a0de9f1de3259991209aaf3054b14264148202820" ++
        "ea52f7b3be2afc8311ae647f6cf0ffff", &.{
        194, -68, -206, -237, -186, -2,  -144, -123, 239, 89, -32, 143,
        65,  182, -101, -40,  4,    171, -58,  38,   -76, 18, 44,  -47,
    });
}

test "Golomb-Rice with a zero divisor" {
    try expectDecode("ee006021c2c9462b249f3b90feffffff", &.{
        2, 1, -1, 2, 1, -1, 2,  2,  2, 1, 2,  -1, 2,  2, 2,
        1, 2, 2,  1, 2, 2,  -1, -1, 1, 1, -1, 2,  -1, 1, -1,
    });
}

test "large magnitudes through a palette" {
    try expectDecode("96005c300e2032649680b1b1b1f1ffff", &.{
        0, 0, 0, 200, -200, 0, 150, 200, -200, 0, 150, 200, -200, 0, 150, 200, -200, 0, 150,
    });
}

test "a stream that is only padding decodes to nothing" {
    const got = try weights.decode(std.testing.allocator, &.{ 0xff, 0xff });
    defer std.testing.allocator.free(got);
    try std.testing.expectEqual(@as(usize, 0), got.len);
}

test "a slice cut short is an underrun" {
    try std.testing.expectError(error.Underrun, weights.decode(std.testing.allocator, &.{ 0x4e, 0x00 }));
}

test "a reserved zero divisor is refused" {
    // ZDIV 5 is neither a Golomb-Rice divisor nor the disable code.
    try std.testing.expectError(error.BadHeader, weights.decode(std.testing.allocator, &.{ 0x05, 0x00, 0x00, 0x00 }));
}

test "the first slice must set up a palette" {
    // ZDIV 6, SLICELEN 0, WDIV 7, WTRUNC 0, NEWPAL 0.
    try std.testing.expectError(error.BadHeader, weights.decode(std.testing.allocator, &.{ 0x06, 0x00, 0x1c, 0x00 }));
}

test "64-bit word bit-reader handles multi-slice reuse and sub-8-byte tail reads identically" {
    const gpa = std.testing.allocator;
    const hex = "ee00dc35bca0944c5ba35c4085e60e40ffffffffffffffffffffffffffffffff";
    var one: [hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&one, hex);
    var quad: [one.len * 4]u8 = undefined;
    for (0..4) |i| {
        @memcpy(quad[i * one.len ..][0..one.len], &one);
    }
    const single = try weights.decode(gpa, &one);
    defer gpa.free(single);
    const multi = try weights.decode(gpa, &quad);
    defer gpa.free(multi);
    try std.testing.expectEqual(single.len * 4, multi.len);
    for (0..4) |i| {
        try std.testing.expectEqualSlices(i16, single, multi[i * single.len ..][0..single.len]);
    }
    // Exercise Bits.get across every bit offset 0..7 and width 0..31 near buffer tail
    var buf: [11]u8 = .{ 0xA5, 0x5A, 0xF0, 0x0F, 0x3C, 0xC3, 0x99, 0x66, 0x12, 0x34, 0x78 };
    for (0..40) |start_bit| {
        for (0..32) |len_usize| {
            const len: u5 = @intCast(len_usize);
            if (start_bit + len > buf.len * 8) continue;
            var bits = Bits{ .buf = &buf, .pos = start_bit };
            const got = try bits.get(len);
            var expected: u32 = 0;
            for (0..len) |bit_i| {
                const pos = start_bit + bit_i;
                const bit = (buf[pos >> 3] >> @intCast(pos & 7)) & 1;
                expected |= @as(u32, bit) << @intCast(bit_i);
            }
            try std.testing.expectEqual(expected, got);
            try std.testing.expectEqual(start_bit + len, bits.pos);
        }
    }
}

fn writeBits(buf: []u8, pos: *usize, value: u32, len: u5) void {
    var i: u5 = 0;
    while (i < len) : (i += 1) {
        if (((value >> i) & 1) != 0) {
            buf[pos.* >> 3] |= @as(u8, 1) << @intCast(pos.* & 7);
        }
        pos.* += 1;
    }
}

fn buildZeroRunStream(buf: []u8, ones_chunks: usize) []const u8 {
    @memset(buf, 0);
    var pos: usize = 0;
    writeBits(buf, &pos, 3, 3); // zdiv = 3 (8-bit unary chunks, 3-bit remainders)
    writeBits(buf, &pos, 0, 15); // nvalues = 1 (z_len = 2)
    writeBits(buf, &pos, 7, 3); // wdiv = uncompressed
    writeBits(buf, &pos, 0, 1); // trunc = 0
    writeBits(buf, &pos, 1, 1); // new_palette = 1
    writeBits(buf, &pos, 0, 5); // direct_offset = 0
    writeBits(buf, &pos, 0, 5); // palette size = 0
    writeBits(buf, &pos, 0, 3); // palette bits = 2 (h.wdiv = 2)
    // Chunk 1: z unary = 8 ones, w produces 12 zero quotients (no bits).
    writeBits(buf, &pos, 0xFF, 8);
    // Chunk 2: z unary = 8 ones, then 2-bit w remainder for w_values[0].
    writeBits(buf, &pos, 0xFF, 8);
    writeBits(buf, &pos, 0, 2);
    for (0..ones_chunks) |_| {
        writeBits(buf, &pos, 0xFF, 8);
    }
    // Terminate zero-run unary with 8 zeros -> z.q[0] = (2 + ones_chunks) * 8.
    writeBits(buf, &pos, 0x00, 8);
    // Two 3-bit remainders for z_values[0..2].
    writeBits(buf, &pos, 0x7, 3);
    writeBits(buf, &pos, 0x7, 3);
    // EOS marker (0b111) and 1-padding to byte boundary.
    writeBits(buf, &pos, 0x7, 3);
    const bytes = (pos + 7) >> 3;
    return buf[0..bytes];
}

test "crafted huge zero-run weight stream is rejected by decodeBounded with zero leaks" {
    const gpa = std.testing.allocator;
    var raw: [16]u8 = undefined;
    // 2 extra 0xFF chunks => z.carry = 32 => z_values[0] = (32 << 3) + 7 = 263, total = 271 weights in 11 bytes.
    const stream = buildZeroRunStream(&raw, 2);
    try std.testing.expect(stream.len <= 11);
    try std.testing.expectError(error.TooLarge, weights.decodeBounded(gpa, stream, 64));
    const ok = try weights.decodeBounded(gpa, stream, 271);
    defer gpa.free(ok);
    try std.testing.expectEqual(@as(usize, 271), ok.len);
    try std.testing.expectError(error.TooLarge, weights.decodeBounded(gpa, stream, 270));
}

test "slice header claiming nvalues above cap is rejected before decoding" {
    const gpa = std.testing.allocator;
    var raw: [8]u8 = @splat(0);
    var pos: usize = 0;
    writeBits(&raw, &pos, 6, 3); // zdiv_disable
    writeBits(&raw, &pos, 0x7FFF, 15); // nvalues = 32768
    writeBits(&raw, &pos, 7, 3); // uncompressed
    writeBits(&raw, &pos, 0, 1); // trunc
    writeBits(&raw, &pos, 1, 1); // new_palette
    writeBits(&raw, &pos, 0, 13); // palette header
    try std.testing.expectError(error.TooLarge, weights.decodeBounded(gpa, &raw, 1024));
}

test "default decode wrapper enforces default_max_weights on huge zero-run stream" {
    const gpa = std.testing.allocator;
    const chunks = (weights.default_max_weights / 64) + 2;
    const buf = try gpa.alloc(u8, chunks + 16);
    defer gpa.free(buf);
    const stream = buildZeroRunStream(buf, chunks);
    try std.testing.expectError(error.TooLarge, weights.decode(gpa, stream));
}
