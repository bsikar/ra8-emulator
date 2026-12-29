//! Classic RA4T1 SCI channel state, 16-byte RX FIFO, and byte register codecs
//! (R01UH0999EJ0140 Rev.1.40 Ch. 24).
pub const ofs = struct {
    pub const smr: u32 = 0x00;
    pub const brr: u32 = 0x01;
    pub const scr: u32 = 0x02;
    pub const tdr: u32 = 0x03;
    pub const ssr: u32 = 0x04;
    pub const rdr: u32 = 0x05;
    pub const scmr: u32 = 0x06;
    pub const semr: u32 = 0x07;
    pub const snfr: u32 = 0x08;
    pub const simr1: u32 = 0x09;
    pub const simr2: u32 = 0x0A;
    pub const simr3: u32 = 0x0B;
    pub const sisr: u32 = 0x0C;
    pub const spmr: u32 = 0x0D;
    pub const tdrhl: u32 = 0x0E;
    pub const rdrhl: u32 = 0x10;
    pub const mddr: u32 = 0x12;
    pub const fcr: u32 = 0x14;
    pub const fdr: u32 = 0x16;
    pub const lsr: u32 = 0x18;
    pub const cdr: u32 = 0x1A;
    pub const dccr: u32 = 0x1C;
    pub const actr: u32 = 0x1D;
    pub const sptr: u32 = 0x20;
};

pub const ssr_bit = struct {
    pub const tend: u8 = 1 << 2;
    pub const per: u8 = 1 << 3;
    pub const fer: u8 = 1 << 4;
    pub const orer: u8 = 1 << 5;
    pub const rdrf: u8 = 1 << 6;
    pub const tdre: u8 = 1 << 7;
    pub const fifo_tend: u8 = 1 << 3;
    pub const fifo_rdf: u8 = 1 << 1;
};

pub const scr_bit = struct {
    pub const teie: u8 = 1 << 2;
    pub const re: u8 = 1 << 4;
    pub const te: u8 = 1 << 5;
    pub const rie: u8 = 1 << 6;
    pub const tie: u8 = 1 << 7;
};

pub const Channel = struct {
    smr: u8 = 0x00,
    brr: u8 = 0xFF,
    scr: u8 = 0x00,
    tdr: u8 = 0xFF,
    ssr: u8 = ssr_bit.tdre | ssr_bit.tend,
    rdr: u8 = 0x00,
    scmr: u8 = 0xF2,
    semr: u8 = 0x00,
    snfr: u8 = 0x00,
    simr1: u8 = 0x00,
    simr2: u8 = 0x00,
    simr3: u8 = 0x00,
    sisr: u8 = 0x00,
    spmr: u8 = 0x00,
    mddr: u8 = 0xFF,
    fcr: u16 = 0xF800,
    fdr: u16 = 0x0000,
    lsr: u16 = 0x0000,
    cdr: u16 = 0x0000,
    dccr: u8 = 0x00,
    actr: u8 = 0x00,
    sptr: u8 = 0x03,
    rx_fifo: [16]u8 = @splat(0),
    rx_head: u8 = 0,
    rx_len: u8 = 0,
    tx_count: u64 = 0,
    rx_count: u64 = 0,
    last_tx: u8 = 0,

    pub fn fifoEnabled(self: *const Channel) bool {
        return (self.fcr & 0x0001) != 0;
    }

    fn rxTrigger(self: *const Channel) u8 {
        const raw: u8 = @truncate((self.fcr >> 8) & 0x0F);
        return if (raw == 0) 16 else raw;
    }

    pub fn syncFifoStatus(self: *Channel) void {
        self.fdr = @as(u16, self.rx_len) & 0x1F;
        if (self.rx_len >= self.rxTrigger()) {
            self.ssr |= ssr_bit.fifo_rdf;
        } else {
            self.ssr &= ~ssr_bit.fifo_rdf;
        }
    }

    pub fn resetRxFifo(self: *Channel) void {
        self.rx_head = 0;
        self.rx_len = 0;
        self.lsr &= ~@as(u16, 0x0001);
        self.syncFifoStatus();
    }

    pub fn receiveByte(self: *Channel, byte: u8) bool {
        if ((self.scr & scr_bit.re) == 0) return false;
        if (self.fifoEnabled()) return self.receiveFifoByte(byte);
        if ((self.ssr & ssr_bit.rdrf) != 0) self.ssr |= ssr_bit.orer;
        self.rdr = byte;
        self.ssr |= ssr_bit.rdrf;
        self.rx_count +%= 1;
        return true;
    }

    fn receiveFifoByte(self: *Channel, byte: u8) bool {
        if (self.rx_len >= self.rx_fifo.len) {
            self.lsr |= 0x0001; // ORER in FIFO mode
            return false;
        }
        const tail: usize = (@as(usize, self.rx_head) + self.rx_len) % self.rx_fifo.len;
        self.rx_fifo[tail] = byte;
        self.rx_len += 1;
        self.rdr = self.rx_fifo[self.rx_head];
        self.rx_count +%= 1;
        self.syncFifoStatus();
        return true;
    }

    pub fn popRxFifo(self: *Channel) u8 {
        if (self.rx_len == 0) return self.rdr;
        const out = self.rx_fifo[self.rx_head];
        self.rx_head = @intCast((@as(usize, self.rx_head) + 1) % self.rx_fifo.len);
        self.rx_len -= 1;
        self.rdr = if (self.rx_len > 0) self.rx_fifo[self.rx_head] else out;
        self.syncFifoStatus();
        return out;
    }
};

pub fn applyFcr(ch: *Channel, value: u16) void {
    const reset_rx = (value & 0x0002) != 0;
    ch.fcr = value & ~@as(u16, 0x0006); // RFRST and TFRST self-clear
    if (reset_rx) ch.resetRxFifo() else ch.syncFifoStatus();
}

pub fn readByte(ch: *const Channel, offset: u32) u8 {
    if (offset < ofs.tdrhl) return readCoreByte(ch, offset);
    return readExtByte(ch, offset);
}

fn readCoreByte(ch: *const Channel, offset: u32) u8 {
    return switch (offset) {
        ofs.smr => ch.smr,
        ofs.brr => ch.brr,
        ofs.scr => ch.scr,
        ofs.tdr => ch.tdr,
        ofs.ssr => if (ch.fifoEnabled()) (ch.ssr & 0x72) | ssr_bit.tdre | ssr_bit.fifo_tend else ch.ssr,
        ofs.rdr => ch.rdr,
        ofs.scmr => ch.scmr,
        ofs.semr => ch.semr,
        ofs.snfr => ch.snfr,
        ofs.simr1 => ch.simr1,
        ofs.simr2 => ch.simr2,
        ofs.simr3 => ch.simr3,
        ofs.sisr => ch.sisr,
        ofs.spmr => ch.spmr,
        else => 0,
    };
}

fn readExtByte(ch: *const Channel, offset: u32) u8 {
    return switch (offset) {
        ofs.tdrhl => ch.tdr,
        ofs.tdrhl + 1 => 0xFF,
        ofs.rdrhl => ch.rdr,
        ofs.rdrhl + 1 => 0,
        ofs.mddr => ch.mddr,
        ofs.fcr => @truncate(ch.fcr),
        ofs.fcr + 1 => @truncate(ch.fcr >> 8),
        ofs.fdr => @truncate(ch.fdr),
        ofs.fdr + 1 => @truncate(ch.fdr >> 8),
        ofs.lsr => @truncate(ch.lsr),
        ofs.lsr + 1 => @truncate(ch.lsr >> 8),
        ofs.cdr => @truncate(ch.cdr),
        ofs.cdr + 1 => @truncate(ch.cdr >> 8),
        ofs.dccr => ch.dccr,
        ofs.actr => ch.actr,
        ofs.sptr => ch.sptr,
        else => 0,
    };
}

pub fn writeExtByte(ch: *Channel, offset: u32, byte: u8) void {
    switch (offset) {
        ofs.mddr => if ((ch.scr & (scr_bit.te | scr_bit.re)) == 0) {
            ch.mddr = byte;
        },
        ofs.fcr => applyFcr(ch, (ch.fcr & 0xFF00) | byte),
        ofs.fcr + 1 => applyFcr(ch, (ch.fcr & 0x00FF) | (@as(u16, byte) << 8)),
        ofs.lsr => ch.lsr &= (@as(u16, byte) | 0xFF00),
        ofs.dccr => ch.dccr = byte,
        ofs.actr => ch.actr = byte,
        ofs.sptr => ch.sptr = byte,
        else => {},
    }
}
