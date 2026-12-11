//! NPU_OP_POOL in MAX mode (pooling_mode 0): the largest IFM element in
//! each kernel window, clamped to ACTIVATION_MIN/MAX, written to the OFM.
const addr = @import("addr.zig");
const dma = @import("dma.zig");
const fm = @import("fm.zig");
const lut = @import("lut.zig");
const minmax = @import("minmax.zig");
const quant = @import("quant.zig");
const regs = @import("regs.zig");

pub const mode_max: u16 = 0;

pub const Error = minmax.Error;

/// The kernel registers, raw.
pub const State = struct {
    width_m1: u16 = 0,
    height_m1: u16 = 0,
    stride: u16 = 0,
};

pub const Outcome = enum { applied, not_modelled };

/// Apply one cmd0 register set to `state`.
pub fn apply(state: *State, code: u10, param: u16) Outcome {
    const slot: *u16 = switch (code) {
        0x120 => &state.width_m1,
        0x121 => &state.height_m1,
        0x122 => &state.stride,
        else => return .not_modelled,
    };
    slot.* = param;
    return .applied;
}

pub const Step = struct { x: u32, y: u32 };

/// The kernel's stride in elements, from KERNEL_STRIDE.
pub fn step(raw: u16) Step {
    return .{
        .x = 1 + ((raw & 1) | ((raw >> 6) & 7) << 1),
        .y = 1 + (((raw >> 1) & 1) | ((raw >> 9) & 7) << 1),
    };
}

/// The TRM's supported stride range, on both axes.
pub const max_step: u32 = 3;

/// Everything the operator reads, as the program left it.
pub const Inputs = struct {
    bases: regs.State,
    maps: fm.State,
    quant: quant.State,
    kernel: State,
};

/// The TRM's max-pool padding limits (table 4-124).
pub const max_pad_before: u16 = 127;
pub const max_pad_after: u16 = 128;

const dilation_bits: u16 = (1 << 3) | (1 << 4);

const Formats = struct {
    ifm: addr.Format,
    ofm: addr.Format,
};

fn supported(inputs: Inputs) Error!Formats {
    const maps = inputs.maps;
    const pad = maps.ifm_pad;
    if (maps.ifm_upscale != 0) return error.OperatorNotModelled;
    if (inputs.kernel.stride & dilation_bits != 0) return error.OperatorNotModelled;
    const s = step(inputs.kernel.stride);
    if (s.x > max_step or s.y > max_step) return error.OperatorNotModelled;
    if (pad.top > max_pad_before or pad.left > max_pad_before) return error.OperatorNotModelled;
    if (pad.bottom > max_pad_after or pad.right > max_pad_after) return error.OperatorNotModelled;
    if (maps.ifm.zero_point != maps.ofm.zero_point) return error.OperatorNotModelled;
    const ifm = addr.ifmFormat(maps.ifm.precision) orelse return error.OperatorNotModelled;
    const ofm = addr.ofmFormat(maps.ofm.precision) orelse return error.OperatorNotModelled;
    if (ifm.size > 2 or ifm.size != ofm.size or ifm.signed != ofm.signed) return error.OperatorNotModelled;
    if (!lut.supported(inputs.quant.activation, ofm)) return error.OperatorNotModelled;
    return .{ .ifm = ifm, .ofm = ofm };
}

/// The IFM's height and width, from the OFM shape, kernel, stride and
/// padding.
pub fn ifmExtent(inputs: Inputs) Step {
    const k = inputs.kernel;
    const s = step(k.stride);
    const shape = inputs.maps.ofmShape();
    const pad = inputs.maps.ifm_pad;
    return .{
        .y = ((shape.height - 1) * s.y + @as(u32, k.height_m1) + 1) -| (@as(u32, pad.top) + pad.bottom),
        .x = ((shape.width - 1) * s.x + @as(u32, k.width_m1) + 1) -| (@as(u32, pad.left) + pad.right),
    };
}

/// The largest IFM element in the window whose output is (y, x, c),
/// leaving out positions that fall in the padding.
fn window(
    memory: anytype,
    regions: *const dma.Regions,
    inputs: Inputs,
    f: addr.Format,
    y: u32,
    x: u32,
    c: u32,
) Error!i32 {
    const maps = inputs.maps;
    const k = inputs.kernel;
    const s = step(k.stride);
    const extent = ifmExtent(inputs);
    var best: ?i32 = null;
    for (0..@as(u32, k.height_m1) + 1) |ky| for (0..@as(u32, k.width_m1) + 1) |kx| {
        const iy = @as(i64, y * s.y) + @as(i64, @intCast(ky)) - maps.ifm_pad.top;
        const ix = @as(i64, x * s.x) + @as(i64, @intCast(kx)) - maps.ifm_pad.left;
        if (iy < 0 or ix < 0 or iy >= extent.y or ix >= extent.x) continue;
        const at = addr.address(inputs.bases.ifm, maps.ifm, inputs.quant.ifm_stride, f, @intCast(iy), @intCast(ix), c);
        const v = try minmax.load(memory, try minmax.location(regions, maps.ifm.region, at, f.size), f);
        best = if (best) |b| @max(b, v) else v;
    };
    return best orelse error.OperatorNotModelled;
}

/// Run one MAX pool over the whole OFM with no LUT table.
pub fn run(memory: anytype, regions: *const dma.Regions, mode: u16, inputs: Inputs) Error!u64 {
    const empty = lut.Table{};
    return runWithLut(memory, regions, mode, inputs, &empty);
}

/// Run one MAX pool over the whole OFM. Returns the elements written.
pub fn runWithLut(
    memory: anytype,
    regions: *const dma.Regions,
    mode: u16,
    inputs: Inputs,
    table: *const lut.Table,
) Error!u64 {
    if (mode != mode_max) return error.OperatorNotModelled;
    const fmts = try supported(inputs);
    const maps = inputs.maps;
    const q = inputs.quant;
    const shape = maps.ofmShape();
    var written: u64 = 0;
    for (0..shape.height) |y| for (0..shape.width) |x| for (0..shape.depth) |c| {
        const yy: u32 = @intCast(y);
        const xx: u32 = @intCast(x);
        const cc: u32 = @intCast(c);
        const top = try window(memory, regions, inputs, fmts.ifm, yy, xx, cc);
        const out = lut.finalize(top, 0, fmts.ofm, q, table);
        const o_at = addr.address(inputs.bases.ofm, maps.ofm, q.ofm_stride, fmts.ofm, yy, xx, cc);
        try minmax.store(memory, try minmax.location(regions, maps.ofm.region, o_at, fmts.ofm.size), out, fmts.ofm);
        written += 1;
    };
    return written;
}
