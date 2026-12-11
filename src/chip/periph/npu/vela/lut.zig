//! Ethos-U55 internal 2 KiB SHRAM lookup table memory and post-scale activation
//! finalization (NPU_SET_ACTIVATION cmd0 0x125, DMA0_DST_REGION 0x103).
//!
//! The hardware holds 2 KiB of LUT RAM at the top of SHRAM, addressed as eight
//! 256-byte slots (LUT0..LUT7, activation opcodes 0x10..0x17). An 8-bit LUT
//! occupies one 256-byte slot (256 x i8/u8 entries); a 32-bit LUT with
//! FORCE_INT8 clip range (activation 0x3010..0x3014) occupies four slots
//! (256 x little-endian i32 entries). Signed int8 inputs map [-128, 127] to
//! table indices [0, 255] via index = value + 128.
const std = @import("std");

const addr = @import("addr.zig");
const dma = @import("dma.zig");
const quant = @import("quant.zig");
const regs = @import("regs.zig");

pub const size: usize = 2048;
pub const slot_size: usize = 256;
pub const lut_region_index: u8 = 3;

pub const clip_ofm_precision: u4 = 0;
pub const clip_force_int8: u4 = 3;

pub const Spec = union(enum) {
    none,
    lut: struct {
        slot: u3,
        clip_range: u4,
    },
};

/// Decode NPU_SET_ACTIVATION (cmd0 0x125). Returns null for unmodelled modes.
pub fn parse(raw: u16) ?Spec {
    if (raw == 0) return .none;
    const func: u8 = @truncate(raw);
    const clip: u4 = @truncate(raw >> 12);
    if (func >= 0x10 and func <= 0x17) {
        if (clip != clip_ofm_precision and clip != clip_force_int8) return null;
        return .{ .lut = .{ .slot = @intCast(func - 0x10), .clip_range = clip } };
    }
    return null;
}

/// Whether `spec` is valid for an output feature map with format `ofm_f`.
pub fn supported(raw: u16, ofm_f: addr.Format) bool {
    const spec = parse(raw) orelse return false;
    return switch (spec) {
        .none => true,
        .lut => |l| switch (ofm_f.size) {
            1 => l.clip_range == clip_ofm_precision,
            4 => ofm_f.signed and l.clip_range == clip_force_int8 and l.slot <= 4,
            else => false,
        },
    };
}

/// The 2 KiB internal SHRAM LUT bank.
pub const Table = struct {
    bytes: [size]u8 = @splat(0),

    /// Copy LUT bytes from an external region into internal SHRAM LUT memory.
    pub fn copyFromMemory(
        self: *Table,
        memory: anytype,
        regions: *const dma.Regions,
        src: dma.Region,
        dst: dma.Region,
        d: regs.Dma,
    ) dma.Error!u64 {
        if (src.stride != dma.stride_1d or dst.stride != dma.stride_1d) return error.StrideNotModelled;
        if (src.internal or !dst.internal or dst.index != lut_region_index) return error.InternalNotModelled;
        if (src.index >= dma.region_count) return error.RegionOutOfRange;
        const start = regions[src.index] +% d.src;
        if (start < d.src or start + d.len > @as(u64, std.math.maxInt(u32)) + 1) return error.AddressTooHigh;
        const lut_off: usize = @intCast(d.dst & (size - 1));
        if (d.len > size or lut_off + d.len > size) return error.InternalNotModelled;
        const from: u32 = @intCast(start);
        var done: u64 = 0;
        while (done < d.len) {
            const step: usize = @intCast(@min(d.len - done, dma.chunk));
            const at: u32 = @intCast(done);
            memory.read(from + at, self.bytes[lut_off + at ..][0..step]) catch return error.Refused;
            done += step;
        }
        return done;
    }

    pub fn lookup8(self: *const Table, slot: u3, value: i32, signed: bool) i32 {
        const idx: usize = if (signed)
            @intCast(std.math.clamp(value, -128, 127) + 128)
        else
            @intCast(std.math.clamp(value, 0, 255));
        const raw = self.bytes[@as(usize, slot) * slot_size + idx];
        return if (signed) @as(i8, @bitCast(raw)) else raw;
    }

    pub fn lookup32(self: *const Table, slot: u3, value: i32) i32 {
        const idx: usize = @intCast(std.math.clamp(value, -128, 127) + 128);
        const base = @as(usize, slot) * slot_size + idx * 4;
        return std.mem.readInt(i32, self.bytes[base..][0..4], .little);
    }
};

fn signExtend8(raw: u16) i32 {
    return @as(i8, @bitCast(@as(u8, @truncate(raw))));
}

fn signExtendFmt(raw: u16, f: addr.Format) i32 {
    if (!f.signed) return raw;
    return if (f.size == 1) signExtend8(raw) else @as(i16, @bitCast(raw));
}

fn dtypeMin(f: addr.Format) i128 {
    return switch (f.size) {
        1 => if (f.signed) std.math.minInt(i8) else 0,
        2 => if (f.signed) std.math.minInt(i16) else 0,
        4 => std.math.minInt(i32),
        else => 0,
    };
}

fn dtypeMax(f: addr.Format) i128 {
    return switch (f.size) {
        1 => if (f.signed) std.math.maxInt(i8) else std.math.maxInt(u8),
        2 => if (f.signed) std.math.maxInt(i16) else std.math.maxInt(u16),
        4 => std.math.maxInt(i32),
        else => 0,
    };
}

/// Apply OFM zero point, activation clamping, and optional SHRAM LUT lookup.
pub fn finalize(value: i128, ofm_zp: i32, ofm_f: addr.Format, q: quant.State, table: *const Table) i32 {
    const spec = parse(q.activation) orelse unreachable;
    switch (spec) {
        .none => {
            if (ofm_f.size == 4) {
                return @intCast(std.math.clamp(value, std.math.minInt(i32), std.math.maxInt(i32)));
            }
            const shifted = value + ofm_zp;
            const low: i128 = @max(@as(i128, signExtendFmt(q.activation_min, ofm_f)), dtypeMin(ofm_f));
            const high: i128 = @min(@as(i128, signExtendFmt(q.activation_max, ofm_f)), dtypeMax(ofm_f));
            return @intCast(std.math.clamp(shifted, low, high));
        },
        .lut => |l| {
            const shifted = value + ofm_zp;
            if (ofm_f.size == 4) {
                const low: i128 = @max(@as(i128, signExtend8(q.activation_min)), -128);
                const high: i128 = @min(@as(i128, signExtend8(q.activation_max)), 127);
                return table.lookup32(l.slot, @intCast(std.math.clamp(shifted, low, high)));
            }
            const low: i128 = @max(@as(i128, signExtendFmt(q.activation_min, ofm_f)), dtypeMin(ofm_f));
            const high: i128 = @min(@as(i128, signExtendFmt(q.activation_max, ofm_f)), dtypeMax(ofm_f));
            return table.lookup8(l.slot, @intCast(std.math.clamp(shifted, low, high)), ofm_f.signed);
        },
    }
}
