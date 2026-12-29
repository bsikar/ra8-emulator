//! The chip's side of off-chip memory (ADR 0004 section 3, RA8EMU-1041).
//! The SDRAM and OSPI apertures decode here; the board supplies what sits
//! behind them as a Port: the SDRAM backing bytes, the mapped OSPI device
//! and a meter that charges each access to the board's timing model.
const std = @import("std");

const Initiator = @import("initiator.zig").Initiator;
const mapped = @import("mapped.zig");

pub const Kind = enum(u1) {
    ospi,
    sdram,

    pub fn label(self: Kind) []const u8 {
        return @tagName(self);
    }

    pub fn base(self: Kind) u32 {
        return switch (self) {
            .ospi => 0x8000_0000,
            .sdram => 0x6800_0000,
        };
    }
};

pub const Hit = struct {
    kind: Kind,
    offset: u32,
};

pub const Direction = enum { read, write };

pub const sdram_alias_base: u32 = 0x7800_0000;
pub const ospi_max: u32 = 256 * 1024 * 1024;
pub const sdram_max: u32 = 128 * 1024 * 1024;

/// The selected capacity behind each aperture.
pub const Geometry = struct {
    ospi: u32,
    sdram: u32,

    pub fn size(self: Geometry, kind: Kind) u32 {
        return switch (kind) {
            .ospi => self.ospi,
            .sdram => self.sdram,
        };
    }

    pub fn locate(self: Geometry, address: u32, len: usize) ?Hit {
        inline for (.{ Kind.ospi, Kind.sdram }) |kind| {
            const capacity = self.size(kind);
            if (holds(kind.base(), capacity, address, len)) return .{ .kind = kind, .offset = address - kind.base() };
            if (kind == .sdram and holds(sdram_alias_base, capacity, address, len)) {
                return .{ .kind = kind, .offset = address - sdram_alias_base };
            }
        }
        return null;
    }

    /// Whether any byte of a non-empty span intersects a configured external
    /// aperture, including SDRAM's Non-secure alias.
    pub fn overlaps(self: Geometry, address: u32, len: usize) bool {
        if (len == 0) return false;
        inline for (.{ Kind.ospi, Kind.sdram }) |kind| {
            const capacity = self.size(kind);
            if (overlap(kind.base(), capacity, address, len)) return true;
            if (kind == .sdram and overlap(sdram_alias_base, capacity, address, len)) return true;
        }
        return false;
    }
};

/// Whether a span intersects any controller-supported external aperture,
/// including a disabled tail beyond the selected capacity.
pub fn supportedOverlap(address: u32, len: usize) bool {
    return overlap(Kind.ospi.base(), ospi_max, address, len) or
        overlap(Kind.sdram.base(), sdram_max, address, len) or
        overlap(sdram_alias_base, sdram_max, address, len);
}

/// Charges one access to whatever timing model the board keeps.
const Meter = struct {
    context: *anyopaque,
    charge: *const fn (context: *anyopaque, initiator: Initiator, hit: Hit, direction: Direction, len: usize) void,

    pub inline fn note(self: Meter, initiator: Initiator, hit: Hit, direction: Direction, len: usize) void {
        self.charge(self.context, initiator, hit, direction, len);
    }
};

/// Gate deciding whether external SDRAM transactions reach the backing store.
/// When absent (standalone store tests without a board SDRAMC), SDRAM is open.
pub const Gate = struct {
    context: *const anyopaque,
    enabled: *const fn (context: *const anyopaque) bool,

    pub inline fn open(self: Gate) bool {
        return self.enabled(self.context);
    }
};

/// Optional on-the-fly decryptor (DOTF AES-CTR) applied to OSPI XIP reads.
pub const XipDecrypt = struct {
    context: *const anyopaque,
    decryptFn: *const fn (context: *const anyopaque, address: u32, bytes: []u8) void,

    pub inline fn apply(self: XipDecrypt, address: u32, bytes: []u8) void {
        self.decryptFn(self.context, address, bytes);
    }
};

/// What the board puts behind the SDRAM and OSPI apertures. SDRAM reads and
/// writes are plain copies into `sdram` once `sdram_gate` (when wired) is open;
/// OSPI goes through the device so its erased state and program rules hold.
pub const Port = struct {
    geometry: Geometry,
    sdram: []u8,
    flash: mapped.Mapped,
    meter: Meter,
    demand_zero: bool = false,
    sdram_gate: ?Gate = null,
    xip_decrypt: ?XipDecrypt = null,

    pub inline fn sdramOpen(self: *const Port, initiator: Initiator) bool {
        if (initiator == .none) return true;
        return if (self.sdram_gate) |gate| gate.open() else true;
    }

    pub fn readExternal(self: *const Port, initiator: Initiator, hit: Hit, into: []u8) bool {
        switch (hit.kind) {
            .ospi => {
                if (!self.flash.read(hit.offset, into)) return false;
                if (self.xip_decrypt) |dec| {
                    if (initiator != .none) dec.apply(Kind.ospi.base() + hit.offset, into);
                }
            },
            .sdram => {
                if (!self.sdramOpen(initiator)) {
                    @memset(into, 0);
                    return true;
                }
                if (hit.offset > self.sdram.len or into.len > self.sdram.len - hit.offset) return false;
                @memcpy(into, self.sdram[hit.offset..][0..into.len]);
            },
        }
        self.meter.note(initiator, hit, .read, into.len);
        return true;
    }
};

fn holds(base: u32, size: u32, address: u32, len: usize) bool {
    if (address < base) return false;
    const offset = address - base;
    return offset <= size and len <= size - offset;
}

fn overlap(base: u32, size: u32, address: u32, len: usize) bool {
    if (len == 0 or size == 0) return false;
    const first = @as(u64, address);
    const last = first +| len;
    const region_first = @as(u64, base);
    const region_last = region_first + size;
    return first < region_last and last > region_first;
}

const port = @This();

test "geometry decodes both apertures and the Non-secure SDRAM alias" {
    const geometry: port.Geometry = .{ .ospi = 1024 * 1024, .sdram = 2 * 1024 * 1024 };
    const flash = geometry.locate(0x8000_0010, 4).?;
    try std.testing.expectEqual(port.Kind.ospi, flash.kind);
    try std.testing.expectEqual(@as(u32, 0x10), flash.offset);
    const alias = geometry.locate(port.sdram_alias_base + 0x20, 4).?;
    try std.testing.expectEqual(port.Kind.sdram, alias.kind);
    try std.testing.expectEqual(@as(u32, 0x20), alias.offset);
    try std.testing.expect(geometry.locate(0x6820_0000, 1) == null);
    try std.testing.expect(geometry.overlaps(0x681F_FFFF, 2));
    try std.testing.expect(!geometry.overlaps(0x6820_0000, 4));
}

test "the controller's whole aperture counts as external past the capacity" {
    try std.testing.expect(port.supportedOverlap(0x8FFF_FFFF, 1));
    try std.testing.expect(port.supportedOverlap(0x6FFF_FFFF, 1));
    try std.testing.expect(!port.supportedOverlap(0x7000_0000, 4));
}

test "supportedOverlap ignores zero-length spans and holds rejects overflowing lengths" {
    try std.testing.expect(!port.supportedOverlap(0x6800_0010, 0));
    try std.testing.expect(!port.supportedOverlap(0x8000_0010, 0));
    const geometry: port.Geometry = .{ .ospi = 0x1000, .sdram = 0x1000 };
    try std.testing.expect(geometry.locate(0x6800_0010, std.math.maxInt(usize)) == null);
    try std.testing.expect(geometry.overlaps(0x6800_0010, std.math.maxInt(usize)));
}
