//! Tightly-Coupled Memory controller (`TCM` @ `0x4001_C800`) and Cortex-M85
//! `ITCMCR` / `DTCMCR` (`0xE001_E010` / `0xE001_E014`) control registers.
//!
//! Register map grounded on `ra8_hal/src/regs/tcm.zig` and `ra8_hal/src/internal/tcm.zig`:
//!   +0x0000  TCMPRCR      8-bit protection register (key 0x78 in [7:1], PR in [0])
//!   +0x0004  TCMWTCR      Wait-state control ([1:0] = 0..3 wait cycles, guarded)
//!   +0x0010  TCMECCMODE   ECC operating mode (0=off, 2=no-correct, 3=correct, guarded)
//!   +0x0014  TCMECC1ST    1-bit ECC error status (read-only to firmware)
//!   +0x0018  TCMECC2ST    2-bit ECC error status (read-only to firmware)
//!   +0x001C  TCMECC1STCLR 1-bit ECC error status clear (W1C, reads 0)
//!   +0x0020  TCMECC2STCLR 2-bit ECC error status clear (W1C, reads 0)
//!   +0x0024  TCMECCOAD    ECC error operation after detection (0=reset/int, 1=NMI, guarded)
//!   +0x0040  TCMSAR       TCM security attribution register (32-bit R/W)
//!   +0x0044  TCMSABARC    ITCM/CTCM security boundary address (1 KiB aligned)
//!   +0x0048  TCMSABARS    DTCM/STCM security boundary address (1 KiB aligned)
//!
//! `ITCMCR` and `DTCMCR` follow Armv8.1-M / Cortex-M85 `MEMSYSCTL`:
//!   [0]    EN     TCM interface enable (R/W when size > 0, forced 0 when absent)
//!   [1]    RMW    Read-modify-write enable for ECC (R/W)
//!   [2]    RETEN  Retry enable (R/W)
//!   [6:3]  SZ     Hardware bank size encoding (read-only; 0x7=64 KiB, 0x8=128 KiB)
const std = @import("std");

const lanes = @import("lanes.zig");
const memmap = @import("../core/memmap.zig");
const periph = @import("registry.zig");
const Store = @import("../core/cpu/memory/store.zig").Store;

const chip_root = @import("../root.zig");

/// Peripheral bus window (`0x4001_C800..0x4001_C8FF`; NS alias folded by bus).
pub const win_base: u32 = 0x4001_C800;
pub const win_span: u32 = 0x100;

/// Offsets within the `TCM` peripheral register window.
pub const off = struct {
    pub const tcmprcr: u32 = 0x0000;
    pub const tcmwtcr: u32 = 0x0004;
    pub const tcmeccmode: u32 = 0x0010;
    pub const tcmecc1st: u32 = 0x0014;
    pub const tcmecc2st: u32 = 0x0018;
    pub const tcmecc1stclr: u32 = 0x001C;
    pub const tcmecc2stclr: u32 = 0x0020;
    pub const tcmeccoad: u32 = 0x0024;
    pub const tcmsar: u32 = 0x0040;
    pub const tcmsabarc: u32 = 0x0044;
    pub const tcmsabars: u32 = 0x0048;
};

/// `TCMPRCR` key constants (`ra8_hal/src/regs/tcm.zig`).
pub const prcr = struct {
    pub const key: u8 = 0x78;
    pub const key_mask: u8 = 0xFE;
    pub const enable: u8 = 0x01;
    pub const unlock: u8 = key | enable;
    pub const lock: u8 = key;
};

/// `TCMECCMODE` operating modes.
pub const ecc_mode = struct {
    pub const disable: u8 = 0;
    pub const enable_no_correct: u8 = 2;
    pub const enable_correct: u8 = 3;
};

/// `ITCMCR` / `DTCMCR` bitfields (`MEMSYSCTL` `0xE001_E010` / `0xE001_E014`).
pub const cr = struct {
    pub const en: u32 = 1 << 0;
    pub const rmw: u32 = 1 << 1;
    pub const reten: u32 = 1 << 2;
    pub const ctrl_mask: u32 = en | rmw | reten;
    pub const sz_shift: u5 = 3;
    pub const sz_mask: u32 = 0xF << sz_shift;
};

/// Alignment mask for `TCMSABARC` / `TCMSABARS` (1 KiB boundary granularity).
pub const boundary_align_mask: u32 = ~@as(u32, 0x3FF);

pub const Config = struct {
    itcm_bytes: u32 = memmap.itcm_max_bytes,
    dtcm_bytes: u32 = memmap.dtcm_max_bytes,
    /// ITCM and DTCM start enabled at reset on RA8D2/RA8P1 (Renesas HUM Sec 2.1.1)
    /// so startup code can copy `.sram_text` into ITCM (`0x0000_0000`) and execute
    /// it without first writing `ITCMCR`.
    itcm_reset_enabled: bool = true,
    dtcm_reset_enabled: bool = true,
};

pub const Error = error{InvalidTcmSize};

/// Build an architectural `ITCMCR` / `DTCMCR` word for `size_bytes` and `enabled`.
pub fn encodeCr(size_bytes: u32, enabled: bool) u32 {
    const sz: u32 = memmap.TcmConfig.sizeField(size_bytes);
    const en_bit: u32 = if (enabled and size_bytes != 0) cr.en else 0;
    return (sz << cr.sz_shift) | en_bit;
}

/// Decode the hardware size (in bytes) carried in an `ITCMCR` / `DTCMCR` word.
pub fn decodedSizeBytes(word: u32) u32 {
    const sz: u4 = @intCast((word & cr.sz_mask) >> cr.sz_shift);
    return memmap.TcmConfig.sizeFromField(sz);
}

pub const Tcm = struct {
    /// TCMPRCR write-enable latch (PR bit 0).
    unlocked: bool = false,
    /// TCMWTCR: TCM wait-state control (0..3 cycles).
    wtcr: u8 = 0,
    /// TCMECCMODE: 0=disable, 2=enable no-correct, 3=enable correct.
    ecc_mode_reg: u8 = 0,
    /// TCMECCOAD: 0=reset/interrupt, 1=NMI on ECC error.
    ecc_oad: u8 = 0,
    /// TCMECC1ST / TCMECC2ST: hardware-latched 1-bit / 2-bit ECC error flags.
    ecc1st: u32 = 0,
    ecc2st: u32 = 0,
    /// TCMSAR / TCMSABARC / TCMSABARS: TrustZone attribution and boundaries.
    sar: u32 = 0,
    sabarc: u32 = 0,
    sabars: u32 = 0,

    /// Configured ITCM and DTCM bank sizes (0 or power-of-two 4 KiB..128 KiB).
    itcm_bytes: u32 = memmap.itcm_max_bytes,
    dtcm_bytes: u32 = memmap.dtcm_max_bytes,
    /// Live Cortex-M85 `ITCMCR` (`0xE001_E010`) and `DTCMCR` (`0xE001_E014`).
    itcmcr: u32 = encodeCr(memmap.itcm_max_bytes, true),
    dtcmcr: u32 = encodeCr(memmap.dtcm_max_bytes, true),

    /// Telemetry counters.
    accepted_keys: u32 = 0,
    ignored_keys: u32 = 0,
    blocked_writes: u32 = 0,
    allowed_writes: u32 = 0,
    ecc_clears: u32 = 0,
    refused_status_writes: u32 = 0,
    cr_writes: u32 = 0,

    pub fn init() Tcm {
        return initWithConfig(.{});
    }

    pub fn initWithConfig(cfg: Config) Tcm {
        const itcm_sz = if (memmap.TcmConfig.isValidSize(cfg.itcm_bytes)) cfg.itcm_bytes else memmap.itcm_max_bytes;
        const dtcm_sz = if (memmap.TcmConfig.isValidSize(cfg.dtcm_bytes)) cfg.dtcm_bytes else memmap.dtcm_max_bytes;
        return .{
            .itcm_bytes = itcm_sz,
            .dtcm_bytes = dtcm_sz,
            .itcmcr = encodeCr(itcm_sz, cfg.itcm_reset_enabled),
            .dtcmcr = encodeCr(dtcm_sz, cfg.dtcm_reset_enabled),
        };
    }

    /// Reconfigure ITCM and DTCM bank sizes (up to 128 KiB each), updating
    /// the read-only `SZ` fields in `ITCMCR`/`DTCMCR` while preserving `EN/RMW/RETEN`.
    pub fn configureSizes(self: *Tcm, itcm_bytes: u32, dtcm_bytes: u32) Error!void {
        if (!memmap.TcmConfig.isValidSize(itcm_bytes) or !memmap.TcmConfig.isValidSize(dtcm_bytes)) {
            return Error.InvalidTcmSize;
        }
        self.itcm_bytes = itcm_bytes;
        self.dtcm_bytes = dtcm_bytes;
        const itcm_ctrl = if (itcm_bytes == 0) (self.itcmcr & (cr.rmw | cr.reten)) else (self.itcmcr & cr.ctrl_mask);
        const dtcm_ctrl = if (dtcm_bytes == 0) (self.dtcmcr & (cr.rmw | cr.reten)) else (self.dtcmcr & cr.ctrl_mask);
        self.itcmcr = (@as(u32, memmap.TcmConfig.sizeField(itcm_bytes)) << cr.sz_shift) | itcm_ctrl;
        self.dtcmcr = (@as(u32, memmap.TcmConfig.sizeField(dtcm_bytes)) << cr.sz_shift) | dtcm_ctrl;
    }

    pub fn quiet(self: *const Tcm) bool {
        return self.accepted_keys == 0 and
            self.ignored_keys == 0 and
            self.blocked_writes == 0 and
            self.allowed_writes == 0 and
            self.ecc_clears == 0 and
            self.refused_status_writes == 0 and
            self.cr_writes == 0;
    }

    pub fn itcmEnabled(self: *const Tcm) bool {
        return self.itcm_bytes != 0 and (self.itcmcr & cr.en) != 0;
    }

    pub fn dtcmEnabled(self: *const Tcm) bool {
        return self.dtcm_bytes != 0 and (self.dtcmcr & cr.en) != 0;
    }

    pub fn itcmSizeBytes(self: *const Tcm) u32 {
        return decodedSizeBytes(self.itcmcr);
    }

    pub fn dtcmSizeBytes(self: *const Tcm) u32 {
        return decodedSizeBytes(self.dtcmcr);
    }

    /// Inject a hardware 1-bit ECC error status mask (for unit/fault tests).
    pub fn injectSingleBitError(self: *Tcm, mask: u32) void {
        self.ecc1st |= mask;
    }

    /// Inject a hardware 2-bit ECC error status mask (for unit/fault tests).
    pub fn injectDoubleBitError(self: *Tcm, mask: u32) void {
        self.ecc2st |= mask;
    }

    /// Seed `ITCMCR` and `DTCMCR` in the core's PPB before execution starts.
    pub fn prime(self: *const Tcm, core: anytype) !void {
        try core.writeWord(memmap.memsysctl.itcmcr, self.itcmcr);
        try core.writeWord(memmap.memsysctl.dtcmcr, self.dtcmcr);
    }

    /// Apply a live firmware store to `ITCMCR` or `DTCMCR`, preserving the
    /// read-only hardware `SZ` field. Returns the canonical word to mirror
    /// back into PPB RAM, or null for any other address.
    pub fn observeControlWrite(self: *Tcm, address: u32, word: u32) ?u32 {
        return switch (address) {
            memmap.memsysctl.itcmcr => blk: {
                const ctrl = if (self.itcm_bytes == 0) (word & (cr.rmw | cr.reten)) else (word & cr.ctrl_mask);
                self.itcmcr = (self.itcmcr & cr.sz_mask) | ctrl;
                self.cr_writes +%= 1;
                break :blk self.itcmcr;
            },
            memmap.memsysctl.dtcmcr => blk: {
                const ctrl = if (self.dtcm_bytes == 0) (word & (cr.rmw | cr.reten)) else (word & cr.ctrl_mask);
                self.dtcmcr = (self.dtcmcr & cr.sz_mask) | ctrl;
                self.cr_writes +%= 1;
                break :blk self.dtcmcr;
            },
            else => null,
        };
    }

    /// Map or gate backing pages in `store` for ITCM (up to 128 KiB) and any
    /// DTCM capacity above the default 64 KiB ECC floor (up to 128 KiB).
    /// Disabling `ITCMCR.EN` or `DTCMCR.EN` hides the dynamic window from guest
    /// accesses without discarding its SRAM contents across re-enable.
    pub fn syncBacking(self: *const Tcm, store: *Store) error{ Full, OutOfMemory }!void {
        if (self.itcmEnabled()) {
            if (!store.backed(memmap.itcm_base, 1) and !store.hasExtra(memmap.itcm_base)) {
                store.map(memmap.itcm_base, self.itcm_bytes) catch |err| switch (err) {
                    error.Mapped => {},
                    error.Full => return error.Full,
                    error.OutOfMemory => return error.OutOfMemory,
                };
            }
            store.setExtraEnabled(memmap.itcm_base, true);
        } else {
            store.setExtraEnabled(memmap.itcm_base, false);
        }
        const floor = memmap.dtcm_end - memmap.dtcm_base;
        if (self.dtcmEnabled()) {
            if (self.dtcm_bytes > floor and !store.backed(memmap.dtcm_end, 1) and !store.hasExtra(memmap.dtcm_end)) {
                store.map(memmap.dtcm_end, self.dtcm_bytes - floor) catch |err| switch (err) {
                    error.Mapped => {},
                    error.Full => return error.Full,
                    error.OutOfMemory => return error.OutOfMemory,
                };
            }
            store.setExtraEnabled(memmap.dtcm_end, true);
        } else {
            store.setExtraEnabled(memmap.dtcm_end, false);
        }
    }

    /// Re-apply `ITCMCR.EN` / `DTCMCR.EN` visibility flags onto already-mapped
    /// dynamic TCM windows without allocating (used during snapshot commit).
    pub fn syncEnabled(self: *const Tcm, store: *Store) void {
        store.setExtraEnabled(memmap.itcm_base, self.itcmEnabled());
        store.setExtraEnabled(memmap.dtcm_end, self.dtcmEnabled());
    }

    /// Poll `ITCMCR` / `DTCMCR` in PPB RAM at chunk boundaries so plain-RAM
    /// writes still enforce read-only `SZ` and update backing visibility.
    pub fn poll(self: *Tcm, core: anytype) !void {
        var changed = false;
        const itcm_raw = try core.readWord(memmap.memsysctl.itcmcr);
        if (itcm_raw != self.itcmcr) {
            const next = self.observeControlWrite(memmap.memsysctl.itcmcr, itcm_raw).?;
            if (next != itcm_raw) try core.writeWord(memmap.memsysctl.itcmcr, next);
            changed = true;
        }
        const dtcm_raw = try core.readWord(memmap.memsysctl.dtcmcr);
        if (dtcm_raw != self.dtcmcr) {
            const next = self.observeControlWrite(memmap.memsysctl.dtcmcr, dtcm_raw).?;
            if (next != dtcm_raw) try core.writeWord(memmap.memsysctl.dtcmcr, next);
            changed = true;
        }
        if (changed) {
            if (comptime @typeInfo(@TypeOf(core)) == .@"struct" and @hasField(@TypeOf(core), "store")) {
                try self.syncBacking(core.store);
            }
        }
    }

    fn readWord(self: *const Tcm, aligned: u32) u32 {
        return switch (aligned) {
            off.tcmprcr => if (self.unlocked) @as(u32, prcr.enable) else 0,
            off.tcmwtcr => self.wtcr,
            off.tcmeccmode => self.ecc_mode_reg,
            off.tcmecc1st => self.ecc1st,
            off.tcmecc2st => self.ecc2st,
            off.tcmecc1stclr, off.tcmecc2stclr => 0,
            off.tcmeccoad => self.ecc_oad,
            off.tcmsar => self.sar,
            off.tcmsabarc => self.sabarc,
            off.tcmsabars => self.sabars,
            else => 0,
        };
    }

    pub fn read(self: *const Tcm, address: u32, width: u3) u32 {
        if (address < win_base or address >= win_base + win_span) return 0;
        const offset = address - win_base;
        const aligned = offset & ~@as(u32, 3);
        return lanes.part(self.readWord(aligned), offset & 3, width);
    }

    pub fn write(self: *Tcm, address: u32, width: u3, value: u32) void {
        if (address < win_base or address >= win_base + win_span) return;
        const offset = address - win_base;
        const aligned = offset & ~@as(u32, 3);
        const lane = offset & 3;
        switch (aligned) {
            off.tcmprcr => {
                if (lane != 0) return;
                const byte: u8 = @truncate(value);
                if ((byte & prcr.key_mask) == prcr.key) {
                    self.unlocked = (byte & prcr.enable) != 0;
                    self.accepted_keys +%= 1;
                } else {
                    self.ignored_keys +%= 1;
                }
            },
            off.tcmwtcr => {
                if (!self.unlocked) {
                    self.blocked_writes +%= 1;
                    return;
                }
                const merged = lanes.merge(self.wtcr, lane, width, value);
                self.wtcr = @truncate(merged & 0x3);
                self.allowed_writes +%= 1;
            },
            off.tcmeccmode => {
                if (!self.unlocked) {
                    self.blocked_writes +%= 1;
                    return;
                }
                const merged = lanes.merge(self.ecc_mode_reg, lane, width, value);
                self.ecc_mode_reg = @truncate(merged & 0x3);
                self.allowed_writes +%= 1;
            },
            off.tcmeccoad => {
                if (!self.unlocked) {
                    self.blocked_writes +%= 1;
                    return;
                }
                const merged = lanes.merge(self.ecc_oad, lane, width, value);
                self.ecc_oad = @truncate(merged & 0x1);
                self.allowed_writes +%= 1;
            },
            off.tcmecc1st, off.tcmecc2st => {
                self.refused_status_writes +%= 1;
            },
            off.tcmecc1stclr => {
                const mask = lanes.merge(0, lane, width, value);
                self.ecc1st &= ~mask;
                self.ecc_clears +%= 1;
            },
            off.tcmecc2stclr => {
                const mask = lanes.merge(0, lane, width, value);
                self.ecc2st &= ~mask;
                self.ecc_clears +%= 1;
            },
            off.tcmsar => {
                self.sar = lanes.merge(self.sar, lane, width, value);
                self.allowed_writes +%= 1;
            },
            off.tcmsabarc => {
                self.sabarc = lanes.merge(self.sabarc, lane, width, value) & boundary_align_mask;
                self.allowed_writes +%= 1;
            },
            off.tcmsabars => {
                self.sabars = lanes.merge(self.sabars, lane, width, value) & boundary_align_mask;
                self.allowed_writes +%= 1;
            },
            else => {},
        }
    }

    pub fn block(self: *Tcm) periph.Block {
        return .{
            .name = "TCM",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = peekThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Tcm = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Tcm = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

fn peekThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const Tcm = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

const test_tcm = @This();
const test_memmap = chip_root.core.memmap;

const Ppb = struct {
    words: std.AutoHashMap(u32, u32),
    fn init(allocator: std.mem.Allocator) Ppb {
        return .{ .words = std.AutoHashMap(u32, u32).init(allocator) };
    }
    fn deinit(self: *Ppb) void {
        self.words.deinit();
    }
    pub fn readWord(self: *Ppb, at: u32) !u32 {
        return self.words.get(at) orelse 0;
    }
    pub fn writeWord(self: *Ppb, at: u32, value: u32) !void {
        try self.words.put(at, value);
    }
};

test "TCMPRCR enforces key 0x78 protection on wait-state and ECC configuration registers" {
    var unit = test_tcm.Tcm.init();
    try std.testing.expect(unit.quiet());
    try std.testing.expect(!unit.unlocked);

    // Locked writes to guarded registers are blocked.
    unit.write(test_tcm.win_base + test_tcm.off.tcmwtcr, 1, 2);
    unit.write(test_tcm.win_base + test_tcm.off.tcmeccmode, 1, test_tcm.ecc_mode.enable_correct);
    unit.write(test_tcm.win_base + test_tcm.off.tcmeccoad, 1, 1);
    try std.testing.expectEqual(@as(u32, 3), unit.blocked_writes);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_tcm.win_base + test_tcm.off.tcmwtcr, 1));
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_tcm.win_base + test_tcm.off.tcmeccmode, 1));
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_tcm.win_base + test_tcm.off.tcmeccoad, 1));

    // Wrong key is ignored and leaves controller locked.
    unit.write(test_tcm.win_base + test_tcm.off.tcmprcr, 1, 0xA5);
    try std.testing.expect(!unit.unlocked);
    try std.testing.expectEqual(@as(u32, 1), unit.ignored_keys);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_tcm.win_base + test_tcm.off.tcmprcr, 1));

    // Valid key 0x78 | 1 unlocks, guarded writes land, re-lock with 0x78 shuts it again.
    unit.write(test_tcm.win_base + test_tcm.off.tcmprcr, 1, test_tcm.prcr.unlock);
    try std.testing.expect(unit.unlocked);
    try std.testing.expectEqual(@as(u32, 1), unit.read(test_tcm.win_base + test_tcm.off.tcmprcr, 1));

    unit.write(test_tcm.win_base + test_tcm.off.tcmwtcr, 1, 2);
    unit.write(test_tcm.win_base + test_tcm.off.tcmeccmode, 1, test_tcm.ecc_mode.enable_correct);
    unit.write(test_tcm.win_base + test_tcm.off.tcmeccoad, 1, 1);
    try std.testing.expectEqual(@as(u32, 2), unit.read(test_tcm.win_base + test_tcm.off.tcmwtcr, 1));
    try std.testing.expectEqual(@as(u32, 3), unit.read(test_tcm.win_base + test_tcm.off.tcmeccmode, 1));
    try std.testing.expectEqual(@as(u32, 1), unit.read(test_tcm.win_base + test_tcm.off.tcmeccoad, 1));

    unit.write(test_tcm.win_base + test_tcm.off.tcmprcr, 1, test_tcm.prcr.lock);
    try std.testing.expect(!unit.unlocked);
    try std.testing.expectEqual(@as(u32, 2), unit.accepted_keys);
    unit.write(test_tcm.win_base + test_tcm.off.tcmwtcr, 1, 0);
    try std.testing.expectEqual(@as(u32, 2), unit.read(test_tcm.win_base + test_tcm.off.tcmwtcr, 1));
    try std.testing.expectEqual(@as(u32, 4), unit.blocked_writes);
}

test "TCM ECC status registers are read-only, W1C-cleared, and security boundaries align to 1 KiB" {
    var unit = test_tcm.Tcm.init();

    // Direct stores to status registers are refused.
    unit.write(test_tcm.win_base + test_tcm.off.tcmecc1st, 4, 0x1);
    unit.write(test_tcm.win_base + test_tcm.off.tcmecc2st, 4, 0x2);
    try std.testing.expectEqual(@as(u32, 2), unit.refused_status_writes);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_tcm.win_base + test_tcm.off.tcmecc1st, 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_tcm.win_base + test_tcm.off.tcmecc2st, 4));

    // Hardware-injected errors read back and clear via W1C even while TCMPRCR is locked.
    unit.injectSingleBitError(0x5);
    unit.injectDoubleBitError(0xA);
    try std.testing.expectEqual(@as(u32, 0x5), unit.read(test_tcm.win_base + test_tcm.off.tcmecc1st, 4));
    try std.testing.expectEqual(@as(u32, 0xA), unit.read(test_tcm.win_base + test_tcm.off.tcmecc2st, 4));

    unit.write(test_tcm.win_base + test_tcm.off.tcmecc1stclr, 4, 0x1);
    unit.write(test_tcm.win_base + test_tcm.off.tcmecc2stclr, 4, 0xA);
    try std.testing.expectEqual(@as(u32, 0x4), unit.read(test_tcm.win_base + test_tcm.off.tcmecc1st, 4));
    try std.testing.expectEqual(@as(u32, 0x0), unit.read(test_tcm.win_base + test_tcm.off.tcmecc2st, 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_tcm.win_base + test_tcm.off.tcmecc1stclr, 4));
    try std.testing.expectEqual(@as(u32, 2), unit.ecc_clears);

    // Security attribution and 1 KiB boundary alignment (matches ra8_hal/src/internal/tcm.zig).
    unit.write(test_tcm.win_base + test_tcm.off.tcmsar, 4, 0x3);
    unit.write(test_tcm.win_base + test_tcm.off.tcmsabarc, 4, 0x0001_03FF);
    unit.write(test_tcm.win_base + test_tcm.off.tcmsabars, 4, 0x2001_0555);
    try std.testing.expectEqual(@as(u32, 0x3), unit.read(test_tcm.win_base + test_tcm.off.tcmsar, 4));
    try std.testing.expectEqual(@as(u32, 0x0001_0000), unit.read(test_tcm.win_base + test_tcm.off.tcmsabarc, 4));
    try std.testing.expectEqual(@as(u32, 0x2001_0400), unit.read(test_tcm.win_base + test_tcm.off.tcmsabars, 4));
}

test "ITCMCR and DTCMCR expose 128 KiB SZ read-only, enable at reset, and gate dynamic backing" {
    var ppb = Ppb.init(std.testing.allocator);
    defer ppb.deinit();

    var unit = test_tcm.Tcm.init();
    try unit.prime(&ppb);
    try std.testing.expectEqual(@as(u32, 128 * 1024), unit.itcmSizeBytes());
    try std.testing.expectEqual(@as(u32, 128 * 1024), unit.dtcmSizeBytes());
    try std.testing.expect(unit.itcmEnabled());
    try std.testing.expect(unit.dtcmEnabled());
    try std.testing.expectEqual(@as(u32, 0x41), try ppb.readWord(test_memmap.memsysctl.itcmcr));
    try std.testing.expectEqual(@as(u32, 0x41), try ppb.readWord(test_memmap.memsysctl.dtcmcr));

    // Firmware tries to overwrite SZ bits along with EN|RMW -> SZ stays 0x8 (128 KiB).
    const next_itcm = unit.observeControlWrite(test_memmap.memsysctl.itcmcr, 0xFFFF_FF03).?;
    try std.testing.expectEqual(@as(u32, 0x43), next_itcm);
    try std.testing.expect(unit.itcmEnabled());
    try std.testing.expectEqual(@as(u32, 128 * 1024), unit.itcmSizeBytes());

    // Backing maps ITCM (128 KiB at 0x0) and upper DTCM (64..128 KiB at 0x2001_0000).
    var store = try Store.init(null);
    defer store.deinit();
    try std.testing.expect(!store.backed(test_memmap.itcm_base, 4));
    try std.testing.expect(!store.backed(test_memmap.dtcm_end, 4));

    try unit.syncBacking(&store);
    try std.testing.expect(store.backed(test_memmap.itcm_base, 4));
    try std.testing.expect(store.backed(test_memmap.itcm_base + 128 * 1024 - 4, 4));
    try std.testing.expect(!store.backed(test_memmap.itcm_base + 128 * 1024, 4));
    try std.testing.expect(store.backed(test_memmap.dtcm_base, 4));
    try std.testing.expect(store.backed(test_memmap.dtcm_base + 128 * 1024 - 4, 4));
    try std.testing.expect(!store.backed(test_memmap.dtcm_base + 128 * 1024, 4));

    // Clearing ITCMCR.EN hides ITCM from guest accesses while preserving SRAM contents across re-enable.
    try store.write(.cpu0, test_memmap.itcm_base + 0x20, &.{ 0xDE, 0xAD, 0xBE, 0xEF });
    try std.testing.expectEqual(@as(u32, 0x40), unit.observeControlWrite(test_memmap.memsysctl.itcmcr, 0).?);
    try std.testing.expect(!unit.itcmEnabled());
    try unit.syncBacking(&store);
    try std.testing.expect(!store.backed(test_memmap.itcm_base, 4));
    try std.testing.expect(!store.allowsExec(test_memmap.itcm_base, 2));

    try std.testing.expectEqual(@as(u32, 0x41), unit.observeControlWrite(test_memmap.memsysctl.itcmcr, test_tcm.cr.en).?);
    try unit.syncBacking(&store);
    try std.testing.expect(store.backed(test_memmap.itcm_base, 4));
    try std.testing.expect(store.allowsExec(test_memmap.itcm_base, 2));
    var readback: [4]u8 = undefined;
    try store.read(.cpu0, test_memmap.itcm_base + 0x20, &readback);
    try std.testing.expectEqualSlices(u8, &.{ 0xDE, 0xAD, 0xBE, 0xEF }, &readback);

    // Explicit disabled-at-reset config still leaves ITCM unmapped until firmware enables EN.
    const disabled_cfg = test_tcm.Tcm.initWithConfig(.{ .itcm_reset_enabled = false });
    try std.testing.expect(!disabled_cfg.itcmEnabled());
    try std.testing.expectEqual(@as(u32, 0x40), disabled_cfg.itcmcr);

    // Configurable sizing validates sizes up to 128 KiB and rejects invalid sizes.
    try unit.configureSizes(64 * 1024, 32 * 1024);
    try std.testing.expectEqual(@as(u32, 64 * 1024), unit.itcmSizeBytes());
    try std.testing.expectEqual(@as(u32, 32 * 1024), unit.dtcmSizeBytes());
    try std.testing.expectError(error.InvalidTcmSize, unit.configureSizes(256 * 1024, 64 * 1024));
    try std.testing.expectError(error.InvalidTcmSize, unit.configureSizes(12 * 1024, 64 * 1024));
}
