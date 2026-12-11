//! SRAM controller: ECC control, bypass-mode 8-bit syndrome access, and error
//! status latching (HUM Ch 58.2.4..58.2.14, Ch 58.3.4 Figure 58.2).
//!
//! Four SRAM banks (SRAM0..2: 512 KB each, SRAM3: 128 KB) share the control
//! window at 0x4000_2000. Configuration registers (SRAMWTSC, SRAMCRn,
//! SRAMECCRGNn) are guarded by SRAMPRCR_S/NS (key 0xA5). SRAMESR is read-only
//! to firmware (cleared via SRAMESCLR) and records single-bit (slot 0, gated
//! by E1STSEN) and double-bit (slot 1) ECC errors detected on reads under
//! ECCMOD=11 within the bank's configured SRAMECCRGNn window.
//!
//! When SRAMCRn.TSTBYP=1, reads and writes to the bank's SRAM address space
//! bypass the data array and read/write the 8-bit ECC syndrome for the
//! addressed 64-bit line instead of mutating data. Subsequent reads under
//! ECCMOD=11 compare the stored 8-bit syndrome against the line's expected
//! SEC-DED check byte and latch only the matching 1-bit or 2-bit slot plus
//! the exact faulting offset in SRAMEAR[bank][slot].
const periph = @import("../registry.zig");
const prot = @import("lock.zig");
const sram_ecc_hook = @import("../../core/cpu/memory/sram_ecc.zig");
pub const syndrome = @import("syndrome.zig");

pub const lock = prot;
pub const protection = prot;

/// SRAM-controller geometry (HUM Ch 58.2).
pub const win_base: u32 = 0x4000_2000;
pub const win_span: u32 = 0x100;

pub const off_cr0: u32 = 0x10;
pub const off_eccrgn0: u32 = 0x30;
pub const off_esr: u32 = 0x40;
pub const off_esclr: u32 = 0x48;
pub const off_ear0: u32 = 0x50;

pub const bank_count: usize = 4;
pub const slots_per_bank: usize = 2;
pub const cr_stride: u32 = 4;
pub const ear_slot_stride: u32 = 4;
pub const ear_bank_stride: u32 = ear_slot_stride * @as(u32, slots_per_bank);

/// SRAMCRn bit fields (HUM Ch 58.2.7 p 3532).
pub const cr = struct {
    pub const oad: u8 = 0x01;
    pub const eccmod_mask: u8 = 0x0C;
    pub const eccmod_disabled: u8 = 0x00;
    pub const eccmod_no_check: u8 = 0x08;
    pub const eccmod_with_chk: u8 = 0x0C;
    pub const e1stsen: u8 = 0x10;
    pub const tstbyp: u8 = 0x80;
};

/// SRAMCRn values driven by the HUM Ch 58.3.4 ECC decoder self-test.
pub const phase = struct {
    pub const write: u8 = 0x08;
    pub const bypass: u8 = 0x80;
    pub const verify: u8 = 0x1C;
};

/// Which ECC error a slot stands for.
pub const Slot = enum {
    corrected,
    uncorrectable,

    pub fn index(self: Slot) u32 {
        return switch (self) {
            .corrected => 0,
            .uncorrectable => 1,
        };
    }
};

const bank_data_offset: [bank_count]u32 = .{
    0x0000_0000, // SRAM0 @ 0x2200_0000
    0x0008_0000, // SRAM1 @ 0x2208_0000
    0x0010_0000, // SRAM2 @ 0x2210_0000
    0x0018_0000, // SRAM3 @ 0x2218_0000
};

const bank_data_size: [bank_count]u32 = .{
    0x0008_0000, // 512 KB
    0x0008_0000, // 512 KB
    0x0008_0000, // 512 KB
    0x0002_0000, // 128 KB
};

const shadow_words: usize = win_span / 4;

pub const Sram = struct {
    /// SRAMESR, the live status word. Two bits per bank.
    esr: u16 = 0,
    /// Register shadows: SRAMPRCR, SRAMWTSC, SRAMCRn, SRAMECCRGNn, SRAMEARnm.
    shadow: [shadow_words]u32 = @splat(0),
    /// Bypass-mode overridden 8-bit ECC syndromes for corrupted 64-bit lines.
    table: syndrome.Table = .{},
    /// True while any bank is in TSTBYP mode or any line carries a corrupted syndrome.
    active_hook: bool = false,
    latches: u32 = 0,
    /// Stores to SRAMESR that tried to raise a flag firmware cannot raise.
    faked: u32 = 0,
    /// SRAMPRCR write-protection state.
    lock: prot.Lock = .{},

    pub fn init() Sram {
        return .{};
    }

    pub fn quiet(self: *const Sram) bool {
        return self.latches == 0 and self.faked == 0 and self.esr == 0 and
            self.lock.quiet();
    }

    pub fn flagged(self: *const Sram, bank: usize, slot: Slot) bool {
        return self.esr & bit(bank, slot) != 0;
    }

    /// Direct fault-injection seam for tests and external fault sources.
    pub fn inject(self: *Sram, bank: usize, slot: Slot) void {
        if (bank >= bank_count) return;
        self.latchFault(bank, slot, bank_data_offset[bank]);
    }

    pub fn read(self: *Sram, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        if (offset >= win_span) return 0;
        const word = offset / 4;
        const inner = offset % 4;
        if (word == off_esr / 4) return part(self.esr, inner, width);
        return part(self.shadow[word], inner, width);
    }

    pub fn write(self: *Sram, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        if (offset >= win_span) return;
        const word = offset / 4;
        const inner = offset % 4;
        if (word == off_esclr / 4) {
            self.clear(@truncate(merge(0, inner, width, value)));
            return;
        }
        if (word == off_esr / 4) {
            self.refuse(@truncate(merge(self.esr, inner, width, value)));
            return;
        }
        const merged = merge(self.shadow[word], inner, width, value);
        if (self.lock.admit(offset - inner) == .blocked) return;
        self.shadow[word] = merged;
        _ = self.lock.latch(offset - inner, merged);
        if (word >= off_cr0 / 4 and word < off_cr0 / 4 + bank_count) {
            self.refreshHook();
        }
    }

    /// Intercept a CPU SRAM read when active_hook is set.
    /// Returns true if TSTBYP bypass mode satisfied the read directly.
    pub fn onMemoryRead(self: *Sram, sram_bytes: []const u8, offset: usize, into: []u8) bool {
        const bank = bankOf(offset) orelse return false;
        const reg_cr = self.crOf(bank);
        const line_off: u32 = @intCast(offset & ~@as(usize, 7));
        if (line_off + 8 > sram_bytes.len) return false;
        const line: *const [8]u8 = sram_bytes[line_off..][0..8];
        if (reg_cr & cr.tstbyp != 0) {
            self.table.readBypass(line_off, line, @intCast(offset & 7), into);
            return true;
        }
        if (reg_cr & cr.eccmod_mask == cr.eccmod_with_chk) {
            self.checkLine(bank, reg_cr, line_off, line);
        }
        return false;
    }

    fn checkLine(self: *Sram, bank: usize, reg_cr: u8, line_off: u32, line: *const [8]u8) void {
        if (line_off - bank_data_offset[bank] >= self.eccRegionBytes(bank)) return;
        switch (self.table.check(line_off, line)) {
            .clean => {},
            .corrected => if (reg_cr & cr.e1stsen != 0) self.latchFault(bank, .corrected, line_off),
            .uncorrectable => self.latchFault(bank, .uncorrectable, line_off),
        }
    }

    /// Intercept a CPU SRAM write when active_hook is set.
    /// Returns true if TSTBYP bypass mode absorbed the write into the ECC syndrome.
    pub fn onMemoryWrite(self: *Sram, sram_bytes: []const u8, offset: usize, bytes: []const u8) bool {
        const bank = bankOf(offset) orelse return false;
        const reg_cr = self.crOf(bank);
        const line_off: u32 = @intCast(offset & ~@as(usize, 7));
        if (line_off + 8 > sram_bytes.len) return false;
        const line: *const [8]u8 = sram_bytes[line_off..][0..8];
        if (reg_cr & cr.tstbyp != 0) {
            self.table.writeBypass(line_off, line, @intCast(offset & 7), bytes);
            self.refreshHook();
            return true;
        }
        const mode = reg_cr & cr.eccmod_mask;
        if (mode == cr.eccmod_no_check or mode == cr.eccmod_with_chk) {
            self.table.clear(line_off);
            self.refreshHook();
        }
        return false;
    }

    pub fn memoryHook(self: *Sram) sram_ecc_hook.Hook {
        return .{
            .context = self,
            .active = &self.active_hook,
            .onRead = readMemThunk,
            .onWrite = writeMemThunk,
        };
    }

    fn crOf(self: *const Sram, bank: usize) u8 {
        return @truncate(self.shadow[(off_cr0 / 4) + bank]);
    }

    fn eccRegionBytes(self: *const Sram, bank: usize) u32 {
        const rgn: u32 = self.shadow[(off_eccrgn0 / 4) + bank] & 0x07;
        const max_rgn: u32 = if (bank == 3) 1 else 4;
        return @min(rgn, max_rgn) * 0x0002_0000;
    }

    fn refreshHook(self: *Sram) void {
        var bypass = false;
        for (0..bank_count) |bank| {
            if (self.crOf(bank) & cr.tstbyp != 0) {
                bypass = true;
                break;
            }
        }
        self.active_hook = bypass or self.table.count != 0;
    }

    fn refuse(self: *Sram, wanted: u16) void {
        self.faked +%= @popCount(wanted & ~self.esr);
    }

    fn latchFault(self: *Sram, bank: usize, slot: Slot, fault_offset: u32) void {
        const mask = bit(bank, slot);
        if (self.esr & mask != 0) return;
        self.esr |= mask;
        self.shadow[earWord(bank, slot)] = fault_offset;
        self.latches +%= 1;
    }

    fn clear(self: *Sram, mask: u16) void {
        self.esr &= ~mask;
        for (0..bank_count) |bank| {
            for ([_]Slot{ .corrected, .uncorrectable }) |slot| {
                if (mask & bit(bank, slot) == 0) continue;
                self.shadow[earWord(bank, slot)] = 0;
            }
        }
    }

    pub fn block(self: *Sram) periph.Block {
        return .{
            .name = "SRAM-ECC",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

fn bankOf(offset: usize) ?usize {
    for (bank_data_offset, bank_data_size, 0..) |base, size, bank| {
        if (offset >= base and offset < base + size) return bank;
    }
    return null;
}

/// The SRAMESR bit for one bank's slot: two bits per bank, low bank first.
pub fn bit(bank: usize, slot: Slot) u16 {
    const position = @as(u32, @intCast(bank)) * @as(u32, slots_per_bank) + slot.index();
    return @as(u16, 1) << @intCast(position);
}

pub fn crAddress(bank: usize) u32 {
    return win_base + off_cr0 + @as(u32, @intCast(bank)) * cr_stride;
}

pub fn eccrgnAddress(bank: usize) u32 {
    return win_base + off_eccrgn0 + @as(u32, @intCast(bank)) * cr_stride;
}

pub fn earAddress(bank: usize, slot: Slot) u32 {
    return win_base + off_ear0 + @as(u32, @intCast(bank)) * ear_bank_stride +
        slot.index() * ear_slot_stride;
}

fn earWord(bank: usize, slot: Slot) usize {
    return (earAddress(bank, slot) - win_base) / 4;
}

fn part(value: anytype, byte_offset: u32, width: u3) u32 {
    const wide: u32 = value;
    if (width >= 4) return wide;
    const shift: u5 = @intCast(byte_offset * 8);
    const shifted = wide >> shift;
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
    const self: *Sram = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Sram = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

fn readMemThunk(context: *anyopaque, sram_bytes: []const u8, offset: usize, into: []u8) bool {
    const self: *Sram = @ptrCast(@alignCast(context));
    return self.onMemoryRead(sram_bytes, offset, into);
}

fn writeMemThunk(context: *anyopaque, sram_bytes: []const u8, offset: usize, bytes: []const u8) bool {
    const self: *Sram = @ptrCast(@alignCast(context));
    return self.onMemoryWrite(sram_bytes, offset, bytes);
}
