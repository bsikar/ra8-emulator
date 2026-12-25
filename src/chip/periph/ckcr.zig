//! Peripheral clock source selects and SREQ -> SRDY handshake in SYSC.
//!
//!   SCICKCR    (+0x055)  SCI_B TCLK     (HUM Ch 9.2.54)
//!   USBCKCR    (+0x074)  USB-FS clock
//!   OCTACKCR   (+0x075)  Octal-SPI      (HUM Ch 9.2.45)
//!   CANFDCKCR  (+0x076)  CAN-FD         (HUM Ch 9.2.46)
//!   USB60CKCR  (+0x077)  USBHS 60 MHz
//!   ESWCKCR    (+0x0DB)  Ethernet switch core
//!   ESWPCKCR   (+0x0DC)  Ethernet PHY
//!
//! Common layout: SEL[3:0], SREQ (b6), SRDY (b7, read-only). Mapped as three
//! separate windows so neighboring registers stay unshadowed. SRDY follows SREQ
//! immediately (0->1->0) with no delay. Module-stop/power-domain preconditions
//! and derived clock rates are not modelled.
const std = @import("std");

const periph = @import("registry.zig");
const prcr = @import("prcr.zig");

const chip_root = @import("../root.zig");

/// One clock source select: where it answers and what to call it.
pub const Slot = struct {
    address: u32,
    name: []const u8,
};

/// Every select this model answers for, in address order.
pub const slots = [_]Slot{
    .{ .address = 0x4001_E055, .name = "SCICKCR" },
    .{ .address = 0x4001_E074, .name = "USBCKCR" },
    .{ .address = 0x4001_E075, .name = "OCTACKCR" },
    .{ .address = 0x4001_E076, .name = "CANFDCKCR" },
    .{ .address = 0x4001_E077, .name = "USB60CKCR" },
    .{ .address = 0x4001_E0DB, .name = "ESWCKCR" },
    .{ .address = 0x4001_E0DC, .name = "ESWPCKCR" },
};

/// A run of adjacent selects, which is what goes on the bus. The gaps
/// between the runs belong to other registers and are left alone.
pub const Window = struct {
    base: u32,
    span: u32,
};

pub const windows = [_]Window{
    .{ .base = 0x4001_E055, .span = 1 },
    .{ .base = 0x4001_E074, .span = 4 },
    .{ .base = 0x4001_E0DB, .span = 2 },
};

/// Which select answers at an address, if any.
pub fn indexOf(address: u32) ?usize {
    for (&slots, 0..) |one, index| {
        if (one.address == address) return index;
    }
    return null;
}

/// Common register layout shared by all seven clock-source selects.
pub const field = struct {
    /// SEL, bits 3:0: the source clock codepoint.
    pub const sel: u8 = 0x0F;
    /// SREQ, bit 6: ask for a switch.
    pub const sreq: u8 = 0x40;
    /// SRDY, bit 7: read-only, the branch is gated and switchable.
    const srdy: u8 = 0x80;
};

/// The group these sit behind: PRC0, the clock generation circuit.
pub const guard: u16 = prcr.group.cgc;

/// One clock source select: the retained bits, and what the handshake did.
pub const Select = struct {
    sel: u8 = 0,
    requested: bool = false,
    /// Times SREQ went up, which is one half-handshake each.
    requests: u32 = 0,
    /// Times SREQ came back down, which is the moment the new source runs.
    switches: u32 = 0,

    /// SRDY is not stored: it is what SREQ means right now.
    pub fn ready(self: *const Select) bool {
        return self.requested;
    }

    pub fn value(self: *const Select) u8 {
        var out = self.sel;
        if (self.requested) out |= field.sreq | field.srdy;
        return out;
    }

    /// SEL lands either way, which is what lets the driver write source and
    /// SREQ together in one store and then drop SREQ in the next.
    pub fn store(self: *Select, written: u8) void {
        const wants = written & field.sreq != 0;
        if (wants and !self.requested) self.requests +|= 1;
        if (!wants and self.requested) self.switches +|= 1;
        self.sel = written & field.sel;
        self.requested = wants;
    }
};

/// Every select as one model, with PRC0 asked before any store. The three
/// runs of adjacent registers go on the bus separately and share this.
pub const Ckcr = struct {
    /// The board's live protection model, not a copy of it.
    protection: *const prcr.Prcr,
    selects: [slots.len]Select = @splat(Select{}),
    /// Stores dropped because PRCR.PRC0 was locked.
    dropped_locked: u32 = 0,

    pub fn init(protection: *const prcr.Prcr) Ckcr {
        return .{ .protection = protection };
    }

    /// A run that never switched a branch has nothing to narrate.
    pub fn quiet(self: *const Ckcr) bool {
        if (self.dropped_locked != 0) return false;
        for (&self.selects) |*one| {
            if (one.requests != 0 or one.switches != 0) return false;
        }
        return true;
    }

    /// How many completed handshakes one select has behind it: SREQ up,
    /// SRDY read back, SREQ down. Callers that need to know whether a
    /// branch's clock was ever declared stable ask this rather than reading
    /// SEL, which says what was picked and not whether it settled.
    pub fn completed(self: *const Ckcr, address: u32) u32 {
        const index = indexOf(address) orelse return 0;
        return self.selects[index].switches;
    }

    pub fn read(self: *const Ckcr, address: u32, width: u3) u32 {
        if (width == 0) return 0;
        const index = indexOf(address) orelse return 0;
        return self.selects[index].value();
    }

    pub fn write(self: *Ckcr, address: u32, width: u3, value: u32) void {
        if (width == 0) return;
        const index = indexOf(address) orelse return;
        if (!self.protection.unlocked(guard)) {
            self.dropped_locked +|= 1;
            return;
        }
        self.selects[index].store(@truncate(value));
    }

    /// One bus entry per run of adjacent selects.
    pub fn block(self: *Ckcr, which: usize) periph.Block {
        return .{
            .name = "CKCR",
            .base = windows[which].base,
            .size = windows[which].span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Ckcr = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Ckcr = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const ckcr = @This();

const test_prcr = chip_root.periph.prcr;

/// A protection model with PRC0 already open, the state a driver reaches
/// through RA8_PROTECTED_WRITE before it touches any of these.
fn test_unlocked() test_prcr.Prcr {
    var t_guard = test_prcr.Prcr.init();
    t_guard.write(test_prcr.win_base, 2, test_prcr.key.value | test_prcr.group.cgc);
    return t_guard;
}

/// The select named, by the name the report uses.
fn at(name: []const u8) u32 {
    for (&ckcr.slots) |one| {
        if (std.mem.eql(u8, one.name, name)) return one.address;
    }
    unreachable;
}

fn slotOf(name: []const u8) usize {
    return ckcr.indexOf(at(name)).?;
}

test "SRDY reads zero until something asks for a switch" {
    var t_guard = test_unlocked();
    var unit = ckcr.Ckcr.init(&t_guard);
    try std.testing.expectEqual(@as(u32, 0), unit.read(at("USBCKCR"), 1));
    try std.testing.expect(unit.quiet());
}

test "SREQ brings SRDY up, which is the wait the driver spins on first" {
    var t_guard = test_unlocked();
    var unit = ckcr.Ckcr.init(&t_guard);
    unit.write(at("USB60CKCR"), 1, ckcr.field.sreq);
    const seen = unit.read(at("USB60CKCR"), 1);
    try std.testing.expect(seen & ckcr.field.srdy != 0);
    try std.testing.expect(seen & ckcr.field.sreq != 0);
}

test "dropping SREQ takes SRDY down, which is the second wait" {
    var t_guard = test_unlocked();
    var unit = ckcr.Ckcr.init(&t_guard);
    const port = at("USB60CKCR");
    unit.write(port, 1, ckcr.field.sreq);
    unit.write(port, 1, 5 | ckcr.field.sreq);
    unit.write(port, 1, 5);
    try std.testing.expectEqual(@as(u32, 5), unit.read(port, 1));
    try std.testing.expectEqual(@as(u32, 1), unit.selects[slotOf("USB60CKCR")].switches);
}

test "the source lands whether or not SREQ rides with it" {
    var t_guard = test_unlocked();
    var unit = ckcr.Ckcr.init(&t_guard);
    const slot = slotOf("USBCKCR");
    unit.write(at("USBCKCR"), 1, 3 | ckcr.field.sreq);
    try std.testing.expectEqual(@as(u8, 3), unit.selects[slot].sel);
    unit.write(at("USBCKCR"), 1, 3);
    try std.testing.expectEqual(@as(u8, 3), unit.selects[slot].sel);
}

test "SRDY is read only: a store cannot set it and a store cannot hold it up" {
    var t_guard = test_unlocked();
    var unit = ckcr.Ckcr.init(&t_guard);
    unit.write(at("OCTACKCR"), 1, ckcr.field.srdy);
    try std.testing.expectEqual(@as(u32, 0), unit.read(at("OCTACKCR"), 1));
}

test "the selects do not share a handshake" {
    var t_guard = test_unlocked();
    var unit = ckcr.Ckcr.init(&t_guard);
    unit.write(at("USBCKCR"), 1, ckcr.field.sreq);
    try std.testing.expectEqual(@as(u32, 0), unit.read(at("CANFDCKCR"), 1));
    try std.testing.expectEqual(@as(u32, 0), unit.read(at("SCICKCR"), 1));
    try std.testing.expectEqual(@as(u32, 0), unit.read(at("ESWPCKCR"), 1));
    try std.testing.expect(unit.read(at("USBCKCR"), 1) & ckcr.field.srdy != 0);
}

test "the SCI and Ethernet-switch branches take the same handshake" {
    var t_guard = test_unlocked();
    var unit = ckcr.Ckcr.init(&t_guard);
    for ([_][]const u8{ "SCICKCR", "ESWCKCR", "ESWPCKCR" }) |name| {
        const port = at(name);
        unit.write(port, 1, ckcr.field.sreq);
        try std.testing.expect(unit.read(port, 1) & ckcr.field.srdy != 0);
        unit.write(port, 1, 8 | ckcr.field.sreq);
        unit.write(port, 1, 8);
        try std.testing.expectEqual(@as(u32, 8), unit.read(port, 1));
        try std.testing.expectEqual(@as(u32, 1), unit.selects[slotOf(name)].switches);
    }
}

test "a store with PRC0 locked is eaten and the branch does not move" {
    var t_guard = test_prcr.Prcr.init();
    var unit = ckcr.Ckcr.init(&t_guard);
    unit.write(at("ESWCKCR"), 1, 5 | ckcr.field.sreq);
    try std.testing.expectEqual(@as(u32, 0), unit.read(at("ESWCKCR"), 1));
    try std.testing.expectEqual(@as(u32, 1), unit.dropped_locked);
}

test "the three runs of adjacent selects are three bus entries" {
    var t_guard = test_unlocked();
    var unit = ckcr.Ckcr.init(&t_guard);
    var covered: usize = 0;
    for (0..ckcr.windows.len) |which| {
        const entry = unit.block(which);
        covered += entry.size;
        for (&ckcr.slots) |one| {
            if (one.address >= entry.base and one.address < entry.base + entry.size) continue;
        }
    }
    try std.testing.expectEqual(ckcr.slots.len, covered);
    for (&ckcr.slots) |one| {
        try std.testing.expect(ckcr.indexOf(one.address) != null);
    }
    try std.testing.expect(ckcr.indexOf(0x4001_E056) == null);
}

test "a run that switched nothing stays out of the report" {
    var t_guard = test_unlocked();
    var unit = ckcr.Ckcr.init(&t_guard);
    _ = unit.read(at("SCICKCR"), 1);
    try std.testing.expect(unit.quiet());
    unit.write(at("SCICKCR"), 1, ckcr.field.sreq);
    try std.testing.expect(!unit.quiet());
}

test "ckcr guards width zero for both locked and unlocked stores without flipping quiet" {
    var locked_guard = test_prcr.Prcr.init();
    var locked = ckcr.Ckcr.init(&locked_guard);
    locked.write(at("USBCKCR"), 0, 3 | ckcr.field.sreq);
    try std.testing.expect(locked.quiet());
    try std.testing.expectEqual(@as(u32, 0), locked.dropped_locked);

    var open_guard = test_unlocked();
    var unit = ckcr.Ckcr.init(&open_guard);
    unit.write(at("USBCKCR"), 0, 5 | ckcr.field.sreq);
    try std.testing.expect(unit.quiet());
    unit.write(at("USBCKCR"), 1, 5 | ckcr.field.sreq);
    try std.testing.expectEqual(@as(u32, 0), unit.read(at("USBCKCR"), 0));
}

test "ckcr blocks expose peekFn and completed tracks handshakes per select" {
    var open_guard = test_unlocked();
    var unit = ckcr.Ckcr.init(&open_guard);
    const blk = unit.block(1);
    const peek = blk.peekFn orelse return error.MissingPeek;
    const addr = at("OCTACKCR");

    blk.writeFn(blk.context, addr, 1, 4 | ckcr.field.sreq);
    try std.testing.expectEqual(@as(u32, 4 | ckcr.field.sreq | ckcr.field.srdy), peek(blk.context, addr, 1));
    try std.testing.expectEqual(@as(u32, 0), unit.completed(addr));
    blk.writeFn(blk.context, addr, 1, 4);
    try std.testing.expectEqual(@as(u32, 1), unit.completed(addr));
    try std.testing.expectEqual(@as(u32, 0), unit.completed(0x4001_E000));
}

test "ckcr saturates requests, switches, and dropped_locked counters near maxInt" {
    var open_guard = test_unlocked();
    var unit = ckcr.Ckcr.init(&open_guard);
    const slot = slotOf("SCICKCR");
    unit.selects[slot].requests = std.math.maxInt(u32);
    unit.selects[slot].switches = std.math.maxInt(u32);
    unit.write(at("SCICKCR"), 1, 2 | ckcr.field.sreq);
    unit.write(at("SCICKCR"), 1, 2);
    try std.testing.expectEqual(std.math.maxInt(u32), unit.selects[slot].requests);
    try std.testing.expectEqual(std.math.maxInt(u32), unit.selects[slot].switches);
    try std.testing.expect(!unit.quiet());

    var locked_guard = test_prcr.Prcr.init();
    var locked = ckcr.Ckcr.init(&locked_guard);
    locked.dropped_locked = std.math.maxInt(u32);
    locked.write(at("SCICKCR"), 1, 2);
    try std.testing.expectEqual(std.math.maxInt(u32), locked.dropped_locked);
    try std.testing.expect(!locked.quiet());
}
