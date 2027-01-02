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

const code_mram = @import("../../core/cpu/memory/code_mram.zig");
const exec = @import("exec.zig");
const Guest = @import("../../core/cpu/memory/guest/guest.zig").Guest;
const Initiator = @import("../../core/cpu/memory/initiator.zig").Initiator;
const lanes = @import("../lanes.zig");
const maci = @import("../maci.zig");
const periph = @import("../registry.zig");

const chip_root = @import("../../root.zig");

pub const arc = @import("arc.zig");
pub const code = @import("code.zig");
pub const entry = @import("entry.zig");
pub const init = @import("init.zig");
pub const option_window = @import("window.zig");
pub const otp = @import("otp.zig");
pub const persist = @import("persist.zig");
pub const snapshot = @import("snapshot.zig");

const mram_regs = @import("regs.zig");

const code_page = code.page;
pub const command = mram_regs.command;
pub const entry_reg = entry;
pub const field = mram_regs.field;
const init_reg = init;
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

    fn codeRead(self: *Mram, address: u32, width: u3) u32 {
        return self.code.read(address, width);
    }

    fn codeWrite(self: *Mram, address: u32, width: u3, value: u32) void {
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

    pub fn codeGateHook(self: *Mram) code_mram.Hook {
        return .{
            .context = self,
            .allowWrite = codeGateThunk,
        };
    }

    pub fn attach(self: *Mram, bus: *periph.Bus, machine: Guest) periph.Error!void {
        self.memory = machine;
        machine.store.code_mram = self.codeGateHook();
        machine.store.tlb_epoch +%= 1;
        _ = option_window.map(machine) catch {
            self.faulted +%= 1;
        };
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

    fn commandBlock(self: *Mram) periph.Block {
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

fn codeGateThunk(context: *anyopaque, initiator: Initiator, address: u32, len: usize) bool {
    const self: *Mram = @ptrCast(@alignCast(context));
    return self.code.allowStore(initiator, address, len);
}

const mram = @This();

const test_maci = chip_root.periph.maci;

const port = mram.command.base;

const enter_pe: u32 = mram.field.key | mram.field.mentry;

const leave_pe: u32 = mram.field.key;

fn test_address(offset: u32) u32 {
    return mram.regs.base + offset;
}

/// Enter program/erase mode, point MSADDR somewhere legal, and run one
/// Program of `halfwords`.
fn programAt(unit: *mram.Mram, target: u32, halfwords: []const u16) void {
    unit.write(test_address(mram.regs.off_mentryr), 4, enter_pe);
    unit.write(test_address(mram.regs.off_msaddr), 4, target);
    test_stream(unit, test_maci.opcode.program, halfwords);
}

fn test_stream(unit: *mram.Mram, opener: u8, halfwords: []const u16) void {
    unit.commandWrite(1, opener);
    unit.commandWrite(1, @intCast(halfwords.len));
    for (halfwords) |value| {
        unit.commandWrite(2, value);
    }
    unit.commandWrite(1, test_maci.opcode.final);
}

test "a fresh controller is quiet, out of program mode and ready" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    try std.testing.expect(unit.quiet());
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_address(mram.regs.off_mentryr), 4));
    try std.testing.expectEqual(mram.field.mrdy, unit.read(test_address(mram.regs.off_mstatr), 4));
}

test "MENTRYR takes the key and reports the mode bit" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    unit.write(test_address(mram.regs.off_mentryr), 4, enter_pe);
    try std.testing.expectEqual(mram.field.mentry, unit.read(test_address(mram.regs.off_mentryr), 4));
    unit.write(test_address(mram.regs.off_mentryr), 4, leave_pe);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_address(mram.regs.off_mentryr), 4));
}

test "a keyless MENTRYR write is refused, where dev enters anyway" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    unit.write(test_address(mram.regs.off_mentryr), 4, mram.field.mentry);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_address(mram.regs.off_mentryr), 4));
    try std.testing.expectEqual(@as(u32, 1), unit.entry.keyless);
}

test "a byte store at MENTRYR carries no key, where the shadow used to vouch" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    unit.write(test_address(mram.regs.off_mentryr), 4, enter_pe);
    unit.write(test_address(mram.regs.off_mentryr), 4, leave_pe);
    unit.write(test_address(mram.regs.off_mentryr), 1, mram.field.mentry);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_address(mram.regs.off_mentryr), 4));
    try std.testing.expectEqual(@as(u32, 1), unit.entry.narrow_writes);
    try std.testing.expectEqual(@as(u32, 0), unit.entry.keyless);
}

test "a byte store of the key half alone does not move the mode" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    unit.write(test_address(mram.regs.off_mentryr) + 1, 1, 0xAA);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_address(mram.regs.off_mentryr), 4));
    try std.testing.expectEqual(@as(u32, 1), unit.entry.narrow_writes);
}

test "a halfword store names the whole of MENTRYR and is taken" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    unit.write(test_address(mram.regs.off_mentryr), 2, enter_pe);
    try std.testing.expectEqual(mram.field.mentry, unit.read(test_address(mram.regs.off_mentryr), 4));
    try std.testing.expectEqual(@as(u32, 0), unit.entry.narrow_writes);
    unit.write(test_address(mram.regs.off_mentryr), 2, leave_pe);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_address(mram.regs.off_mentryr), 4));
}

test "a refused narrow store leaves program/erase mode standing" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    unit.write(test_address(mram.regs.off_mentryr), 4, enter_pe);
    unit.write(test_address(mram.regs.off_mentryr), 1, 0x00);
    try std.testing.expectEqual(mram.field.mentry, unit.read(test_address(mram.regs.off_mentryr), 4));
    try std.testing.expectEqual(@as(u32, 1), unit.entry.narrow_writes);
}

test "a wrong key in a whole-register store is still counted keyless" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    unit.write(test_address(mram.regs.off_mentryr), 2, 0x5580);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_address(mram.regs.off_mentryr), 4));
    try std.testing.expectEqual(@as(u32, 1), unit.entry.keyless);
    try std.testing.expectEqual(@as(u32, 0), unit.entry.narrow_writes);
}

test "the bytes above MENTRYR still merge into the shadow" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    unit.write(test_address(mram.regs.off_mentryr) + 2, 2, 0x1234);
    try std.testing.expectEqual(@as(u32, 0), unit.entry.narrow_writes);
    try std.testing.expectEqual(@as(u32, 0), unit.entry.keyless);
}

test "MSADDR keeps the bytes a narrow store does not name" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    unit.write(test_address(mram.regs.off_msaddr), 4, 0x02E0_7600);
    unit.write(test_address(mram.regs.off_msaddr), 1, 0x10);
    try std.testing.expectEqual(@as(u32, 0x02E0_7610), unit.msaddr);
    try std.testing.expectEqual(@as(u32, 0x02E0_7610), unit.read(test_address(mram.regs.off_msaddr), 4));
}

test "a program inside the window lands in the cells" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    programAt(&unit, otp.window.lo, &[_]u16{ 0x3412, 0x7856 });
    try std.testing.expectEqual(@as(u32, 1), unit.programs);
    try std.testing.expectEqual(@as(u8, 0x12), unit.otp.byte(otp.window.lo));
    try std.testing.expectEqual(@as(u8, 0x78), unit.otp.byte(otp.window.lo + 3));
}

test "a config set is counted as its own command" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    unit.write(test_address(mram.regs.off_mentryr), 4, enter_pe);
    unit.write(test_address(mram.regs.off_msaddr), 4, otp.window.lo);
    test_stream(&unit, test_maci.opcode.config_set, &[_]u16{0x00FF});
    try std.testing.expectEqual(@as(u32, 1), unit.config_sets);
    try std.testing.expectEqual(@as(u32, 0), unit.programs);
}

test "a program outside the window is rejected and locks the sequencer" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    programAt(&unit, 0x2700_0000, &[_]u16{0xFFFF});
    try std.testing.expectEqual(@as(u32, 1), unit.illegal);
    try std.testing.expectEqual(@as(u32, 0), unit.programs);
    try std.testing.expect(unit.locked);
}

test "a program into the unmapped Extra-MRAM gap is rejected with ILGLERR and CMDLK" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    for ([_]u32{ 0x02E0_7700, 0x02E0_7840, 0x02E0_9600, 0x02E1_76F0, 0x02E1_7800, 0x02E1_7940 }) |addr| {
        programAt(&unit, addr, &[_]u16{0xFFFF});
        try std.testing.expect(unit.locked);
        try std.testing.expect(unit.read(test_address(mram.regs.off_mstatr), 4) & mram.field.ilglerr != 0);
        try std.testing.expect(unit.read(test_address(mram.regs.off_mastat), 4) & mram.field.cmdlk != 0);
        unit.commandWrite(1, test_maci.opcode.status_clear);
        try std.testing.expect(!unit.locked);
    }
    try std.testing.expectEqual(@as(u32, 6), unit.illegal);
    try std.testing.expectEqual(@as(u32, 0), unit.programs);
}

test "a rejection is readable in MSTATR and MASTAT, where dev answers ready" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    programAt(&unit, 0x2700_0000, &[_]u16{0xFFFF});
    const expected = mram.field.mrdy | mram.field.ilgcomerr | mram.field.ilglerr;
    try std.testing.expectEqual(expected, unit.read(test_address(mram.regs.off_mstatr), 4));
    const access = mram.field.cmdlk | mram.field.mreae;
    try std.testing.expectEqual(access, unit.read(test_address(mram.regs.off_mastat), 4));
}

test "a command-locked sequencer accepts nothing" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    programAt(&unit, 0x2700_0000, &[_]u16{0xFFFF});
    programAt(&unit, otp.window.lo, &[_]u16{0x0F0F});
    try std.testing.expectEqual(@as(u32, 1), unit.locked_out);
    try std.testing.expectEqual(@as(u32, 0), unit.programs);
}

test "leaving program mode releases the lock and the latches" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    programAt(&unit, 0x2700_0000, &[_]u16{0xFFFF});
    unit.write(test_address(mram.regs.off_mentryr), 4, leave_pe);
    try std.testing.expect(!unit.locked);
    try std.testing.expectEqual(mram.field.mrdy, unit.read(test_address(mram.regs.off_mstatr), 4));
    programAt(&unit, otp.window.lo, &[_]u16{0x0F0F});
    try std.testing.expectEqual(@as(u32, 1), unit.programs);
}

test "a command without program mode entered is refused" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    unit.write(test_address(mram.regs.off_msaddr), 4, otp.window.lo);
    test_stream(&unit, test_maci.opcode.program, &[_]u16{0x1234});
    try std.testing.expectEqual(@as(u32, 1), unit.outside_mode);
    try std.testing.expectEqual(@as(u32, 0), unit.programs);
}

test "a trailer on a short stream is refused, where dev commits what arrived" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    unit.write(test_address(mram.regs.off_mentryr), 4, enter_pe);
    unit.write(test_address(mram.regs.off_msaddr), 4, otp.window.lo);
    unit.commandWrite(1, test_maci.opcode.program);
    unit.commandWrite(1, 8);
    unit.commandWrite(2, 0x1111);
    unit.commandWrite(1, test_maci.opcode.final);
    try std.testing.expectEqual(@as(u32, 1), unit.malformed);
    try std.testing.expectEqual(otp.window.erased, unit.otp.byte(otp.window.lo));
}

test "a rewrite of a programmed cell is refused with PRGERR and command lock" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    programAt(&unit, otp.window.lo, &[_]u16{0x0F0F});
    programAt(&unit, otp.window.lo, &[_]u16{0xFFFF});
    try std.testing.expectEqual(@as(u32, 1), unit.rewrites);
    try std.testing.expectEqual(@as(u32, 1), unit.programs);
    try std.testing.expectEqual(@as(u8, 0x0F), unit.otp.byte(otp.window.lo));
    try std.testing.expect(unit.locked);
    try std.testing.expectEqual(
        mram.field.mrdy | mram.field.prgerr,
        unit.read(test_address(mram.regs.off_mstatr), 4),
    );
    try std.testing.expectEqual(mram.field.cmdlk, unit.read(test_address(mram.regs.off_mastat), 4));
}

test "ECC-protected OTP rejects a second distinct program even when only clearing bits" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    programAt(&unit, otp.window.lo, &[_]u16{0x3F3F});
    programAt(&unit, otp.window.lo, &[_]u16{0x0F0F});
    try std.testing.expectEqual(@as(u32, 1), unit.rewrites);
    try std.testing.expectEqual(@as(u32, 1), unit.programs);
    try std.testing.expectEqual(@as(u8, 0x3F), unit.otp.byte(otp.window.lo));
    try std.testing.expect(unit.locked);
    try std.testing.expect(unit.read(test_address(mram.regs.off_mstatr), 4) & mram.field.prgerr != 0);
}

test "a program that only clears further bits in non-ECC OTP still runs" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    const pbps_sec: u32 = 0x02E1_7700;
    programAt(&unit, pbps_sec, &[_]u16{0x3F3F});
    programAt(&unit, pbps_sec, &[_]u16{0x0F0F});
    try std.testing.expectEqual(@as(u32, 2), unit.programs);
    try std.testing.expectEqual(@as(u8, 0x0F), unit.otp.byte(pbps_sec));
    try std.testing.expect(!unit.locked);
}

test "status clear and forced stop release command lock while staying in PE mode" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    programAt(&unit, 0x2700_0000, &[_]u16{0xFFFF});
    try std.testing.expect(unit.locked);
    unit.commandWrite(1, test_maci.opcode.status_clear);
    try std.testing.expect(!unit.locked);
    try std.testing.expectEqual(mram.field.mrdy, unit.read(test_address(mram.regs.off_mstatr), 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_address(mram.regs.off_mastat), 4));
    try std.testing.expectEqual(mram.field.mentry, unit.read(test_address(mram.regs.off_mentryr), 4));

    programAt(&unit, 0x2700_0000, &[_]u16{0xFFFF});
    try std.testing.expect(unit.locked);
    unit.commandWrite(1, test_maci.opcode.forced_stop);
    try std.testing.expect(!unit.locked);
    try std.testing.expectEqual(mram.field.mrdy, unit.read(test_address(mram.regs.off_mstatr), 4));
}

test "controller reset clears volatile state while preserving OTP cells" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    programAt(&unit, otp.window.lo, &[_]u16{0x0001});
    programAt(&unit, 0x2700_0000, &[_]u16{0xFFFF});
    try std.testing.expect(unit.locked);

    unit.resetController();
    try std.testing.expect(!unit.locked);
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_address(mram.regs.off_mentryr), 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_address(mram.regs.off_msaddr), 4));
    try std.testing.expectEqual(mram.field.mrdy, unit.read(test_address(mram.regs.off_mstatr), 4));
    try std.testing.expectEqual(@as(u32, 0), unit.read(test_address(mram.regs.off_mastat), 4));
    try std.testing.expectEqual(@as(u8, 0x01), unit.otp.byte(otp.window.lo));
}

test "firmware cannot clear the errors it raised" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    programAt(&unit, 0x2700_0000, &[_]u16{0xFFFF});
    unit.write(test_address(mram.regs.off_mstatr), 4, 0);
    unit.write(test_address(mram.regs.off_mastat), 4, 0);
    try std.testing.expectEqual(@as(u32, 2), unit.read_only);
    try std.testing.expect(unit.read(test_address(mram.regs.off_mstatr), 4) & mram.field.ilglerr != 0);
}

test "a stray byte mid-stream leaves the command unrun" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    unit.write(test_address(mram.regs.off_mentryr), 4, enter_pe);
    unit.write(test_address(mram.regs.off_msaddr), 4, otp.window.lo);
    unit.commandWrite(1, test_maci.opcode.program);
    unit.commandWrite(1, 1);
    unit.commandWrite(2, 0x1234);
    unit.commandWrite(1, 0x55);
    try std.testing.expect(unit.quiet());
}

test "the command port reads zero" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    const block = unit.commandBlock();
    try std.testing.expectEqual(@as(u32, 0), block.readFn(block.context, port, 4));
}

test "the code-MRAM page reports idle and ready and enforces keyed gate writes" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    const status = mram.code_page.base + mram.code_page.off_mrcps;
    try std.testing.expectEqual(mram.code_page.ready, unit.codeRead(status, 4));
    unit.codeWrite(mram.code_page.base, 2, 0xA501);
    try std.testing.expectEqual(@as(u32, 0), unit.codeRead(mram.code_page.base, 2));
    try std.testing.expectEqual(@as(u32, 1), unit.code.keyless);
    unit.codeWrite(mram.code_page.base, 2, 0x8601);
    try std.testing.expectEqual(@as(u32, 1), unit.codeRead(mram.code_page.base, 2));
}

test "the three windows are where the manual puts them" {
    var unit = mram.Mram.init(std.testing.allocator);
    defer unit.deinit();

    try std.testing.expectEqual(@as(u32, 0x4013_E000), unit.block().base);
    try std.testing.expectEqual(@as(u32, 0x4012_0000), unit.commandBlock().base);
    try std.testing.expectEqual(@as(u32, 0x4013_F000), unit.codeBlock().base);
}

test {
    _ = arc;
    _ = code;
    _ = entry;
    _ = exec;
    _ = init;
    _ = option_window;
    _ = otp;
    _ = persist;
    _ = snapshot;
}
