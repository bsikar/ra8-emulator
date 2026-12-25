//! Row-chunk fast paths for DRW solid fills and 1:1 axis-aligned textured blits.
//!
//! Used only when no spatial limiter is active and the framebuffer pixel cache
//! is disabled and clean. Every chunk validates address range and bus access
//! before updating counters and falls back to the exact per-pixel path on any
//! fault, wrap, or unmapped address, preserving bit-exact pixels and counters.
const std = @import("std");

const blend = @import("blend.zig");
const cache = @import("cache.zig");
const Drw = @import("drw.zig").Drw;
const Guest = @import("../../core/cpu/memory/guest/guest.zig").Guest;
const memmap = @import("../../core/memmap.zig");
const tex = @import("tex.zig");

const chip_root = @import("../../root.zig");
const store_memory = @import("../test_store_memory.zig");

const chunk_bytes: usize = 512;

/// Attempt a bulk row-chunk render for an unshaped, uncached bounding box.
/// Returns true when the entire render was handled (updating `drawn`).
pub fn render(unit: *Drw, memory: Guest, w: u32, h: u32, painting: blend.Style, bytes: u32, drawn: *u64) bool {
    if (!painting.textured) {
        renderSolid(unit, memory, w, h, painting, bytes, drawn);
        return true;
    }
    return renderTextured(unit, memory, w, h, painting, bytes, drawn);
}

fn renderSolid(unit: *Drw, memory: Guest, w: u32, h: u32, painting: blend.Style, bytes: u32, drawn: *u64) void {
    const src_a = blend.part(unit.color1, 24);
    if (painting.ignoresDestination(src_a)) {
        renderSolidOpaque(unit, memory, w, h, painting, bytes, drawn);
        return;
    }
    renderSolidBlended(unit, memory, w, h, painting, bytes, drawn);
}

fn fillPattern(buf: *[chunk_bytes]u8, stored: u32, bytes: u32) void {
    switch (bytes) {
        1 => @memset(buf, @truncate(stored)),
        2 => {
            const half: u16 = @truncate(stored);
            var i: usize = 0;
            while (i < chunk_bytes) : (i += 2) {
                std.mem.writeInt(u16, buf[i..][0..2], half, .little);
            }
        },
        else => {
            var i: usize = 0;
            while (i < chunk_bytes) : (i += 4) {
                std.mem.writeInt(u32, buf[i..][0..4], stored, .little);
            }
        },
    }
}

fn trySolidOpaqueChunk(memory: Guest, at: u64, slice: []const u8) bool {
    if (at + slice.len - 1 > std.math.maxInt(u32)) return false;
    memory.write(@intCast(at), slice) catch return false;
    return true;
}

fn renderSolidOpaque(
    unit: *Drw,
    memory: Guest,
    width: u32,
    height: u32,
    painting: blend.Style,
    bytes: u32,
    drawn: *u64,
) void {
    const stored = painting.pack(painting.shade(unit.color1, unit.color2, 0));
    var pattern: [chunk_bytes]u8 = undefined;
    fillPattern(&pattern, stored, bytes);
    const max_px: u32 = @intCast(chunk_bytes / bytes);
    var row: u32 = 0;
    while (row < height) : (row += 1) {
        const line = @as(u64, unit.origin) + @as(u64, row) * unit.pitch * bytes;
        var col: u32 = 0;
        while (col < width) {
            const count = @min(width - col, max_px);
            const at = line + @as(u64, col) * bytes;
            const span = @as(usize, count) * bytes;
            if (trySolidOpaqueChunk(memory, at, pattern[0..span])) {
                drawn.* += count;
            } else {
                fallbackSolidChunk(unit, memory, at, count, painting, bytes, drawn);
            }
            col += count;
        }
    }
}

inline fn mixTerm(s_fs: u32, d_ch: u32, fd: u32) u32 {
    const num = s_fs + d_ch * fd + blend.channel.round;
    return @min(num / blend.channel.one, blend.channel.mask);
}

const SolidPrecomp = struct {
    style: blend.Style,
    src_a: u32,
    fd: u32,
    sr_fs: u32,
    sg_fs: u32,
    sb_fs: u32,
    sa_fs: u32,
    alpha_fd: u32,
    color2_a: u32,

    fn init(style: blend.Style, color1: u32, color2: u32) SolidPrecomp {
        const src_a = blend.part(color1, 24);
        const f = style.factors(src_a);
        return .{
            .style = style,
            .src_a = src_a,
            .fd = f.dst,
            .sr_fs = blend.part(color1, 16) * f.src,
            .sg_fs = blend.part(color1, 8) * f.src,
            .sb_fs = blend.part(color1, 0) * f.src,
            .sa_fs = src_a * f.alpha_src,
            .alpha_fd = f.alpha_dst,
            .color2_a = blend.part(color2, 24),
        };
    }

    inline fn shadePixel(self: SolidPrecomp, raw: u32) u32 {
        const dst = self.style.unpack(raw);
        const r = mixTerm(self.sr_fs, blend.part(dst, 16), self.fd);
        const g = mixTerm(self.sg_fs, blend.part(dst, 8), self.fd);
        const b = mixTerm(self.sb_fs, blend.part(dst, 0), self.fd);
        const a: u32 = if (self.style.blend_alpha)
            mixTerm(self.sa_fs, blend.part(dst, 24), self.alpha_fd)
        else switch (self.style.write_alpha) {
            .color2 => self.color2_a,
            .source => self.src_a,
            .zero => 0,
            .framebuffer => blend.part(dst, 24),
        };
        return self.style.pack((a << 24) | (r << 16) | (g << 8) | b);
    }
};

fn shadeSolidChunk(buf: []u8, count: u32, pre: SolidPrecomp, bytes: u32) void {
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const raw = readRawPixel(buf, i, bytes);
        writeRawPixel(buf, i, bytes, pre.shadePixel(raw));
    }
}

fn renderSolidBlended(
    unit: *Drw,
    memory: Guest,
    width: u32,
    height: u32,
    painting: blend.Style,
    bytes: u32,
    drawn: *u64,
) void {
    const pre = SolidPrecomp.init(painting, unit.color1, unit.color2);
    var buf: [chunk_bytes]u8 = undefined;
    const max_px: u32 = @intCast(chunk_bytes / bytes);
    var row: u32 = 0;
    while (row < height) : (row += 1) {
        const line = @as(u64, unit.origin) + @as(u64, row) * unit.pitch * bytes;
        var col: u32 = 0;
        while (col < width) {
            const count = @min(width - col, max_px);
            const at = line + @as(u64, col) * bytes;
            const span = @as(usize, count) * bytes;
            if (trySolidBlendedChunk(memory, at, buf[0..span], count, pre, bytes)) {
                drawn.* += count;
            } else {
                fallbackSolidChunk(unit, memory, at, count, painting, bytes, drawn);
            }
            col += count;
        }
    }
}

fn trySolidBlendedChunk(memory: Guest, at: u64, slice: []u8, count: u32, pre: SolidPrecomp, bytes: u32) bool {
    if (at + slice.len - 1 > std.math.maxInt(u32)) return false;
    const addr: u32 = @intCast(at);
    memory.read(addr, slice) catch return false;
    shadeSolidChunk(slice, count, pre, bytes);
    memory.write(addr, slice) catch return false;
    return true;
}

fn fallbackSolidChunk(
    unit: *Drw,
    memory: Guest,
    start_at: u64,
    count: u32,
    painting: blend.Style,
    bytes: u32,
    drawn: *u64,
) void {
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const at = start_at + @as(u64, i) * bytes;
        if (at > std.math.maxInt(u32)) {
            unit.faults +%= 1;
            continue;
        }
        unit.paintPixel(memory, @intCast(at), painting, bytes, unit.color1);
        drawn.* += 1;
    }
}

inline fn readRawPixel(buf: []const u8, index: usize, bpp: u32) u32 {
    return switch (bpp) {
        1 => buf[index],
        2 => std.mem.readInt(u16, buf[index * 2 ..][0..2], .little),
        else => std.mem.readInt(u32, buf[index * 4 ..][0..4], .little),
    };
}

inline fn writeRawPixel(buf: []u8, index: usize, bpp: u32, value: u32) void {
    switch (bpp) {
        1 => buf[index] = @truncate(value),
        2 => std.mem.writeInt(u16, buf[index * 2 ..][0..2], @truncate(value), .little),
        else => std.mem.writeInt(u32, buf[index * 4 ..][0..4], value, .little),
    }
}

const TexState = struct {
    unit: *Drw,
    memory: Guest,
    cfg: tex.Source.LinearRow,
    painting: blend.Style,
    bytes: u32,
    direct_565: bool,
    opaque_replace: bool,
    tex_buf: [chunk_bytes]u8 = undefined,
    dst_buf: [chunk_bytes]u8 = undefined,
};

fn renderTextured(
    unit: *Drw,
    memory: Guest,
    width: u32,
    height: u32,
    painting: blend.Style,
    bytes: u32,
    drawn: *u64,
) bool {
    const cfg = unit.texture.linearRow(unit.control2, width) orelse return false;
    const max_px: u32 = @intCast(@min(chunk_bytes / bytes, chunk_bytes / cfg.bpp));
    var st = TexState{
        .unit = unit,
        .memory = memory,
        .cfg = cfg,
        .painting = painting,
        .bytes = bytes,
        .direct_565 = !cfg.colkey_enabled and cfg.format == .rgb565 and painting.isDirectRgb565Replace(),
        .opaque_replace = !cfg.colkey_enabled and painting.isConstantReplace(),
    };
    var row: u32 = 0;
    while (row < height) : (row += 1) {
        const line = @as(u64, unit.origin) + @as(u64, row) * unit.pitch * bytes;
        const v = cfg.v_start + @as(i64, row) * cfg.v_step;
        if (v < 0 or v > cfg.v_mask) {
            fallbackTexturedSpan(unit, memory, line, row, 0, width, painting, bytes, drawn);
            continue;
        }
        const tex_line = @as(u64, unit.texture.texorigin) + (@as(u64, @intCast(v)) + cfg.u_start) * cfg.bpp;
        var col: u32 = 0;
        while (col < width) {
            const count = @min(width - col, max_px);
            const dst_at = line + @as(u64, col) * bytes;
            const tex_at = tex_line + @as(u64, col) * cfg.bpp;
            if (!tryTexturedChunk(&st, dst_at, tex_at, count, drawn)) {
                fallbackTexturedSpan(unit, memory, line, row, col, count, painting, bytes, drawn);
            }
            col += count;
        }
    }
    return true;
}

fn tryTexturedChunk(st: *TexState, dst_at: u64, tex_at: u64, count: u32, drawn: *u64) bool {
    const dst_span = @as(usize, count) * st.bytes;
    const tex_span = @as(usize, count) * st.cfg.bpp;
    const last_tex = tex_at + @as(u64, count - 1) * st.cfg.bpp;
    const tex_guard = (count - 1) * st.cfg.bpp + 4;
    if (dst_at < tex_at + tex_guard and tex_at < dst_at + dst_span) return false;
    if (dst_at + dst_span - 1 > std.math.maxInt(u32)) return false;
    if (last_tex > std.math.maxInt(u32) - 4) return false;
    const tex_addr: u32 = @intCast(tex_at);
    const dst_addr: u32 = @intCast(dst_at);
    if (!memmap.initiatorHolds(tex_addr, tex_guard)) return false;
    st.memory.read(tex_addr, st.tex_buf[0..tex_span]) catch return false;

    if (st.direct_565) {
        st.memory.write(dst_addr, st.tex_buf[0..dst_span]) catch return false;
        st.unit.texture.texels +%= count;
        drawn.* += count;
        return true;
    }
    if (st.opaque_replace) {
        shadeTexturedOpaque(st, count);
        st.memory.write(dst_addr, st.dst_buf[0..dst_span]) catch return false;
        st.unit.texture.texels +%= count;
        drawn.* += count;
        return true;
    }
    st.memory.read(dst_addr, st.dst_buf[0..dst_span]) catch return false;
    const stats = shadeTexturedBlended(st, count);
    st.memory.write(dst_addr, st.dst_buf[0..dst_span]) catch return false;
    st.unit.texture.texels +%= count;
    st.unit.texture.keyed +%= stats.keyed;
    drawn.* += stats.drawn;
    return true;
}

fn shadeTexturedOpaque(st: *TexState, count: u32) void {
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const raw = readRawPixel(&st.tex_buf, i, st.cfg.bpp);
        const src = st.unit.texture.expandTexel(st.cfg.format, st.unit.control2, raw);
        const stored = st.painting.pack(st.painting.shade(src, st.unit.color2, 0));
        writeRawPixel(&st.dst_buf, i, st.bytes, stored);
    }
}

fn shadeTexturedBlended(st: *TexState, count: u32) struct { drawn: u64, keyed: u64 } {
    var ok: u64 = 0;
    var keyed: u64 = 0;
    const key_rgb = st.unit.texture.colkey & tex.limits.rgb_mask;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const raw = readRawPixel(&st.tex_buf, i, st.cfg.bpp);
        const src = st.unit.texture.expandTexel(st.cfg.format, st.unit.control2, raw);
        if (st.cfg.colkey_enabled and (src & tex.limits.rgb_mask) == key_rgb) {
            keyed += 1;
            continue;
        }
        const under = readRawPixel(&st.dst_buf, i, st.bytes);
        const stored = st.painting.pack(st.painting.shade(src, st.unit.color2, st.painting.unpack(under)));
        writeRawPixel(&st.dst_buf, i, st.bytes, stored);
        ok += 1;
    }
    return .{ .drawn = ok, .keyed = keyed };
}

fn fallbackTexturedSpan(
    unit: *Drw,
    memory: Guest,
    line: u64,
    row: u32,
    start_col: u32,
    count: u32,
    painting: blend.Style,
    bytes: u32,
    drawn: *u64,
) void {
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        const col = start_col + i;
        const at = line + @as(u64, col) * bytes;
        if (at > std.math.maxInt(u32)) {
            unit.faults +%= 1;
            continue;
        }
        const src = unit.texture.sample(memory, unit.control2, col, row) orelse continue;
        unit.paintPixel(memory, @intCast(at), painting, bytes, src);
        drawn.* += 1;
    }
}

const test_drw = chip_root.periph.drw;
const test_pdctr = chip_root.periph.pdctr;
const test_prcr = chip_root.periph.prcr;

fn testPoweredDrw(guard: *test_prcr.Prcr, domain: *test_pdctr.Pdctr, memory: Guest) test_drw.Drw {
    guard.* = test_prcr.Prcr.init();
    guard.write(test_prcr.win_base, 2, test_prcr.unlockWord(test_pdctr.guard));
    domain.* = test_pdctr.Pdctr.init(guard, .graphics);
    domain.write(test_pdctr.Domain.graphics.base(), 1, 0);
    var unit = test_drw.Drw.init(domain);
    unit.memory = memory;
    return unit;
}

test "direct RGB565 replace fast path is bit-exact over all 65536 values" {
    const style = blend.Style.decode((@as(u32, 1) << blend.control2.format_low_shift) | blend.control2.dst_invert);
    try std.testing.expect(style.isDirectRgb565Replace());
    var raw: u32 = 0;
    while (raw <= 0xFFFF) : (raw += 1) {
        const src = chip_root.periph.drw.clut.expand565(raw);
        const stored = style.pack(style.shade(src, 0x5A00_0000, 0x1234_5678));
        try std.testing.expectEqual(raw, stored);
    }
}

test "blended solid chunk matches per-pixel shade across all framebuffer formats" {
    const formats = [_]u32{ 0, 1, 2, 3 };
    for (formats) |fmt| {
        const ctrl2: u32 = (fmt << blend.control2.format_low_shift) | (@as(u32, 1) << 9) |
            (@as(u32, 1) << 10) | blend.control2.dst_invert;
        const style = blend.Style.decode(ctrl2);
        const color1: u32 = 0x73C5_4A91;
        const color2: u32 = 0xA200_0000;
        const pre = SolidPrecomp.init(style, color1, color2);
        const bytes = style.format.bytesPerPixel();
        var fast_buf: [64]u8 = undefined;
        var slow_buf: [64]u8 = undefined;
        for (0..64) |i| {
            const v: u8 = @truncate(i *% 37 +% 11);
            fast_buf[i] = v;
            slow_buf[i] = v;
        }
        const count: u32 = @intCast(64 / bytes);
        shadeSolidChunk(&fast_buf, count, pre, bytes);
        var px: usize = 0;
        while (px < count) : (px += 1) {
            const slot = slow_buf[px * bytes ..][0..bytes];
            const under = cache.unpack(slot);
            const stored = style.pack(style.shade(color1, color2, style.unpack(under)));
            cache.pack(slot, stored);
        }
        try std.testing.expectEqualSlices(u8, &slow_buf, &fast_buf);
    }
}

test "fast solid opaque, solid blended, and 1:1 textured blit match cached slow path bit-for-bit" {
    const memory = try store_memory.open();
    defer store_memory.close(memory);
    var guard: test_prcr.Prcr = undefined;
    var domain: test_pdctr.Pdctr = undefined;

    const fb_fast: u32 = 0x2200_0000;
    const fb_slow: u32 = 0x2201_0000;
    const tex_addr: u32 = 0x2202_0000;
    const w: u32 = 40;
    const h: u32 = 12;
    var seed: [40 * 12 * 2]u8 = undefined;
    var tex_data: [40 * 12 * 2]u8 = undefined;
    for (0..seed.len) |i| {
        seed[i] = @truncate(i *% 29 +% 5);
        tex_data[i] = @truncate(i *% 53 +% 17);
    }
    try memory.write(tex_addr, &tex_data);

    const modes = [_]u32{
        (1 << 20) | blend.control2.dst_invert,
        (1 << 20) | (1 << 9) | (1 << 10) | blend.control2.dst_invert,
        (1 << 20) | (1 << 18) | blend.control2.dst_invert | blend.control2.texture_enable,
        (1 << 20) | (1 << 18) | (1 << 9) | (1 << 10) | blend.control2.dst_invert |
            blend.control2.texture_enable | tex.control2.colkey_enable,
    };

    for (modes) |ctrl2| {
        try memory.write(fb_fast, &seed);
        try memory.write(fb_slow, &seed);

        var fast_unit = testPoweredDrw(&guard, &domain, memory);
        var slow_unit = testPoweredDrw(&guard, &domain, memory);
        slow_unit.write(test_drw.win_base + test_drw.off.cachectl, 4, cache.bits.enable_fb);

        for ([_]*test_drw.Drw{ &fast_unit, &slow_unit }, [_]u32{ fb_fast, fb_slow }) |u, fb| {
            u.write(test_drw.win_base + test_drw.off.control2, 4, ctrl2);
            u.write(test_drw.win_base + test_drw.off.color1, 4, 0x66D1_38A4);
            u.write(test_drw.win_base + test_drw.off.color2, 4, 0xCC00_0000);
            u.write(test_drw.win_base + test_drw.off.pitch, 4, w);
            u.write(test_drw.win_base + test_drw.off.size, 4, (h << 16) | w);
            u.write(test_drw.win_base + tex.off.texorigin, 4, tex_addr);
            u.write(test_drw.win_base + tex.off.texpitch, 4, w);
            u.write(test_drw.win_base + tex.off.texmask, 4, ((w * h - 1) << 11) | (w - 1));
            u.write(test_drw.win_base + tex.off.luxadd, 4, 1 << 4);
            u.write(test_drw.win_base + tex.off.lvyaddi, 4, w);
            u.write(test_drw.win_base + tex.off.colkey, 4, chip_root.periph.drw.clut.expand565(
                std.mem.readInt(u16, tex_data[0..2], .little),
            ));
            u.write(test_drw.win_base + test_drw.off.origin, 4, fb);
        }
        slow_unit.write(test_drw.win_base + test_drw.off.cachectl, 4, cache.bits.flush_fb);

        var out_fast: [40 * 12 * 2]u8 = undefined;
        var out_slow: [40 * 12 * 2]u8 = undefined;
        try memory.read(fb_fast, &out_fast);
        try memory.read(fb_slow, &out_slow);
        try std.testing.expectEqualSlices(u8, &out_slow, &out_fast);
        try std.testing.expectEqual(slow_unit.pixels, fast_unit.pixels);
        try std.testing.expectEqual(slow_unit.faults, fast_unit.faults);
        try std.testing.expectEqual(slow_unit.texture.texels, fast_unit.texture.texels);
        try std.testing.expectEqual(slow_unit.texture.keyed, fast_unit.texture.keyed);
    }
}

test "overlapping horizontal self-blit falls back to exact per-pixel order" {
    const memory = try store_memory.open();
    defer store_memory.close(memory);
    var guard: test_prcr.Prcr = undefined;
    var domain: test_pdctr.Pdctr = undefined;

    const base_fast: u32 = 0x2204_0000;
    const base_slow: u32 = 0x2205_0000;
    const w: u32 = 32;
    const h: u32 = 4;
    var seed: [(32 + 1) * 4 * 2]u8 = undefined;
    for (0..seed.len) |i| {
        seed[i] = @truncate(i *% 43 +% 7);
    }
    try memory.write(base_fast, &seed);
    try memory.write(base_slow, &seed);

    var fast_unit = testPoweredDrw(&guard, &domain, memory);
    var slow_unit = testPoweredDrw(&guard, &domain, memory);
    // Enable an always-admitting limiter on slow_unit to force the exact uncached per-pixel path.
    slow_unit.write(test_drw.win_base + test_drw.limit.off.start, 4, 0x1000);
    slow_unit.write(test_drw.win_base + test_drw.off.control, 4, 1);

    const ctrl2: u32 = (1 << 20) | (1 << 18) | blend.control2.dst_invert | blend.control2.texture_enable;
    for ([_]*test_drw.Drw{ &fast_unit, &slow_unit }, [_]u32{ base_fast, base_slow }) |u, base| {
        u.write(test_drw.win_base + test_drw.off.control2, 4, ctrl2);
        u.write(test_drw.win_base + test_drw.off.color2, 4, 0xFF00_0000);
        u.write(test_drw.win_base + test_drw.off.pitch, 4, w + 1);
        u.write(test_drw.win_base + test_drw.off.size, 4, (h << 16) | w);
        u.write(test_drw.win_base + tex.off.texorigin, 4, base);
        u.write(test_drw.win_base + tex.off.texpitch, 4, w + 1);
        u.write(test_drw.win_base + tex.off.texmask, 4, (((w + 1) * h - 1) << 11) | (w - 1));
        u.write(test_drw.win_base + tex.off.luxadd, 4, 1 << 4);
        u.write(test_drw.win_base + tex.off.lvyaddi, 4, w + 1);
        // Overlapping right shift by 1 pixel (+2 bytes) on each row
        u.write(test_drw.win_base + test_drw.off.origin, 4, base + 2);
    }

    var out_fast: [(32 + 1) * 4 * 2]u8 = undefined;
    var out_slow: [(32 + 1) * 4 * 2]u8 = undefined;
    try memory.read(base_fast, &out_fast);
    try memory.read(base_slow, &out_slow);
    try std.testing.expectEqualSlices(u8, &out_slow, &out_fast);
    try std.testing.expectEqual(slow_unit.pixels, fast_unit.pixels);
    try std.testing.expectEqual(slow_unit.texture.texels, fast_unit.texture.texels);
}
