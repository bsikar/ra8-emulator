//! GPT_OPS Output Phase Switching Control Register at 0x4032_3F00
//! (HUM Ch 22.2.46, ra8_hal/regs/gpt.zig).
//!
//!   OPSCR (+0x00, 32b)  UF/VF/WF(b2:0), U/V/W RO monitors(b6:4), EN(b8),
//!                       FB(b16), P(b17), N(b18), INV(b19), RV(b20), ALIGN(b21),
//!                       GRP(b25:24), GODF(b26), NFEN(b29), NFCS(b31:30).
//!
//! Sits ahead of GTCLKCR (0x4032_3F10) without overlapping it.
const std = @import("std");

const lanes = @import("../lanes.zig");
const periph = @import("../registry.zig");

const chip_root = @import("../../root.zig");

pub const win_base: u32 = 0x4032_3F00;
pub const win_span: u32 = 4;

pub const bit = struct {
    pub const uf: u32 = 1 << 0;
    pub const vf: u32 = 1 << 1;
    pub const wf: u32 = 1 << 2;
    pub const u: u32 = 1 << 4;
    pub const v: u32 = 1 << 5;
    pub const w: u32 = 1 << 6;
    pub const en: u32 = 1 << 8;
    pub const fb: u32 = 1 << 16;
    pub const p: u32 = 1 << 17;
    pub const n: u32 = 1 << 18;
    pub const inv: u32 = 1 << 19;
    pub const rv: u32 = 1 << 20;
    pub const align_: u32 = 1 << 21;
    pub const grp_mask: u32 = 0x3 << 24;
    pub const godf: u32 = 1 << 26;
    pub const nfen: u32 = 1 << 29;
    pub const nfcs_mask: u32 = 0x3 << 30;

    pub const soft_phase: u32 = uf | vf | wf;
    pub const writable: u32 = soft_phase | en | fb | p | n | inv | rv | align_ | grp_mask | godf | nfen | nfcs_mask;
};

pub const OutputPhases = struct {
    u_up: bool = false,
    u_low: bool = false,
    v_up: bool = false,
    v_low: bool = false,
    w_up: bool = false,
    w_low: bool = false,
};

pub const Unit = struct {
    /// Writable OPSCR control bits (RO monitors U/V/W synthesized on read).
    ctrl: u32 = 0,
    /// External 3-phase Hall-sensor inputs (bits 2:0 = W, V, U) when FB == 0.
    ext_phases: u3 = 0,
    /// External POEG disable asserted for this OPSCR group.
    output_disabled: bool = false,
    stores: u32 = 0,

    pub fn init() Unit {
        return .{};
    }

    pub fn quiet(self: *const Unit) bool {
        return self.stores == 0 and self.ctrl == 0 and self.ext_phases == 0;
    }

    /// Update external U/V/W Hall inputs monitored when `FB == 0`.
    pub fn setExternalPhases(self: *Unit, u: bool, v: bool, w: bool) void {
        self.ext_phases = @as(u3, @intFromBool(u)) |
            (@as(u3, @intFromBool(v)) << 1) |
            (@as(u3, @intFromBool(w)) << 2);
    }

    /// Active 3-bit input phase (bits 2:0 = W, V, U): software UF/VF/WF when FB=1, else external.
    pub fn monitoredPhases(self: *const Unit) u3 {
        if (self.ctrl & bit.fb != 0) return @truncate(self.ctrl & bit.soft_phase);
        return self.ext_phases;
    }

    /// Live OPSCR register value including read-only U/V/W monitor bits.
    pub fn word(self: *const Unit) u32 {
        const phases: u32 = self.monitoredPhases();
        return self.ctrl | (phases << 4);
    }

    /// Selected POEG output-disable group index (0..3 for groups A..D).
    pub fn disableGroup(self: *const Unit) u2 {
        return @truncate(self.ctrl >> 24);
    }

    /// Decode 6-step BLDC commutation phase outputs (HUM Ch 22.3.10 Table 22.14).
    pub fn outputPhases(self: *const Unit) OutputPhases {
        if (self.ctrl & bit.en == 0 or self.output_disabled) return .{};
        const raw = self.monitoredPhases();
        const code: u3 = if (self.ctrl & bit.rv != 0) ~raw else raw;
        var out: OutputPhases = switch (code) {
            0b001 => .{ .v_up = true, .w_low = true },
            0b011 => .{ .u_up = true, .w_low = true },
            0b010 => .{ .u_up = true, .v_low = true },
            0b110 => .{ .w_up = true, .v_low = true },
            0b100 => .{ .w_up = true, .u_low = true },
            0b101 => .{ .v_up = true, .u_low = true },
            else => .{},
        };
        if (self.ctrl & bit.inv != 0) {
            out = .{
                .u_up = !out.u_up,
                .u_low = !out.u_low,
                .v_up = !out.v_up,
                .v_low = !out.v_low,
                .w_up = !out.w_up,
                .w_low = !out.w_low,
            };
        }
        return out;
    }

    pub fn read(self: *const Unit, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        if (width == 0 or offset >= win_span) return 0;
        return lanes.part(self.word(), lanes.lane(offset), width);
    }

    pub fn write(self: *Unit, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        if (width == 0 or offset >= win_span) return;
        const merged = lanes.merge(self.ctrl, lanes.lane(offset), width, value);
        self.ctrl = merged & bit.writable;
        self.stores +%= 1;
    }

    pub fn block(self: *Unit) periph.Block {
        return .{
            .name = "GPT-OPS",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Unit = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Unit = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const ops = @This();
const TestBus = chip_root.periph.registry.Bus;

test "GPT_OPS monitors external or software phases and masks reserved/RO bits" {
    var bus = TestBus.init(std.testing.allocator);
    defer bus.deinit();
    var unit = ops.Unit.init();
    try bus.add(unit.block());

    try std.testing.expect(unit.quiet());
    unit.setExternalPhases(true, false, true);
    try std.testing.expectEqual(bit.u | bit.w, bus.read(win_base, 4));

    // Attempt to write RO monitor bits directly is ignored; FB=1 switches monitor to UF/VF/WF.
    bus.write(win_base, 4, bit.u | bit.v | bit.w | bit.fb | bit.vf | bit.en);
    try std.testing.expectEqual(bit.fb | bit.vf | bit.en | bit.v, bus.read(win_base, 4));

    const fwd = unit.outputPhases();
    try std.testing.expect(fwd.u_up and fwd.v_low and !fwd.w_up);

    // Reverse rotation flips phase decoding; disable forces all outputs low.
    bus.write(win_base, 4, bit.fb | bit.vf | bit.en | bit.rv);
    const rev = unit.outputPhases();
    try std.testing.expect(rev.v_up and rev.u_low);

    unit.output_disabled = true;
    try std.testing.expectEqual(OutputPhases{}, unit.outputPhases());
}
