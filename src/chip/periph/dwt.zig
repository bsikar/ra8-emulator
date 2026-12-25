//! The DWT comparators as firmware programs them: DWT_COMPn and
//! DWT_FUNCTIONn, from 0xE000_1020 in steps of 16 bytes (DDI0553, DWT).
//! Comparators only match while DEMCR.TRCENA is set; DWT_CTRL and DWT_CYCCNT
//! belong to src/chip/periph/clocks.zig.
//!
//! FUNCTION.ID is read-only and says which MATCH kinds a comparator takes.
//! DDI0553B.y D1.2.64 lists the legal encodings. Comparator 0 must take
//! Cycle Counter when the cycle counter exists, which clocks.zig models, and
//! can never be the limit of a pair, so it reads 0b01011. The others read
//! 0b11010: they also take Instruction Address Limit and Data Address
//! Limit, which pair comparator n with comparator n-1 as an inclusive
//! range (E2.1.107 and E2.1.110). A range match is reported on comparator
//! n-1: its MATCHED is set and its ACTION applies.
//!
//! Data Value (0b1000, 0b1001 writes, 0b1010 reads) compares the value
//! a store writes with DWT_COMPn, masked by DWT_VMASKn, in the byte lanes
//! DATAVSIZE picks (E2.1.109). Linked Data Value (0b1011) also needs
//! comparator n-1 to match the access's address. Only the odd comparators
//! take the value kinds (ID 0b11110); comparator 0 never links. Loads
//! and stores both carry their value to the DWT.
//!
//! DWT_CTRL.NUMCOMP [31:28] says how many comparators the core has, and is
//! read-only. Comparators past NUMCOMP read as zero and ignore writes.
const std = @import("std");

const cpuid = @import("cpuid.zig");

const chip_root = @import("../root.zig");

/// Which side of an access a comparator or a watch matches.
pub const Access = enum { read, write };

pub const base: u32 = 0xE000_1000;

pub const offsets = struct {
    pub const comp0: u32 = 0x020;
    pub const function0: u32 = 0x028;
    /// DWT_CYCCNT, which clocks.zig counts; a Cycle Counter comparator
    /// watches it.
    pub const cyccnt: u32 = 0x004;
    pub const vmask0: u32 = 0x02C;
    pub const stride: u32 = 0x010;
};

pub const limits = struct {
    /// Comparators modelled on each core.
    pub const comparators: usize = 8;
    /// One past the last comparator register, from `base`.
    pub const end: u32 = offsets.comp0 + comparators * offsets.stride;
};

/// DWT_CTRL fields the debug model owns. The rest belongs to clocks.zig.
pub const ctrl_bits = struct {
    pub const numcomp_shift: u5 = 28;
    pub const numcomp_mask: u32 = 0xF << numcomp_shift;
};

/// The comparators the core a CPUID word names has: 4 on a Cortex-M33
/// or Cortex-M55, 8 on the Cortex-M85 and anything unrecognised.
pub fn numcompOf(identity: u32) u4 {
    return switch (cpuid.part(identity)) {
        cpuid.partno.cortex_m33, cpuid.partno.cortex_m55 => 4,
        else => limits.comparators,
    };
}

/// DWT_CTRL at reset for an explicit comparator count.
pub fn ctrlValue(numcomp: u4) u32 {
    return @as(u32, numcomp) << ctrl_bits.numcomp_shift;
}

/// DWT_CTRL readback preserving read-only `numcomp` over `value`.
pub fn ctrlWordFor(numcomp: u4, value: u32) u32 {
    return (value & ~ctrl_bits.numcomp_mask) | ctrlValue(numcomp);
}

/// DWT_CTRL at reset for that core: NUMCOMP, with every other bit clear.
pub fn ctrlReset(identity: u32) u32 {
    return ctrlValue(numcompOf(identity));
}

/// DWT_FUNCTION.MATCH values this model compares.
pub const match = struct {
    pub const disabled: u32 = 0b0000;
    pub const cycle_counter: u32 = 0b0001;
    pub const instruction: u32 = 0b0010;
    pub const data: u32 = 0b0100;
    pub const data_write: u32 = 0b0101;
    const data_read: u32 = 0b0110;
    const instruction_limit: u32 = 0b0011;
    const data_limit: u32 = 0b0111;
    const data_value: u32 = 0b1000;
    const data_value_write: u32 = 0b1001;
    pub const data_value_read: u32 = 0b1010;
    const linked_data_value: u32 = 0b1011;
};

pub const function_bits = struct {
    pub const match_mask: u32 = 0xF;
    pub const action_shift: u5 = 4;
    const action_mask: u32 = 0x3;
    /// ACTION: generate a debug event, which halts the core.
    pub const action_debug: u32 = 0b01;
    pub const size_shift: u5 = 10;
    pub const size_mask: u32 = 0x3;
    pub const matched: u32 = 1 << 24;
    /// MATCH, ACTION and DATAVSIZE; everything else is read-only.
    pub const writable: u32 = 0xC3F;
    pub const id_shift: u5 = 27;
};

/// DWT_FUNCTION.ID values (DDI0553B.y D1.2.64).
pub const id = struct {
    /// Cycle Counter, Instruction Address, Data Address, Data Address With Value.
    const cycles_instruction_data: u32 = 0b01011;
    /// Instruction Address and its Limit, Data Address and its Limit, Data
    /// Address With Value.
    const instruction_data_limits: u32 = 0b11010;
    /// All of the above plus Data Value and Linked Data Value.
    const instruction_data_values: u32 = 0b11110;
    /// ID<2>: the comparator takes Data Value and Linked Data Value.
    const value_bit: u32 = 1 << 2;

    /// The ID comparator `index` reads. Comparator 0 never links and Arm
    /// recommends the odd comparators link, so only those take values.
    pub fn of(index: usize) u32 {
        if (index == 0) return cycles_instruction_data;
        return if (index % 2 == 1) instruction_data_values else instruction_data_limits;
    }

    /// Whether comparator `index` takes the Data Value kinds.
    fn takesValues(index: usize) bool {
        return of(index) & value_bit != 0;
    }
};

pub const Dwt = struct {
    comps: [limits.comparators]u32 = @splat(0),
    functions: [limits.comparators]u32 = @splat(0),
    vmasks: [limits.comparators]u32 = @splat(0),
    /// DWT_CTRL.NUMCOMP: the comparators this core has. Those past it are
    /// absent, so they read as zero, ignore writes and never match.
    numcomp: u4 = limits.comparators,
    /// A register changed since memory last showed the register file.
    changed: bool = false,
    /// DEMCR.TRCENA: with it clear the DWT is off and nothing matches.
    trcena: bool = false,
    /// DWT_CYCCNT as the last cycle check saw it, and whether that sighting
    /// is current. Every count between two sightings is checked, so a stale
    /// one would sweep a range the counter never crossed.
    cycles_seen: u32 = 0,
    cycles_primed: bool = false,

    /// The register at `offset` from `base`, without a read's side
    /// effects, or null when the offset is not a comparator register.
    pub fn peek(self: *const Dwt, offset: u32) ?u32 {
        const slot = Slot.of(offset) orelse return null;
        if (slot.index >= self.numcomp) return 0;
        return switch (slot.register) {
            .comp => self.comps[slot.index],
            .function => self.functions[slot.index] | id.of(slot.index) << function_bits.id_shift,
            .vmask => if (id.takesValues(slot.index) and
                isDataValue(self.code(slot.index))) self.vmasks[slot.index] else 0,
        };
    }

    /// Write the register at `offset`. False when it is not one of the
    /// comparator registers, so the caller can treat it as unclaimed.
    pub fn write(self: *Dwt, offset: u32, value: u32) bool {
        const slot = Slot.of(offset) orelse return false;
        if (slot.index >= self.numcomp) return true;
        switch (slot.register) {
            .comp => self.comps[slot.index] = value,
            .function => {
                const kept = self.functions[slot.index] & function_bits.matched;
                self.functions[slot.index] = kept | (value & function_bits.writable);
            },
            .vmask => self.vmasks[slot.index] = value,
        }
        self.changed = true;
        return true;
    }

    /// A DWT_CTRL word as a read sees it: NUMCOMP is read-only, so a store
    /// keeps every other bit and NUMCOMP stays this core's count.
    pub fn ctrlWord(self: *const Dwt, value: u32) u32 {
        return (value & ~ctrl_bits.numcomp_mask) | @as(u32, self.numcomp) << ctrl_bits.numcomp_shift;
    }

    /// Clear MATCHED after firmware reads an active comparator FUNCTION register.
    pub fn loaded(self: *Dwt, offset: u32) void {
        const slot = Slot.of(offset) orelse return;
        if (slot.index >= self.numcomp or slot.register != .function) return;
        if (self.functions[slot.index] & function_bits.matched == 0) return;
        self.functions[slot.index] &= ~function_bits.matched;
        self.changed = true;
    }

    /// The halting comparator an instruction fetch at `pc` matches.
    pub fn matchesPc(self: *Dwt, pc: u32) ?usize {
        var found: [1]usize = undefined;
        return if (self.accessAll(pc & ~@as(u32, 1), 2, null, null, &found) > 0) found[0] else null;
    }

    /// Whether comparator 0 is a live Cycle Counter comparator. Only it can
    /// be one (DDI0553B.y D1.2.64; M85 TRM 101924, DWT comparators).
    pub fn watchesCycles(self: *const Dwt) bool {
        return self.trcena and self.numcomp > 0 and self.code(0) == match.cycle_counter;
    }

    /// DWT_CYCCNT was written directly with `value`. MATCH 0b0001 checks
    /// the comparator each time DWT_CYCCNT is written, directly or not.
    pub fn cycleWritten(self: *Dwt, value: u32) ?usize {
        self.cycles_seen = value;
        self.cycles_primed = true;
        if (!self.watchesCycles() or value != self.comps[0]) return null;
        return self.cycleMatch();
    }

    /// DWT_CYCCNT reads `now` after counting on its own. Each increment is
    /// checked, so a stretch that counted past the comparator value still
    /// matches it. The first sighting only primes.
    pub fn cycleCounted(self: *Dwt, now: u32) ?usize {
        const before = self.cycles_seen;
        const primed = self.cycles_primed;
        self.cycles_seen = now;
        self.cycles_primed = true;
        if (!primed or !self.watchesCycles() or now == before) return null;
        const reach = self.comps[0] -% before;
        if (reach == 0 or reach > now -% before) return null;
        return self.cycleMatch();
    }

    fn cycleMatch(self: *Dwt) ?usize {
        self.functions[0] |= function_bits.matched;
        self.changed = true;
        const action = (self.functions[0] >> function_bits.action_shift) & function_bits.action_mask;
        return if (action == function_bits.action_debug) 0 else null;
    }

    /// Every halting comparator an access matches, in comparator order,
    /// filling `into`. Every comparator it matches has MATCHED set,
    /// halting or not; `value` is what the access moved, when known,
    /// without which no Data Value comparator matches.
    pub fn accessAll(self: *Dwt, address: u32, width: u32, kind: ?Access, value: ?u32, into: []usize) usize {
        if (!self.trcena) return 0;
        var found: usize = 0;
        const active: usize = @min(self.numcomp, @as(u4, limits.comparators));
        for (0..active) |index| {
            const owner = self.reporter(index, address, width, kind, value) orelse continue;
            self.functions[owner] |= function_bits.matched;
            self.changed = true;
            const action = self.functions[owner] >> function_bits.action_shift & function_bits.action_mask;
            if (action != function_bits.action_debug) continue;
            if (found < into.len) {
                into[found] = owner;
                found += 1;
            }
        }
        return found;
    }

    /// The comparator that reports a match made by comparator `index`: itself,
    /// or the lower half of a range when `index` is its limit. Null when
    /// `index` makes no match. A comparator that a limit pairs with matches
    /// only as part of that range.
    fn reporter(self: *const Dwt, index: usize, address: u32, width: u32, kind: ?Access, value: ?u32) ?usize {
        if (isDataValue(self.code(index))) {
            const seen = kind orelse return null;
            return if (self.valueMatches(index, address, width, seen, value orelse return null)) index else null;
        }
        const limit = if (kind == null) match.instruction_limit else match.data_limit;
        if (self.code(index) == limit) return self.rangeLower(index, address, width, kind);
        if (index + 1 < @min(self.numcomp, limits.comparators) and self.code(index + 1) == limit) return null;
        if (!covers(self.functions[index], kind)) return null;
        if (!overlaps(self.comps[index], self.functions[index], address, width)) return null;
        return index;
    }

    /// Comparator `index - 1` when the access falls in the inclusive range
    /// from its address up to comparator `index`'s, which is a limit.
    fn rangeLower(self: *const Dwt, index: usize, address: u32, width: u32, kind: ?Access) ?usize {
        if (index == 0 or width == 0) return null;
        const lower = index - 1;
        const code_lower = self.code(lower);
        const paired = if (kind == null) code_lower == match.instruction else isDataAddress(code_lower);
        if (!paired or !covers(self.functions[lower], kind)) return null;
        const start = self.comps[lower] & ~(width - 1);
        if (address < start or address > self.comps[index]) return null;
        return lower;
    }

    /// DWT_DataValueMatch (E2.1.109): the bytes of `value` that DATAVSIZE
    /// and the access select, after VMASK, against the same lanes of
    /// DWT_COMPn. A Linked Data Value comparator also needs comparator n-1,
    /// a Data Address comparator of the same DATAVSIZE, to match the access,
    /// and takes its read or write filter and byte lanes from it.
    fn valueMatches(self: *const Dwt, index: usize, address: u32, width: u32, kind: Access, value: u32) bool {
        if (!id.takesValues(index) or width > 4) return false;
        const code_now = self.code(index);
        if (code_now == match.data_value_write and kind != .write) return false;
        if (code_now == match.data_value_read and kind != .read) return false;
        const vsize = sizeOf(self.functions[index]);
        if (vsize > width) return false;
        const lanes: u32 = if (code_now == match.linked_data_value)
            self.linkedMatchLanes(index, vsize, address, width, kind) orelse return false
        else
            (@as(u32, 1) << @intCast(width)) - 1;
        return matchValueLanes(value & ~self.vmasks[index], self.comps[index], lanes, vsize);
    }
    fn linkedMatchLanes(self: *const Dwt, index: usize, vsize: u32, address: u32, width: u32, kind: Access) ?u32 {
        if (index == 0) return null;
        const lower = index - 1;
        if (!isDataAddress(self.code(lower)) or !covers(self.functions[lower], kind)) return null;
        if (sizeOf(self.functions[lower]) != vsize) return null;
        if (!overlaps(self.comps[lower], self.functions[lower], address, width)) return null;
        return linkedLanes(vsize, width, self.comps[lower]);
    }
    fn matchValueLanes(masked: u32, comp: u32, lanes: u32, vsize: u32) bool {
        var equal: [4]bool = undefined;
        for (&equal, 0..) |*lane, n| {
            const shift: u5 = @intCast(n * 8);
            const used = lanes >> @intCast(n) & 1 != 0;
            lane.* = used and (masked >> shift) & 0xFF == (comp >> shift) & 0xFF;
        }
        return switch (vsize) {
            1 => equal[0] or equal[1] or equal[2] or equal[3],
            2 => (equal[3] and equal[2]) or (equal[1] and equal[0]),
            else => equal[0] and equal[1] and equal[2] and equal[3],
        };
    }
    fn code(self: *const Dwt, index: usize) u32 {
        return self.functions[index] & function_bits.match_mask;
    }
};
/// DATAVSIZE in bytes.
fn sizeOf(function: u32) u32 {
    return @as(u32, 1) << @intCast((function >> function_bits.size_shift) & function_bits.size_mask);
}
/// The byte lanes a Linked Data Value comparator looks at, picked by the
/// low bits of the linked address (the byte_mask cases of E2.1.109). Null
/// when DATAVSIZE is wider than the access.
fn linkedLanes(vsize: u32, width: u32, linked_address: u32) ?u32 {
    const low: u5 = @intCast(linked_address & 0b11);
    return switch (vsize * 8 + width) {
        1 * 8 + 1 => 0b0001,
        1 * 8 + 2 => @as(u32, 1) << (low & 1),
        1 * 8 + 4 => @as(u32, 1) << low,
        2 * 8 + 2 => 0b0011,
        2 * 8 + 4 => @as(u32, 0b11) << (low & 0b10),
        4 * 8 + 4 => 0b1111,
        else => null,
    };
}
/// MATCH 0b10xx: Data Value, its read and write forms, and Linked Data Value.
fn isDataValue(code: u32) bool {
    return code >> 2 == 0b10;
}
fn isDataAddress(code: u32) bool {
    return code == match.data or code == match.data_write or code == match.data_read;
}
const Register = enum { comp, function, vmask };
const Slot = struct {
    index: usize,
    register: Register,

    fn of(offset: u32) ?Slot {
        if (offset < offsets.comp0 or offset >= limits.end) return null;
        const from = offset - offsets.comp0;
        const register: Register = switch (from % offsets.stride) {
            0 => .comp,
            offsets.function0 - offsets.comp0 => .function,
            offsets.vmask0 - offsets.comp0 => .vmask,
            else => return null,
        };
        return .{ .index = from / offsets.stride, .register = register };
    }
};

/// Whether a comparator set up as `function` looks at this kind of
/// access; a null kind is an instruction fetch.
fn covers(function: u32, kind: ?Access) bool {
    const code = function & function_bits.match_mask;
    const seen = kind orelse return code == match.instruction;
    return switch (seen) {
        .read => code == match.data or code == match.data_read,
        .write => code == match.data or code == match.data_write,
    };
}

/// Whether `width` bytes at `address` touch the bytes the comparator
/// covers: DATAVSIZE gives the size, and the address is aligned to it.
fn overlaps(comp: u32, function: u32, address: u32, width: u32) bool {
    if (width == 0) return false;
    const size = @as(u32, 1) << @intCast((function >> function_bits.size_shift) & function_bits.size_mask);
    const start: u64 = comp & ~(size - 1);
    return @as(u64, address) < start + size and start < @as(u64, address) + width;
}

test "only the comparator registers are claimed, not CTRL or CYCCNT" {
    var unit = dwt.Dwt{};
    try std.testing.expect(!unit.write(0x000, 1));
    try std.testing.expect(!unit.write(0x004, 1));
    try std.testing.expect(!unit.write(dwt.offsets.comp0 + 4, 1));
    try std.testing.expect(!unit.write(dwt.limits.end, 1));
    try std.testing.expect(unit.write(dwt.offsets.comp0 + dwt.offsets.stride, 0x2000_0040));
    try std.testing.expectEqual(@as(?u32, 0x2000_0040), unit.peek(dwt.offsets.comp0 + dwt.offsets.stride));
}

test "FUNCTION keeps MATCH, ACTION and DATAVSIZE and drops read-only bits" {
    var unit = dwt.Dwt{};
    try std.testing.expect(unit.write(test_function(0), 0xFFFF_FFFF));
    const id0 = dwt.id.cycles_instruction_data << dwt.function_bits.id_shift;
    try std.testing.expectEqual(@as(?u32, id0 | dwt.function_bits.writable), unit.peek(test_function(0)));
}

test "a halting data write comparator matches a store and sets MATCHED" {
    var unit = dwt.Dwt{ .trcena = true };
    var matched: [dwt.limits.comparators]usize = undefined;
    _ = unit.write(dwt.offsets.comp0, 0x2000_1000);
    _ = unit.write(test_function(0), dwt.match.data_write | halts | word_size);
    try std.testing.expectEqual(@as(usize, 0), unit.accessAll(0x2000_1000, 4, .read, null, &matched));
    try std.testing.expectEqual(@as(usize, 0), unit.accessAll(0x2000_1004, 4, .write, null, &matched));
    try std.testing.expectEqual(@as(usize, 1), unit.accessAll(0x2000_1002, 1, .write, null, &matched));
    try std.testing.expectEqual(@as(usize, 0), matched[0]);
    try std.testing.expect(unit.peek(test_function(0)).? & dwt.function_bits.matched != 0);
}

test "a trigger-only comparator sets MATCHED without halting, and a read clears it" {
    var unit = dwt.Dwt{ .trcena = true };
    var matched: [dwt.limits.comparators]usize = undefined;
    _ = unit.write(dwt.offsets.comp0, 0x2000_1000);
    _ = unit.write(test_function(0), dwt.match.data | word_size);
    try std.testing.expectEqual(@as(usize, 0), unit.accessAll(0x2000_1000, 4, .read, null, &matched));
    try std.testing.expect(unit.peek(test_function(0)).? & dwt.function_bits.matched != 0);
    unit.loaded(test_function(0));
    try std.testing.expectEqual(@as(u32, 0), unit.peek(test_function(0)).? & dwt.function_bits.matched);
}

test "an instruction address comparator matches the fetch, Thumb bit or not" {
    var unit = dwt.Dwt{ .trcena = true };
    _ = unit.write(dwt.offsets.comp0, 0x0000_0200);
    _ = unit.write(test_function(0), dwt.match.instruction | halts | (1 << dwt.function_bits.size_shift));
    try std.testing.expectEqual(@as(?usize, null), unit.matchesPc(0x202));
    try std.testing.expectEqual(@as(?usize, 0), unit.matchesPc(0x201));
}

test "with DEMCR.TRCENA clear nothing matches and MATCHED stays clear" {
    var unit = dwt.Dwt{};
    var matched: [dwt.limits.comparators]usize = undefined;
    _ = unit.write(dwt.offsets.comp0, 0x2000_1000);
    _ = unit.write(test_function(0), dwt.match.data | halts | word_size);
    _ = unit.write(dwt.offsets.comp0 + dwt.offsets.stride, 0x0000_0200);
    _ = unit.write(test_function(1), dwt.match.instruction | halts | (1 << dwt.function_bits.size_shift));
    try std.testing.expectEqual(@as(usize, 0), unit.accessAll(0x2000_1000, 4, .write, null, &matched));
    try std.testing.expectEqual(@as(?usize, null), unit.matchesPc(0x200));
    try std.testing.expectEqual(@as(u32, 0), unit.peek(test_function(0)).? & dwt.function_bits.matched);
    unit.trcena = true;
    try std.testing.expectEqual(@as(usize, 1), unit.accessAll(0x2000_1000, 4, .write, null, &matched));
    try std.testing.expectEqual(@as(usize, 0), matched[0]);
    try std.testing.expectEqual(@as(?usize, 1), unit.matchesPc(0x200));
}

test "FUNCTION.ID is read-only: comparator 0 adds Cycle Counter, odd comparators take values" {
    var unit = dwt.Dwt{};
    const shift = dwt.function_bits.id_shift;
    try std.testing.expectEqual(@as(?u32, dwt.id.cycles_instruction_data << shift), unit.peek(test_function(0)));
    for (1..dwt.limits.comparators) |n| {
        const expected = if (n % 2 == 1) dwt.id.instruction_data_values else dwt.id.instruction_data_limits;
        try std.testing.expectEqual(@as(?u32, expected << shift), unit.peek(test_function(@intCast(n))));
    }
    _ = unit.write(test_function(1), 0);
    try std.testing.expectEqual(@as(?u32, dwt.id.instruction_data_values << shift), unit.peek(test_function(1)));
}

const one_byte: u32 = 0;

const halfword: u32 = 1 << dwt.function_bits.size_shift;

fn arm(unit: *dwt.Dwt, n: u32, comp: u32, function_value: u32) void {
    _ = unit.write(dwt.offsets.comp0 + n * dwt.offsets.stride, comp);
    _ = unit.write(test_function(n), function_value);
}

test "an Instruction Address Limit makes an inclusive range reported on the lower comparator" {
    var unit = dwt.Dwt{ .trcena = true };
    arm(&unit, 0, 0x100, dwt.match.instruction | halts | halfword);
    arm(&unit, 1, 0x10E, dwt.match.instruction_limit | halfword);
    try std.testing.expectEqual(@as(?usize, 0), unit.matchesPc(0x100));
    try std.testing.expectEqual(@as(?usize, 0), unit.matchesPc(0x108));
    try std.testing.expectEqual(@as(?usize, 0), unit.matchesPc(0x10F));
    try std.testing.expectEqual(@as(?usize, null), unit.matchesPc(0x110));
    try std.testing.expectEqual(@as(?usize, null), unit.matchesPc(0x0FE));
    try std.testing.expect(unit.peek(test_function(0)).? & dwt.function_bits.matched != 0);
    try std.testing.expectEqual(@as(u32, 0), unit.peek(test_function(1)).? & dwt.function_bits.matched);
}

test "a Data Address Limit range keeps the lower comparator's read or write filter" {
    var unit = dwt.Dwt{ .trcena = true };
    var matched: [dwt.limits.comparators]usize = undefined;
    arm(&unit, 2, 0x2000_0000, dwt.match.data_write | halts | one_byte);
    arm(&unit, 3, 0x2000_00FF, dwt.match.data_limit | one_byte);
    try std.testing.expectEqual(@as(usize, 1), unit.accessAll(0x2000_0080, 4, .write, null, &matched));
    try std.testing.expectEqual(@as(usize, 2), matched[0]);
    try std.testing.expectEqual(@as(usize, 1), unit.accessAll(0x2000_00FF, 1, .write, null, &matched));
    try std.testing.expectEqual(@as(usize, 2), matched[0]);
    try std.testing.expectEqual(@as(usize, 0), unit.accessAll(0x2000_0080, 4, .read, null, &matched));
    try std.testing.expectEqual(@as(usize, 0), unit.accessAll(0x2000_0100, 4, .write, null, &matched));
    try std.testing.expectEqual(@as(?usize, null), unit.matchesPc(0x2000_0080));
}

test "a limit with nothing to pair with matches nothing" {
    var unit = dwt.Dwt{ .trcena = true };
    var matched: [dwt.limits.comparators]usize = undefined;
    arm(&unit, 0, 0x2000_00FF, dwt.match.data_limit | halts);
    arm(&unit, 2, 0x300, dwt.match.instruction_limit | halts | halfword);
    try std.testing.expectEqual(@as(usize, 0), unit.accessAll(0x2000_0000, 4, .write, null, &matched));
    try std.testing.expectEqual(@as(?usize, null), unit.matchesPc(0x200));
    try std.testing.expectEqual(@as(?usize, null), unit.matchesPc(0x300));
}

fn test_vmask(n: u32) u32 {
    return dwt.offsets.vmask0 + n * dwt.offsets.stride;
}

test "a Data Value comparator matches a store of its value, in the lanes DATAVSIZE picks" {
    var unit = dwt.Dwt{ .trcena = true };
    var matched: [dwt.limits.comparators]usize = undefined;
    arm(&unit, 1, 0xCAFE_F00D, dwt.match.data_value_write | halts | word_size);
    try std.testing.expectEqual(@as(usize, 1), unit.accessAll(0x2000_0010, 4, .write, 0xCAFE_F00D, &matched));
    try std.testing.expectEqual(@as(usize, 1), matched[0]);
    try std.testing.expectEqual(@as(usize, 0), unit.accessAll(0x2000_0010, 4, .write, 0xCAFE_F00E, &matched));
    try std.testing.expectEqual(@as(usize, 0), unit.accessAll(0x2000_0010, 4, .read, 0xCAFE_F00D, &matched));
    try std.testing.expectEqual(@as(usize, 0), unit.accessAll(0x2000_0010, 4, .write, null, &matched));
    try std.testing.expectEqual(@as(usize, 0), unit.accessAll(0x2000_0010, 2, .write, 0xF00D, &matched));
    try std.testing.expect(unit.peek(test_function(1)).? & dwt.function_bits.matched != 0);
}

test "a byte Data Value comparator matches any byte lane the access carries" {
    var unit = dwt.Dwt{ .trcena = true };
    var matched: [dwt.limits.comparators]usize = undefined;
    arm(&unit, 3, 0x5A5A_5A5A, dwt.match.data_value | halts | one_byte);
    try std.testing.expectEqual(@as(usize, 1), unit.accessAll(0x2000_0000, 1, .write, 0x5A, &matched));
    try std.testing.expectEqual(@as(usize, 3), matched[0]);
    try std.testing.expectEqual(@as(usize, 1), unit.accessAll(0x2000_0000, 4, .write, 0x0000_5A00, &matched));
    try std.testing.expectEqual(@as(usize, 3), matched[0]);
    try std.testing.expectEqual(@as(usize, 0), unit.accessAll(0x2000_0000, 1, .write, 0x5A00, &matched));
}

test "DWT_VMASK masks bits out of the value compare and reads zero for other MATCH kinds" {
    var unit = dwt.Dwt{ .trcena = true };
    var matched: [dwt.limits.comparators]usize = undefined;
    arm(&unit, 5, 0x0000_1200, dwt.match.data_value | halts | word_size);
    try std.testing.expect(unit.write(test_vmask(5), 0x0000_00FF));
    try std.testing.expectEqual(@as(?u32, 0xFF), unit.peek(test_vmask(5)));
    try std.testing.expectEqual(@as(usize, 1), unit.accessAll(0x2000_0000, 4, .write, 0x0000_12AB, &matched));
    try std.testing.expectEqual(@as(usize, 5), matched[0]);
    try std.testing.expectEqual(@as(usize, 0), unit.accessAll(0x2000_0000, 4, .write, 0x0000_13AB, &matched));
    _ = unit.write(test_function(5), dwt.match.data | word_size);
    try std.testing.expectEqual(@as(?u32, 0), unit.peek(test_vmask(5)));
}

test "an even comparator does not take the value kinds" {
    var unit = dwt.Dwt{ .trcena = true };
    var matched: [dwt.limits.comparators]usize = undefined;
    arm(&unit, 2, 0x0000_0042, dwt.match.data_value | halts | word_size);
    _ = unit.write(test_vmask(2), 0xFF);
    try std.testing.expectEqual(@as(usize, 0), unit.accessAll(0x2000_0000, 4, .write, 0x42, &matched));
    try std.testing.expectEqual(@as(?u32, 0), unit.peek(test_vmask(2)));
}

test "Linked Data Value needs comparator n-1's address and reads the lane it picks" {
    var unit = dwt.Dwt{ .trcena = true };
    var matched: [dwt.limits.comparators]usize = undefined;
    arm(&unit, 0, 0x2000_0002, dwt.match.data_write | one_byte);
    arm(&unit, 1, 0x7777_7777, dwt.match.linked_data_value | halts | one_byte);
    try std.testing.expectEqual(@as(usize, 1), unit.accessAll(0x2000_0000, 4, .write, 0x0077_0000, &matched));
    try std.testing.expectEqual(@as(usize, 1), matched[0]);
    try std.testing.expectEqual(@as(usize, 0), unit.accessAll(0x2000_0000, 4, .write, 0x0000_0077, &matched));
    try std.testing.expectEqual(@as(usize, 0), unit.accessAll(0x2000_0004, 4, .write, 0x0077_0000, &matched));
    try std.testing.expectEqual(@as(usize, 0), unit.accessAll(0x2000_0000, 4, .read, 0x0077_0000, &matched));
    try std.testing.expect(unit.peek(test_function(0)).? & dwt.function_bits.matched != 0);
    try std.testing.expect(unit.peek(test_function(1)).? & dwt.function_bits.matched != 0);
}

test "Linked Data Value matches nothing when the DATAVSIZEs differ" {
    var unit = dwt.Dwt{ .trcena = true };
    var matched: [dwt.limits.comparators]usize = undefined;
    arm(&unit, 2, 0x2000_0000, dwt.match.data | word_size);
    arm(&unit, 3, 0x0000_0042, dwt.match.linked_data_value | halts | one_byte);
    try std.testing.expectEqual(@as(usize, 0), unit.accessAll(0x2000_0000, 4, .write, 0x42, &matched));
}

test "a read Data Value comparator matches the value a load brings back" {
    var unit = dwt.Dwt{ .trcena = true };
    var matched: [dwt.limits.comparators]usize = undefined;
    arm(&unit, 1, 0x0000_ABCD, dwt.match.data_value_read | halts | (1 << dwt.function_bits.size_shift));
    try std.testing.expectEqual(@as(usize, 1), unit.accessAll(0x2000_0000, 2, .read, 0xABCD, &matched));
    try std.testing.expectEqual(@as(usize, 1), matched[0]);
    try std.testing.expectEqual(@as(usize, 0), unit.accessAll(0x2000_0000, 2, .write, 0xABCD, &matched));
    try std.testing.expectEqual(@as(usize, 0), unit.accessAll(0x2000_0000, 2, .read, 0xABCE, &matched));
}

test "NUMCOMP is 8 on the Cortex-M85 and 4 on the Cortex-M33" {
    const t_cpuid = chip_root.periph.cpuid;
    try std.testing.expectEqual(@as(u4, 8), dwt.numcompOf(t_cpuid.cpu0));
    try std.testing.expectEqual(@as(u4, 4), dwt.numcompOf(t_cpuid.cpu1));
    try std.testing.expectEqual(@as(u32, 0x8000_0000), dwt.ctrlReset(t_cpuid.cpu0));
    try std.testing.expectEqual(@as(u32, 0x4000_0000), dwt.ctrlReset(t_cpuid.cpu1));
}

test "a DWT_CTRL store keeps NUMCOMP and the other bits it wrote" {
    const unit = dwt.Dwt{ .numcomp = 4 };
    try std.testing.expectEqual(@as(u32, 0x4000_0001), unit.ctrlWord(0x0000_0001));
    try std.testing.expectEqual(@as(u32, 0x4FFF_FFFF), unit.ctrlWord(0xFFFF_FFFF));
}

test "comparators past NUMCOMP read zero, ignore writes and never match" {
    var unit = dwt.Dwt{ .numcomp = 4, .trcena = true };
    var matched: [dwt.limits.comparators]usize = undefined;
    const comp4 = dwt.offsets.comp0 + 4 * dwt.offsets.stride;
    try std.testing.expect(unit.write(comp4, 0x2000_1000));
    try std.testing.expect(unit.write(test_function(4), dwt.match.data_write | halts | word_size));
    try std.testing.expectEqual(@as(?u32, 0), unit.peek(comp4));
    try std.testing.expectEqual(@as(?u32, 0), unit.peek(test_function(4)));
    try std.testing.expectEqual(@as(usize, 0), unit.accessAll(0x2000_1000, 4, .write, null, &matched));
    _ = unit.write(dwt.offsets.comp0 + 3 * dwt.offsets.stride, 0x2000_1000);
    _ = unit.write(test_function(3), dwt.match.data_write | halts | word_size);
    try std.testing.expectEqual(@as(usize, 1), unit.accessAll(0x2000_1000, 4, .write, null, &matched));
    try std.testing.expectEqual(@as(usize, 3), matched[0]);
}

const counts: u32 = dwt.match.cycle_counter | halts;

fn cycleUnit(value: u32, function0: u32) dwt.Dwt {
    var unit = dwt.Dwt{ .trcena = true };
    _ = unit.write(dwt.offsets.comp0, value);
    _ = unit.write(test_function(0), function0);
    return unit;
}

test "a Cycle Counter comparator matches a count that steps over its value" {
    var unit = cycleUnit(100, counts);
    try std.testing.expect(unit.watchesCycles());
    try std.testing.expectEqual(@as(?usize, null), unit.cycleCounted(50));
    try std.testing.expectEqual(@as(?usize, null), unit.cycleCounted(99));
    try std.testing.expectEqual(@as(?usize, 0), unit.cycleCounted(150));
    try std.testing.expect(unit.peek(test_function(0)).? & dwt.function_bits.matched != 0);
    try std.testing.expectEqual(@as(?usize, null), unit.cycleCounted(200));
}

test "the first sighting of CYCCNT only primes the Cycle Counter comparator" {
    var unit = cycleUnit(100, counts);
    try std.testing.expectEqual(@as(?usize, null), unit.cycleCounted(500));
    try std.testing.expect(unit.peek(test_function(0)).? & dwt.function_bits.matched == 0);
}

test "a Cycle Counter comparator matches across the counter wrapping" {
    var unit = cycleUnit(5, counts);
    _ = unit.cycleCounted(0xFFFF_FFF0);
    try std.testing.expectEqual(@as(?usize, 0), unit.cycleCounted(0x10));
}

test "a direct CYCCNT write is checked, and is not counted again" {
    var unit = cycleUnit(7, counts);
    try std.testing.expectEqual(@as(?usize, null), unit.cycleWritten(6));
    try std.testing.expectEqual(@as(?usize, 0), unit.cycleWritten(7));
    try std.testing.expectEqual(@as(?usize, null), unit.cycleCounted(7));
}

test "a trigger-only Cycle Counter match sets MATCHED without halting" {
    var unit = cycleUnit(10, dwt.match.cycle_counter);
    _ = unit.cycleWritten(0);
    try std.testing.expectEqual(@as(?usize, null), unit.cycleCounted(20));
    try std.testing.expect(unit.peek(test_function(0)).? & dwt.function_bits.matched != 0);
}

test "only comparator 0 counts cycles, and only while TRCENA is set" {
    var off = cycleUnit(10, counts);
    off.trcena = false;
    _ = off.cycleWritten(0);
    try std.testing.expectEqual(@as(?usize, null), off.cycleCounted(20));
    var unit = dwt.Dwt{ .trcena = true };
    _ = unit.write(dwt.offsets.comp0 + dwt.offsets.stride, 10);
    _ = unit.write(test_function(1), counts);
    try std.testing.expect(!unit.watchesCycles());
}

test "Cortex-M55 defaults to four DWT comparators" {
    const m55_id = chip_root.periph.cpuid.wordAt(
        chip_root.periph.cpuid.partno.cortex_m55,
        .{ .variant = 1, .patch = 1 },
    );
    try std.testing.expectEqual(@as(u4, 4), dwt.numcompOf(m55_id));
    try std.testing.expectEqual(@as(u32, 0x4000_0000), dwt.ctrlValue(dwt.numcompOf(m55_id)));
}

const dwt = @This();

const word_size: u32 = 2 << dwt.function_bits.size_shift;

const halts: u32 = dwt.function_bits.action_debug << dwt.function_bits.action_shift;

fn test_function(n: u32) u32 {
    return dwt.offsets.function0 + n * dwt.offsets.stride;
}

test "overlaps matches at 0xFFFF_FFFC without wraparound and rejects zero width" {
    var unit = dwt.Dwt{ .trcena = true };
    _ = unit.write(dwt.offsets.comp0, 0xFFFF_FFFC);
    _ = unit.write(test_function(0), dwt.match.data | halts | word_size);
    var found: [2]usize = undefined;
    try std.testing.expectEqual(@as(usize, 0), unit.accessAll(0xFFFF_FFFC, 0, .read, null, &found));
    try std.testing.expectEqual(@as(usize, 1), unit.accessAll(0xFFFF_FFFC, 4, .read, null, &found));
    try std.testing.expectEqual(@as(usize, 0), found[0]);
}

test "rangeLower ignores zero-width access and reporter clamps numcomp past comparators" {
    var unit = dwt.Dwt{ .trcena = true, .numcomp = 15 };
    _ = unit.write(dwt.offsets.comp0, 0x2000_0000);
    _ = unit.write(test_function(0), dwt.match.data | halts);
    _ = unit.write(dwt.offsets.comp0 + dwt.offsets.stride, 0x2000_0010);
    _ = unit.write(test_function(1), dwt.match.data_limit | halts);
    var found: [2]usize = undefined;
    try std.testing.expectEqual(@as(usize, 0), unit.accessAll(0x2000_0004, 0, .read, null, &found));
    // Comparator 7 must not probe functions[8] when numcomp exceeds limits.comparators.
    const slot7 = dwt.offsets.comp0 + 7 * dwt.offsets.stride;
    _ = unit.write(slot7, 0x2000_0100);
    _ = unit.write(test_function(7), dwt.match.data | halts | word_size);
    try std.testing.expectEqual(@as(usize, 1), unit.accessAll(0x2000_0100, 4, .write, null, &found));
    try std.testing.expectEqual(@as(usize, 7), found[0]);
}

test "loaded ignores comparator indices past numcomp" {
    var unit = dwt.Dwt{ .numcomp = 4 };
    unit.functions[5] = dwt.function_bits.matched;
    unit.changed = false;
    unit.loaded(test_function(5));
    try std.testing.expect(!unit.changed);
    try std.testing.expect(unit.functions[5] & dwt.function_bits.matched != 0);
}
