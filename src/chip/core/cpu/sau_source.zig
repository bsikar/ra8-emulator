//! The board's SAU as the Zig core's attribution source (RA8EMU-352).
//!
//! The firmware programs the SAU the board keeps (src/chip/periph/sau/sau.zig); this
//! answers the core's two questions from it: which state a fetched address
//! belongs to (SG, the INVEP check) and what TT reports for a target.
//! The IDAU is the board's RA8 map when it gives one (RA8EMU-277, address
//! bit 28 and SRAMSABARn); with none it is the empty IDAU, which leaves the
//! SAU to decide, as it did before.
const std = @import("std");

const attribution = @import("attribution.zig");
const sau = @import("../../periph/sau/sau.zig");
const sau_attr = @import("../../periph/sau/attribution.zig");
const tt = @import("../tt.zig");

const chip_root = @import("../../root.zig");

pub const SauSource = struct {
    unit: *const sau.Sau,
    idau: ?*const sau.idau.Map = null,

    pub fn source(self: *SauSource) attribution.Attribution {
        return .{ .context = self, .stateFn = state, .respondFn = respond };
    }

    /// An exempt address takes the accessing state. The core asks this
    /// only for a Non-secure fetch, so exempt answers Non-secure.
    fn state(context: *anyopaque, address: u32) attribution.State {
        const self: *SauSource = @ptrCast(@alignCast(context));
        const answer = sau_attr.attribute(self.unit, self.idauAt(address), address);
        return if (answer.exempt) .non_secure else answer.state;
    }

    fn respond(context: *anyopaque, target: u32, secure: bool) u32 {
        const self: *SauSource = @ptrCast(@alignCast(context));
        return tt.respondWith(self.unit, self.idauAt(target), target, secure);
    }

    fn idauAt(self: *const SauSource, address: u32) sau_attr.Idau {
        const map = self.idau orelse return .{};
        return map.answer(address);
    }
};

const test_sau = chip_root.periph.sau;

const cpu_mod = chip_root.core.cpu.cpu;

const test_SauSource = cpu_mod.sau_source.SauSource;

const test_State = cpu_mod.attribution.State;

const SramUnit = chip_root.periph.cpscu.sram.Unit;

const enable: u32 = 1 << 0;

const tt_s: u32 = 1 << 22;

/// Region 0 over `base`..`limit`, Non-secure.
fn nonSecure(unit: *test_sau.Sau, base: u32, limit: u32) void {
    unit.table[0] = test_sau.Region.fromPair(base, (limit & 0xFFFF_FFE0) | 1);
}

test "with no map the SAU alone decides, as before" {
    var unit = test_sau.Sau{ .ctrl = enable };
    nonSecure(&unit, 0x0200_0000, 0x0200_FFFF);
    var source = test_SauSource{ .unit = &unit };
    try std.testing.expectEqual(test_State.non_secure, source.source().of(0x0200_0100));
}

test "the map keeps bit-28-clear code out of Non-secure" {
    var unit = test_sau.Sau{ .ctrl = enable };
    nonSecure(&unit, 0x0200_0000, 0x0200_FFFF);
    const map = test_sau.idau.Map{};
    var source = test_SauSource{ .unit = &unit, .idau = &map };
    try std.testing.expectEqual(test_State.callable, source.source().of(0x0200_0100));
}

test "the Non-secure code alias stays Non-secure under the map" {
    var unit = test_sau.Sau{ .ctrl = enable };
    nonSecure(&unit, 0x1200_0000, 0x1200_FFFF);
    const map = test_sau.idau.Map{};
    var source = test_SauSource{ .unit = &unit, .idau = &map };
    try std.testing.expectEqual(test_State.non_secure, source.source().of(0x1200_0100));
}

test "TT on SRAM below a bank's boundary reports Secure" {
    var unit = test_sau.Sau{ .ctrl = enable };
    nonSecure(&unit, 0x3200_0000, 0x3200_FFFF);
    const sram = SramUnit{ .sabar = .{ 0x0008_0000, 0x0010_0000, 0x0018_0000, 0x001A_0000 } };
    const map = test_sau.idau.Map{ .sram = &sram };
    var mapped = test_SauSource{ .unit = &unit, .idau = &map };
    var bare = test_SauSource{ .unit = &unit };
    const word = mapped.source().respondFn.?(@ptrCast(&mapped), 0x3200_0100, true);
    const before = bare.source().respondFn.?(@ptrCast(&bare), 0x3200_0100, true);
    try std.testing.expect(word & tt_s != 0);
    try std.testing.expect(before & tt_s == 0);
}

/// The four regions the EK-RA8D2 ns_usb_handoff boot programs
/// (trustzone_init.zig tz_partition_apply), plus the RA8 IDAU.
fn handoffSau() test_sau.Sau {
    var unit = test_sau.Sau{ .ctrl = enable };
    unit.table[0] = test_sau.Region.fromPair(0x0200_7E00, 0x0200_7F20 | 2 | 1);
    unit.table[1] = test_sau.Region.fromPair(0x1000_0000, 0x1FFF_FFE0 | 1);
    unit.table[2] = test_sau.Region.fromPair(0x3000_0000, 0x3FFF_FFE0 | 1);
    unit.table[3] = test_sau.Region.fromPair(0x5000_0000, 0xDFFF_FFE0 | 1);
    return unit;
}

test "the handoff boot's veneers are callable, the code around them Secure (RA8EMU-395)" {
    var unit = handoffSau();
    const map = test_sau.idau.Map{};
    var source = test_SauSource{ .unit = &unit, .idau = &map };
    try std.testing.expectEqual(test_State.callable, source.source().of(0x0200_7EC0));
    try std.testing.expectEqual(test_State.callable, source.source().of(0x0200_7F3E));
    try std.testing.expectEqual(test_State.secure, source.source().of(0x0200_7F40));
    try std.testing.expectEqual(test_State.secure, source.source().of(0x0200_585C));
    try std.testing.expectEqual(test_State.non_secure, source.source().of(0x3210_00D8));
}
