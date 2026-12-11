//! The extra-MRAM controller: program/erase mode, MACI command sequencer,
//! option-setting OTP enforcement, and hardware anti-rollback counters.
//!
//! Three register windows share one block: MRMS program-mode registers at
//! 0x4013_E000 (MASTAT, MSADDR, MCNTSELR, MCNTDTR0/1, MSTATR, MENTRYR,
//! MSUINITR), the MACI command-issuing port at 0x4012_0000, and the code-MRAM
//! program-control page at 0x4013_F000.
//!
//! Per RA8D2 HUM Ch 59.7.1 Table 59.10 pp 3584-3585 and Ch 59.9.2 Table 59.36
//! p 3612:
//! - Extra-MRAM Program targets (`0x02E0_7600..0x02E1_79F0`) are OTP. ECC-
//!   protected OTP units (`0x02E0_7600..0x02E0_76FF`) accept only one distinct
//!   16-byte program; non-ECC OTP units (`0x02E1_7700..0x02E1_79FF`) allow
//!   repeated bit-clearing (`1 -> 0`) programs. Any illegal rewrite or commit
//!   failure latches `MSTATR.PRGERR` and enters command-lock (`MASTAT.CMDLK`).
//! - Hardware anti-rollback counters (`ARC_SEC`, `ARC_NSEC`, `ARC_OEMBL`) live
//!   at `0x02F2_7E00..0x02F2_7E2F` and advance strictly monotonically via MACI
//!   Increment Counter (`0x35`, `0xD0`) and Read Counter (`0x39`, `0xD0`),
//!   subject to `ARCLS` locks and `ARCCS` configuration.
//! - Status Clear (`0x50`), Forced Stop (`0xB3`), and leaving PE mode release
//!   command-lock. MCU reset clears volatile controller state while preserving
//!   nonvolatile OTP cells and anti-rollback counters.
const std = @import("std");

const exec = @import("exec.zig");
const Guest = @import("../../core/cpu/memory/guest/guest.zig").Guest;
const lanes = @import("../lanes.zig");
const maci = @import("../maci.zig");
const periph = @import("../registry.zig");

pub const arc = @import("arc.zig");
pub const code = @import("code.zig");
pub const entry = @import("entry.zig");
pub const init = @import("init.zig");
pub const option_window = @import("window.zig");
pub const otp = @import("otp.zig");
pub const persist = @import("persist.zig");
pub const snapshot = @import("snapshot.zig");

const mram_regs = @import("regs.zig");

pub const code_page = code.page;
pub const command = mram_regs.command;
pub const entry_reg = entry;
pub const field = mram_regs.field;
pub const init_reg = init;
pub const regs = mram_regs.regs;
pub const window = otp.window;

const shadow_words: usize = regs.span / 4;

pub const Mram = struct {
    otp: otp.Cells,
    counters: arc.Counters = .{},
    stream: maci.Sequencer = .{},
    shadow: [shadow_words]u32 = @splat(0),
    code: code.Page = .{},
    setup: init_reg.Init = .{},
    /// Guest memory for write-through and counter readback; null in unit tests.
    memory: ?Guest = null,
    /// Optional nonvolatile persistence hook; separate from debugger snapshots.
    backing: ?persist.Backing = null,
    errors: u32 = 0,
    access: u32 = 0,
    msaddr: u32 = 0,
    cntsel: u8 = 0,
    cnt_data: [2]u32 = .{ 0, 0 },
    last_cmd_read_oembl: bool = false,
    entry: entry_reg.Entry = .{},
    locked: bool = false,

    programs: u32 = 0,
    config_sets: u32 = 0,
    arc_increments: u32 = 0,
    arc_reads: u32 = 0,
    illegal: u32 = 0,
    locked_out: u32 = 0,
    paused_kicks: u32 = 0,
    outside_mode: u32 = 0,
    malformed: u32 = 0,
    rewrites: u32 = 0,
    read_only: u32 = 0,
    faulted: u32 = 0,

    pub fn init(allocator: std.mem.Allocator) Mram {
        return .{ .otp = otp.Cells.init(allocator) };
    }

    pub fn deinit(self: *Mram) void {
        self.otp.deinit();
    }

    pub fn quiet(self: *const Mram) bool {
        return self.programs == 0 and self.config_sets == 0 and
            self.arc_increments == 0 and self.arc_reads == 0 and
            self.illegal == 0 and self.locked_out == 0 and
            self.paused_kicks == 0 and self.outside_mode == 0 and
            self.malformed == 0 and self.rewrites == 0 and
            self.read_only == 0 and self.entry.quiet() and
            self.faulted == 0 and self.code.quiet() and self.setup.quiet();
    }

    pub fn status(self: *const Mram) u32 {
        return field.mrdy | self.errors;
    }

    /// Reset volatile controller registers while preserving nonvolatile OTP
    /// cells, hardware anti-rollback counters, and host backing wiring.
    pub fn resetController(self: *Mram) void {
        self.stream.reset();
        self.shadow = @splat(0);
        self.code = .{};
        self.setup = .{};
        self.errors = 0;
        self.access = 0;
        self.msaddr = 0;
        self.cntsel = 0;
        self.cnt_data = .{ 0, 0 };
        self.last_cmd_read_oembl = false;
        self.entry = .{};
        self.locked = false;
        self.syncToGuest();
    }

    /// Load a previously persisted nonvolatile extra-MRAM image into this unit
    /// and synchronize mapped guest memory if attached.
    pub fn loadPersisted(self: *Mram, bytes: []const u8) persist.Error!void {
        const decoded = try persist.decode(self.otp.written.allocator, bytes);
        self.otp.deinit();
        self.otp = decoded.otp;
        self.counters = decoded.arc;
        self.syncToGuest();
    }

    pub fn savePersisted(self: *const Mram, allocator: std.mem.Allocator) error{OutOfMemory}![]u8 {
        return persist.encode(allocator, &self.otp, self.counters);
    }

    pub fn syncToGuest(self: *Mram) void {
        const memory = self.memory orelse return;
        var it = self.otp.written.iterator();
        while (it.next()) |kv| {
            const byte = [_]u8{kv.value_ptr.*};
            memory.write(kv.key_ptr.*, &byte) catch {
                self.faulted +%= 1;
            };
        }
        self.counters.syncToGuest(memory) catch {
            self.faulted +%= 1;
        };
    }

    pub fn read(self: *Mram, address: u32, width: u3) u32 {
        const offset = address -% regs.base;
        if (offset >= regs.span) return 0;
        const byte = offset % 4;
        return switch (offset & ~@as(u32, 3)) {
            regs.off_mentryr => lanes.part(self.entry.status(), byte, width),
            regs.off_mstatr => lanes.part(self.status(), byte, width),
            regs.off_mastat => lanes.part(self.access, byte, width),
            regs.off_mcntselr => lanes.part(self.cntsel, byte, width),
            regs.off_mcntdtr0 => lanes.part(self.cnt_data[0], byte, width),
            regs.off_mcntdtr1 => lanes.part(self.cnt_data[1], byte, width),
            init_reg.off => lanes.part(self.setup.read(), byte, width),
            else => lanes.part(self.shadow[offset / 4], byte, width),
        };
    }

    pub fn write(self: *Mram, address: u32, width: u3, value: u32) void {
        const offset = address -% regs.base;
        if (offset >= regs.span) return;
        const byte = offset % 4;
        switch (offset & ~@as(u32, 3)) {
            regs.off_mstatr, regs.off_mastat, regs.off_mcntdtr0, regs.off_mcntdtr1 => self.read_only +%= 1,
            regs.off_mentryr => self.enter(offset, byte, width, value),
            regs.off_msaddr => self.msaddr = self.store(offset, byte, width, value),
            regs.off_mcntselr => self.writeCntSel(byte, width, value),
            init_reg.off => self.writeSetup(byte, width, value),
            else => _ = self.store(offset, byte, width, value),
        }
    }

    pub fn commandWrite(self: *Mram, width: u3, value: u32) void {
        if (width == 2) {
            self.stream.halfwordWritten(@truncate(value));
            return;
        }
        if (self.stream.byteWritten(@truncate(value)) != .commit) return;
        exec.run(self);
        self.stream.reset();
    }

    pub fn codeRead(self: *Mram, address: u32, width: u3) u32 {
        return self.code.read(address, width);
    }

    pub fn codeWrite(self: *Mram, address: u32, width: u3, value: u32) void {
        self.code.write(address, width, value);
    }

    fn writeCntSel(self: *Mram, byte: u32, width: u3, value: u32) void {
        if (byte != 0) return;
        _ = width;
        self.cntsel = @truncate(value & field.cntsel_mask);
    }

    fn writeSetup(self: *Mram, byte: u32, width: u3, value: u32) void {
        const before = self.setup.kicks;
        self.setup.write(byte, width, value);
        if (self.setup.kicks == before) return;
        // HUM Ch 59.5.19 p 3564 & Ch 59.5.20 p 3565: SUINIT initializes MSADDR and MCNTSELR.
        self.msaddr = 0;
        self.shadow[regs.off_msaddr / 4] = 0;
        self.cntsel = 0;
    }

    fn enter(self: *Mram, offset: u32, byte: u32, width: u3, value: u32) void {
        if (byte >= regs.mentryr_bytes) {
            _ = self.store(offset, byte, width, value);
            return;
        }
        const outcome = self.entry.write(byte, width, value);
        if (outcome == .refused) return;
        const word = offset / 4;
        self.shadow[word] = lanes.merge(self.shadow[word], byte, width, value);
        if (outcome == .entered) return;
        exec.clearLock(self);
    }

    fn store(self: *Mram, offset: u32, byte: u32, width: u3, value: u32) u32 {
        const word = offset / 4;
        self.shadow[word] = lanes.merge(self.shadow[word], byte, width, value);
        return self.shadow[word];
    }

    pub fn attach(self: *Mram, bus: *periph.Bus, machine: Guest) periph.Error!void {
        self.memory = machine;
        _ = option_window.map(machine) catch 0;
        self.counters.mapAndSync(machine) catch {
            self.faulted +%= 1;
        };
        self.syncToGuest();
        try bus.add(self.block());
        try bus.add(self.commandBlock());
        try bus.add(self.codeBlock());
    }

    pub fn block(self: *Mram) periph.Block {
        return .{
            .name = "MRAM",
            .base = regs.base,
            .size = regs.span,
            .context = self,
            .readFn = readThunk,
            .writeFn = writeThunk,
        };
    }

    pub fn commandBlock(self: *Mram) periph.Block {
        return .{
            .name = "MACI",
            .base = command.base,
            .size = command.span,
            .context = self,
            .readFn = commandReadThunk,
            .writeFn = commandWriteThunk,
        };
    }

    pub fn codeBlock(self: *Mram) periph.Block {
        return .{
            .name = "MRAM-pgm",
            .base = code_page.base,
            .size = code_page.span,
            .context = self,
            .readFn = codeReadThunk,
            .writeFn = codeWriteThunk,
        };
    }
};

fn readThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Mram = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn writeThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Mram = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

fn commandReadThunk(context: *anyopaque, address: u32, width: u3) u32 {
    _ = context;
    _ = address;
    _ = width;
    return 0;
}

fn commandWriteThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    _ = address;
    const self: *Mram = @ptrCast(@alignCast(context));
    self.commandWrite(width, value);
}

fn codeReadThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Mram = @ptrCast(@alignCast(context));
    return self.codeRead(address, width);
}

fn codeWriteThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Mram = @ptrCast(@alignCast(context));
    self.codeWrite(address, width, value);
}
