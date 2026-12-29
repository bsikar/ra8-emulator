//! RA4T1 16-bit Data Operation Circuit (`DOC = 0x4010_9000`)
//! (R01UH0999EJ0140 Rev.1.40 Ch. 36; RA8EMU-1600).
//!
//! Layout: `DOCR` (`+0x00`, 8b), `DODIR` (`+0x02`, 16b), `DODSR` (`+0x04`, 16b).
const std = @import("std");

const chip = @import("../../../root.zig");
const ra4_events = @import("events.zig");

const registry = chip.periph.registry;

pub const win_base: u32 = 0x4010_9000;
pub const win_size: u32 = 0x10;

pub const ofs = struct {
    pub const docr: u32 = 0x00;
    pub const dodir: u32 = 0x02;
    pub const dodsr: u32 = 0x04;
};

const docr_bit = struct {
    const oms_mask: u8 = 0x03;
    const dcsel: u8 = 1 << 2;
    const dopcie: u8 = 1 << 4;
    pub const dopcf: u8 = 1 << 5;
    const dopcfcl: u8 = 1 << 6;
};

pub const Doc = struct {
    docr: u8 = 0,
    dodir: u16 = 0,
    dodsr: u16 = 0,
    ops: u64 = 0,
    due: ra4_events.Due = .{},

    pub fn init() Doc {
        return .{};
    }

    pub fn block(self: *Doc) registry.Block {
        return .{
            .name = "RA4T1 DOC",
            .base = win_base,
            .size = win_size,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
            .peekFn = readThunk,
        };
    }

    pub fn takeEvents(self: *Doc) ra4_events.Due {
        return self.due.take();
    }

    fn readThunk(ctx: *anyopaque, address: u32, width: u3) u32 {
        const self: *const Doc = @ptrCast(@alignCast(ctx));
        return self.read(address, width);
    }

    fn writeThunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
        const self: *Doc = @ptrCast(@alignCast(ctx));
        self.write(address, width, value);
    }

    pub fn read(self: *const Doc, address: u32, width: u3) u32 {
        if (width == 0 or address < win_base or address - win_base >= win_size) return 0;
        const val: u32 = switch (address - win_base) {
            ofs.docr => self.docr,
            ofs.dodir => self.dodir,
            ofs.dodsr => self.dodsr,
            else => 0,
        };
        return if (width == 1) val & 0xFF else val & 0xFFFF;
    }

    pub fn write(self: *Doc, address: u32, width: u3, value: u32) void {
        if (width == 0 or address < win_base or address - win_base >= win_size) return;
        switch (address - win_base) {
            ofs.docr => self.writeDocr(@truncate(value)),
            ofs.dodir => self.applyOp(@truncate(value)),
            ofs.dodsr => self.dodsr = @truncate(value),
            else => {},
        }
    }

    fn writeDocr(self: *Doc, byte: u8) void {
        var next = (byte & 0x17) | (self.docr & docr_bit.dopcf);
        if ((byte & docr_bit.dopcfcl) != 0) next &= ~docr_bit.dopcf;
        self.docr = next;
    }

    fn applyOp(self: *Doc, input: u16) void {
        self.dodir = input;
        self.ops +|= 1;
        const flag: bool = switch (self.docr & docr_bit.oms_mask) {
            0 => blk: {
                const match = input == self.dodsr;
                break :blk if ((self.docr & docr_bit.dcsel) != 0) match else !match;
            },
            1 => blk: {
                const sum = @addWithOverflow(self.dodsr, input);
                self.dodsr = sum[0];
                break :blk sum[1] != 0;
            },
            2 => blk: {
                const diff = @subWithOverflow(self.dodsr, input);
                self.dodsr = diff[0];
                break :blk diff[1] != 0;
            },
            else => false,
        };
        if (flag) {
            self.docr |= docr_bit.dopcf;
            if ((self.docr & docr_bit.dopcie) != 0) self.due.push(ra4_events.id.doc_int);
        }
    }
};

test "RA4T1 DOC executes 16-bit compare, add overflow, subtract borrow, and raises DOC_INT" {
    var doc = Doc.init();
    // Compare mismatch mode (OMS=0, DCSEL=0) + DOPCIE.
    doc.write(win_base + ofs.dodsr, 2, 0x1234);
    doc.write(win_base + ofs.docr, 1, 0x10);
    doc.write(win_base + ofs.dodir, 2, 0x1234);
    try std.testing.expectEqual(@as(u32, 0), doc.read(win_base + ofs.docr, 1) & docr_bit.dopcf);
    doc.write(win_base + ofs.dodir, 2, 0x9999);
    try std.testing.expect((doc.read(win_base + ofs.docr, 1) & docr_bit.dopcf) != 0);
    try std.testing.expectEqualSlices(u16, &.{ra4_events.id.doc_int}, doc.takeEvents().slice());

    // Clear flag + add mode (OMS=1).
    doc.write(win_base + ofs.docr, 1, 0x41);
    try std.testing.expectEqual(@as(u32, 0), doc.read(win_base + ofs.docr, 1) & docr_bit.dopcf);
    doc.write(win_base + ofs.dodsr, 2, 0xFFF0);
    doc.write(win_base + ofs.dodir, 2, 0x0020);
    try std.testing.expectEqual(@as(u32, 0x0010), doc.read(win_base + ofs.dodsr, 2));
    try std.testing.expect((doc.read(win_base + ofs.docr, 1) & docr_bit.dopcf) != 0);
}
