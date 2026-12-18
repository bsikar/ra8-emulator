//! POEG: Port Output Enable for GPT, the block that forces timer outputs into
//! high impedance on port input, output-short, oscillation-stop, or software
//! stop requests (HUM Ch 21.2.1 pp. 872-873, Ch 21.3.5-21.3.6 p 875).
//!
//! Four groups live at 0x4021_2000 with a 0x100 stride. Each carries a 32-bit
//! POEGG at offset 0:
//!   - PIDF (b0), IOCF (b1), OSTPF (b2): external fault latches (write-0-to-clear).
//!   - SSF (b3): software stop request (R/W).
//!   - PIDE (b4), IOCE (b5), OSTPE (b6), INV (b28): write-once after reset.
//!   - ST (b16): read-only filtered GTETRGn pin input status (inverted by INV),
//!     NOT an OR of the output-disable request flags.
const std = @import("std");

const periph = @import("registry.zig");

/// POEG geometry. The Non-secure alias is folded onto this base by the bus.
pub const win_base: u32 = 0x4021_2000;
pub const group_stride: u32 = 0x100;
pub const group_count: usize = 4;
pub const win_span: u32 = group_stride * @as(u32, group_count);

/// POEGG, the one register this model interprets.
pub const off_poegg: u32 = 0x00;

/// POEGG fields (HUM Ch 21.2.1 pp. 872-873).
pub const field = struct {
    pub const pidf: u32 = 0x0000_0001;
    pub const iocf: u32 = 0x0000_0002;
    pub const ostpf: u32 = 0x0000_0004;
    pub const ssf: u32 = 0x0000_0008;
    pub const pide: u32 = 0x0000_0010;
    pub const ioce: u32 = 0x0000_0020;
    pub const ostpe: u32 = 0x0000_0040;
    pub const st: u32 = 0x0001_0000;
    pub const inv: u32 = 0x1000_0000;
    /// Output-disable request flags that force GPT outputs high-impedance.
    pub const requests: u32 = pidf | iocf | ostpf | ssf;
    /// The three request flags only an external trigger source raises.
    pub const external: u32 = pidf | iocf | ostpf;
    /// Enable/polarity bits that can be modified only once after reset.
    pub const write_once: u32 = pide | ioce | ostpe | inv;
};

/// What asked for the shutoff.
pub const Source = enum {
    pin,
    output_short,
    oscillation_stop,

    pub fn mask(self: Source) u32 {
        return switch (self) {
            .pin => field.pidf,
            .output_short => field.iocf,
            .oscillation_stop => field.ostpf,
        };
    }
};

const shadow_words: usize = group_stride / 4;

/// One group: request flags, write-once enables, filtered GTETRGn pin input,
/// shadowed remainder, and run telemetry.
pub const Group = struct {
    requests: u32 = 0,
    others: u32 = 0,
    shadow: [shadow_words]u32 = @splat(0),
    pin_high: bool = false,
    asserts: u32 = 0,
    clears: u32 = 0,
    faked: u32 = 0,
    locked_writes: u32 = 0,
    shadow_writes: u32 = 0,

    pub fn disabled(self: *const Group) bool {
        return self.requests & field.requests != 0;
    }

    /// Filtered GTETRGn input status reflected in POEGGn.ST (bit 16), inverted
    /// when POEGGn.INV (bit 28) is set (HUM Ch 21.2.1 p 873).
    pub fn st(self: *const Group) bool {
        return self.pin_high != (self.others & field.inv != 0);
    }

    /// POEGG as firmware reads it: live flags, config bits, and read-only ST.
    pub fn poegg(self: *const Group) u32 {
        return self.requests | self.others | (if (self.st()) field.st else 0);
    }

    pub fn quiet(self: *const Group) bool {
        return self.asserts == 0 and self.clears == 0 and self.faked == 0 and self.locked_writes == 0;
    }

    fn settle(self: *Group, next: u32) void {
        const was = self.disabled();
        self.requests = next & field.requests;
        const now = self.disabled();
        if (!was and now) self.asserts +%= 1;
        if (was and !now) self.clears +%= 1;
    }
};

pub const Poeg = struct {
    groups: [group_count]Group = @splat(Group{}),

    pub fn init() Poeg {
        return .{};
    }

    pub fn quiet(self: *const Poeg) bool {
        for (&self.groups) |*group| {
            if (!group.quiet()) return false;
        }
        return true;
    }

    /// Update the raw GTETRGn pin level presented to POEGGn.ST.
    pub fn setPin(self: *Poeg, group: usize, high: bool) void {
        if (group >= group_count) return;
        self.groups[group].pin_high = high;
    }

    /// A trigger source raises its external fault latch on a group.
    pub fn trigger(self: *Poeg, group: usize, source: Source) void {
        if (group >= group_count) return;
        const unit = &self.groups[group];
        unit.settle(unit.requests | source.mask());
    }

    pub fn read(self: *Poeg, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        const group = offset / group_stride;
        if (group >= group_count) return 0;
        const unit = &self.groups[group];
        const inner = offset % group_stride;
        if (inner < 4) return part(unit.poegg(), inner, width);
        return part(unit.shadow[inner / 4], inner % 4, width);
    }

    pub fn write(self: *Poeg, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        const group = offset / group_stride;
        if (group >= group_count) return;
        const unit = &self.groups[group];
        const inner = offset % group_stride;
        if (inner < 4) {
            self.writePoegg(group, merge(unit.poegg(), inner, width, value));
            return;
        }
        const word = inner / 4;
        unit.shadow[word] = merge(unit.shadow[word], inner % 4, width, value);
        unit.shadow_writes +%= 1;
    }

    fn writePoegg(self: *Poeg, group: usize, candidate: u32) void {
        const unit = &self.groups[group];
        const wanted = candidate & field.external;
        const held = unit.requests & field.external;
        unit.faked +%= @popCount(wanted & ~held);
        const held_once = unit.others & field.write_once;
        const wanted_once = candidate & field.write_once;
        const refused_once = held_once & ~wanted_once;
        unit.locked_writes +%= @popCount(refused_once);
        unit.others = (candidate & ~(field.requests | field.st)) | refused_once;
        unit.settle((held & wanted) | (candidate & field.ssf));
    }

    pub fn block(self: *Poeg) periph.Block {
        return .{
            .name = "POEG",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

fn part(value: u32, byte_offset: u32, width: u3) u32 {
    if (width >= 4) return value;
    const shift: u5 = @intCast(byte_offset * 8);
    const shifted = value >> shift;
    return if (width == 1) shifted & 0xFF else shifted & 0xFFFF;
}

fn merge(current: u32, byte_offset: u32, width: u3, value: u32) u32 {
    if (width >= 4) return value;
    const shift: u5 = @intCast(byte_offset * 8);
    const bits: u32 = if (width == 1) 0xFF else 0xFFFF;
    const window: u32 = bits << shift;
    return (current & ~window) | ((value & bits) << shift);
}

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Poeg = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Poeg = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

fn groupAddress(group: usize) u32 {
    return win_base + @as(u32, @intCast(group)) * group_stride;
}

const poeg = @This();

const g0 = poeg.groupAddress(0);

const g1 = poeg.groupAddress(1);

fn test_unit() poeg.Poeg {
    return poeg.Poeg.init();
}

test "a fresh group drives its outputs with ST clear" {
    var block = test_unit();
    try std.testing.expectEqual(@as(u32, 0), block.read(g0, 4));
    try std.testing.expect(!block.groups[0].disabled());
    try std.testing.expect(block.quiet());
}

test "software stop sets SSF and disables outputs without asserting pin ST" {
    var block = test_unit();
    block.write(g0, 4, poeg.field.ssf);
    try std.testing.expectEqual(poeg.field.ssf, block.read(g0, 4));
    try std.testing.expect(block.groups[0].disabled());
    try std.testing.expectEqual(@as(u32, 1), block.groups[0].asserts);
}

test "clearing the software stop re-enables the outputs" {
    var block = test_unit();
    block.write(g0, 4, poeg.field.ssf);
    block.write(g0, 4, 0);
    try std.testing.expectEqual(@as(u32, 0), block.read(g0, 4));
    try std.testing.expect(!block.groups[0].disabled());
    try std.testing.expectEqual(@as(u32, 1), block.groups[0].clears);
}

test "ST is read-only filtered GTETRGn pin input and honors INV bit 28" {
    var block = test_unit();
    block.write(g0, 4, poeg.field.st);
    try std.testing.expectEqual(@as(u32, 0), block.read(g0, 4));
    try std.testing.expectEqual(@as(u32, 0), block.groups[0].asserts);

    block.setPin(0, true);
    try std.testing.expectEqual(poeg.field.st, block.read(g0, 4));
    try std.testing.expect(!block.groups[0].disabled());

    block.write(g0, 4, poeg.field.inv);
    try std.testing.expectEqual(poeg.field.inv, block.read(g0, 4));
    block.setPin(0, false);
    try std.testing.expectEqual(poeg.field.inv | poeg.field.st, block.read(g0, 4));
}

test "write-once enable bits PIDE, IOCE, OSTPE, and INV cannot be cleared once set" {
    var block = test_unit();
    const all_en = poeg.field.pide | poeg.field.ioce | poeg.field.ostpe | poeg.field.inv;
    try std.testing.expectEqual(@as(u32, 0x1000_0070), all_en);
    block.write(g0, 4, all_en);
    try std.testing.expectEqual(all_en | poeg.field.st, block.read(g0, 4));
    try std.testing.expectEqual(@as(u32, 0), block.groups[0].locked_writes);

    // RMW asserting SSF while preserving enables is not a refusal.
    block.write(g0, 4, all_en | poeg.field.ssf);
    try std.testing.expectEqual(@as(u32, 0), block.groups[0].locked_writes);

    // Attempting to clear PIDE, IOCE, OSTPE, INV is refused and counted.
    block.write(g0, 4, 0);
    try std.testing.expectEqual(all_en | poeg.field.st, block.read(g0, 4));
    try std.testing.expectEqual(@as(u32, 4), block.groups[0].locked_writes);
}

test "firmware cannot fake a pin-fault shutoff" {
    var block = test_unit();
    block.write(g0, 4, poeg.field.pidf);
    try std.testing.expectEqual(@as(u32, 0), block.read(g0, 4));
    try std.testing.expectEqual(@as(u32, 1), block.groups[0].faked);
    try std.testing.expectEqual(@as(u32, 0), block.groups[0].asserts);
}

test "all three external flags at once are all refused, and all counted" {
    var block = test_unit();
    block.write(g0, 4, poeg.field.external);
    try std.testing.expectEqual(@as(u32, 0), block.read(g0, 4));
    try std.testing.expectEqual(@as(u32, 3), block.groups[0].faked);
}

test "a trigger source raises a request without asserting pin ST" {
    var block = test_unit();
    block.trigger(0, .pin);
    try std.testing.expectEqual(poeg.field.pidf, block.read(g0, 4));
    try std.testing.expect(block.groups[0].disabled());
    try std.testing.expectEqual(@as(u32, 1), block.groups[0].asserts);
}

test "a latched trigger is cleared by writing zero to it" {
    var block = test_unit();
    block.trigger(0, .output_short);
    block.write(g0, 4, 0);
    try std.testing.expectEqual(@as(u32, 0), block.read(g0, 4));
    try std.testing.expectEqual(@as(u32, 1), block.groups[0].clears);
}

test "a latched trigger survives a write that only clears SSF" {
    var block = test_unit();
    block.trigger(0, .oscillation_stop);
    block.write(g0, 4, poeg.field.ostpf);
    try std.testing.expectEqual(poeg.field.ostpf, block.read(g0, 4));
    try std.testing.expectEqual(@as(u32, 0), block.groups[0].clears);
}

test "the outputs stay disabled while any one request is still up" {
    var block = test_unit();
    block.trigger(0, .pin);
    block.write(g0, 4, poeg.field.pidf | poeg.field.ssf);
    block.write(g0, 4, poeg.field.pidf);
    try std.testing.expect(block.groups[0].disabled());
    try std.testing.expectEqual(@as(u32, 1), block.groups[0].asserts);
    try std.testing.expectEqual(@as(u32, 0), block.groups[0].clears);
}

test "re-asserting a request already up is not a second shutoff" {
    var block = test_unit();
    block.write(g0, 4, poeg.field.ssf);
    block.write(g0, 4, poeg.field.ssf);
    try std.testing.expectEqual(@as(u32, 1), block.groups[0].asserts);
}

test "a byte store to the low byte asserts SSF" {
    var block = test_unit();
    block.write(g0, 1, poeg.field.ssf);
    try std.testing.expectEqual(poeg.field.ssf, block.read(g0, 4));
}

test "a byte store leaves the bytes it does not name alone" {
    var block = test_unit();
    block.write(g0 + 3, 1, 0xA5);
    block.write(g0, 1, poeg.field.ssf);
    try std.testing.expectEqual(@as(u32, 0xA5), block.read(g0 + 3, 1));
    try std.testing.expect(block.groups[0].disabled());
}

test "a halfword store to the ST half cannot disable the outputs" {
    var block = test_unit();
    block.write(g0 + 2, 2, 1);
    try std.testing.expect(!block.groups[0].disabled());
    try std.testing.expectEqual(@as(u32, 0), block.read(g0, 4));
}

test "a narrow read names one byte of POEGG" {
    var block = test_unit();
    block.setPin(0, true);
    block.write(g0, 4, poeg.field.ssf);
    try std.testing.expectEqual(poeg.field.ssf, block.read(g0, 1));
    try std.testing.expectEqual(@as(u32, 1), block.read(g0 + 2, 1));
}

test "groups are independent" {
    var block = test_unit();
    block.write(g1, 4, poeg.field.ssf);
    try std.testing.expect(block.groups[1].disabled());
    try std.testing.expect(!block.groups[0].disabled());
    try std.testing.expectEqual(@as(u32, 0), block.read(g0, 4));
}

test "an address past the last group answers nothing" {
    var block = test_unit();
    const past = poeg.win_base + poeg.win_span;
    block.write(past, 4, poeg.field.ssf);
    try std.testing.expectEqual(@as(u32, 0), block.read(past, 4));
    try std.testing.expect(block.quiet());
}

test "the rest of the group window is shadowed, not dropped" {
    var block = test_unit();
    block.write(g0 + 0x20, 4, 0xDEAD_BEEF);
    try std.testing.expectEqual(@as(u32, 0xDEAD_BEEF), block.read(g0 + 0x20, 4));
    try std.testing.expectEqual(@as(u32, 1), block.groups[0].shadow_writes);
}

test "a shadowed write is not a shutoff" {
    var block = test_unit();
    block.write(g0 + 0x20, 4, poeg.field.requests);
    try std.testing.expect(!block.groups[0].disabled());
    try std.testing.expect(block.quiet());
}

test "trigger declines a group that does not exist" {
    var block = test_unit();
    block.trigger(poeg.group_count, .pin);
    try std.testing.expect(block.quiet());
}

test "the block descriptor covers all four groups" {
    var block = test_unit();
    const descriptor = block.block();
    try std.testing.expectEqual(poeg.win_base, descriptor.base);
    try std.testing.expectEqual(@as(u32, 0x400), descriptor.size);
}

test "the descriptor thunks reach the same state as the methods" {
    var block = test_unit();
    const descriptor = block.block();
    descriptor.writeFn(descriptor.context, g0, 4, poeg.field.ssf);
    try std.testing.expectEqual(poeg.field.ssf, descriptor.readFn(descriptor.context, g0, 4));
}

test "a byte store to SSF keeps upper bits including INV and reflects ST" {
    var block = test_unit();
    block.write(g1, 4, 0x3000_0000);
    block.write(g1, 1, poeg.field.ssf);
    try std.testing.expectEqual(
        @as(u32, 0x3000_0008 | poeg.field.st),
        block.read(g1, 4),
    );
}
