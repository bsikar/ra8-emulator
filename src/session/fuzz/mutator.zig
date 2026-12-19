//! Byte-level and structure-aware fuzzer mutator (RA8EMU-1438).
//!
//! Implements AFL-style havoc mutations (bit/byte flips, arithmetic +/-1..35,
//! interesting boundary integers, block delete/clone/insert/swap, dictionary
//! token injection, and two-input splice crossover) plus structure-aware
//! framing preservation for length-prefixed, TLV, CRLF line, USB SETUP, and
//! Ethernet inputs. Pure in-memory (no host file I/O).
const std = @import("std");

pub const max_dict_tokens: usize = 256;
pub const max_token_len: usize = 64;

/// Optional framing discipline maintained after byte-level mutations.
pub const StructureHint = enum {
    raw,
    len16,
    tlv,
    crlf,
    usb_setup,
    eth_frame,

    pub fn parse(text: []const u8) ?StructureHint {
        if (std.mem.eql(u8, text, "raw")) return .raw;
        if (std.mem.eql(u8, text, "len16")) return .len16;
        if (std.mem.eql(u8, text, "tlv")) return .tlv;
        if (std.mem.eql(u8, text, "crlf")) return .crlf;
        if (std.mem.eql(u8, text, "usb") or std.mem.eql(u8, text, "usb_setup")) return .usb_setup;
        if (std.mem.eql(u8, text, "eth") or std.mem.eql(u8, text, "eth_frame")) return .eth_frame;
        return null;
    }
};

const Token = struct {
    bytes: [max_token_len]u8 = undefined,
    len: u8 = 0,

    fn slice(self: *const Token) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// Bounded dictionary of fuzzing tokens (embedded protocol defaults + user tokens).
pub const Dictionary = struct {
    tokens: [max_dict_tokens]Token = undefined,
    count: usize = 0,

    pub fn initDefault() Dictionary {
        var dict: Dictionary = .{};
        const defaults = [_][]const u8{
            "\x00\x00\x00\x00",
            "\xFF\xFF\xFF\xFF",
            "\r\n",
            "AT\r\n",
            "OK\r\n",
            "GET / HTTP/1.1\r\n\r\n",
            "\x7fELF",
            "FAT32",
            "RA8!",
            "\x08\x00",
            "\x08\x06",
            "\x80\x06\x00\x01\x00\x00\x12\x00",
        };
        for (defaults) |tok| {
            _ = dict.add(tok);
        }
        return dict;
    }

    pub fn add(self: *Dictionary, bytes: []const u8) bool {
        if (bytes.len == 0 or bytes.len > max_token_len or self.count >= max_dict_tokens) return false;
        @memcpy(self.tokens[self.count].bytes[0..bytes.len], bytes);
        self.tokens[self.count].len = @intCast(bytes.len);
        self.count += 1;
        return true;
    }

    /// Parse AFL dictionary text (`name="value"` or `"value"` lines, `#` comments).
    pub fn parseAflText(self: *Dictionary, text: []const u8) usize {
        var added: usize = 0;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw_line| {
            const line = std.mem.trim(u8, raw_line, " \t\r");
            if (line.len == 0 or line[0] == '#') continue;
            const first_q = std.mem.indexOfScalar(u8, line, '"') orelse continue;
            const last_q = std.mem.lastIndexOfScalar(u8, line, '"') orelse continue;
            if (last_q <= first_q) continue;
            var decoded: [max_token_len]u8 = undefined;
            const n = decodeEscapes(line[first_q + 1 .. last_q], &decoded);
            if (n > 0 and self.add(decoded[0..n])) added += 1;
        }
        return added;
    }

    pub fn at(self: *const Dictionary, idx: usize) []const u8 {
        return self.tokens[idx].slice();
    }
};

fn decodeEscapes(src: []const u8, out: []u8) usize {
    var i: usize = 0;
    var n: usize = 0;
    while (i < src.len and n < out.len) {
        const step = decodeEscapeAt(src, i);
        out[n] = step.byte;
        n += 1;
        i += step.consumed;
    }
    return n;
}

fn decodeEscapeAt(src: []const u8, i: usize) struct { byte: u8, consumed: usize } {
    if (src[i] != '\\' or i + 1 >= src.len) return .{ .byte = src[i], .consumed = 1 };
    const next = src[i + 1];
    if (next == 'x') {
        if (decodeHexByte(src, i + 2)) |byte| return .{ .byte = byte, .consumed = 4 };
    }
    const mapped: u8 = switch (next) {
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        '0' => 0,
        else => next,
    };
    return .{ .byte = mapped, .consumed = 2 };
}

fn decodeHexByte(src: []const u8, at: usize) ?u8 {
    if (at + 2 > src.len) return null;
    const hi = hexNibble(src[at]) orelse return null;
    const lo = hexNibble(src[at + 1]) orelse return null;
    return (hi << 4) | lo;
}

fn hexNibble(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

const interesting_8 = [_]u8{ 0, 1, 16, 32, 64, 100, 127, 128, 255 };
const interesting_16 = [_]u16{ 0, 1, 128, 255, 256, 512, 1000, 1024, 4096, 0x7FFF, 0x8000, 0xFFFF };
const interesting_32 = [_]u32{
    0,           1,           0x0000_FFFF, 0x0001_0000, 0x2000_0000,
    0x2200_0000, 0x7FFF_FFFF, 0x8000_0000, 0xE000_ED00, 0xFFFF_FFFF,
};

/// Deterministic coverage-guided fuzzer mutator.
pub const Mutator = struct {
    prng: std.Random.DefaultPrng,
    dict: Dictionary,
    max_len: usize = 256,
    structure: StructureHint = .raw,

    pub fn init(seed: u64, max_len: usize, structure: StructureHint) Mutator {
        return .{
            .prng = std.Random.DefaultPrng.init(seed),
            .dict = Dictionary.initDefault(),
            .max_len = @max(max_len, 1),
            .structure = structure,
        };
    }

    pub fn rng(self: *Mutator) std.Random {
        return self.prng.random();
    }

    /// Mutate `seed` into `out_buf` using stacked havoc, dictionary, optional
    /// splice crossover, and structure-aware framing fixups.
    pub fn mutate(
        self: *Mutator,
        seed: []const u8,
        splice_partner: ?[]const u8,
        out_buf: []u8,
    ) []u8 {
        const cap = @min(self.max_len, out_buf.len);
        if (cap == 0) return out_buf[0..0];

        var len: usize = @min(seed.len, cap);
        if (len > 0) {
            @memcpy(out_buf[0..len], seed[0..len]);
        } else {
            out_buf[0] = self.rng().int(u8);
            len = 1;
        }

        if (splice_partner) |partner| {
            if (partner.len > 1 and len > 1 and self.rng().intRangeLessThan(u8, 0, 8) == 0) {
                len = self.applySplice(out_buf, len, cap, partner);
            }
        }

        const shift = self.rng().intRangeAtMost(u3, 0, 3);
        const rounds: usize = @as(usize, 1) << shift;
        var r: usize = 0;
        while (r < rounds) : (r += 1) {
            len = self.applyOneOp(out_buf, len, cap);
        }

        len = self.applyStructure(out_buf, len, cap);
        return out_buf[0..len];
    }

    fn applySplice(self: *Mutator, buf: []u8, cur_len: usize, cap: usize, partner: []const u8) usize {
        const split_a = self.rng().intRangeLessThan(usize, 1, cur_len);
        const split_b = self.rng().intRangeLessThan(usize, 0, partner.len);
        const tail_len = @min(partner.len - split_b, cap - split_a);
        @memcpy(buf[split_a..][0..tail_len], partner[split_b..][0..tail_len]);
        return @max(split_a + tail_len, 1);
    }

    fn applyOneOp(self: *Mutator, buf: []u8, cur_len: usize, cap: usize) usize {
        var len = cur_len;
        const r = self.rng();
        const op = r.intRangeLessThan(u8, 0, 14);
        switch (op) {
            0 => { // Single bit flip
                const pos = r.intRangeLessThan(usize, 0, len);
                buf[pos] ^= @as(u8, 1) << r.int(u3);
            },
            1 => { // Byte flip
                const pos = r.intRangeLessThan(usize, 0, len);
                buf[pos] ^= 0xFF;
            },
            2 => { // Random byte overwrite
                const pos = r.intRangeLessThan(usize, 0, len);
                buf[pos] = r.int(u8);
            },
            3 => { // 8-bit arithmetic +/- 1..35
                const pos = r.intRangeLessThan(usize, 0, len);
                const delta = r.intRangeAtMost(u8, 1, 35);
                buf[pos] = if (r.boolean()) buf[pos] +% delta else buf[pos] -% delta;
            },
            4 => self.mutateArith16(buf[0..len]),
            5 => self.mutateArith32(buf[0..len]),
            6 => { // Interesting 8-bit
                const pos = r.intRangeLessThan(usize, 0, len);
                buf[pos] = interesting_8[r.intRangeLessThan(usize, 0, interesting_8.len)];
            },
            7 => self.mutateInteresting16(buf[0..len]),
            8 => self.mutateInteresting32(buf[0..len]),
            9 => len = self.mutateDeleteBlock(buf, len),
            10 => len = self.mutateInsertBlock(buf, len, cap),
            11 => len = self.mutateCloneBlock(buf, len, cap),
            12 => len = self.mutateDict(buf, len, cap),
            else => { // Swap two bytes
                if (len >= 2) {
                    const a = r.intRangeLessThan(usize, 0, len);
                    const b = r.intRangeLessThan(usize, 0, len);
                    std.mem.swap(u8, &buf[a], &buf[b]);
                }
            },
        }
        return @max(len, 1);
    }

    fn mutateArith16(self: *Mutator, slice: []u8) void {
        if (slice.len < 2) return;
        const r = self.rng();
        const pos = r.intRangeLessThan(usize, 0, slice.len - 1);
        const endian: std.builtin.Endian = if (r.boolean()) .little else .big;
        var val = std.mem.readInt(u16, slice[pos..][0..2], endian);
        const delta = r.intRangeAtMost(u16, 1, 35);
        val = if (r.boolean()) val +% delta else val -% delta;
        std.mem.writeInt(u16, slice[pos..][0..2], val, endian);
    }

    fn mutateArith32(self: *Mutator, slice: []u8) void {
        if (slice.len < 4) return;
        const r = self.rng();
        const pos = r.intRangeLessThan(usize, 0, slice.len - 3);
        const endian: std.builtin.Endian = if (r.boolean()) .little else .big;
        var val = std.mem.readInt(u32, slice[pos..][0..4], endian);
        const delta = r.intRangeAtMost(u32, 1, 35);
        val = if (r.boolean()) val +% delta else val -% delta;
        std.mem.writeInt(u32, slice[pos..][0..4], val, endian);
    }

    fn mutateInteresting16(self: *Mutator, slice: []u8) void {
        if (slice.len < 2) return;
        const r = self.rng();
        const pos = r.intRangeLessThan(usize, 0, slice.len - 1);
        const val = interesting_16[r.intRangeLessThan(usize, 0, interesting_16.len)];
        const endian: std.builtin.Endian = if (r.boolean()) .little else .big;
        std.mem.writeInt(u16, slice[pos..][0..2], val, endian);
    }

    fn mutateInteresting32(self: *Mutator, slice: []u8) void {
        if (slice.len < 4) return;
        const r = self.rng();
        const pos = r.intRangeLessThan(usize, 0, slice.len - 3);
        const val = interesting_32[r.intRangeLessThan(usize, 0, interesting_32.len)];
        const endian: std.builtin.Endian = if (r.boolean()) .little else .big;
        std.mem.writeInt(u32, slice[pos..][0..4], val, endian);
    }

    fn mutateDeleteBlock(self: *Mutator, buf: []u8, len: usize) usize {
        if (len <= 1) return len;
        const r = self.rng();
        const del_len = r.intRangeAtMost(usize, 1, @min(len - 1, 16));
        const pos = r.intRangeLessThan(usize, 0, len - del_len + 1);
        const tail = len - pos - del_len;
        if (tail > 0) std.mem.copyForwards(u8, buf[pos..][0..tail], buf[pos + del_len ..][0..tail]);
        return len - del_len;
    }

    fn mutateInsertBlock(self: *Mutator, buf: []u8, len: usize, cap: usize) usize {
        if (len >= cap) return len;
        const r = self.rng();
        const add_len = r.intRangeAtMost(usize, 1, @min(cap - len, 16));
        const pos = r.intRangeAtMost(usize, 0, len);
        const tail = len - pos;
        if (tail > 0) std.mem.copyBackwards(u8, buf[pos + add_len ..][0..tail], buf[pos..][0..tail]);
        if (r.boolean()) {
            r.bytes(buf[pos..][0..add_len]);
        } else {
            @memset(buf[pos..][0..add_len], r.int(u8));
        }
        return len + add_len;
    }

    fn mutateCloneBlock(self: *Mutator, buf: []u8, len: usize, cap: usize) usize {
        if (len >= cap or len == 0) return len;
        const r = self.rng();
        const copy_len = r.intRangeAtMost(usize, 1, @min(len, @min(cap - len, 16)));
        const src = r.intRangeLessThan(usize, 0, len - copy_len + 1);
        const dst = r.intRangeAtMost(usize, 0, len);
        var tmp: [16]u8 = undefined;
        @memcpy(tmp[0..copy_len], buf[src..][0..copy_len]);
        const tail = len - dst;
        if (tail > 0) std.mem.copyBackwards(u8, buf[dst + copy_len ..][0..tail], buf[dst..][0..tail]);
        @memcpy(buf[dst..][0..copy_len], tmp[0..copy_len]);
        return len + copy_len;
    }

    fn mutateDict(self: *Mutator, buf: []u8, len: usize, cap: usize) usize {
        if (self.dict.count == 0) return len;
        const r = self.rng();
        const tok = self.dict.at(r.intRangeLessThan(usize, 0, self.dict.count));
        if (tok.len == 0 or tok.len > cap) return len;
        if (r.boolean() and len + tok.len <= cap) {
            const pos = r.intRangeAtMost(usize, 0, len);
            const tail = len - pos;
            if (tail > 0) std.mem.copyBackwards(u8, buf[pos + tok.len ..][0..tail], buf[pos..][0..tail]);
            @memcpy(buf[pos..][0..tok.len], tok);
            return len + tok.len;
        }
        const pos = if (len > tok.len) r.intRangeLessThan(usize, 0, len - tok.len + 1) else 0;
        @memcpy(buf[pos..][0..tok.len], tok);
        return @max(len, pos + tok.len);
    }

    fn applyStructure(self: *Mutator, buf: []u8, cur_len: usize, cap: usize) usize {
        return switch (self.structure) {
            .raw => cur_len,
            .len16 => frameLen16(buf, cur_len, cap),
            .tlv => frameTlv(buf, cur_len, cap),
            .crlf => frameCrlf(buf, cur_len, cap),
            .usb_setup => frameFixedMin(buf, cur_len, cap, 8, true),
            .eth_frame => frameFixedMin(buf, cur_len, cap, 14, false),
        };
    }

    fn frameLen16(buf: []u8, cur_len: usize, cap: usize) usize {
        if (cap < 2) return cur_len;
        const len = @max(cur_len, 2);
        std.mem.writeInt(u16, buf[0..2], @intCast(len - 2), .little);
        return len;
    }

    fn frameTlv(buf: []u8, cur_len: usize, cap: usize) usize {
        if (cap < 3) return cur_len;
        const len = @max(cur_len, 3);
        buf[1] = @intCast(@min(len - 2, 255));
        return len;
    }

    fn frameCrlf(buf: []u8, cur_len: usize, cap: usize) usize {
        if (cap < 2) return cur_len;
        const len = @max(cur_len, 2);
        buf[len - 2] = '\r';
        buf[len - 1] = '\n';
        return len;
    }

    fn frameFixedMin(buf: []u8, cur_len: usize, cap: usize, target: usize, exact: bool) usize {
        if (cap < target) return cur_len;
        if (cur_len < target) @memset(buf[cur_len..target], 0);
        return if (exact) target else @max(cur_len, target);
    }
};

// --- tests ---

test "Dictionary parses AFL quoted tokens and hex escapes" {
    var dict: Dictionary = .{};
    const text =
        \\# comment line
        \\kw1="RA8\x21\x00"
        \\"AT\r\n"
    ;
    const count = dict.parseAflText(text);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqualSlices(u8, "RA8!\x00", dict.at(0));
    try std.testing.expectEqualSlices(u8, "AT\r\n", dict.at(1));
}

test "Mutator produces deterministic varied outputs and honors structure hints" {
    var m1 = Mutator.init(12345, 64, .raw);
    var m2 = Mutator.init(12345, 64, .raw);
    var b1: [64]u8 = undefined;
    var b2: [64]u8 = undefined;
    const seed = "hello world 1234";
    const o1 = m1.mutate(seed, "partner_bytes", &b1);
    const o2 = m2.mutate(seed, "partner_bytes", &b2);
    try std.testing.expectEqualSlices(u8, o1, o2);

    var m_len = Mutator.init(99, 64, .len16);
    var b_len: [64]u8 = undefined;
    const framed = m_len.mutate("abcdef", null, &b_len);
    try std.testing.expect(framed.len >= 2);
    try std.testing.expectEqual(@as(u16, @intCast(framed.len - 2)), std.mem.readInt(u16, framed[0..2], .little));

    var m_usb = Mutator.init(7, 64, .usb_setup);
    var b_usb: [64]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 8), m_usb.mutate("abc", null, &b_usb).len);
}
