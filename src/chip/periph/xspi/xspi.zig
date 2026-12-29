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

const dotf_mod = @import("../dotf/dotf.zig");
const octaclk = @import("../octaclk.zig");
const periph = @import("../registry.zig");
const xspi_nor = @import("nor.zig");

pub const nor = xspi_nor;
const lanes = @import("../lanes.zig");
pub const reset = @import("reset.zig");
pub const xip = @import("xip.zig");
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
    /// CDCTL0.TRNUM[14:13]: number of slots to run minus 1 (0 = slot 0, 1 = slots 0..1).
    pub const trnum_shift: u5 = 13;
    pub const trnum_mask: u32 = 0x3;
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

    /// The opcode byte, recovered from the left-justified CMD field: the
    /// driver puts a one-byte opcode in the high half of CMD and a two-byte
    /// one across both.
    pub fn opcode(cdt: u32) u8 {
        const size = (cdt >> pos_cmdsize) & mask_cmdsize;
        const command = (cdt >> pos_cmd) & mask_cmd;
        const shift: u5 = @intCast(8 * (2 -| size));
        return @truncate(command >> shift);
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
    part_cs1: ?xspi_nor.Nor = null,
    octa: ?*const octaclk.Octa = null,
    dotf: ?*const dotf_mod.Dotf = null,
    dotf_channel: usize = 0,
    xip_reads: u32 = 0,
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
            self.stalled == 0 and self.xip_reads == 0;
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
                const trnum = (word >> field.trnum_shift) & field.trnum_mask;
                self.executeSlot(0);
                if (trnum >= 1) self.executeSlot(1);
                self.complete = true;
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

    fn buffer(self: *Xspi, slot_idx: u32, index: u32) *u32 {
        return &self.shadow[(off_cdbuf / 4) + slot_idx * 4 + index];
    }

    /// Run the slot-0 command and raise CMDCMP. A refused command still
    /// completes: the engine has done with the descriptor either way, and a
    /// driver polling CMDCMP would otherwise hang on a mistake the report
    /// already names.
    fn executeSlot(self: *Xspi, slot_idx: u32) void {
        const cdt = self.buffer(slot_idx, slot.cdt).*;
        const address = self.buffer(slot_idx, slot.address).*;
        const size = descriptor.dataSize(cdt);
        if (self.resetting.step(descriptor.opcode(cdt))) self.write_enabled = false;
        switch (@as(Opcode, @fromBackingInt(@intCast(descriptor.opcode(cdt))))) {
            .read_id => self.buffer(slot_idx, slot.data0).* = if (self.part) |flash| flash.jedecWord() else 0,
            .read_status => self.buffer(slot_idx, slot.data0).* = if (self.write_enabled) status.wel else 0,
            .write_enable => self.write_enabled = true,
            .read => self.doRead(slot_idx, address, size),
            .page_program => self.doProgram(slot_idx, address, size),
            .sector_erase => self.doErase(address),
            else => {},
        }
    }

    fn doRead(self: *Xspi, slot_idx: u32, address: u32, size: u32) void {
        if (!self.fits(address, size)) return;
        var words = [2]u32{ 0, 0 };
        for (0..size) |index| {
            const value: u32 = self.part.?.byte(address + @as(u32, @intCast(index)));
            const shift: u5 = @intCast((index % 4) * 8);
            words[index / 4] |= value << shift;
        }
        self.buffer(slot_idx, slot.data0).* = words[0];
        self.buffer(slot_idx, slot.data1).* = words[1];
        self.reads +%= 1;
    }

    /// Program the data bytes into the part. NOR only clears bits, so this
    /// cannot put a one back where a previous program took it away, and the
    /// address counter is only as wide as a page, so a tail past the end of
    /// the page lands back at the start of the same page.
    fn doProgram(self: *Xspi, slot_idx: u32, address: u32, size: u32) void {
        if (!self.armed()) return;
        if (!self.fitsProgram(address, size)) return;
        if (self.part.?.crossesPage(address, size)) self.wrapped +%= 1;
        const words = [2]u32{ self.buffer(slot_idx, slot.data0).*, self.buffer(slot_idx, slot.data1).* };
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

    /// Memory-mapped XIP read on CS0 (`0x8000_0000`/`0x7000_0000`) or CS1 (`0x9000_0000`/`0x7800_0000`).
    pub fn readXip(self: *Xspi, cs: u1, address: u32, width: u3) u32 {
        self.xip_reads +%= 1;
        const dev = if (cs == 0) self.part else self.part_cs1;
        return xip.readWord(dev, self.dotf, self.dotf_channel, xip.csBase(self.dotf_channel, cs), address, width);
    }

    pub fn xipBlock(self: *Xspi, cs: u1) periph.Block {
        const base = xip.csBase(self.dotf_channel, cs);
        const span = xip.csSpan(self.dotf_channel);
        return .{
            .name = if (cs == 0) "XSPI XIP CS0" else "XSPI XIP CS1",
            .base = base,
            .size = span,
            .context = self,
            .readFn = if (cs == 0) readXipCs0Thunk else readXipCs1Thunk,
            .writeFn = ignoreXipWrite,
        };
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

fn readXipCs0Thunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Xspi = @ptrCast(@alignCast(context));
    return self.readXip(0, address, width);
}

fn readXipCs1Thunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Xspi = @ptrCast(@alignCast(context));
    return self.readXip(1, address, width);
}

fn ignoreXipWrite(_: *anyopaque, _: u32, _: u3, _: u32) void {}

/// The address of a slot-0 command-descriptor word, so a test or a later
/// slice does not do the arithmetic itself.
pub fn bufferAddress(index: u32) u32 {
    return win_base + off_cdbuf + index * 4;
}

test "XSPI XIP reads CS0 and CS1 through NOR and applies active DOTF AES-CTR" {
    const Mem = struct {
        data: [64]u8 = @splat(0xFF),

        fn cap(_: *const anyopaque) u32 {
            return 64;
        }

        fn jedec(_: *const anyopaque) u24 {
            return 0xEF4018;
        }

        fn readByte(ctx: *const anyopaque, addr: u32) u8 {
            const s: *const @This() = @ptrCast(@alignCast(ctx));
            return s.data[addr];
        }

        fn prog(ctx: *anyopaque, addr: u32, val: u8) bool {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.data[addr] &= val;
            return true;
        }

        fn erase(_: *anyopaque, _: u32) void {}

        const vtable: xspi_nor.Nor.VTable = .{
            .capacityFn = cap,
            .jedecWordFn = jedec,
            .byteFn = readByte,
            .programFn = prog,
            .eraseFn = erase,
        };

        fn norHandle(self: *@This()) xspi_nor.Nor {
            return .{ .context = self, .vtable = &vtable, .page_len = 16 };
        }
    };
    var cs0: Mem = .{};
    var cs1: Mem = .{};
    cs0.data[0] = 0x11;
    cs0.data[1] = 0x22;
    cs0.data[2] = 0x33;
    cs0.data[3] = 0x44;
    cs1.data[0] = 0xAA;
    cs1.data[1] = 0xBB;
    var cipher = dotf_mod.Dotf.init();
    var ctrl: Xspi = .{ .part = cs0.norHandle(), .part_cs1 = cs1.norHandle(), .dotf = &cipher };
    try std.testing.expectEqual(@as(u32, 0x4433_2211), ctrl.readXip(0, xip.xspi0_cs0_base, 4));
    try std.testing.expectEqual(@as(u32, 0xBBAA), ctrl.readXip(1, xip.xspi0_cs1_base, 2));

    // Activate DOTF over 0x8000_0000 and verify XIP read decrypts transparently.
    cipher.write(dotf_mod.win_base + dotf_mod.off.convaread, 4, xip.xspi0_cs0_base);
    cipher.write(dotf_mod.win_base + dotf_mod.off.convareast, 4, xip.xspi0_cs0_base);
    cipher.write(dotf_mod.win_base + dotf_mod.off.reg00, 4, (1 << 9) | (1 << 24) | (2 << 28));
    const k: [16]u8 = @splat(0x42);
    cipher.channels[0].setKeyIv(&k, @splat(0x13));
    const enc = ctrl.readXip(0, xip.xspi0_cs0_base, 4);
    try std.testing.expect(enc != 0x4433_2211);
    var roundtrip: [4]u8 = undefined;
    std.mem.writeInt(u32, &roundtrip, enc, .little);
    cipher.decryptXip(0, xip.xspi0_cs0_base, &roundtrip);
    try std.testing.expectEqual(@as(u32, 0x4433_2211), std.mem.readInt(u32, &roundtrip, .little));
}

test {
    _ = nor;
    _ = xip;
    _ = xspi1;
}
