//! DRW: the D/AVE 2D drawing engine, and the pixels it actually stores.
//!
//! The RA8D2 2D rasterizer sits at 0x4044_4000 (HUM Ch 62, ra8_drw_regs.h),
//! inside the switchable graphics power domain, so it asks pdctr.zig before
//! it answers anything. It is the second consumer of that seam after GLCDC,
//! and the block the C tree's issue #247 was actually about: the engine had
//! never rasterized on the bench because nothing ever cleared PDCTRGD.PDDE,
//! and the emulator modelled no power domain at all, so the app passed.
//! Ported from board_periph_drw.c on dev; the blend arithmetic lives next
//! door in blend.zig.
//!
//! The geometry rule is the whole block in one sentence (HUM Ch 62.6.2
//! p 3716): the engine scans the bounding box SIZE gives it, anchored at the
//! pixel ORIGIN points at, stepping PITCH pixels per row, and WRITING ORIGIN
//! IS THE TRIGGER. So an axis-aligned rectangle needs no spatial limiter,
//! and a driver that programs SIZE last has drawn nothing.
//!
//! Every DRW register except STATUS, HWREVISION and the performance counters
//! is write-only on silicon (HUM Ch 62.2, R/W column "W"), so the shadow below
//! is not a convenience, it is the only copy of what was programmed, and the
//! only thing a narrow store can merge its untouched lanes into.
const std = @import("std");

const chip_root = @import("../../root.zig");
const store_memory = @import("../test_store_memory.zig");

pub const blend = @import("blend.zig");
pub const cache = @import("cache.zig");
pub const clut = @import("clut.zig");
pub const dlist = @import("dlist.zig");
const Guest = @import("../../core/cpu/memory/guest/guest.zig").Guest;
const lanes = @import("../lanes.zig");
pub const limit = @import("limit.zig");
const pdctr = @import("../pdctr.zig");
const periph = @import("../registry.zig");
pub const regs = @import("regs.zig");
pub const snapshot = @import("snapshot.zig");
pub const tex = @import("tex.zig");
pub const texel = @import("texel.zig");

/// The map is next door in regs.zig, re-exported so a caller still names
/// an offset on the block.
pub const win_base = regs.win_base;
pub const win_span = regs.win_span;
pub const off = regs.off;
pub const field = regs.field;
pub const hardware_revision = regs.hardware_revision;

/// Why a render the firmware asked for produced no pixels. Both unmodelled
/// cases fail SAFE: nothing is drawn, so an app relying on them goes visibly
/// blank here rather than reporting a false pass on invented pixels.
pub const Decline = enum {
    /// The domain is gated: on silicon the write never reached a flip-flop.
    unpowered,
    /// SIZE, PITCH or ORIGIN not programmed yet, e.g. the init ORIGIN write.
    unprogrammed,
    /// A quadratic limiter coupling (CONTROL.QUAD1/2/3) is enabled. It is a
    /// different evaluation from the six linear edges, not a harder one, and
    /// no in-tree primitive programs it.
    quad,
    /// A pattern source, which this model does not read. The texture
    /// source next to it is read for real; see tex.zig.
    patterned,
    /// A texture source programmed in a way tex.zig will not sample:
    /// an undocumented READFORMAT, an indexed format with the CLUT
    /// disabled, bilinear filtering, an RLE source, or a texture whose
    /// origin or pitch was never programmed.
    untexturable,
    /// No memory to draw into, which only a board built without an engine
    /// hits: the geometry was fine and the pixels had nowhere to go.
    unbacked,
};

/// The drawing engine: the write-only register shadow, the power domain it
/// lives in, the memory it rasterizes into, and the counters behind the
/// end-of-run line.
pub const Drw = struct {
    domain: *const pdctr.Pdctr,
    /// Where the pixels go. Held by value because an engine handle is a
    /// handle; a board built by a test that never rasterizes leaves it null
    /// and a render is declined as unbacked rather than silently counted.
    memory: ?Guest = null,

    /// The six edge limiters, and the tree CONTROL folds them down.
    limits: limit.Set = .{},
    /// The texture source: the U/V generators, the palette and the texels.
    texture: tex.Source = .{},
    /// The framebuffer cache a painted pixel goes into while CENABLEFX is
    /// set, and the texture cache next to it.
    pixel_cache: cache.Framebuffer = .{},
    texel_cache: cache.Texture = .{},

    control: u32 = 0,
    control2: u32 = 0,
    color1: u32 = 0,
    color2: u32 = 0,
    size: u32 = 0,
    pitch: u32 = 0,
    origin: u32 = 0,

    writes: u32 = 0,
    dropped_unpowered: u32 = 0,
    dark_reads: u32 = 0,
    /// Bounding boxes rasterized, and the last one's shape.
    renders: u32 = 0,
    last_width: u32 = 0,
    last_height: u32 = 0,
    pixels: u64 = 0,
    /// Renders declined, and why the most recent one was.
    declined: u32 = 0,
    last_decline: ?Decline = null,
    /// Renders the limiters actually shaped, and the bounding-box pixels
    /// they kept out.
    limited: u32 = 0,
    clipped: u64 = 0,
    /// Pixels painted at full coverage that sit inside the sub-pixel band at
    /// a limiter boundary, where an anti-aliasing engine would part-cover.
    hard_edges: u64 = 0,
    /// Display lists executed, and entries whose encoding stopped the reader.
    dlists: u32 = 0,
    dlist_stops: u32 = 0,
    /// Pixel accesses the memory refused, e.g. a framebuffer base pointing
    /// at nothing mapped.
    faults: u32 = 0,

    pub fn init(domain: *const pdctr.Pdctr) Drw {
        return .{ .domain = domain };
    }

    pub fn quiet(self: *const Drw) bool {
        return self.writes == 0 and self.dropped_unpowered == 0 and self.dark_reads == 0;
    }

    fn style(self: *const Drw) blend.Style {
        return blend.Style.decode(self.control2);
    }

    /// Width and height of the box SIZE currently describes.
    pub fn box(self: *const Drw) struct { width: u32, height: u32 } {
        return .{
            .width = self.size & field.size_mask,
            .height = self.size >> field.height_shift & field.size_mask,
        };
    }

    /// STATUS reads as idle apart from CACHEDIRTY: this model rasterizes
    /// inside the ORIGIN write, so the engine is never busy by the time
    /// firmware can look, but pixels the framebuffer cache is still holding
    /// are a thing a driver polls for. Every other register is write-only and
    /// reads back zero, HWREVISION aside.
    pub fn read(self: *Drw, address: u32, width: u3) u32 {
        if (!self.domain.powered()) {
            self.dark_reads +%= 1;
            return 0;
        }
        const offset = address -% win_base;
        if (offset >= win_span) return 0;
        return lanes.part(self.readWord(lanes.word(offset)), lanes.lane(offset), width);
    }

    /// The whole register an access lands in, before its lanes are cut.
    fn readWord(self: *Drw, offset: u32) u32 {
        return switch (offset) {
            off.control => if (self.pixel_cache.dirty()) cache.status.cache_dirty else 0,
            off.control2 => hardware_revision,
            else => 0,
        };
    }

    /// A store reaches the lanes the width names and no others: a halfword
    /// into the top of SIZE sets the height and leaves the width standing.
    pub fn write(self: *Drw, address: u32, width: u3, value: u32) void {
        // An unpowered block does not latch: dev snoops the value anyway, so
        // a firmware that forgot PDCTRGD draws a complete picture there and
        // nothing on the bench.
        if (!self.domain.powered()) {
            self.dropped_unpowered +%= 1;
            return;
        }
        const offset = address -% win_base;
        if (offset >= win_span) return;
        self.writes +%= 1;
        const word = lanes.word(offset);
        self.writeWord(word, lanes.merge(self.held(word), lanes.lane(offset), width, value));
    }

    /// What the shadow holds, which is what a narrow store merges into: these
    /// registers are write-only on silicon, so it is the only place the lanes
    /// an access does not name survive. One consumed by its write rather than
    /// kept (CACHECTL, DLISTSTART, TEXCLDATA) holds nothing and merges into 0.
    fn held(self: *const Drw, offset: u32) u32 {
        if (self.limits.held(offset)) |value| return value;
        if (self.texture.held(offset)) |value| return value;
        return switch (offset) {
            off.control => self.control,
            off.control2 => self.control2,
            off.color1 => self.color1,
            off.color2 => self.color2,
            off.size => self.size,
            off.pitch => self.pitch,
            off.origin => self.origin,
            else => 0,
        };
    }

    /// The whole register once the lanes are merged in. An access naming any
    /// lane of ORIGIN still triggers: the strobe is the register's.
    fn writeWord(self: *Drw, offset: u32, value: u32) void {
        switch (offset) {
            off.origin => {
                self.origin = value;
                self.render();
            },
            off.dliststart => self.runList(value),
            else => self.latch(offset, value),
        }
    }

    /// Take a value into the shadow. The limiters and the texture source
    /// keep their own state; the IRQ and performance registers are accepted
    /// and dropped, because nothing in this model reads them back.
    fn latch(self: *Drw, offset: u32, value: u32) void {
        if (self.limits.latch(offset, value)) return;
        if (self.texture.latch(offset, value)) return;
        if (offset == off.cachectl) {
            // The one register whose write does work rather than landing in
            // the shadow: a flush moves pixels, an enable changes where the
            // next painted one goes.
            self.pixel_cache.control(self.memory, value);
            self.texel_cache.control(value);
            return;
        }
        switch (offset) {
            off.control => self.control = value,
            off.control2 => self.control2 = value,
            off.color1 => self.color1 = value,
            off.color2 => self.color2 = value,
            off.size => self.size = value,
            off.pitch => self.pitch = value,
            else => {},
        }
    }

    /// Why this configuration cannot be rasterized, or null when it can.
    pub fn declineReason(self: *const Drw) ?Decline {
        const shape = self.box();
        if (!self.domain.powered()) return .unpowered;
        if (shape.width == 0 or shape.height == 0 or self.pitch == 0 or self.origin == 0) return .unprogrammed;
        if (self.control & limit.control.quads != 0) return .quad;
        const painting = self.style();
        if (painting.patterned) return .patterned;
        if (painting.textured and self.texture.refusal(self.control2) != null) return .untexturable;
        if (self.memory == null) return .unbacked;
        return null;
    }

    /// Scan the bounding box, compositing COLOR1 over every pixel in it.
    pub fn render(self: *Drw) void {
        if (self.declineReason()) |reason| {
            self.decline(reason);
            return;
        }
        const shape = self.box();
        const painting = self.style();
        const bytes = painting.format.bytesPerPixel();
        const memory = self.memory.?;
        const shaped = limit.Set.active(self.control);
        var drawn: u64 = 0;
        var row: u32 = 0;
        while (row < shape.height) : (row += 1) {
            const line = @as(u64, self.origin) + @as(u64, row) * self.pitch * bytes;
            var column: u32 = 0;
            while (column < shape.width) : (column += 1) {
                if (shaped and !self.covered(column, row)) {
                    self.clipped +%= 1;
                    continue;
                }
                const at = line + @as(u64, column) * bytes;
                if (at > std.math.maxInt(u32)) {
                    self.faults +%= 1;
                    continue;
                }
                const source = self.sourceColour(memory, painting, column, row) orelse continue;
                self.paint(memory, @intCast(at), painting, bytes, source);
                drawn += 1;
            }
        }
        self.renders +%= 1;
        if (shaped) self.limited +%= 1;
        self.last_width = shape.width;
        self.last_height = shape.height;
        self.pixels +%= drawn;
    }

    /// Whether the limiters admit this pixel of the bounding box, counting
    /// the ones that land on a boundary the engine would soften.
    fn covered(self: *Drw, column: u32, row: u32) bool {
        if (!self.limits.admits(self.control, column, row)) return false;
        if (self.limits.onEdge(self.control, column, row)) self.hard_edges +%= 1;
        return true;
    }

    /// What this pixel starts as: COLOR1 for a plain fill, the texel under
    /// it for a textured blit, and null when the texture says to leave the
    /// framebuffer alone (a colour-keyed texel, or one that went nowhere).
    fn sourceColour(self: *Drw, memory: Guest, painting: blend.Style, column: u32, row: u32) ?u32 {
        if (!painting.textured) return self.color1;
        return self.texture.sample(memory, self.control2, column, row);
    }

    fn paint(self: *Drw, memory: Guest, at: u32, painting: blend.Style, bytes: u32, source: u32) void {
        const under = self.destination(memory, at, bytes) orelse return;
        const stored = painting.pack(painting.shade(source, self.color2, painting.unpack(under)));
        if (self.pixel_cache.store(self.memory, at, bytes, stored)) return;
        var cell = @as([4]u8, @splat(0));
        const slot = cell[0..bytes];
        cache.pack(slot, stored);
        memory.write(at, slot) catch {
            self.faults +%= 1;
        };
    }

    /// What is under this pixel before the blend: whatever the framebuffer
    /// cache is holding for it, else the word in memory. Reading memory
    /// while the cache holds a newer value is how a second primitive over
    /// the same pixel composites against the wrong colour.
    fn destination(self: *Drw, memory: Guest, at: u32, bytes: u32) ?u32 {
        if (self.pixel_cache.load(at)) |cached| return cached;
        var cell = @as([4]u8, @splat(0));
        const slot = cell[0..bytes];
        memory.read(at, slot) catch {
            self.faults +%= 1;
            return null;
        };
        return cache.unpack(slot);
    }

    /// An init ORIGIN write with nothing programmed yet is not a failed
    /// render, so only a box the firmware meant is counted as declined.
    fn decline(self: *Drw, reason: Decline) void {
        self.last_decline = reason;
        if (reason == .unprogrammed) return;
        self.declined +%= 1;
    }

    /// Run a display list: dlist.zig reads it, this executes what it
    /// hands back, exactly as a CPU write to the same register would.
    fn runList(self: *Drw, at: u32) void {
        const memory = self.memory orelse return self.decline(.unbacked);
        self.dlists +%= 1;
        var reader = dlist.Reader.init(memory, at);
        while (true) {
            switch (reader.next()) {
                .entry => |one| self.execute(one.index, one.value),
                .stop => |why| {
                    switch (why) {
                        .ended => {},
                        .fault => self.faults +%= 1,
                        .unmodelled => self.dlist_stops +%= 1,
                    }
                    return;
                },
            }
        }
    }

    /// One list entry. A register index is its byte offset over four, and an
    /// ORIGIN entry triggers exactly as a CPU write to it would.
    fn execute(self: *Drw, index: u32, value: u32) void {
        const offset = index * dlist.encoding.bytes_per_word;
        if (offset == off.origin) {
            self.origin = value;
            self.render();
            return;
        }
        self.latch(offset, value);
    }

    pub fn block(self: *Drw) periph.Block {
        return .{
            .name = "DRW",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Drw = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Drw = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

test "the block is dark until the graphics domain is powered" {
    const guard = unlockedGuard();
    var domain = test_pdctr.Pdctr.init(&guard, .graphics);
    var unit = drw.Drw.init(&domain);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_at(drw.off.control2), 4));
    unit.write(test_at(drw.off.color1), 4, 0xFF00_FF00);
    try std.testing.expectEqual(@as(u32, 0), unit.color1);
    try std.testing.expectEqual(@as(u32, 1), unit.dark_reads);
    try std.testing.expectEqual(@as(u32, 1), unit.dropped_unpowered);
}

test "issue #247: HWREVISION answers once PDCTRGD.PDDE is cleared" {
    const guard = unlockedGuard();
    const domain = poweredDomain(&guard);
    var unit = drw.Drw.init(&domain);
    try std.testing.expectEqual(drw.hardware_revision, unit.read(test_at(drw.off.control2), 4));
}

test "STATUS reads idle and every other register reads zero" {
    const guard = unlockedGuard();
    const domain = poweredDomain(&guard);
    var unit = drw.Drw.init(&domain);
    unit.write(test_at(drw.off.color1), 4, 0xFF00_FF00);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_at(drw.off.control), 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_at(drw.off.color1), 4));
    try std.testing.expectEqual(@as(u32, 0xFF00_FF00), unit.color1);
}

test "the shadow takes the registers this model rasterizes from" {
    const guard = unlockedGuard();
    const domain = poweredDomain(&guard);
    var unit = drw.Drw.init(&domain);
    unit.write(test_at(drw.off.control), 4, 0x1);
    unit.write(test_at(drw.off.color2), 4, 0x8000_0000);
    unit.write(test_at(drw.off.size), 4, 16 | 8 << 16);
    unit.write(test_at(drw.off.cachectl), 4, cache.bits.enable_fb);
    try std.testing.expectEqual(@as(u32, 0x1), unit.control);
    try std.testing.expectEqual(@as(u32, 0x8000_0000), unit.color2);
    try std.testing.expectEqual(@as(u32, 16), unit.box().width);
    try std.testing.expectEqual(@as(u32, 8), unit.box().height);
    // CACHECTL does not land in the shadow: it drives the caches.
    try std.testing.expect(unit.pixel_cache.enabled);
}

test "an ORIGIN write with nothing programmed is not counted as declined" {
    const guard = unlockedGuard();
    const domain = poweredDomain(&guard);
    var unit = drw.Drw.init(&domain);
    unit.write(test_at(drw.off.origin), 4, fb_base);
    try std.testing.expectEqual(@as(u32, 0), unit.declined);
    try std.testing.expectEqual(drw.Decline.unprogrammed, unit.last_decline.?);
}

test "a quadratic coupling and a pattern source are declined" {
    const guard = unlockedGuard();
    const domain = poweredDomain(&guard);
    var unit = drw.Drw.init(&domain);
    programFill(&unit, 16, 16, 480, 0xFF00_FF00);

    unit.write(test_at(drw.off.control), 4, limit.control.quads);
    unit.write(test_at(drw.off.origin), 4, fb_base);
    try std.testing.expectEqual(drw.Decline.quad, unit.last_decline.?);

    unit.write(test_at(drw.off.control), 4, 0);
    unit.write(test_at(drw.off.control2), 4, blend.control2.pattern_enable);
    unit.write(test_at(drw.off.origin), 4, fb_base);
    try std.testing.expectEqual(drw.Decline.patterned, unit.last_decline.?);

    // A texture source is read for real, so it is declined only while the
    // texture itself is unprogrammed: TEXORIGIN is still zero here.
    unit.write(test_at(drw.off.control2), 4, blend.control2.texture_enable);
    unit.write(test_at(drw.off.origin), 4, fb_base);
    try std.testing.expectEqual(drw.Decline.untexturable, unit.last_decline.?);

    try std.testing.expectEqual(@as(u32, 3), unit.declined);
    try std.testing.expectEqual(@as(u32, 0), unit.renders);
}

test "the framebuffer cache is no longer a decline: the render happens and the pixels are held" {
    const guard = unlockedGuard();
    const domain = poweredDomain(&guard);
    var unit = drw.Drw.init(&domain);
    const memory = try store_memory.open();
    defer store_memory.close(memory);
    unit.memory = memory;

    const ram: u32 = 0x2200_0000;
    try memory.writeWord(ram, 0);
    programFill(&unit, 2, 2, 2, 0xFF00_FF00);
    // What the HAL writes ahead of every line and every triangle.
    unit.write(test_at(drw.off.cachectl), 4, cache.bits.enable_fb | cache.bits.enable_tx | cache.bits.flush_fb);
    unit.write(test_at(drw.off.origin), 4, ram);

    try std.testing.expectEqual(@as(u32, 0), unit.declined);
    try std.testing.expectEqual(@as(u32, 1), unit.renders);
    try std.testing.expectEqual(@as(u64, 4), unit.pixels);
    // Painted, held, and not in memory until the flush: STATUS says so.
    try std.testing.expect(unit.pixel_cache.dirty());
    try std.testing.expectEqual(@as(u32, 0), try memory.readWord(ram));
    try std.testing.expectEqual(cache.status.cache_dirty, unit.read(test_at(drw.off.control), 4));

    unit.write(test_at(drw.off.cachectl), 4, cache.bits.enable_fb | cache.bits.flush_fb);
    try std.testing.expectEqual(@as(u32, 0xFF00_FF00), try memory.readWord(ram));
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_at(drw.off.control), 4));
}

test "a render with no memory behind it is declined, not silently counted" {
    const guard = unlockedGuard();
    const domain = poweredDomain(&guard);
    var unit = drw.Drw.init(&domain);
    programFill(&unit, 4, 4, 480, 0xFF00_FF00);
    unit.write(test_at(drw.off.origin), 4, fb_base);
    try std.testing.expectEqual(drw.Decline.unbacked, unit.last_decline.?);
    try std.testing.expectEqual(@as(u32, 0), unit.renders);
}

/// A board's worth of machine for the rasterizing tests: SDRAM backed, the
/// domain powered, the store handed to the block as its framebuffer memory.
const Bench = struct {
    core: test_Guest,
    guard: prcr.Prcr,
    domain: test_pdctr.Pdctr,
    unit: drw.Drw,

    fn open(self: *Bench) !void {
        self.core = try store_memory.open();
        self.guard = unlockedGuard();
        self.domain = poweredDomain(&self.guard);
        self.unit = drw.Drw.init(&self.domain);
        self.unit.memory = self.core;
    }

    fn close(self: *Bench) void {
        store_memory.close(self.core);
    }

    fn pixel(self: *Bench, index: u32) !u32 {
        return self.core.readWord(fb_base + index * 4);
    }
};

test "writing ORIGIN scans the bounding box and stores the pixels" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();

    programFill(&bench.unit, 4, 2, 8, 0xFF00_FF00);
    bench.unit.write(test_at(drw.off.origin), 4, fb_base);

    try std.testing.expectEqual(@as(u32, 1), bench.unit.renders);
    try std.testing.expectEqual(@as(u64, 8), bench.unit.pixels);
    try std.testing.expectEqual(@as(u32, 4), bench.unit.last_width);
    try std.testing.expectEqual(@as(u32, 2), bench.unit.last_height);
    try std.testing.expectEqual(@as(u32, 0xFF00_FF00), try bench.pixel(0));
    try std.testing.expectEqual(@as(u32, 0xFF00_FF00), try bench.pixel(3));
    // Row two starts a PITCH of pixels along, not a width of them.
    try std.testing.expectEqual(@as(u32, 0), try bench.pixel(4));
    try std.testing.expectEqual(@as(u32, 0xFF00_FF00), try bench.pixel(8));
}

test "the box is anchored where ORIGIN points, so a corner stays untouched" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();

    programFill(&bench.unit, 2, 1, 8, 0xFF11_2233);
    bench.unit.write(test_at(drw.off.origin), 4, fb_base + 8);

    try std.testing.expectEqual(@as(u32, 0), try bench.pixel(0));
    try std.testing.expectEqual(@as(u32, 0xFF11_2233), try bench.pixel(2));
    try std.testing.expectEqual(@as(u32, 0xFF11_2233), try bench.pixel(3));
}

test "the reset blend adds to what is already in the framebuffer" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();

    try bench.core.writeWord(fb_base, 0x0000_0010);
    const argb8888 = @as(u32, 2) << blend.control2.format_low_shift;
    bench.unit.write(test_at(drw.off.control2), 4, argb8888);
    bench.unit.write(test_at(drw.off.color1), 4, 0xFF00_FF00);
    bench.unit.write(test_at(drw.off.size), 4, 1 | 1 << 16);
    bench.unit.write(test_at(drw.off.pitch), 4, 1);
    bench.unit.write(test_at(drw.off.origin), 4, fb_base);

    // Alpha comes from COLOR2, which is zero: issue #170 in one read-back.
    try std.testing.expectEqual(@as(u32, 0x0000_FF10), try bench.pixel(0));
}

test "an RGB565 fill stores two bytes per pixel" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();

    const rgb565 = @as(u32, 1) << blend.control2.format_low_shift;
    bench.unit.write(test_at(drw.off.control2), 4, rgb565 | blend.control2.dst_invert);
    bench.unit.write(test_at(drw.off.color1), 4, 0xFFFF_0000);
    bench.unit.write(test_at(drw.off.size), 4, 2 | 1 << 16);
    bench.unit.write(test_at(drw.off.pitch), 4, 2);
    bench.unit.write(test_at(drw.off.origin), 4, fb_base);

    try std.testing.expectEqual(@as(u32, 0xF800_F800), try bench.pixel(0));
}

test "a framebuffer base pointing at nothing mapped is counted, not fatal" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();

    programFill(&bench.unit, 2, 1, 8, 0xFF00_FF00);
    bench.unit.write(test_at(drw.off.origin), 4, 0x3000_0000);

    try std.testing.expectEqual(@as(u32, 1), bench.unit.renders);
    try std.testing.expectEqual(@as(u32, 2), bench.unit.faults);
}

test "a display list programs registers and its ORIGIN entry draws" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();

    const list = fb_base + 0x800;
    const entries = [_]u32{
        dlist.encoding.one_index | drw.off.control2 / 4, opaque_fill,
        dlist.encoding.one_index | drw.off.color1 / 4,   0xFF44_5566,
        dlist.encoding.one_index | drw.off.size / 4,     2 | 1 << 16,
        dlist.encoding.one_index | drw.off.pitch / 4,    2,
        dlist.encoding.one_index | drw.off.origin / 4,   fb_base,
        dlist.encoding.end_of_list,                      0,
    };
    for (entries, 0..) |word, index| {
        try bench.core.writeWord(list + @as(u32, @intCast(index)) * 4, word);
    }
    bench.unit.write(test_at(drw.off.dliststart), 4, list);

    try std.testing.expectEqual(@as(u32, 1), bench.unit.dlists);
    try std.testing.expectEqual(@as(u32, 1), bench.unit.renders);
    try std.testing.expectEqual(@as(u32, 0xFF44_5566), try bench.pixel(0));
    try std.testing.expectEqual(@as(u32, 0xFF44_5566), try bench.pixel(1));
}

test "an end-of-list wait keeps reading, and a DLISTSTART entry stops" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();

    const list = fb_base + 0x800;
    const wait = dlist.encoding.end_of_list | dlist.encoding.argument_wait << dlist.encoding.argument_shift;
    const entries = [_]u32{
        wait,
        dlist.encoding.one_index | drw.off.color1 / 4,
        0x1122_3344,
        dlist.encoding.one_index | dlist.encoding.dliststart_index,
        dlist.encoding.one_index | drw.off.color2 / 4,
        0x5566_7788,
    };
    for (entries, 0..) |word, index| {
        try bench.core.writeWord(list + @as(u32, @intCast(index)) * 4, word);
    }
    bench.unit.write(test_at(drw.off.dliststart), 4, list);

    try std.testing.expectEqual(@as(u32, 0x1122_3344), bench.unit.color1);
    try std.testing.expectEqual(@as(u32, 0), bench.unit.color2);
    try std.testing.expectEqual(@as(u32, 0), bench.unit.dlist_stops);
}

test "an unmodelled multi-index tag stops the reader instead of guessing" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();

    const list = fb_base + 0x800;
    try bench.core.writeWord(list, 0x0000_0003);
    try bench.core.writeWord(list + 4, dlist.encoding.one_index | drw.off.color1 / 4);
    bench.unit.write(test_at(drw.off.dliststart), 4, list);

    try std.testing.expectEqual(@as(u32, 1), bench.unit.dlist_stops);
    try std.testing.expectEqual(@as(u32, 0), bench.unit.color1);
}

test "the block claims its own window on the bus" {
    const guard = unlockedGuard();
    const domain = poweredDomain(&guard);
    var unit = drw.Drw.init(&domain);
    const claim = unit.block();
    try std.testing.expectEqualStrings("DRW", claim.name);
    try std.testing.expectEqual(drw.win_base, claim.base);
    try std.testing.expect(claim.covers(test_at(drw.off.dliststart)));
    try std.testing.expect(!claim.covers(drw.win_base + drw.win_span));
}

test "a run that never touched the engine has nothing to narrate" {
    const guard = unlockedGuard();
    const domain = poweredDomain(&guard);
    var unit = drw.Drw.init(&domain);
    try std.testing.expect(unit.quiet());
    unit.write(test_at(drw.off.color1), 4, 1);
    try std.testing.expect(!unit.quiet());
}

test "a narrow store reaches the lanes it names and leaves the rest standing" {
    const guard = unlockedGuard();
    const domain = poweredDomain(&guard);
    var unit = drw.Drw.init(&domain);
    // A halfword into the top of SIZE is the height, not a new box.
    unit.write(test_at(drw.off.size), 4, 480 | @as(u32, 272) << drw.field.height_shift);
    unit.write(test_at(drw.off.size + 2), 2, 136);
    try std.testing.expectEqual(@as(u32, 480), unit.box().width);
    try std.testing.expectEqual(@as(u32, 136), unit.box().height);
    // A byte into the top of COLOR1 is the alpha, not a new colour.
    unit.write(test_at(drw.off.color1), 4, 0x0012_3456);
    unit.write(test_at(drw.off.color1 + 3), 1, 0xFF);
    try std.testing.expectEqual(@as(u32, 0xFF12_3456), unit.color1);
    // A pitch laid down in two halfword stores keeps both halves.
    unit.write(test_at(drw.off.pitch), 2, 0x0480);
    unit.write(test_at(drw.off.pitch + 2), 2, 0x0001);
    try std.testing.expectEqual(@as(u32, 0x0001_0480), unit.pitch);
}

test "a narrow store into a limiter keeps the lanes it does not name" {
    const guard = unlockedGuard();
    const domain = poweredDomain(&guard);
    var unit = drw.Drw.init(&domain);
    unit.write(test_at(limit.off.start), 4, 0x1234_5678);
    unit.write(test_at(limit.off.start), 2, 0xABCD);
    try std.testing.expectEqual(@as(i32, @bitCast(@as(u32, 0x1234_ABCD))), unit.limits.edges[0].start);
}

test "a halfword read of HWREVISION answers the half it asked for" {
    const guard = unlockedGuard();
    const domain = poweredDomain(&guard);
    var unit = drw.Drw.init(&domain);
    try std.testing.expectEqual(@as(u32, 0x0107), unit.read(test_at(drw.off.control2), 2));
    try std.testing.expectEqual(@as(u32, 0x0FBE), unit.read(test_at(drw.off.control2 + 2), 2));
    try std.testing.expectEqual(@as(u32, 0xBE), unit.read(test_at(drw.off.control2 + 2), 1));
}

test "an ORIGIN half laid on top of the other triggers the box it makes" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();

    programFill(&bench.unit, 2, 2, 8, 0xFFFF_0000);
    bench.unit.write(test_at(drw.off.origin), 2, fb_base & 0xFFFF);
    bench.unit.write(test_at(drw.off.origin + 2), 2, fb_base >> 16);
    try std.testing.expectEqual(fb_base, bench.unit.origin);
    try std.testing.expectEqual(@as(u32, 1), bench.unit.renders);
    try std.testing.expectEqual(@as(u64, 4), bench.unit.pixels);
}

test {
    _ = blend;
    _ = cache;
    _ = clut;
    _ = limit;
    _ = regs;
    _ = snapshot;
    _ = tex;
    _ = texel;
}

const drw = @This();

const test_pdctr = chip_root.periph.pdctr;

const prcr = chip_root.periph.prcr;

const test_Guest = store_memory.Guest;

/// The SDRAM address the graphics examples draw into.
const fb_base: u32 = 0x6800_0000;

fn unlockedGuard() prcr.Prcr {
    var guard = prcr.Prcr.init();
    guard.write(prcr.win_base, 2, prcr.unlockWord(test_pdctr.guard));
    return guard;
}

/// A powered graphics domain: PDDE written as 0, which is the polarity trap.
fn poweredDomain(guard: *const prcr.Prcr) test_pdctr.Pdctr {
    var domain = test_pdctr.Pdctr.init(guard, .graphics);
    domain.write(test_pdctr.Domain.graphics.base(), 1, 0);
    return domain;
}

fn test_at(offset: u32) u32 {
    return drw.win_base + offset;
}

/// CONTROL2 for a 32-bit replacing fill that keeps its own alpha: BDI so the
/// fill replaces instead of adding, and WRITEALPHA = 01 so the stored alpha
/// is the source's. Both are corrections the driver had to make; leaving
/// either at its reset value is a bench divergence, not a detail.
const opaque_fill = @as(u32, 2) << blend.control2.format_low_shift |
    blend.control2.dst_invert |
    @as(u32, 1) << blend.control2.write_alpha_shift;

/// Program an opaque fill of `width` x `height`, without triggering it.
fn programFill(unit: *drw.Drw, width: u32, height: u32, pitch: u32, color: u32) void {
    unit.write(test_at(drw.off.control2), 4, opaque_fill);
    unit.write(test_at(drw.off.color1), 4, color);
    unit.write(test_at(drw.off.size), 4, width | height << 16);
    unit.write(test_at(drw.off.pitch), 4, pitch);
}

test "alpha blending over an RGB565 red destination preserves red instead of corrupting to green" {
    var bench: Bench = undefined;
    try bench.open();
    defer bench.close();

    // Seed destination pixel 0 with RGB565 pure red (0xF800).
    try bench.core.write(fb_base, &.{ 0x00, 0xF8 });
    // Source is transparent blue (alpha = 0), SrcFactor = alpha, DstFactor = 1 - alpha -> result must remain red!
    const rgb565 = @as(u32, 1) << blend.control2.format_low_shift;
    const ctrl2 = rgb565 | (1 << 9) | (1 << 10) | blend.control2.dst_invert;
    bench.unit.write(test_at(drw.off.control2), 4, ctrl2);
    bench.unit.write(test_at(drw.off.color1), 4, 0x0000_00FF);
    bench.unit.write(test_at(drw.off.size), 4, 1 | 1 << 16);
    bench.unit.write(test_at(drw.off.pitch), 4, 1);
    bench.unit.write(test_at(drw.off.origin), 4, fb_base);

    var out: [2]u8 = undefined;
    try bench.core.read(fb_base, &out);
    try std.testing.expectEqual(@as(u16, 0xF800), std.mem.readInt(u16, &out, .little));
    // Out-of-range read/write below win_base must not underflow.
    try std.testing.expectEqual(@as(u32, 0), bench.unit.read(drw.win_base - 4, 4));
    bench.unit.write(drw.win_base - 4, 4, 1);
}
