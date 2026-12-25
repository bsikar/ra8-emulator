//! Stack pointer overrun snapshots and MSP/PSP high-water mark tracking.
const std = @import("std");

const banked = @import("../banked.zig");
const memmap = @import("../memmap.zig");

/// Normalize Non-secure SRAM and SDRAM aliases to their backing Secure address
/// so high-water marks compare consistently with ELF stack bounds.
fn canonicalAddress(address: u32) u32 {
    if (address >= memmap.ns_sram_base and address <= memmap.ns_sram_end) return address - memmap.ns_offset;
    if (address >= memmap.ns_sdram_base and address <= memmap.ns_sdram_end) return address - memmap.ns_offset;
    return address;
}

/// Per-stack high-water mark: lowest observed non-zero SP and maximum bytes
/// used against known stack bounds (`top > limit`).
const Watermark = struct {
    lowest: u32 = 0,
    seen: bool = false,
    limit: u32 = 0,
    top: u32 = 0,
    max_used_bytes: u32 = 0,

    fn knownBounds(self: Watermark) bool {
        return canonicalAddress(self.top) > canonicalAddress(self.limit);
    }

    pub fn configure(self: *Watermark, limit: u32, top: u32) void {
        self.limit = limit;
        self.top = top;
        if (self.seen) self.updateMaxUsed(self.lowest);
    }

    pub fn observe(self: *Watermark, sp: u32) void {
        if (sp == 0) return;
        const canon = canonicalAddress(sp);
        if (self.knownBounds()) {
            const top = canonicalAddress(self.top);
            if (canon > top) return;
        }
        if (!self.seen or canon < canonicalAddress(self.lowest)) {
            self.lowest = sp;
            self.seen = true;
        }
        self.updateMaxUsed(sp);
    }

    /// Lowest SP observed across execution and `current_sp`, ignoring zero.
    fn lowestWith(self: Watermark, current_sp: u32) u32 {
        if (!self.seen) return current_sp;
        if (current_sp == 0) return self.lowest;
        return if (canonicalAddress(current_sp) < canonicalAddress(self.lowest)) current_sp else self.lowest;
    }

    /// Maximum bytes used given stack `[limit, top]` and `current_sp`.
    /// Returns 0 when bounds are unknown (`top <= limit`).
    fn maxUsedFor(self: Watermark, limit: u32, top: u32, current_sp: u32) u32 {
        const c_limit = canonicalAddress(limit);
        const c_top = canonicalAddress(top);
        if (c_top <= c_limit) return 0;
        var best: u32 = self.max_used_bytes;
        if (self.seen) {
            const c_low = canonicalAddress(self.lowest);
            if (c_low <= c_top) {
                best = @max(best, c_top -| c_low);
            }
        }
        if (current_sp != 0) {
            const c_cur = canonicalAddress(current_sp);
            if (c_cur <= c_top) {
                best = @max(best, c_top -| c_cur);
            }
        }
        return best;
    }

    fn updateMaxUsed(self: *Watermark, sp: u32) void {
        if (!self.knownBounds()) return;
        const c_top = canonicalAddress(self.top);
        const c_sp = canonicalAddress(sp);
        if (c_sp <= c_top) {
            self.max_used_bytes = @max(self.max_used_bytes, c_top -| c_sp);
        }
    }
};

/// Combined MSP and PSP stack high-water mark tracker embedded in `Active`.
pub const HighWater = struct {
    msp: Watermark = .{},
    psp: Watermark = .{},

    pub fn observe(self: *HighWater, msp: u32, psp: u32) void {
        self.msp.observe(msp);
        self.psp.observe(psp);
    }

    fn observeInitial(self: *HighWater, msp: u32, psp: u32) void {
        if (!self.msp.seen) self.msp.observe(msp);
        if (!self.psp.seen) self.psp.observe(psp);
    }

    pub fn mspLowest(self: HighWater, current_msp: u32) u32 {
        return self.msp.lowestWith(current_msp);
    }

    pub fn pspLowest(self: HighWater, current_psp: u32) u32 {
        return self.psp.lowestWith(current_psp);
    }

    pub fn mspMaxUsed(self: HighWater, limit: u32, top: u32, current_msp: u32) u32 {
        return self.msp.maxUsedFor(limit, top, current_msp);
    }

    pub fn pspMaxUsed(self: HighWater, limit: u32, top: u32, current_psp: u32) u32 {
        return self.psp.maxUsedFor(limit, top, current_psp);
    }
};

/// CCR.STKOFHFNMIGN (bit 10): ignore stack-limit faults at negative
/// execution priority (HardFault, NMI, or FAULTMASK set), DDI0553 B3.21.
pub const ccr_stkofhfnmign: u32 = 1 << 10;

/// Whether stack-limit checking is suppressed by CCR.STKOFHFNMIGN because
/// execution priority is negative or entry targets HardFault (3) / NMI (2).
pub fn limitIgnored(cpu: anytype, target_exception: ?u9) bool {
    const neg = cpu.boosted() or target_exception == 2 or target_exception == 3;
    if (!neg) return false;
    const ccr = cpu.bus.readWord(memmap.scb.ccr) catch return false;
    return ccr & ccr_stkofhfnmign != 0;
}

/// The four stack pointers an instruction may move, taken before it runs so
/// a write that crosses MSPLIM or PSPLIM can be undone. SG and BXNS swap the
/// banks without moving a pointer, so each is compared in its own bank.
pub const StackPointers = struct {
    msp: u32,
    psp: u32,
    other_msp: u32,
    other_psp: u32,
    state: banked.State,

    pub fn read(cpu: anytype) StackPointers {
        if (comptime !@typeInfo(@TypeOf(cpu)).pointer.attrs.@"const") {
            cpu.active.stack_hwm.observeInitial(cpu.regs.msp, cpu.regs.psp);
        }
        return .{
            .msp = cpu.regs.msp,
            .psp = cpu.regs.psp,
            .other_msp = cpu.banked.other.msp,
            .other_psp = cpu.banked.other.psp,
            .state = cpu.banked.current,
        };
    }

    /// Whether a pointer the instruction changed now sits below its limit.
    /// When no overrun occurred on a mutable CPU, records MSP/PSP watermarks.
    pub fn overrun(self: StackPointers, cpu: anytype) bool {
        const r = &cpu.regs;
        const o = &cpu.banked.other;
        const was = self.inBanks(cpu);
        const crossed = (r.msp != was.msp and r.msp < r.msplim) or
            (r.psp != was.psp and r.psp < r.psplim) or
            (o.msp != was.other_msp and o.msp < o.msplim) or
            (o.psp != was.other_psp and o.psp < o.psplim);
        const hit = crossed and !limitIgnored(cpu, null);
        if (!hit and comptime !@typeInfo(@TypeOf(cpu)).pointer.attrs.@"const") {
            cpu.active.stack_hwm.observe(r.msp, r.psp);
        }
        return hit;
    }

    pub fn restore(self: StackPointers, cpu: anytype) void {
        const was = self.inBanks(cpu);
        cpu.regs.msp = was.msp;
        cpu.regs.psp = was.psp;
        cpu.banked.other.msp = was.other_msp;
        cpu.banked.other.psp = was.other_psp;
    }

    /// The snapshot laid out the way the banks sit now.
    fn inBanks(self: StackPointers, cpu: anytype) StackPointers {
        if (cpu.banked.current == self.state) return self;
        return .{
            .msp = self.other_msp,
            .psp = self.other_psp,
            .other_msp = self.msp,
            .other_psp = self.psp,
            .state = cpu.banked.current,
        };
    }
};

test "HighWater tracks lowest SP and max bytes used even after stack unwinds" {
    var hwm: HighWater = .{};
    const limit = memmap.sram_base + 0x1000;
    const top = memmap.sram_base + 0x2000;
    hwm.observe(top, 0);
    hwm.observe(top - 0x120, memmap.sram_base + 0x3800);
    hwm.observe(top - 0x480, memmap.sram_base + 0x3400);
    // Unwind back toward top.
    hwm.observe(top - 0x40, memmap.sram_base + 0x3700);

    try std.testing.expectEqual(top - 0x480, hwm.mspLowest(top - 0x40));
    try std.testing.expectEqual(@as(u32, 0x480), hwm.mspMaxUsed(limit, top, top - 0x40));
    try std.testing.expectEqual(memmap.sram_base + 0x3400, hwm.pspLowest(memmap.sram_base + 0x3700));
    try std.testing.expectEqual(
        @as(u32, 0x600),
        hwm.pspMaxUsed(memmap.sram_base + 0x3000, memmap.sram_base + 0x3A00, memmap.sram_base + 0x3700),
    );
    // Unknown bounds must report 0 max bytes used.
    try std.testing.expectEqual(@as(u32, 0), hwm.mspMaxUsed(0, 0, top - 0x40));
}

test "HighWater respects Non-secure SRAM alias normalization and ignores zero SP" {
    var hwm: HighWater = .{};
    hwm.observe(0, 0);
    try std.testing.expect(!hwm.msp.seen);
    try std.testing.expect(!hwm.psp.seen);

    const limit = memmap.sram_base + 0x1000;
    const top = memmap.sram_base + 0x2000;
    hwm.observe(memmap.ns_sram_base + 0x1A00, 0);
    try std.testing.expectEqual(@as(u32, 0x600), hwm.mspMaxUsed(limit, top, memmap.ns_sram_base + 0x1E00));
}
