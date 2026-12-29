//! Byte-level register read/write dispatch for RA4T1 `SYSC`
//! (R01UH0999EJ0140 Rev.1.40 Ch. 8, Ch. 10, Ch. 11).
const sysc = @import("sysc.zig");

const ofs = sysc.ofs;
const prc = sysc.prc;

pub fn readByte(self: *const sysc.Sysc, offset: u32) u8 {
    if (offset < 0x0C0) return readClockLow(self, offset);
    if (offset < 0x410) return readMid(self, offset);
    return readHigh(self, offset);
}

fn readClockLow(self: *const sysc.Sysc, offset: u32) u8 {
    return switch (offset) {
        ofs.sbycr => @truncate(self.sbycr),
        ofs.sbycr + 1 => @truncate(self.sbycr >> 8),
        ofs.sckdivcr...ofs.sckdivcr + 3 => byteOf(self.sckdivcr, offset - ofs.sckdivcr),
        ofs.sckscr => self.sckscr,
        ofs.pllccr => @truncate(self.pllccr),
        ofs.pllccr + 1 => @truncate(self.pllccr >> 8),
        ofs.pllcr => self.pllcr,
        ofs.mosccr => self.mosccr,
        ofs.hococr => self.hococr,
        ofs.hococr2 => self.hococr2,
        ofs.mococr => self.mococr,
        ofs.oscsf => self.oscsf(),
        ofs.ckocr => self.ckocr,
        ofs.mocoutcr => self.mocoutcr,
        ofs.hocoutcr => self.hocoutcr,
        else => 0,
    };
}

fn readMid(self: *const sysc.Sysc, offset: u32) u8 {
    return switch (offset) {
        ofs.rstsr1 => @truncate(self.rstsr1),
        ofs.rstsr1 + 1 => @truncate(self.rstsr1 >> 8),
        ofs.lvd1cr1 => self.lvd1cr1,
        ofs.lvd1sr => self.lvd1sr,
        ofs.lvd2cr1 => self.lvd2cr1,
        ofs.lvd2sr => self.lvd2sr,
        ofs.lvdsar => @truncate(self.lvdsar),
        ofs.prcrn => @truncate(self.prcr & sysc.prcrn_mask),
        ofs.prcr => @truncate(self.prcr & sysc.prcr_mask),
        else => 0,
    };
}

fn readHigh(self: *const sysc.Sysc, offset: u32) u8 {
    return switch (offset) {
        ofs.rstsr0 => self.rstsr0,
        ofs.rstsr2 => self.rstsr2,
        ofs.momcr => self.momcr,
        ofs.lvd1cmpcr => self.lvd1cmpcr,
        ofs.lvd2cmpcr => self.lvd2cmpcr,
        ofs.lvd1cr0 => self.lvd1cr0,
        ofs.lvd2cr0 => self.lvd2cr0,
        ofs.sosccr => self.sosccr,
        ofs.somcr => self.somcr,
        ofs.lococr => self.lococr,
        ofs.locoutcr => self.locoutcr,
        else => 0,
    };
}

pub fn writeSpecial(self: *sysc.Sysc, offset: u32, width: u3, value: u32) bool {
    if (width == 2 and (offset == ofs.prcr or offset == ofs.prcrn)) {
        self.writePrcr(offset == ofs.prcrn, @truncate(value));
        return true;
    }
    if (width == 4 and offset == ofs.sckdivcr) {
        self.writeCgcWord(&self.sckdivcr, value & 0x7700_7777);
        return true;
    }
    if (width == 2 and offset == ofs.pllccr) {
        self.writeProtected16(&self.pllccr, prc.clock, @truncate(value));
        return true;
    }
    if (width == 2 and offset == ofs.sbycr) {
        self.writeProtected16(&self.sbycr, prc.low_power, @truncate(value));
        return true;
    }
    return false;
}

pub fn writeByte(self: *sysc.Sysc, offset: u32, byte: u8) void {
    if (offset >= ofs.sckdivcr and offset < ofs.sckdivcr + 4) {
        writeSckdivcrByte(self, offset - ofs.sckdivcr, byte);
        return;
    }
    if (offset < 0x0C0) {
        writeClockLow(self, offset, byte);
        return;
    }
    if (offset < 0x410) {
        writeMid(self, offset, byte);
        return;
    }
    writeHigh(self, offset, byte);
}

fn writeSckdivcrByte(self: *sysc.Sysc, byte_index: u32, byte: u8) void {
    if (!self.allows(prc.clock)) {
        self.ignored_protected +|= 1;
        return;
    }
    const shift: u5 = @intCast(byte_index * 8);
    const byte_mask: u8 = if (byte_index == 2) 0x00 else 0x77;
    const mask_32: u32 = @as(u32, 0xFF) << shift;
    self.sckdivcr = (self.sckdivcr & ~mask_32) | (@as(u32, byte & byte_mask) << shift);
}

fn writeClockLow(self: *sysc.Sysc, offset: u32, byte: u8) void {
    switch (offset) {
        ofs.sckscr => self.writeSckscr(byte),
        ofs.pllcr => self.writeProtectedByte(&self.pllcr, prc.clock, byte & 0x01),
        ofs.mosccr => self.writeProtectedByte(&self.mosccr, prc.clock, byte & 0x01),
        ofs.hococr => self.writeProtectedByte(&self.hococr, prc.clock, byte & 0x01),
        ofs.hococr2 => self.writeHococr2(byte),
        ofs.mococr => self.writeProtectedByte(&self.mococr, prc.clock, byte & 0x01),
        ofs.ckocr => self.writeProtectedByte(&self.ckocr, prc.clock, byte & 0x8F),
        ofs.mocoutcr => self.writeProtectedByte(&self.mocoutcr, prc.clock, byte),
        ofs.hocoutcr => self.writeProtectedByte(&self.hocoutcr, prc.clock, byte),
        ofs.sbycr => self.writeLpmByte(&self.sbycr, byte, 0),
        ofs.sbycr + 1 => self.writeLpmByte(&self.sbycr, byte, 8),
        else => {},
    }
}

fn writeMid(self: *sysc.Sysc, offset: u32, byte: u8) void {
    switch (offset) {
        ofs.rstsr1 => self.rstsr1 &= (@as(u16, byte) | 0xFF00),
        ofs.rstsr1 + 1 => self.rstsr1 &= ((@as(u16, byte) << 8) | 0x00FF),
        ofs.lvd1cr1 => self.writeProtectedByte(&self.lvd1cr1, prc.lvd, byte & 0x07),
        ofs.lvd1sr => self.lvd1sr = (self.lvd1sr & 0x02) | (self.lvd1sr & byte & 0x01),
        ofs.lvd2cr1 => self.writeProtectedByte(&self.lvd2cr1, prc.lvd, byte & 0x07),
        ofs.lvd2sr => self.lvd2sr = (self.lvd2sr & 0x02) | (self.lvd2sr & byte & 0x01),
        ofs.lvdsar => {
            if (!self.allows(prc.security)) {
                self.ignored_protected +|= 1;
                return;
            }
            self.lvdsar = byte & 0x03;
        },
        else => {},
    }
}

fn writeHigh(self: *sysc.Sysc, offset: u32, byte: u8) void {
    switch (offset) {
        ofs.rstsr0 => self.rstsr0 &= byte,
        ofs.rstsr2 => self.rstsr2 &= byte,
        ofs.momcr => self.writeProtectedByte(&self.momcr, prc.clock, byte),
        ofs.lvd1cmpcr => self.writeProtectedByte(&self.lvd1cmpcr, prc.lvd, byte & 0x9F),
        ofs.lvd2cmpcr => self.writeProtectedByte(&self.lvd2cmpcr, prc.lvd, byte & 0x87),
        ofs.lvd1cr0 => self.writeProtectedByte(&self.lvd1cr0, prc.lvd, byte & 0xC7),
        ofs.lvd2cr0 => self.writeProtectedByte(&self.lvd2cr0, prc.lvd, byte & 0xC7),
        ofs.sosccr => self.writeProtectedByte(&self.sosccr, prc.clock, byte & 0x01),
        ofs.somcr => self.writeProtectedByte(&self.somcr, prc.clock, byte),
        ofs.lococr => self.writeProtectedByte(&self.lococr, prc.clock, byte & 0x01),
        ofs.locoutcr => self.writeProtectedByte(&self.locoutcr, prc.clock, byte),
        else => {},
    }
}

pub fn updateLvdMon(sr: *u8, cmpcr: u8, cr0: u8, mv: u16, threshold: u16) bool {
    const enabled = (cmpcr & 0x80) != 0 and (cr0 & 0x04) != 0;
    const above = mv >= threshold;
    if (above) sr.* |= 0x02 else sr.* &= ~@as(u8, 0x02);
    if (enabled and !above) {
        sr.* |= 0x01;
        return (cr0 & 0x01) != 0;
    }
    return false;
}

fn byteOf(word: u32, index: u32) u8 {
    return @truncate(word >> @intCast(index * 8));
}
