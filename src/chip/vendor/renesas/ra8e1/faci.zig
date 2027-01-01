//! RA8E1 Flash Sequencer (`FACI_HP` command @ `0x4010_0000`, registers @ `0x4011_E000`).
//!
//! Addresses and register offsets match `R01UH1129EJ0110` Ch 50 and `R7FA8E1AF.h`.
const std = @import("std");

const Guest = @import("../../../core/cpu/memory/guest/guest.zig").Guest;
const lanes = @import("../../../periph/lanes.zig");
const periph = @import("../../../periph/registry.zig");

pub const cmd_base: u32 = 0x4010_0000;
pub const cmd_span: u32 = 0x10;
pub const reg_base: u32 = 0x4011_E000;
pub const reg_span: u32 = 0x200;

pub const off = struct {
    pub const fastat: u32 = 0x010;
    pub const faeint: u32 = 0x014;
    pub const frdyie: u32 = 0x018;
    pub const fsaddr: u32 = 0x030;
    pub const feaddr: u32 = 0x034;
    pub const fmeprot: u32 = 0x044;
    pub const fstatr: u32 = 0x080;
    pub const fentryr: u32 = 0x084;
    pub const fckmhz: u32 = 0x0DC;
};

pub const field = struct {
    pub const fstatr_frdy: u32 = 1 << 15;
    pub const fentryr_key: u16 = 0xAA00;
    pub const fentryr_mask: u16 = 0x0081;
    pub const fmeprot_key: u16 = 0xD900;
};

pub const cmd = struct {
    pub const block_erase: u8 = 0x20;
    pub const status_clear: u8 = 0x50;
    pub const blank_check: u8 = 0x71;
    pub const forced_stop: u8 = 0xB3;
    pub const confirm: u8 = 0xD0;
    pub const program: u8 = 0xE8;
};

const SeqState = enum {
    idle,
    await_erase_confirm,
    await_blank_confirm,
    await_prog_count,
    await_prog_data,
    await_prog_confirm,
};

pub const Faci = struct {
    shadow: [reg_span / 4]u32 = initShadow(),
    memory: ?Guest = null,
    state: SeqState = .idle,
    prog_words_left: u16 = 0,
    prog_buf: [128]u8 = @splat(0xFF),
    prog_len: usize = 0,
    commands: u32 = 0,
    erases: u32 = 0,
    programs: u32 = 0,

    fn initShadow() [reg_span / 4]u32 {
        var regs: [reg_span / 4]u32 = @splat(0);
        regs[off.fstatr / 4] = field.fstatr_frdy;
        return regs;
    }

    pub fn init() Faci {
        return .{};
    }

    pub fn readReg(self: *const Faci, address: u32, width: u3) u32 {
        const offset = address -% reg_base;
        if (offset >= reg_span) return 0;
        return lanes.part(self.shadow[offset / 4], lanes.lane(offset), width);
    }

    pub fn writeReg(self: *Faci, address: u32, width: u3, value: u32) void {
        const offset = address -% reg_base;
        if (offset >= reg_span) return;
        const word_off = offset & ~@as(u32, 3);
        if (word_off == off.fstatr) return;
        if (word_off == off.fentryr) {
            const v: u16 = @truncate(value);
            if ((v & 0xFF00) == field.fentryr_key) self.shadow[off.fentryr / 4] = v & field.fentryr_mask;
            return;
        }
        if (word_off == off.fmeprot) {
            const v: u16 = @truncate(value);
            if ((v & 0xFF00) == field.fmeprot_key) self.shadow[off.fmeprot / 4] = v & 0x0001;
            return;
        }
        const idx = word_off / 4;
        self.shadow[idx] = lanes.merge(self.shadow[idx], lanes.lane(offset), width, value);
    }

    pub fn writeCmd(self: *Faci, _: u32, width: u3, value: u32) void {
        self.commands +%= 1;
        const byte: u8 = @truncate(value);
        switch (self.state) {
            .idle => self.startCommand(byte),
            .await_erase_confirm => {
                if (byte == cmd.confirm) self.performErase();
                self.state = .idle;
            },
            .await_blank_confirm => self.state = .idle,
            .await_prog_count => {
                self.prog_words_left = byte;
                self.prog_len = 0;
                self.state = if (byte == 0) .await_prog_confirm else .await_prog_data;
            },
            .await_prog_data => self.pushProgramWord(width, value),
            .await_prog_confirm => {
                if (byte == cmd.confirm) self.performProgram();
                self.state = .idle;
            },
        }
    }

    fn startCommand(self: *Faci, byte: u8) void {
        switch (byte) {
            cmd.block_erase => self.state = .await_erase_confirm,
            cmd.blank_check => self.state = .await_blank_confirm,
            cmd.program => self.state = .await_prog_count,
            cmd.status_clear, cmd.forced_stop => {
                self.shadow[off.fastat / 4] = 0;
                self.shadow[off.fstatr / 4] = field.fstatr_frdy;
                self.state = .idle;
            },
            else => {},
        }
    }

    fn pushProgramWord(self: *Faci, width: u3, value: u32) void {
        const bytes: usize = if (width >= 2) 2 else 1;
        if (self.prog_len + bytes <= self.prog_buf.len) {
            self.prog_buf[self.prog_len] = @truncate(value);
            if (bytes == 2) self.prog_buf[self.prog_len + 1] = @truncate(value >> 8);
            self.prog_len += bytes;
        }
        self.prog_words_left -|= 1;
        if (self.prog_words_left == 0) self.state = .await_prog_confirm;
    }

    fn performErase(self: *Faci) void {
        self.erases +%= 1;
        const guest = self.memory orelse return;
        const addr = self.shadow[off.fsaddr / 4];
        const span: usize = if (addr >= 0x2700_0000 and addr < 0x2700_3000) 64 else 8192;
        var ones: [64]u8 = @splat(0xFF);
        var done: usize = 0;
        while (done < span) : (done += ones.len) {
            guest.program(addr +% @as(u32, @intCast(done)), &ones) catch return;
        }
    }

    fn performProgram(self: *Faci) void {
        self.programs +%= 1;
        const guest = self.memory orelse return;
        const addr = self.shadow[off.fsaddr / 4];
        guest.program(addr, self.prog_buf[0..self.prog_len]) catch return;
    }

    pub fn cmdBlock(self: *Faci) periph.Block {
        return .{
            .name = "RA8E1 FACI CMD",
            .base = cmd_base,
            .size = cmd_span,
            .context = self,
            .readFn = cmdReadThunk,
            .writeFn = cmdWriteThunk,
        };
    }

    pub fn regBlock(self: *Faci) periph.Block {
        return .{
            .name = "RA8E1 FACI REGS",
            .base = reg_base,
            .size = reg_span,
            .context = self,
            .readFn = regReadThunk,
            .writeFn = regWriteThunk,
        };
    }
};

fn cmdReadThunk(_: *anyopaque, _: u32, _: u3) u32 {
    return 0;
}

fn cmdWriteThunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Faci = @ptrCast(@alignCast(ctx));
    self.writeCmd(address, width, value);
}

fn regReadThunk(ctx: *anyopaque, address: u32, width: u3) u32 {
    const self: *Faci = @ptrCast(@alignCast(ctx));
    return self.readReg(address, width);
}

fn regWriteThunk(ctx: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Faci = @ptrCast(@alignCast(ctx));
    self.writeReg(address, width, value);
}

test "RA8E1 FACI reports FRDY, gates FENTRYR on 0xAA00 key, and tracks erase/program commands" {
    var unit = Faci.init();
    try std.testing.expectEqual(field.fstatr_frdy, unit.readReg(reg_base + off.fstatr, 4));
    unit.writeReg(reg_base + off.fentryr, 2, 0x0080);
    try std.testing.expectEqual(@as(u32, 0), unit.readReg(reg_base + off.fentryr, 2));
    unit.writeReg(reg_base + off.fentryr, 2, field.fentryr_key | 0x0080);
    try std.testing.expectEqual(@as(u32, 0x0080), unit.readReg(reg_base + off.fentryr, 2));

    unit.writeReg(reg_base + off.fsaddr, 4, 0x2700_0000);
    unit.writeCmd(cmd_base, 1, cmd.block_erase);
    unit.writeCmd(cmd_base, 1, cmd.confirm);
    try std.testing.expectEqual(@as(u32, 1), unit.erases);

    unit.writeCmd(cmd_base, 1, cmd.program);
    unit.writeCmd(cmd_base, 1, 2);
    unit.writeCmd(cmd_base, 2, 0x1234);
    unit.writeCmd(cmd_base, 2, 0x5678);
    unit.writeCmd(cmd_base, 1, cmd.confirm);
    try std.testing.expectEqual(@as(u32, 1), unit.programs);
    try std.testing.expectEqual(@as(usize, 4), unit.prog_len);
}
