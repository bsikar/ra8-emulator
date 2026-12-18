//! The panel when only the background plane is on (RA8EMU-489). The output
//! stage composes BG x GR2 x GR1, so with BG_EN.EN set and the pixel clock
//! running the controller scans frames of the BG_BGC colour even when
//! neither graphics layer reads a byte. lcd_color_cycle drives the panel
//! this way. A layer that has RENB set but a descriptor this model cannot
//! believe is still refused as no layer: on silicon that fetch would
//! underflow, and painting the backdrop over it would hide the fault.

const std = @import("std");

const glcdc = @import("glcdc.zig");
const mix = @import("mix.zig");
const scan = @import("scan.zig");

const chip_root = @import("../../root.zig");

/// Whether either graphics layer has RENB set, believable or not.
pub fn anyLayerReading(unit: *const glcdc.Glcdc) bool {
    for (0..mix.layers) |index| {
        const at = glcdc.off.layer_base + glcdc.off.layer_stride * @as(u32, @intCast(index)) +
            glcdc.off.flmrd;
        if (unit.registers[at / 4] & glcdc.field.renb != 0) return true;
    }
    return false;
}

/// A frame of the background colour alone, or the refusal that explains
/// why there is none.
pub fn show(unit: *glcdc.Glcdc) ?scan.Picture {
    if (!unit.domain.powered()) return unit.scanner.refuseNoLayer();
    if (anyLayerReading(unit)) return unit.scanner.refuseNoLayer();
    if (!unit.outputEnabled()) return unit.scanner.refuseNoLayer();
    if (!unit.system.startFrame()) return unit.scanner.refuseUnclocked();
    const memory = unit.memory orelse return null;
    const panel = mix.Panel{
        .width = unit.panelWidth(),
        .height = unit.panelHeight(),
        .background = unit.registers[glcdc.off.bg_bgc / 4],
        .stage = &unit.output,
    };
    if (panel.width == 0 or panel.height == 0) return unit.scanner.refuseNoLayer();
    return switch (unit.mixer.run(memory, panel, &.{})) {
        .picture => |picture| unit.frameLanded(picture),
        .refused => |why| unit.scanner.refuseWith(why),
    };
}

const test_glcdc = chip_root.periph.glcdc;

const backdrop = test_glcdc.backdrop;

const pdctr = chip_root.periph.pdctr;

const prcr = chip_root.periph.prcr;

const layer1 = test_glcdc.win_base + test_glcdc.off.layer_base;

const bg_en = test_glcdc.win_base + test_glcdc.off.bg_en;

fn unlockedGuard() prcr.Prcr {
    var guard = prcr.Prcr.init();
    guard.write(prcr.win_base, 2, prcr.unlockWord(pdctr.guard));
    return guard;
}

fn poweredDomain(guard: *const prcr.Prcr) pdctr.Pdctr {
    var domain = pdctr.Pdctr.init(guard, .graphics);
    domain.write(pdctr.Domain.graphics.base(), 1, 0);
    return domain;
}

test "a background-only panel with no pixel clock is refused as unclocked" {
    const guard = unlockedGuard();
    const domain = poweredDomain(&guard);
    var unit = test_glcdc.Glcdc.init(&domain);
    unit.write(bg_en, 4, test_glcdc.field.bg_en);
    try std.testing.expect(!backdrop.anyLayerReading(&unit));
    try std.testing.expectEqual(@as(?chip_root.periph.glcdc.scan.Picture, null), unit.scanOut());
    try std.testing.expectEqual(@as(u32, 1), unit.scanner.count(.unclocked));
    try std.testing.expectEqual(@as(u32, 0), unit.scanner.count(.no_layer));
}

test "with the output stage off there is still no layer and no frame" {
    const guard = unlockedGuard();
    const domain = poweredDomain(&guard);
    var unit = test_glcdc.Glcdc.init(&domain);
    try std.testing.expectEqual(@as(?chip_root.periph.glcdc.scan.Picture, null), unit.scanOut());
    try std.testing.expectEqual(@as(u32, 1), unit.scanner.count(.no_layer));
    try std.testing.expectEqual(@as(u32, 0), unit.scanner.count(.unclocked));
}

test "a layer with RENB set over a descriptor nobody can believe is not painted over" {
    const guard = unlockedGuard();
    const domain = poweredDomain(&guard);
    var unit = test_glcdc.Glcdc.init(&domain);
    unit.write(bg_en, 4, test_glcdc.field.bg_en);
    unit.write(layer1 + test_glcdc.off.flmrd, 4, 1);
    try std.testing.expect(backdrop.anyLayerReading(&unit));
    try std.testing.expectEqual(@as(?chip_root.periph.glcdc.scan.Picture, null), unit.scanOut());
    try std.testing.expectEqual(@as(u32, 1), unit.scanner.count(.no_layer));
}
