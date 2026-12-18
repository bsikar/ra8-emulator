//! The quantisation, activation and stride registers a Vela program sets:
//! what the operators need to scale, clamp and step through a feature map.
//!
//! cmd0 sets carry their value in the 16-bit parameter. The cmd1 scale sets
//! carry the 32-bit scale in the payload word and the shift in the
//! parameter, which is how Vela's `cmd1_with_offset` emits them; the stride
//! sets carry the stride in the payload. Values are kept raw. Opcodes from
//! Arm's Vela 3.12.0 (Apache-2.0) ethos_u55_regs.py `cmd0` and `cmd1`.
const std = @import("std");

const chip_root = @import("../../../root.zig");

/// A scale the operators multiply by, then shift right.
pub const Scale = struct { scale: u32 = 0, shift: u16 = 0 };

/// Byte strides between columns (x), rows (y) and channel blocks (c).
pub const Stride = struct { x: u32 = 0, y: u32 = 0, c: u32 = 0 };

pub const State = struct {
    acc_format: u16 = 0,
    activation: u16 = 0,
    activation_min: u16 = 0,
    activation_max: u16 = 0,
    scale_region: u16 = 0,
    ofm_scale: Scale = .{},
    opa_scale: Scale = .{},
    opb_scale: Scale = .{},
    ifm_stride: Stride = .{},
    ofm_stride: Stride = .{},
    ifm2_stride: Stride = .{},
};

pub const Outcome = enum { applied, not_modelled };

/// Apply one cmd0 register set to `state`.
pub fn applyCmd0(state: *State, code: u10, param: u16) Outcome {
    const slot: *u16 = switch (code) {
        0x124 => &state.acc_format,
        0x125 => &state.activation,
        0x126 => &state.activation_min,
        0x127 => &state.activation_max,
        0x129 => &state.scale_region,
        else => return .not_modelled,
    };
    slot.* = param;
    return .applied;
}

fn scaleField(state: *State, code: u10) ?*Scale {
    return switch (code) {
        0x024 => &state.ofm_scale,
        0x025 => &state.opa_scale,
        0x026 => &state.opb_scale,
        else => null,
    };
}

fn strideField(state: *State, code: u10) ?*u32 {
    return switch (code) {
        0x004 => &state.ifm_stride.x,
        0x005 => &state.ifm_stride.y,
        0x006 => &state.ifm_stride.c,
        0x014 => &state.ofm_stride.x,
        0x015 => &state.ofm_stride.y,
        0x016 => &state.ofm_stride.c,
        0x084 => &state.ifm2_stride.x,
        0x085 => &state.ifm2_stride.y,
        0x086 => &state.ifm2_stride.c,
        else => null,
    };
}

/// Apply one cmd1 register set (its opcode, parameter and payload word).
pub fn applyCmd1(state: *State, code: u10, param: u16, payload: u32) Outcome {
    if (scaleField(state, code)) |slot| {
        slot.* = .{ .scale = payload, .shift = param };
        return .applied;
    }
    const slot = strideField(state, code) orelse return .not_modelled;
    slot.* = payload;
    return .applied;
}

const vela = chip_root.periph.npu.vela;

const quant = vela.quant;

test "the cmd0 activation and accumulator sets each keep their parameter" {
    var state = quant.State{};
    try std.testing.expectEqual(quant.Outcome.applied, quant.applyCmd0(&state, 0x124, 1));
    try std.testing.expectEqual(quant.Outcome.applied, quant.applyCmd0(&state, 0x126, 0xFF80));
    try std.testing.expectEqual(quant.Outcome.applied, quant.applyCmd0(&state, 0x127, 0x007F));
    try std.testing.expectEqual(quant.Outcome.applied, quant.applyCmd0(&state, 0x129, 4));
    try std.testing.expectEqual(@as(u16, 1), state.acc_format);
    try std.testing.expectEqual(@as(u16, 0xFF80), state.activation_min);
    try std.testing.expectEqual(@as(u16, 0x007F), state.activation_max);
    try std.testing.expectEqual(@as(u16, 4), state.scale_region);
}

test "a cmd1 scale takes the scale from the payload and the shift from the parameter" {
    var state = quant.State{};
    try std.testing.expectEqual(quant.Outcome.applied, quant.applyCmd1(&state, 0x024, 31, 0x4000_0000));
    try std.testing.expectEqual(quant.Outcome.applied, quant.applyCmd1(&state, 0x025, 20, 0x1234_5678));
    try std.testing.expectEqual(quant.Scale{ .scale = 0x4000_0000, .shift = 31 }, state.ofm_scale);
    try std.testing.expectEqual(quant.Scale{ .scale = 0x1234_5678, .shift = 20 }, state.opa_scale);
}

test "strides land per feature map and per axis" {
    var state = quant.State{};
    _ = quant.applyCmd1(&state, 0x004, 0, 16);
    _ = quant.applyCmd1(&state, 0x005, 0, 128);
    _ = quant.applyCmd1(&state, 0x016, 0, 1024);
    _ = quant.applyCmd1(&state, 0x084, 0, 8);
    try std.testing.expectEqual(quant.Stride{ .x = 16, .y = 128, .c = 0 }, state.ifm_stride);
    try std.testing.expectEqual(@as(u32, 1024), state.ofm_stride.c);
    try std.testing.expectEqual(@as(u32, 8), state.ifm2_stride.x);
}

test "a set this file does not keep is reported and changes nothing" {
    var state = quant.State{};
    try std.testing.expectEqual(quant.Outcome.not_modelled, quant.applyCmd0(&state, 0x120, 2));
    try std.testing.expectEqual(quant.Outcome.not_modelled, quant.applyCmd1(&state, 0x000, 0, 9));
    try std.testing.expectEqual(quant.State{}, state);
}

test "the runner keeps the scale and stride registers the program set" {
    const Memory = struct {
        pub fn read(_: *@This(), _: u32, _: []u8) error{Refused}!void {}
        pub fn write(_: *@This(), _: u32, _: []const u8) error{Refused}!void {}
    };
    var memory = Memory{};
    const regions: vela.dma.Regions = @splat(0);
    // OFM_SCALE shift 12 + payload, IFM_STRIDE_X + payload, ACTIVATION_MAX, STOP.
    const words = [_]u32{ 0x000C_4024, 0x0000_7FFF, 0x0000_4004, 0x0000_0020, 0x007F_0127, 0x0000_0000 };
    const result = try vela.run.run(&memory, &regions, &words);
    try std.testing.expectEqual(quant.Scale{ .scale = 0x7FFF, .shift = 12 }, result.quant.ofm_scale);
    try std.testing.expectEqual(@as(u32, 0x20), result.quant.ifm_stride.x);
    try std.testing.expectEqual(@as(u16, 0x7F), result.quant.activation_max);
}
