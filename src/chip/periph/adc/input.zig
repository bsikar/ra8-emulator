//! Persistent analog input store and live sampler seam for ADC_B (RA8EMU-1586).
//!
//! Host harnesses and `CustomPart` plugins can inject static analog codes per
//! channel (`Store`) or attach a dynamic `Sampler` callback that computes a
//! conversion code on demand from plant state. Both survive live `ADSTRn` and
//! ELC-triggered scans and format their output through `ADDOPCRCn.ADPRC`.

const std = @import("std");

const scan = @import("scan.zig");

/// Maximum ordinary analog input channels backed by `ADDR0..22`.
pub const channels: usize = 23;

/// Optional dynamic sample callback consulted during `convertSlot()`.
pub const Sampler = struct {
    context: *anyopaque,
    sampleFn: *const fn (context: *anyopaque, channel: u32, format: scan.Format) ?u16,

    pub fn sample(self: Sampler, channel: u32, format: scan.Format) ?u16 {
        return self.sampleFn(self.context, channel, format);
    }
};

/// Persistent per-channel injected analog codes (plain snapshot-safe state).
pub const Store = struct {
    injected_codes: [channels]?u16 = @splat(null),

    /// Persist `code` for `channel`. Returns false when `channel` is out of range.
    pub fn inject(self: *Store, channel: usize, code: u16) bool {
        if (channel >= channels) return false;
        self.injected_codes[channel] = code;
        return true;
    }

    /// Clear any persisted code on `channel` so scans return to midscale.
    pub fn clear(self: *Store, channel: usize) void {
        if (channel < channels) self.injected_codes[channel] = null;
    }

    /// Read the persisted code for `channel`, if any.
    pub fn get(self: *const Store, channel: usize) ?u16 {
        if (channel >= channels) return null;
        return self.injected_codes[channel];
    }

    /// Resolve the conversion code for one pin slot before falling back to midscale.
    /// Order: live `sampler` callback -> persisted code for physical `source` ->
    /// persisted code for virtual `slot_index` -> `format.midscale()`.
    pub fn resolve(
        self: *const Store,
        sampler: ?Sampler,
        slot_index: usize,
        source: u32,
        format: scan.Format,
    ) u16 {
        if (sampler) |cb| {
            if (cb.sample(source, format)) |code| return format.maskCode(code);
        }
        if (source < channels) {
            if (self.injected_codes[source]) |code| return format.maskCode(code);
        }
        if (slot_index < channels) {
            if (self.injected_codes[slot_index]) |code| return format.maskCode(code);
        }
        return format.midscale();
    }
};

test "store persists injected codes, masks to format width, and falls back to midscale" {
    var store: Store = .{};
    try std.testing.expectEqual(@as(u16, 0x0800), store.resolve(null, 3, 3, .bits12));
    try std.testing.expect(store.inject(3, 0x0ABC));
    try std.testing.expectEqual(@as(u16, 0x0ABC), store.resolve(null, 3, 3, .bits12));
    try std.testing.expectEqual(@as(u16, 0x02BC), store.resolve(null, 3, 3, .bits10));
    // Virtual slot 0 mapped to physical source AN003 resolves AN003's injected value.
    try std.testing.expectEqual(@as(u16, 0x0ABC), store.resolve(null, 0, 3, .bits12));
    store.clear(3);
    try std.testing.expectEqual(@as(u16, 0x0800), store.resolve(null, 3, 3, .bits12));
    try std.testing.expect(!store.inject(channels, 1));
}

test "dynamic sampler overrides persisted code when it answers a channel" {
    const Plant = struct {
        code: ?u16 = 0x0555,
        fn sample(ctx: *anyopaque, channel: u32, _: scan.Format) ?u16 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return if (channel == 7) self.code else null;
        }
    };
    var plant: Plant = .{};
    var store: Store = .{};
    _ = store.inject(7, 0x0111);
    const cb: Sampler = .{ .context = &plant, .sampleFn = Plant.sample };
    try std.testing.expectEqual(@as(u16, 0x0555), store.resolve(cb, 7, 7, .bits12));
    plant.code = null;
    try std.testing.expectEqual(@as(u16, 0x0111), store.resolve(cb, 7, 7, .bits12));
}
