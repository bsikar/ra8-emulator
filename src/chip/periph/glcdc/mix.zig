//! The panel mixer: the background colour, the graphics layers stacked on
//! it, and what a viewer ends up seeing.
//!
//! One framebuffer is not a panel. The block composites the background
//! plane, then graphics 1, then graphics 2 on top of it, each layer sitting
//! in its own rectangle and reaching the panel only as far as its AB1
//! DISPSEL, its chroma key and its alpha allow. dev picks a single layer and
//! hashes it: GR1 when GR1.FLMRD is set, GR2 otherwise. An overlay over a
//! background image, which is the whole reason there are two layers, has
//! never been in a witness from that tree at all.

const std = @import("std");

const blend = @import("blend.zig");
const clut = @import("clut.zig");
const Guest = @import("../../core/cpu/memory/guest/guest.zig").Guest;
const mix_fast = @import("mix_fast.zig");
const output = @import("out.zig");
const scan = @import("scan.zig");

const chip_root = @import("../../root.zig");
const store_memory = @import("../test_store_memory.zig");

/// How many layers stack on the panel.
pub const layers: u32 = 2;

/// The panel the layers are composited onto.
pub const Panel = struct {
    width: u32,
    height: u32,
    /// BG.BGC, shown wherever no layer reaches the panel.
    background: u32,
    /// The output stage the composited pixel leaves through, or null on a
    /// mix that only cares about what the layers put together.
    stage: ?*output.Stage = null,
};

/// One layer as the mixer sees it: where its pixels come from, the palette
/// they are looked up in, and the blend stage in front of them.
pub const Plane = struct {
    shape: scan.Shape,
    palette: *const clut.Palette,
    stage: *blend.Layer,
};

/// A mix either produced the panel or refused, for one of the reasons a
/// single-framebuffer scan refuses.
pub const Result = union(enum) {
    picture: scan.Picture,
    refused: scan.Refusal,
};

/// The compositor. Counters here are about the panel as a whole; what each
/// layer contributed is counted on the layer's own blend stage.
pub const Mixer = struct {
    /// Panels composited.
    mixes: u32 = 0,
    /// Pixels where more than one layer reached the panel.
    overlapped: u32 = 0,
    /// Pixels where no layer did, so the background colour shows.
    bare: u32 = 0,

    pub fn quiet(self: *const Mixer) bool {
        return self.mixes == 0;
    }

    /// Composite the panel. Planes are bottom first, so graphics 1 then
    /// graphics 2, which is the order the block stacks them in.
    pub fn run(self: *Mixer, memory: Guest, panel: Panel, planes: []const Plane) Result {
        for (planes) |plane| {
            if (scan.validate(plane.shape, plane.palette)) |why| return .{ .refused = why };
        }
        var fold = scan.Fold{};
        var lines: [layers][scan.limits.chunk]u8 = undefined;
        var at: u32 = 0;
        while (at < panel.height) : (at += 1) {
            var fetched: [layers]?[]const u8 = .{ null, null };
            for (planes, 0..) |plane, index| {
                fetched[index] = readRow(memory, plane.shape, plane.stage.rect(), at, &lines[index]) catch {
                    return .{ .refused = .fault };
                };
            }
            self.row(&fold, panel, planes, fetched, at);
        }
        self.mixes +%= 1;
        return .{ .picture = fold.picture() };
    }

    /// One panel row, left to right.
    fn row(
        self: *Mixer,
        fold: *scan.Fold,
        panel: Panel,
        planes: []const Plane,
        fetched: [layers]?[]const u8,
        at: u32,
    ) void {
        var rects: [layers]blend.Rect = undefined;
        for (planes, 0..) |plane, index| {
            rects[index] = plane.stage.rect();
        }
        if (tryFastSingleRow(fold, panel, planes, rects[0], fetched[0], at)) return;
        var column: u32 = 0;
        while (column < panel.width) : (column += 1) {
            var colour = blend.opaqueColour(panel.background);
            var reached: u32 = 0;
            for (planes, 0..) |*plane, index| {
                const source = sample(&plane.shape, rects[index], plane.palette, fetched[index], column);
                const shown = plane.stage.contributionIn(rects[index], source, column, at) orelse continue;
                colour = blend.over(shown, colour);
                reached += 1;
            }
            if (reached == 0) self.bare +%= 1;
            if (reached > 1) self.overlapped +%= 1;
            // What the panel receives is what leaves the output stage, not
            // what the mixer put together.
            if (panel.stage) |stage| colour = stage.apply(colour, column, at);
            fold.pixel(colour);
        }
    }
};

/// Attempt the fast opaque single-plane path when the output stage passes through.
fn tryFastSingleRow(
    fold: *scan.Fold,
    panel: Panel,
    planes: []const Plane,
    rect: blend.Rect,
    line: ?[]const u8,
    at: u32,
) bool {
    if (!canFastSingleRow(panel, planes.len)) return false;
    if (!mix_fast.tryMixSingleOpaqueRow(fold, planes[0].stage, &planes[0].shape, rect, line, panel.width, at)) {
        return false;
    }
    if (panel.stage) |stage| stage.pixels +%= panel.width;
    return true;
}

/// Whether a single-plane row can bypass the per-pixel output stage loop.
fn canFastSingleRow(panel: Panel, plane_count: usize) bool {
    if (plane_count != 1) return false;
    const stage = panel.stage orelse return true;
    return stage.passthrough() and stage.capture == null;
}

/// The bytes of the framebuffer line under one panel row, or null when the
/// layer's rectangle does not reach that row.
fn readRow(
    memory: Guest,
    shape: scan.Shape,
    rect: blend.Rect,
    at: u32,
    into: []u8,
) !?[]const u8 {
    if (at < rect.top or at - rect.top >= rect.height) return null;
    const line = at - rect.top;
    if (line >= shape.height) return null;
    const wanted = shape.lineBytes();
    if (wanted > into.len) return null;
    try memory.read(shape.base + line * shape.stride, into[0..wanted]);
    return into[0..wanted];
}

/// The colour one layer's framebuffer holds under a panel coordinate, or
/// null where the layer has no pixel there.
fn sample(
    shape: *const scan.Shape,
    rect: blend.Rect,
    palette: *const clut.Palette,
    line: ?[]const u8,
    column: u32,
) ?u32 {
    const bytes = line orelse return null;
    if (column < rect.left) return null;
    const local = column - rect.left;
    if (local >= shape.width) return null;
    const raw = scan.fetch(bytes, local, shape.bits);
    return shape.decode(raw, palette);
}

/// One layer as pure composition sees it: the shape, a copy of the palette
/// it decodes through, and a copy of the blend placement.
pub const Input = struct {
    shape: scan.Shape,
    palette: clut.Palette,
    stage: blend.Layer,
};

/// The copied inputs of a pure composition: everything composition would
/// otherwise reach into the model for, owned by value, so composing
/// changes nothing. The blend placements arrive exactly as a scan would
/// imply them and the output stage as the panel is driven from it; the
/// meters their per-pixel work bumps land on these copies and are thrown
/// away. Composition never writes a palette either, so the copies here
/// are honest even though nothing would break if it did.
pub const Source = struct {
    /// The framebuffers, read as bytes. RAM reads have no side effects.
    memory: Guest,
    width: u32 = 0,
    height: u32 = 0,
    /// BG.BGC, shown wherever no layer reaches the panel.
    background: u32 = 0,
    /// The output stage as a copy.
    stage: output.Stage = .{},
    /// The layers bottom first, graphics 1 then graphics 2.
    planes: [layers]Input = undefined,
    count: usize = 0,
};

/// Composite the panel purely: the same stack the scan composites, run
/// over the source's own copies, writing every pixel into `into` row by
/// row and folding the same hash a scan's fold would. The refusals are
/// the ones the scan would give for the same state.
pub fn compose(source: Source, into: []u32) Result {
    for (source.planes[0..source.count]) |plane| {
        if (scan.validate(plane.shape, &plane.palette)) |why| return .{ .refused = why };
    }
    if (into.len < @as(usize, source.width) * source.height) return .{ .refused = .too_big };
    var scratch = source;
    var fold = scan.Fold{};
    var rects: [layers]blend.Rect = undefined;
    for (scratch.planes[0..scratch.count], 0..) |*plane, index| {
        rects[index] = plane.stage.rect();
    }
    const apply_stage = !scratch.stage.passthrough() or scratch.stage.capture != null;
    const base_colour = blend.opaqueColour(scratch.background);
    var lines: [layers][scan.limits.chunk]u8 = undefined;
    var at: u32 = 0;
    while (at < scratch.height) : (at += 1) {
        var fetched: [layers]?[]const u8 = .{ null, null };
        for (scratch.planes[0..scratch.count], 0..) |*plane, index| {
            fetched[index] = readRow(scratch.memory, plane.shape, rects[index], at, &lines[index]) catch {
                return .{ .refused = .fault };
            };
        }
        composeRow(&scratch, &rects, &fetched, apply_stage, base_colour, at, into, &fold);
    }
    return .{ .picture = fold.picture() };
}

fn composeRow(
    scratch: *Source,
    rects: *const [layers]blend.Rect,
    fetched: *const [layers]?[]const u8,
    apply_stage: bool,
    base_colour: u32,
    at: u32,
    into: []u32,
    fold: *scan.Fold,
) void {
    const row_out = into[@as(usize, at) * scratch.width ..][0..scratch.width];
    if (!apply_stage and scratch.count == 1) {
        if (mix_fast.tryComposeSingleOpaqueRow(
            fold,
            &scratch.planes[0].stage,
            &scratch.planes[0].shape,
            rects[0],
            fetched[0],
            row_out,
            scratch.width,
            at,
        )) return;
    }
    if (!apply_stage and scratch.count == 2) {
        if (mix_fast.tryComposeTwoLayerOverlayRow(
            fold,
            &scratch.planes[0].stage,
            &scratch.planes[0].shape,
            rects[0],
            fetched[0],
            &scratch.planes[1].stage,
            &scratch.planes[1].shape,
            rects[1],
            fetched[1],
            row_out,
            scratch.width,
            at,
        )) return;
    }
    var column: u32 = 0;
    while (column < scratch.width) : (column += 1) {
        var colour = base_colour;
        for (scratch.planes[0..scratch.count], 0..) |*plane, index| {
            const fetched_colour = sample(&plane.shape, rects[index], &plane.palette, fetched[index], column);
            const shown = plane.stage.contributionIn(rects[index], fetched_colour, column, at) orelse continue;
            colour = blend.over(shown, colour);
        }
        if (apply_stage) colour = scratch.stage.apply(colour, column, at);
        into[@as(usize, at) * scratch.width + column] = colour;
        fold.pixel(colour);
    }
}

const mix = @This();

const test_scan = chip_root.periph.glcdc.scan;

const test_blend = chip_root.periph.glcdc.blend;

const test_clut = chip_root.periph.glcdc.clut;

const test_pixel = chip_root.periph.glcdc.pixel;

const test_Guest = store_memory.Guest;

const memmap = chip_root.core.memmap;

const lower_base: u32 = memmap.sram_base;

const upper_base: u32 = memmap.sram_base + 0x1000;

fn test_shape(base: u32, width: u32, height: u32) test_scan.Shape {
    const format = test_pixel.Format.argb8888;
    return .{
        .base = base,
        .width = width,
        .height = height,
        .stride = width * 4,
        .bits = format.bits(),
        .decode = format.decoder(),
        .indexed = format.indexed(),
        .window_end = memmap.sram_end,
    };
}

/// Fill a framebuffer with one ARGB8888 colour.
fn fill(core: test_Guest, base: u32, count: u32, colour: u32) !void {
    var word: [4]u8 = undefined;
    std.mem.writeInt(u32, &word, colour, .little);
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        try core.write(base + index * 4, &word);
    }
}

fn test_stage(width: u32, height: u32, mode: test_blend.Display) test_blend.Layer {
    var out = test_blend.Layer{};
    out.ab1 = test_blend.field.grcdispon | @backingInt(mode);
    out.ab2 = height & test_blend.field.size_mask;
    out.ab3 = width & test_blend.field.size_mask;
    return out;
}

test "with no layer on it the panel is the background colour" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    var mixer = mix.Mixer{};
    const out = mixer.run(core, .{ .width = 2, .height = 2, .background = 0x0000_FF00 }, &.{});
    const picture = out.picture;
    try std.testing.expectEqual(@as(u32, 4), picture.pixels);
    try std.testing.expectEqual(@as(u32, 1), picture.colours);
    try std.testing.expectEqual(@as(u32, 0), picture.blank);
    try std.testing.expectEqual(@as(u32, 4), mixer.bare);
}

test "one displayed layer covers the background it sits on" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try fill(core, lower_base, 4, 0xFF11_2233);
    var lower = test_stage(2, 2, .shown);
    var mixer = mix.Mixer{};
    var palette = test_clut.Palette{};
    const planes = [_]mix.Plane{
        .{ .shape = test_shape(lower_base, 2, 2), .palette = &palette, .stage = &lower },
    };
    const out = mixer.run(core, .{ .width = 2, .height = 2, .background = 0x0000_FF00 }, &planes);
    try std.testing.expectEqual(@as(u32, 1), out.picture.colours);
    try std.testing.expectEqual(@as(u32, 0), mixer.bare);
    try std.testing.expectEqual(@as(u32, 4), lower.shown);
}

test "an upper layer in its own rectangle covers only what it reaches" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try fill(core, lower_base, 4, 0xFF11_2233);
    try fill(core, upper_base, 1, 0xFFAA_BBCC);
    var lower = test_stage(2, 2, .shown);
    var upper = test_stage(1, 1, .shown);
    var palette = test_clut.Palette{};
    var mixer = mix.Mixer{};
    const planes = [_]mix.Plane{
        .{ .shape = test_shape(lower_base, 2, 2), .palette = &palette, .stage = &lower },
        .{ .shape = test_shape(upper_base, 1, 1), .palette = &palette, .stage = &upper },
    };
    const out = mixer.run(core, .{ .width = 2, .height = 2, .background = 0 }, &planes);
    // Two colours on the panel: the overlay in one corner, the lower layer
    // in the other three. dev would have reported one framebuffer or the
    // other, never both.
    try std.testing.expectEqual(@as(u32, 2), out.picture.colours);
    try std.testing.expectEqual(@as(u32, 1), mixer.overlapped);
    try std.testing.expectEqual(@as(u32, 1), upper.shown);
    try std.testing.expectEqual(@as(u32, 4), lower.shown);
}

test "a transparent upper layer lets the lower one through" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try fill(core, lower_base, 4, 0xFF11_2233);
    try fill(core, upper_base, 4, 0xFFAA_BBCC);
    var lower = test_stage(2, 2, .shown);
    var upper = test_stage(2, 2, .transparent);
    var palette = test_clut.Palette{};
    var mixer = mix.Mixer{};
    const planes = [_]mix.Plane{
        .{ .shape = test_shape(lower_base, 2, 2), .palette = &palette, .stage = &lower },
        .{ .shape = test_shape(upper_base, 2, 2), .palette = &palette, .stage = &upper },
    };
    const out = mixer.run(core, .{ .width = 2, .height = 2, .background = 0 }, &planes);
    try std.testing.expectEqual(@as(u32, 1), out.picture.colours);
    try std.testing.expectEqual(@as(u32, 0), mixer.overlapped);
    try std.testing.expectEqual(@as(u32, 4), upper.hidden);
}

test "a half-transparent blended layer mixes with what is under it" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try fill(core, lower_base, 1, 0xFF00_0000);
    try fill(core, upper_base, 1, 0x80FF_FFFF);
    var lower = test_stage(1, 1, .shown);
    var upper = test_stage(1, 1, .blended);
    var palette = test_clut.Palette{};
    var mixer = mix.Mixer{};
    const planes = [_]mix.Plane{
        .{ .shape = test_shape(lower_base, 1, 1), .palette = &palette, .stage = &lower },
        .{ .shape = test_shape(upper_base, 1, 1), .palette = &palette, .stage = &upper },
    };
    const out = mixer.run(core, .{ .width = 1, .height = 1, .background = 0 }, &planes);
    try std.testing.expectEqual(@as(u32, 1), out.picture.pixels);
    try std.testing.expectEqual(@as(u32, 1), mixer.overlapped);
    // Mid grey, not either source colour.
    const mixed = test_blend.over(0x80FF_FFFF, 0xFF00_0000);
    try std.testing.expect(mixed != 0xFF00_0000 and mixed != 0xFFFF_FFFF);
}

test "a panel row past the end of a layer's rectangle shows the background" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try fill(core, lower_base, 2, 0xFF11_2233);
    var lower = test_stage(2, 1, .shown);
    var palette = test_clut.Palette{};
    var mixer = mix.Mixer{};
    const planes = [_]mix.Plane{
        .{ .shape = test_shape(lower_base, 2, 1), .palette = &palette, .stage = &lower },
    };
    _ = mixer.run(core, .{ .width = 2, .height = 2, .background = 0x0000_FF00 }, &planes);
    try std.testing.expectEqual(@as(u32, 2), mixer.bare);
    try std.testing.expectEqual(@as(u32, 2), lower.shown);
}

test "a CLUT layer over an empty palette refuses the whole panel" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    var lower = test_stage(2, 2, .shown);
    var palette = test_clut.Palette{};
    var indexed = test_shape(lower_base, 2, 2);
    indexed.indexed = true;
    indexed.bits = 8;
    const planes = [_]mix.Plane{
        .{ .shape = indexed, .palette = &palette, .stage = &lower },
    };
    var mixer = mix.Mixer{};
    const out = mixer.run(core, .{ .width = 2, .height = 2, .background = 0 }, &planes);
    try std.testing.expectEqual(test_scan.Refusal.no_palette, out.refused);
    try std.testing.expect(mixer.quiet());
}

test "a framebuffer running off the end of its RAM window refuses the panel" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    var lower = test_stage(2, 2, .shown);
    var palette = test_clut.Palette{};
    var past = test_shape(lower_base, 2, 2);
    past.window_end = lower_base + 4;
    const planes = [_]mix.Plane{
        .{ .shape = past, .palette = &palette, .stage = &lower },
    };
    var mixer = mix.Mixer{};
    const out = mixer.run(core, .{ .width = 2, .height = 2, .background = 0 }, &planes);
    try std.testing.expectEqual(test_scan.Refusal.off_ram, out.refused);
}

test "mixer and output stage counters wrap cleanly on u32 overflow" {
    const core = try store_memory.open();
    defer store_memory.close(core);
    try fill(core, lower_base, 4, 0xFF11_2233);
    try fill(core, upper_base, 1, 0xFFAA_BBCC);

    var mixer = mix.Mixer{
        .mixes = std.math.maxInt(u32),
        .bare = std.math.maxInt(u32) - 1,
        .overlapped = std.math.maxInt(u32),
    };
    _ = mixer.run(core, .{ .width = 2, .height = 2, .background = 0 }, &.{});
    try std.testing.expectEqual(@as(u32, 0), mixer.mixes);
    try std.testing.expectEqual(@as(u32, 2), mixer.bare);

    var lower = test_stage(1, 1, .shown);
    var upper = test_stage(1, 1, .shown);
    var palette = test_clut.Palette{};
    const two_planes = [_]mix.Plane{
        .{ .shape = test_shape(lower_base, 1, 1), .palette = &palette, .stage = &lower },
        .{ .shape = test_shape(upper_base, 1, 1), .palette = &palette, .stage = &upper },
    };
    _ = mixer.run(core, .{ .width = 1, .height = 1, .background = 0 }, &two_planes);
    try std.testing.expectEqual(@as(u32, 1), mixer.mixes);
    try std.testing.expectEqual(@as(u32, 0), mixer.overlapped);

    var out_stage = output.Stage{ .pixels = std.math.maxInt(u32) - 1 };
    var single = test_stage(2, 2, .shown);
    const one_plane = [_]mix.Plane{
        .{ .shape = test_shape(lower_base, 2, 2), .palette = &palette, .stage = &single },
    };
    _ = mixer.run(core, .{ .width = 2, .height = 2, .background = 0, .stage = &out_stage }, &one_plane);
    try std.testing.expectEqual(@as(u32, 2), out_stage.pixels);
}

test "mix_fast activates for wired passthrough stage and falls back when output stage transforms" {
    const test_gam = chip_root.periph.glcdc.gamma;
    const core = try store_memory.open();
    defer store_memory.close(core);
    try fill(core, lower_base, 4, 0xFF1E_8040);

    var palette = test_clut.Palette{};
    var ref_layer = test_stage(2, 2, .shown);
    var mixer = mix.Mixer{};
    const ref_panel = mix.Panel{ .width = 2, .height = 2, .background = 0 };
    try std.testing.expect(canFastSingleRow(ref_panel, 1));
    const ref = mixer.run(core, ref_panel, &.{
        .{ .shape = test_shape(lower_base, 2, 2), .palette = &palette, .stage = &ref_layer },
    }).picture;

    // Wired passthrough stage activates mix_fast and preserves stage.pixels parity.
    var pass_stage = output.Stage{};
    var pass_layer = test_stage(2, 2, .shown);
    const pass_panel = mix.Panel{ .width = 2, .height = 2, .background = 0, .stage = &pass_stage };
    try std.testing.expect(pass_stage.passthrough());
    try std.testing.expect(canFastSingleRow(pass_panel, 1));
    const pass_pic = mixer.run(core, pass_panel, &.{
        .{ .shape = test_shape(lower_base, 2, 2), .palette = &palette, .stage = &pass_layer },
    }).picture;
    try std.testing.expectEqual(ref, pass_pic);
    try std.testing.expectEqual(@as(u32, 4), pass_stage.pixels);
    try std.testing.expectEqual(@as(u32, 4), pass_layer.shown);

    // Armed capture keeps passthrough() true but disables fast bypass so capture fills.
    var captured = [_]u32{ 0, 0, 0, 0 };
    pass_stage.capture = .{ .pixels = &captured, .width = 2, .height = 2 };
    try std.testing.expect(!canFastSingleRow(pass_panel, 1));
    _ = mixer.run(core, pass_panel, &.{
        .{ .shape = test_shape(lower_base, 2, 2), .palette = &palette, .stage = &pass_layer },
    });
    try std.testing.expectEqualSlices(u32, &[_]u32{ 0xFF1E_8040, 0xFF1E_8040, 0xFF1E_8040, 0xFF1E_8040 }, &captured);
    try std.testing.expectEqual(@as(u32, 8), pass_stage.pixels);

    // Gamma enabled falls back to output stage.
    var gamma_stage = output.Stage{};
    for (0..test_gam.geometry.registers) |i| {
        const half = test_gam.field.unity / 2;
        _ = gamma_stage.latch(0x1300 + @as(u32, @intCast(i)) * 4, half << test_gam.field.gain_shift | half);
    }
    _ = gamma_stage.latch(output.off.gamsw, 1);
    const gamma_panel = mix.Panel{ .width = 2, .height = 2, .background = 0, .stage = &gamma_stage };
    try std.testing.expect(!canFastSingleRow(gamma_panel, 1));
    var gamma_layer = test_stage(2, 2, .shown);
    const gamma_pic = mixer.run(core, gamma_panel, &.{
        .{ .shape = test_shape(lower_base, 2, 2), .palette = &palette, .stage = &gamma_layer },
    }).picture;
    try std.testing.expect(gamma_pic.hash != ref.hash);
    try std.testing.expectEqual(@as(u32, 4), gamma_stage.corrected);
    try std.testing.expectEqual(@as(u32, 4), gamma_stage.pixels);

    // Color adjust (contrast) falls back to output stage.
    var color_stage = output.Stage{};
    _ = color_stage.latch(output.off.contrast, (64 << output.field.green_shift) | (64 << 8) | 64);
    _ = color_stage.latch(output.off.vlatch, 1);
    const color_panel = mix.Panel{ .width = 2, .height = 2, .background = 0, .stage = &color_stage };
    try std.testing.expect(!canFastSingleRow(color_panel, 1));
    var color_layer = test_stage(2, 2, .shown);
    const color_pic = mixer.run(core, color_panel, &.{
        .{ .shape = test_shape(lower_base, 2, 2), .palette = &palette, .stage = &color_layer },
    }).picture;
    try std.testing.expect(color_pic.hash != ref.hash);
    try std.testing.expectEqual(@as(u32, 4), color_stage.pixels);

    // RGB565 narrowing with pattern dither falls back to output stage.
    var dither_stage = output.Stage{};
    _ = dither_stage.latch(output.off.set, @as(u32, @backingInt(output.Format.rgb565)) << output.field.format_shift);
    _ = dither_stage.latch(output.off.pdtha, (3 << 8) | (3 << 2) | (3 << 6));
    _ = dither_stage.latch(output.off.vlatch, 1);
    const dither_panel = mix.Panel{ .width = 2, .height = 2, .background = 0, .stage = &dither_stage };
    try std.testing.expect(!canFastSingleRow(dither_panel, 1));
    var dither_layer = test_stage(2, 2, .shown);
    const dither_pic = mixer.run(core, dither_panel, &.{
        .{ .shape = test_shape(lower_base, 2, 2), .palette = &palette, .stage = &dither_layer },
    }).picture;
    try std.testing.expect(dither_pic.hash != ref.hash);
    try std.testing.expect(dither_stage.dithered > 0);
    try std.testing.expect(dither_stage.narrowed > 0);
    try std.testing.expectEqual(@as(u32, 4), dither_stage.pixels);
}

test {
    _ = mix_fast;
}
