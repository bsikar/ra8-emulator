//! XSPI0 manual-command engine at 0x4026_8000 backed by `nor.zig`.
//!
//! Firmware fills slot-0 descriptor words in CDBUF, sets CDCTL0.TRREQ, polls
//! INTS.CMDCMP, and clears via INTC. Commands complete synchronously (WIP reads
//! 0). Hardware rules enforced:
//! - WREN sets the write-enable latch; program/erase require it and clear it.
//! - Slot 0 holds 8 bytes max; >8-byte or out-of-range descriptors are refused.
//! - Page programs wrap within a 256-byte page (counted); reads stream linearly.
//! - INTS rejects direct writes (clear only via INTC); narrow writes merge lanes.
//!
//! Memory-mapped CSa reads, timing/calibration, slot 1, and INTE masks are not
//! modelled.

const std = @import("std");

const octaclk = @import("../octaclk.zig");
const periph = @import("../registry.zig");
const xspi_nor = @import("nor.zig");

pub const nor = xspi_nor;
const lanes = @import("../lanes.zig");
pub const reset = @import("reset.zig");
pub const xspi1 = @import("xspi1.zig");

/// XSPI0 geometry.
pub const win_base: u32 = 0x4026_8000;
pub const win_span: u32 = 0x200;

/// The registers this model interprets. Everything else in the window is
/// shadow.
pub const off_cdctl0: u32 = 0x070;
const off_cdbuf: u32 = 0x080;
pub const off_ints: u32 = 0x190;
pub const off_intc: u32 = 0x194;

/// The bits dev's own masks name.
pub const field = struct {
    /// CDCTL0.TRREQ, the kick. It self-clears when the command completes.
    pub const trreq: u32 = 0x0000_0001;
    /// INTS.CMDCMP, command complete.
    pub const cmdcmp: u32 = 0x0000_0001;
};

/// The slot-0 command descriptor: four words at CDBUF.
pub const slot = struct {
    pub const cdt: u32 = 0;
    pub const address: u32 = 1;
    pub const data0: u32 = 2;
    pub const data1: u32 = 3;
    /// Bytes the two data words hold, and so the most one command can move.
    pub const data_bytes: u32 = 8;
};

/// CDT field positions and widths (ra8_hal/regs/ospi.zig).
pub const descriptor = struct {
    const pos_cmdsize: u5 = 0;
    const mask_cmdsize: u32 = 0x3;
    pub const pos_datasize: u5 = 5;
    const mask_datasize: u32 = 0xF;
    pub const pos_cmd: u5 = 16;
    const mask_cmd: u32 = 0xFFFF;

    /// The primary opcode byte from the left-justified CMD[15:0] field:
    /// both 1-byte (CMDSIZE=1) and 2-byte (CMDSIZE=2) commands transmit
    /// CMD[15:8] first (HUM Ch 44); CMDSIZE=0/3 carry no opcode.
    pub fn opcode(cdt: u32) u8 {
        const size = (cdt >> pos_cmdsize) & mask_cmdsize;
        if (size == 0 or size > 2) return 0;
        const command = (cdt >> pos_cmd) & mask_cmd;
        return @truncate(command >> 8);
    }

    pub fn dataSize(cdt: u32) u32 {
        return (cdt >> pos_datasize) & mask_datasize;
    }
};

/// The JEDEC opcodes the engine decodes. The software reset pair is
/// sequenced in reset.zig; everything else (mode switches) completes
/// without touching the part, as it does on dev.
pub const Opcode = enum(u8) {
    page_program = 0x02,
    read = 0x03,
    read_status = 0x05,
    write_enable = 0x06,
    sector_erase = 0x20,
    read_id = 0x9F,
    _,
};

/// RDSR result bits.
pub const status = struct {
    /// Write in progress. Never set here: a command completes inside the
    /// store that kicked it.
    pub const wip: u32 = 0x01;
    /// Write enable latch.
    pub const wel: u32 = 0x02;
};

const shadow_words: usize = win_span / 4;

pub const Xspi = struct {
    /// The NOR part, plugged in by the board. With none, every command that
    /// reaches for the part runs off it.
    part: ?xspi_nor.Nor = null,
    /// The OCTACLK watch, or null on a board without one, in which case the
    /// engine works the way it always did here.
    octa: ?*const octaclk.Octa = null,
    shadow: [shadow_words]u32 = @splat(0),
    /// INTS.CMDCMP, held rather than shadowed.
    complete: bool = false,
    /// The write-enable latch WREN sets and a program or erase spends.
    write_enabled: bool = false,
    /// RSTEN then RST, which drops the latch.
    resetting: reset.Sequence = .{},
    reads: u32 = 0,
    programs: u32 = 0,
    erases: u32 = 0,
    /// Programs and erases that arrived with the latch clear.
    unarmed: u32 = 0,
    /// Descriptors asking for more bytes than slot 0 holds.
    oversized: u32 = 0,
    /// Commands whose address and length run off the end of the part.
    out_of_part: u32 = 0,
    /// Programs whose tail wrapped to the start of its own page.
    wrapped: u32 = 0,
    /// Stores to INTS: firmware cannot raise a completion itself.
    faked: u32 = 0,
    /// Programs the model could not find room to hold.
    lost: u32 = 0,
    /// Kicks that went nowhere because the OSPI came out of module stop
    /// before OCTACLK was declared stable.
    stalled: u32 = 0,

    pub fn quiet(self: *const Xspi) bool {
        return self.reads == 0 and self.programs == 0 and self.erases == 0 and
            self.unarmed == 0 and self.oversized == 0 and self.out_of_part == 0 and
            self.wrapped == 0 and self.faked == 0 and self.lost == 0 and
            self.stalled == 0;
    }

    pub fn read(self: *Xspi, address: u32, width: u3) u32 {
        const offset = address -% win_base;
        if (offset >= win_span) return 0;
        const byte = offset % 4;
        return switch (offset & ~@as(u32, 3)) {
            off_ints => lanes.part(self.interrupts(), byte, width),
            // Write-one-to-clear, with nothing behind it to read.
            off_intc => 0,
            else => lanes.part(self.shadow[offset / 4], byte, width),
        };
    }

    pub fn write(self: *Xspi, address: u32, width: u3, value: u32) void {
        const offset = address -% win_base;
        if (offset >= win_span) return;
        const byte = offset % 4;
        switch (offset & ~@as(u32, 3)) {
            off_ints => self.faked +%= 1,
            off_intc => {
                if (lanes.merge(0, byte, width, value) & field.cmdcmp != 0) self.complete = false;
            },
            off_cdctl0 => {
                const word = self.store(offset, byte, width, value);
                if (word & field.trreq == 0) return;
                if (self.stalledByClock()) return;
                self.execute();
                self.shadow[offset / 4] &= ~field.trreq;
            },
            else => _ = self.store(offset, byte, width, value),
        }
    }

    /// HUM Ch 11.2.7 MSTPCRB Note 3: the OSPI module-stop bits must be
    /// written after OCTACLK is stable. Released early, the manual-command
    /// engine cannot retire CDCTL0.TRREQ after the first CDT write, so the
    /// kick lands, TRREQ stays up, CMDCMP never comes, and the driver's
    /// bounded poll gives up with a hardware timeout. That is the bench
    /// symptom ra8_hal/xspi.zig records, and it is what this returns true for.
    fn stalledByClock(self: *Xspi) bool {
        const unit = self.octa orelse return false;
        if (!unit.wedged) return false;
        self.stalled +%= 1;
        return true;
    }

    /// INTS as this model computes it.
    fn interrupts(self: *const Xspi) u32 {
        return if (self.complete) field.cmdcmp else 0;
    }

    fn store(self: *Xspi, offset: u32, byte: u32, width: u3, value: u32) u32 {
        const word = offset / 4;
        self.shadow[word] = lanes.merge(self.shadow[word], byte, width, value);
        return self.shadow[word];
    }

    fn buffer(self: *Xspi, index: u32) *u32 {
        return &self.shadow[(off_cdbuf / 4) + index];
    }

    /// Run the slot-0 command and raise CMDCMP. A refused command still
    /// completes: the engine has done with the descriptor either way, and a
    /// driver polling CMDCMP would otherwise hang on a mistake the report
    /// already names.
    fn execute(self: *Xspi) void {
        const cdt = self.buffer(slot.cdt).*;
        const address = self.buffer(slot.address).*;
        const size = descriptor.dataSize(cdt);
        if (self.resetting.step(descriptor.opcode(cdt))) self.write_enabled = false;
        switch (@as(Opcode, @fromBackingInt(@intCast(descriptor.opcode(cdt))))) {
            .read_id => self.buffer(slot.data0).* = if (self.part) |flash| flash.jedecWord() else 0,
            .read_status => self.buffer(slot.data0).* = if (self.write_enabled) status.wel else 0,
            .write_enable => self.write_enabled = true,
            .read => self.doRead(address, size),
            .page_program => self.doProgram(address, size),
            .sector_erase => self.doErase(address),
            else => {},
        }
        self.complete = true;
    }

    /// Copy the data bytes out of the part into CDD0 and CDD1.
    fn doRead(self: *Xspi, address: u32, size: u32) void {
        if (!self.fits(address, size)) return;
        var words = [2]u32{ 0, 0 };
        for (0..size) |index| {
            const value: u32 = self.part.?.byte(address + @as(u32, @intCast(index)));
            const shift: u5 = @intCast((index % 4) * 8);
            words[index / 4] |= value << shift;
        }
        self.buffer(slot.data0).* = words[0];
        self.buffer(slot.data1).* = words[1];
        self.reads +%= 1;
    }

    /// Program the data bytes into the part. NOR only clears bits, so this
    /// cannot put a one back where a previous program took it away, and the
    /// address counter is only as wide as a page, so a tail past the end of
    /// the page lands back at the start of the same page.
    fn doProgram(self: *Xspi, address: u32, size: u32) void {
        if (!self.armed()) return;
        if (!self.fitsProgram(address, size)) return;
        if (self.part.?.crossesPage(address, size)) self.wrapped +%= 1;
        const words = [2]u32{ self.buffer(slot.data0).*, self.buffer(slot.data1).* };
        for (0..size) |index| {
            const shift: u5 = @intCast((index % 4) * 8);
            const value: u8 = @truncate(words[index / 4] >> shift);
            const at = self.part.?.programStep(address, @intCast(index));
            if (!self.part.?.program(at, value)) {
                self.lost +%= 1;
                return;
            }
        }
        self.programs +%= 1;
        self.write_enabled = false;
    }

    /// Erase the 4 KiB sector the address falls in.
    fn doErase(self: *Xspi, address: u32) void {
        if (!self.armed()) return;
        const flash = self.part orelse {
            self.out_of_part +%= 1;
            return;
        };
        if (address >= flash.capacity()) {
            self.out_of_part +%= 1;
            return;
        }
        flash.erase(address);
        self.erases +%= 1;
        self.write_enabled = false;
    }

    /// The write-enable latch, checked the way the part checks it.
    fn armed(self: *Xspi) bool {
        if (self.write_enabled) return true;
        self.unarmed +%= 1;
        return false;
    }

    /// Whether slot 0 and the part can both carry a program. A program stays
    /// inside the page it started in, so the only way off the part is a start
    /// address that is already past the end of it.
    fn fitsProgram(self: *Xspi, address: u32, size: u32) bool {
        if (size > slot.data_bytes) {
            self.oversized +%= 1;
            return false;
        }
        const flash = self.part orelse {
            self.out_of_part +%= 1;
            return false;
        };
        if (address >= flash.capacity()) {
            self.out_of_part +%= 1;
            return false;
        }
        return true;
    }

    /// Whether slot 0 and the part can both carry a read, which is not paged
    /// and so really can run off the end.
    fn fits(self: *Xspi, address: u32, size: u32) bool {
        if (size > slot.data_bytes) {
            self.oversized +%= 1;
            return false;
        }
        const flash = self.part orelse {
            self.out_of_part +%= 1;
            return false;
        };
        if (!flash.holds(address, size)) {
            self.out_of_part +%= 1;
            return false;
        }
        return true;
    }

    pub fn block(self: *Xspi) periph.Block {
        return .{
            .name = "XSPI",
            .base = win_base,
            .size = win_span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Xspi = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Xspi = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

/// The address of a slot-0 command-descriptor word, so a test or a later
/// slice does not do the arithmetic itself.
pub fn bufferAddress(index: u32) u32 {
    return win_base + off_cdbuf + index * 4;
}

test {
    _ = nor;
    _ = xspi1;
}

test "descriptor.opcode extracts primary MSB for 1-byte and 2-byte CMD and 0 for size 0/3" {
    try std.testing.expectEqual(@as(u8, 0x9F), descriptor.opcode(1 | (@as(u32, 0x9F00) << descriptor.pos_cmd)));
    try std.testing.expectEqual(@as(u8, 0x9F), descriptor.opcode(2 | (@as(u32, 0x9F60) << descriptor.pos_cmd)));
    try std.testing.expectEqual(@as(u8, 0), descriptor.opcode(0 | (@as(u32, 0x9F60) << descriptor.pos_cmd)));
    try std.testing.expectEqual(@as(u8, 0), descriptor.opcode(3 | (@as(u32, 0x9F60) << descriptor.pos_cmd)));
}
