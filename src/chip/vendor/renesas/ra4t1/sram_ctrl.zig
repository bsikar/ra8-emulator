//! RA4T1 SRAM Control (`0x4000_2000`) register window and SEC-DED ECC hook
//! (R01UH0999EJ0140 Rev.1.40 Ch. 38).
const chip = @import("../../../root.zig");

const sram_ecc_hook = chip.core.cpu.memory.sram_ecc;

pub const win_base: u32 = 0x4000_2000;
pub const win_size: u32 = 0x100;

pub const ofs = struct {
    pub const parioad: u32 = 0x00;
    pub const sramprcr: u32 = 0x04;
    pub const sramwtsc: u32 = 0x08;
    pub const sramprcr2: u32 = 0x0C;
    pub const eccmode: u32 = 0xC0;
    pub const ecc2sts: u32 = 0xC1;
    pub const ecc1stsen: u32 = 0xC2;
    pub const ecc1sts: u32 = 0xC3;
    pub const eccprcr: u32 = 0xC4;
    pub const eccprcr2: u32 = 0xD0;
    pub const eccetst: u32 = 0xD4;
    pub const eccoad: u32 = 0xD8;
};

pub fn readReg(self: anytype, address: u32, width: u3) u32 {
    if (address < win_base or address - win_base >= win_size) return 0;
    const val: u32 = switch (address - win_base) {
        ofs.parioad => self.parioad,
        ofs.sramprcr => self.sramprcr,
        ofs.sramwtsc => self.sramwtsc,
        ofs.sramprcr2 => self.sramprcr2,
        ofs.eccmode => self.eccmode,
        ofs.ecc2sts => self.ecc2sts,
        ofs.ecc1stsen => self.ecc1stsen,
        ofs.ecc1sts => self.ecc1sts,
        ofs.eccprcr => self.eccprcr,
        ofs.eccprcr2 => self.eccprcr2,
        ofs.eccetst => self.eccetst,
        ofs.eccoad => self.eccoad,
        else => 0,
    };
    return maskWidth(val, width);
}

pub fn writeReg(self: anytype, address: u32, width: u3, value: u32) void {
    if (width == 0 or address < win_base or address - win_base >= win_size) return;
    const off = address - win_base;
    const b: u8 = @truncate(value);
    if (off < ofs.eccmode) {
        writeSramBase(self, off, b);
    } else {
        writeEccReg(self, off, b);
    }
}

fn writeSramBase(self: anytype, off: u32, b: u8) void {
    switch (off) {
        ofs.sramprcr => writeKeyedBit(&self.sramprcr, b),
        ofs.parioad => if ((self.sramprcr & 1) != 0) {
            self.parioad = b & 1;
        },
        ofs.sramprcr2 => writeKeyedBit(&self.sramprcr2, b),
        ofs.sramwtsc => if ((self.sramprcr2 & 1) != 0) {
            self.sramwtsc = b & 1;
        },
        else => {},
    }
}

fn writeEccReg(self: anytype, off: u32, b: u8) void {
    switch (off) {
        ofs.eccprcr => writeKeyedBit(&self.eccprcr, b),
        ofs.eccprcr2 => writeKeyedBit(&self.eccprcr2, b),
        ofs.eccmode => setEccMode(self, b & 3),
        ofs.ecc2sts => self.ecc2sts &= b,
        ofs.ecc1stsen => self.ecc1stsen = b & 1,
        ofs.ecc1sts => self.ecc1sts &= b,
        ofs.eccetst => setEccTest(self, b & 1),
        ofs.eccoad => if ((self.eccprcr2 & 1) != 0) {
            self.eccoad = b & 1;
        },
        else => {},
    }
}

fn writeKeyedBit(target: *u8, b: u8) void {
    if ((b >> 1) == 0x78) target.* = b & 1;
}

pub fn hookFor(comptime Owner: type, self: *Owner) sram_ecc_hook.Hook {
    const Callbacks = struct {
        fn onRead(ctx: *anyopaque, sram_bytes: []const u8, offset: usize, into: []u8) bool {
            const owner: *Owner = @ptrCast(@alignCast(ctx));
            return handleRead(owner, sram_bytes, offset, into);
        }

        fn onWrite(ctx: *anyopaque, sram_bytes: []const u8, offset: usize, bytes: []const u8) bool {
            const owner: *Owner = @ptrCast(@alignCast(ctx));
            return handleWrite(owner, sram_bytes, offset, bytes);
        }
    };
    return .{
        .context = self,
        .active = &self.ecc_active,
        .onRead = Callbacks.onRead,
        .onWrite = Callbacks.onWrite,
    };
}

fn setEccMode(self: anytype, mode: u8) void {
    self.eccmode = mode;
    self.ecc_active = (self.eccmode != 0) or (self.eccetst != 0);
}

fn setEccTest(self: anytype, tst: u8) void {
    self.eccetst = tst;
    self.ecc_active = (self.eccmode != 0) or (self.eccetst != 0);
}

fn handleRead(self: anytype, sram_bytes: []const u8, offset: usize, into: []u8) bool {
    const line_off: usize = offset & ~@as(usize, 7);
    if (line_off + 8 > sram_bytes.len) return false;
    const line: *const [8]u8 = @ptrCast(sram_bytes[line_off..][0..8]);
    if ((self.eccetst & 1) != 0) {
        self.ecc_table.readBypass(@intCast(line_off), line, @intCast(offset & 7), into);
        return true;
    }
    if ((self.eccmode & 3) == 3) {
        switch (self.ecc_table.check(@intCast(line_off), line)) {
            .clean => {},
            .corrected => if ((self.ecc1stsen & 1) != 0) {
                self.ecc1sts |= 1;
            },
            .uncorrectable => self.ecc2sts |= 1,
        }
    }
    return false;
}

fn handleWrite(self: anytype, sram_bytes: []const u8, offset: usize, bytes: []const u8) bool {
    const line_off: usize = offset & ~@as(usize, 7);
    if (line_off + 8 > sram_bytes.len) return false;
    const line: *const [8]u8 = @ptrCast(sram_bytes[line_off..][0..8]);
    if ((self.eccetst & 1) != 0) {
        self.ecc_table.writeBypass(@intCast(line_off), line, @intCast(offset & 7), bytes);
        return true;
    }
    self.ecc_table.clear(@intCast(line_off));
    return false;
}

fn maskWidth(value: u32, width: u3) u32 {
    return switch (width) {
        0 => 0,
        1 => value & 0xFF,
        2 => value & 0xFFFF,
        else => value,
    };
}
