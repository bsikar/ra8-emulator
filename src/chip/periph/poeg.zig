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

pub fn groupAddress(group: usize) u32 {
    return win_base + @as(u32, @intCast(group)) * group_stride;
}
