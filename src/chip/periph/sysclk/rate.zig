//! Each core's clock, in Hz, derived from the modelled clock tree
//! (RA8EMU-515, slice 1).
//!
//! CPUCLKn = the SCKSCR source's frequency / the core's SCKDIVCR2 nibble
//! (CPUCLK0 bits 3:0, CPUCLK1 bits 7:4; HUM R01UH1065EJ0130 9.2.3). A PLL
//! source is its own input / PLIDIV x PLLMUL / PLODIVP.
//!
//! Reference board frequencies:
//!   MOCO 8 MHz, HOCO 20 MHz
//!   main XTAL 24 MHz (EK-RA8D2 quickstart PLLCCR 0xFA02 / PLLCCR2 0x451
//!                                (24 / 3 x 250 / 2 = 1 GHz, pll.zig)
//! LOCO and the sub-clock have no frequency there, so they answer null, as
//! does a prohibited divider or PLL code. Null means "rate unknown": a
//! caller keeps the rate it had rather than guessing one.
const div = @import("div.zig");
const pll_config = @import("../pll/config.zig");
const sysclk = @import("sysclk.zig");

const moco_hz: u64 = 8_000_000;
pub const hoco_hz: u64 = 20_000_000;
const xtal_hz: u64 = 24_000_000;

/// One PLL's configuration words, as the board's PLL unit holds them.
pub const PllConfig = pll_config.Config;

pub const Core = enum { cpu0, cpu1 };

/// What the rate is derived from: the selected source, the SCKDIVCR2 word
/// and both PLLs' configuration.
pub const Inputs = struct {
    source: sysclk.Source,
    divcr2: u16,
    pll1: pll_config.Config,
    pll2: pll_config.Config,
    hoco_hz: u64 = hoco_hz,
};

/// CPUCLK0 or CPUCLK1 in Hz, or null when the tree does not say.
pub fn coreHz(inputs: Inputs, core: Core) ?u64 {
    const at = switch (core) {
        .cpu0 => div.shift2.cpuclk0,
        .cpu1 => div.shift2.cpuclk1,
    };
    const ratio = div.ratio(div.codeAt(inputs.divcr2, at)) orelse return null;
    return (sourceHz(inputs) orelse return null) / ratio;
}

/// The frequency of the selected source, before the core divider.
pub fn sourceHz(inputs: Inputs) ?u64 {
    return switch (inputs.source) {
        .moco => moco_hz,
        .hoco => inputs.hoco_hz,
        .main => xtal_hz,
        .pll1 => pllPFor(inputs.pll1, inputs.hoco_hz),
        .pll2 => pllPFor(inputs.pll2, inputs.hoco_hz),
        .loco, .subck, .reserved => null,
    };
}

/// A PLL's P output with an explicit HOCO frequency in Hz.
fn pllPFor(config: pll_config.Config, selected_hoco_hz: u64) ?u64 {
    const input: u64 = switch (config.source()) {
        .main => xtal_hz,
        .hoco => selected_hoco_hz,
    };
    const in_ratio = config.inputRatio() orelse return null;
    const p = config.outputRatios()[0] orelse return null;
    const quarters: u64 = config.multiplier().quarters;
    if (quarters == 0) return null;
    return input * quarters / (4 * @as(u64, in_ratio) * p);
}

/// A PLL's P output: input / PLIDIV x PLLMUL / PLODIVP. The multiplier is
/// in quarters (PLLMULNF), so the product is taken in quarters too.
pub fn pllP(config: pll_config.Config) ?u64 {
    return pllPFor(config, hoco_hz);
}

test "sysclk rate derives direct oscillator sources and nulls unmodelled ones" {
    const base = Inputs{ .source = .moco, .divcr2 = 0, .pll1 = .{}, .pll2 = .{} };
    try std.testing.expectEqual(@as(?u64, 8_000_000), sourceHz(base));
    var hoco_in = base;
    hoco_in.source = .hoco;
    try std.testing.expectEqual(@as(?u64, 20_000_000), sourceHz(hoco_in));
    hoco_in.hoco_hz = 48_000_000;
    try std.testing.expectEqual(@as(?u64, 48_000_000), sourceHz(hoco_in));
    var main_in = base;
    main_in.source = .main;
    try std.testing.expectEqual(@as(?u64, 24_000_000), sourceHz(main_in));
    for ([_]sysclk.Source{ .loco, .subck, .reserved }) |src| {
        var unk = base;
        unk.source = src;
        try std.testing.expectEqual(@as(?u64, null), sourceHz(unk));
    }
}

test "sysclk rate computes EK-RA8D2 1 GHz PLL1 and rejects invalid configs or dividers" {
    const qs: PllConfig = .{ .ccr = 0x0000_FA02, .ccr2 = 0x0451 };
    try std.testing.expectEqual(@as(?u64, 1_000_000_000), pllP(qs));
    const inputs = Inputs{ .source = .pll1, .divcr2 = 0x0010, .pll1 = qs, .pll2 = .{} };
    try std.testing.expectEqual(@as(?u64, 1_000_000_000), coreHz(inputs, .cpu0));
    try std.testing.expectEqual(@as(?u64, 500_000_000), coreHz(inputs, .cpu1));
    const bad_div = Inputs{ .source = .pll1, .divcr2 = 0x0070, .pll1 = qs, .pll2 = .{} };
    try std.testing.expectEqual(@as(?u64, null), coreHz(bad_div, .cpu1));
    const bad_in: PllConfig = .{ .ccr = 0x0000_FA03, .ccr2 = 0x0451 };
    try std.testing.expectEqual(@as(?u64, null), pllP(bad_in));
    const zero_mul: PllConfig = .{ .ccr = 0x0000_0000, .ccr2 = 0x0451 };
    try std.testing.expectEqual(@as(?u64, null), pllP(zero_mul));
}

const std = @import("std");
