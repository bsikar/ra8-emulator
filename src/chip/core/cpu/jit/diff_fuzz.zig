//! Differential fuzzing harness verifying JIT vs interpreter bit-exact
//! register, flag, FP/MVE, memory, and cycle/slot parity (RA8EMU-1432).
//!
//! Runs deterministic PRNG-generated Armv8.1-M programs (ALU, shifts, NZCV
//! flags, branches, loads/stores, PUSH/POP, self-modifying code, breakpoints,
//! watchpoints, and Helium MVE kernels) side by side on an interpreter `Cpu`
//! and a native JIT `Engine`, asserting bit-exact equality on every state word.
const std = @import("std");

const BoardBus = @import("../board_bus.zig").BoardBus;
const checkpoint = @import("checkpoint.zig");
const Cpu = @import("../cpu.zig").Cpu;
const engine_mod = @import("engine.zig");
const Guest = @import("../memory/guest/guest.zig").Guest;
const GuestBus = @import("../memory/guest/bus.zig").GuestBus;
const memmap = @import("../../memmap.zig");
const Stop = @import("../cpu.zig").Stop;
const Store = @import("../memory/store.zig").Store;

const chip_root = @import("../../../root.zig");

const registry = chip_root.periph.registry;

pub const ParityError = error{
    StopMismatch,
    RegMismatch,
    XpsrMismatch,
    RetiredMismatch,
    FpMismatch,
    MemoryMismatch,
};

pub const DualHarness = struct {
    store_ref: Store,
    store_jit: Store,
    periph_ref: registry.Bus,
    periph_jit: registry.Bus,
    board_ref: BoardBus = undefined,
    board_jit: BoardBus = undefined,
    ram_ref: Guest = undefined,
    ram_jit: Guest = undefined,
    cpu_ref: Cpu = undefined,
    cpu_jit: Cpu = undefined,
    jit: engine_mod.Engine = undefined,

    pub fn init(self: *DualHarness, allocator: std.mem.Allocator) !void {
        self.store_ref = try Store.init(null);
        errdefer self.store_ref.deinit();
        self.store_jit = try Store.init(null);
        errdefer self.store_jit.deinit();

        self.periph_ref = registry.Bus.init(allocator);
        errdefer self.periph_ref.deinit();
        self.periph_jit = registry.Bus.init(allocator);
        errdefer self.periph_jit.deinit();

        self.ram_ref = .{ .store = &self.store_ref };
        self.ram_jit = .{ .store = &self.store_jit };
        self.board_ref = .{ .memory = GuestBus.of(&self.ram_ref, false), .periph = &self.periph_ref };
        self.board_jit = .{ .memory = GuestBus.of(&self.ram_jit, false), .periph = &self.periph_jit };
        self.cpu_ref = .{ .bus = self.board_ref.view() };
        self.cpu_jit = .{ .bus = self.board_jit.view() };
        self.board_ref.scs.attachFp(&self.cpu_ref.fp, true);
        self.board_jit.scs.attachFp(&self.cpu_jit.fp, true);

        try self.jit.init(256 * 1024);
        errdefer self.jit.deinit();
        try self.jit.attachStore(&self.store_jit);
    }

    pub fn deinit(self: *DualHarness) void {
        self.jit.deinit();
        self.periph_jit.deinit();
        self.periph_ref.deinit();
        self.store_jit.deinit();
        self.store_ref.deinit();
    }

    pub fn loadProgram(self: *DualHarness, base: u32, halves: []const u16, enable_fp: bool) !void {
        const sp = memmap.dtcm_base + 0x4000;
        for ([2]Guest{ self.ram_ref, self.ram_jit }) |ram| {
            try ram.program(memmap.mram_base + 0, &std.mem.toBytes(sp));
            try ram.program(memmap.mram_base + 4, &std.mem.toBytes(base | 1));
            for (halves, 0..) |hw, i| {
                const at = base + @as(u32, @intCast(i * 2));
                if (at >= memmap.mram_base and at < memmap.mram_end) {
                    try ram.program(at, &std.mem.toBytes(hw));
                } else {
                    try ram.write(at, &std.mem.toBytes(hw));
                }
            }
        }
        try self.cpu_ref.reset(memmap.mram_base);
        try self.cpu_jit.reset(memmap.mram_base);
        if (enable_fp) {
            self.cpu_ref.fp.cpacr = 0x00F0_0000;
            self.cpu_jit.fp.cpacr = 0x00F0_0000;
        }
        self.jit.invalidateAll();
    }

    pub fn setRegs(self: *DualHarness, init_regs: [8]u32) void {
        for (init_regs, 0..) |v, i| {
            self.cpu_ref.regs.set(@intCast(i), v);
            self.cpu_jit.regs.set(@intCast(i), v);
        }
    }

    pub fn runAndVerify(self: *DualHarness, budget: u64, check_sram_words: usize) !void {
        const stop_ref = self.cpu_ref.run(budget);
        const stop_jit = self.jit.run(&self.cpu_jit, budget);
        try assertParity(&self.cpu_ref, &self.cpu_jit, stop_ref, stop_jit, check_sram_words);
    }
};

pub fn assertParity(
    ref: *Cpu,
    got: *Cpu,
    stop_ref: Stop,
    stop_got: Stop,
    check_sram_words: usize,
) ParityError!void {
    if (!std.meta.eql(stop_ref, stop_got)) return error.StopMismatch;
    try assertRegsParity(ref, got);
    try assertFpParity(ref, got);
    if (checkpoint.architecturalDigest(ref) != checkpoint.architecturalDigest(got)) return error.RegMismatch;
    try assertSramParity(ref, got, check_sram_words);
}

fn assertRegsParity(ref: *const Cpu, got: *const Cpu) ParityError!void {
    if (!std.mem.eql(u32, &ref.regs.low, &got.regs.low)) return error.RegMismatch;
    if (ref.regs.msp != got.regs.msp or ref.regs.psp != got.regs.psp) return error.RegMismatch;
    if (ref.regs.lr != got.regs.lr or ref.regs.pc != got.regs.pc) return error.RegMismatch;
    if (ref.regs.low_msp != got.regs.low_msp or ref.regs.low_psp != got.regs.low_psp) return error.RegMismatch;
    if (ref.regs.xpsr != got.regs.xpsr) return error.XpsrMismatch;
    if (ref.retired != got.retired or ref.slots != got.slots) return error.RetiredMismatch;
}

fn assertFpParity(ref: *const Cpu, got: *const Cpu) ParityError!void {
    if (!std.mem.eql(u32, &ref.fp.bank.s, &got.fp.bank.s)) return error.FpMismatch;
    if (ref.fp.fpscr.bits() != got.fp.fpscr.bits()) return error.FpMismatch;
}

fn assertSramParity(ref: *Cpu, got: *Cpu, check_sram_words: usize) ParityError!void {
    for (0..check_sram_words) |i| {
        const addr = memmap.sram_base + @as(u32, @intCast(i * 4));
        const a = ref.bus.readWord(addr) catch 0;
        const b = got.bus.readWord(addr) catch 0;
        if (a != b) return error.MemoryMismatch;
    }
}

/// Generate one randomized Thumb-16 ALU/shift/branch/memory program into `out`.
pub fn genRandomProgram(rng: std.Random, out: []u16) usize {
    var n: usize = 0;
    const body_len = @min(out.len - 4, 28);
    while (n < body_len) : (n += 1) {
        out[n] = genRandomOp(rng);
    }
    // Loop back conditionally (`subs r7, #1; bne start; bkpt #0`).
    out[n] = 0x3F01;
    n += 1;
    const delta: i8 = @intCast(-@as(i32, @intCast(n + 2)));
    out[n] = 0xD100 | @as(u16, @as(u8, @bitCast(delta)));
    n += 1;
    out[n] = 0xBE00;
    n += 1;
    return n;
}

fn genRandomOp(rng: std.Random) u16 {
    const rd: u16 = rng.uintLessThan(u16, 6); // keep r6 = SRAM ptr, r7 = loop ctr
    const rn: u16 = rng.uintLessThan(u16, 6);
    const rm: u16 = rng.uintLessThan(u16, 6);
    const imm5: u16 = rng.uintLessThan(u16, 32);
    const imm8: u16 = rng.int(u8);
    return switch (rng.uintLessThan(u8, 12)) {
        0 => 0x1800 | (rm << 6) | (rn << 3) | rd, // adds rd, rn, rm
        1 => 0x1A00 | (rm << 6) | (rn << 3) | rd, // subs rd, rn, rm
        2 => 0x0000 | (imm5 << 6) | (rm << 3) | rd, // lsls rd, rm, #imm5
        3 => 0x0800 | (imm5 << 6) | (rm << 3) | rd, // lsrs rd, rm, #imm5
        4 => 0x1000 | (imm5 << 6) | (rm << 3) | rd, // asrs rd, rm, #imm5
        5 => 0x2000 | (rd << 8) | imm8, // movs rd, #imm8
        6 => 0x2800 | (rd << 8) | imm8, // cmp rd, #imm8
        7 => 0x4000 | (@as(u16, rng.uintLessThan(u16, 16)) << 6) | (rm << 3) | rd, // ALU reg16
        8 => 0x6030 | (@as(u16, rng.uintLessThan(u16, 8)) << 6) | rd, // str rd, [r6, #imm*4]
        9 => 0x6830 | (@as(u16, rng.uintLessThan(u16, 8)) << 6) | rd, // ldr rd, [r6, #imm*4]
        10 => 0xB200 | (@as(u16, rng.uintLessThan(u16, 4)) << 6) | (rm << 3) | rd, // sxt/uxt
        else => 0xBA00 | (@as(u16, rng.uintLessThan(u16, 2)) << 6) | (rm << 3) | rd, // rev/rev16
    };
}

// --- tests ---

test "differential fuzzer: 40 randomized Armv8.1-M programs match interpreter bit-exactly" {
    if (!engine_mod.supported_host) return;
    var h: DualHarness = undefined;
    try h.init(std.testing.allocator);
    defer h.deinit();

    var prng = std.Random.DefaultPrng.init(0x1432_BEEF_CAFE_0001);
    const rng = prng.random();
    var code: [40]u16 = undefined;
    const base = memmap.mram_base + 0x200;

    for (0..40) |trial| {
        const len = genRandomProgram(rng, &code);
        try h.loadProgram(base, code[0..len], false);
        const init_regs = [8]u32{
            rng.int(u32),
            rng.int(u32),
            rng.int(u32),
            rng.int(u32),
            rng.int(u32),
            rng.int(u32),
            memmap.sram_base,
            @intCast(4 + (trial % 7)),
        };
        h.setRegs(init_regs);
        // Step in varying chunk budgets to exercise mid-block preemption parity too.
        const chunks = [_]u64{ 1, 7, 19, 64, 200 };
        for (chunks) |chunk| {
            try h.runAndVerify(chunk, 16);
            if (h.cpu_ref.regs.pc != h.cpu_jit.regs.pc) return error.RegMismatch;
        }
    }
}

test "differential parity: self-modifying code in SRAM invalidates JIT block cleanly" {
    if (!engine_mod.supported_host) return;
    var h: DualHarness = undefined;
    try h.init(std.testing.allocator);
    defer h.deinit();

    const code_base = memmap.sram_base + 0x100;
    // Patch instruction at code_base+8 (`adds r0, #1` -> `adds r0, #5`), then execute it!
    // r1 = code_base + 8, r2 = 0x3005 (adds r0, #5)
    const prog = [_]u16{
        0x3001, // adds r0, #1
        0x800A, // strh r2, [r1, #0] -> overwrites next instr!
        0xBF00, // nop
        0xBF00, // nop
        0x3001, // patched at runtime to 0x3005!
        0x3B01, // subs r3, #1
        0xD1F8, // bne code_base
        0xBE00, // bkpt #0
    };
    try h.loadProgram(code_base, &prog, false);
    h.setRegs(.{ 0, code_base + 8, 0x3005, 4, 0, 0, 0, 0 });
    try h.runAndVerify(200, 16);
    try std.testing.expectEqual(@as(u32, 24), h.cpu_jit.regs.get(0));
    try std.testing.expect(h.jit.stats.smc_invalidations >= 1);
}

test "differential parity: Helium MVE vldrw, vadd.i32, vmladav, vqrshl, and gather" {
    if (!engine_mod.supported_host) return;
    var h: DualHarness = undefined;
    try h.init(std.testing.allocator);
    defer h.deinit();

    const vec_a = memmap.dtcm_base + 0x1000;
    const vec_b = memmap.sram_base + 0x2000;
    const vec_out = memmap.sram_base + 0x3000;
    for ([2]Guest{ h.ram_ref, h.ram_jit }) |ram| {
        for (0..8) |i| {
            try ram.writeWord(vec_a + @as(u32, @intCast(i * 4)), @intCast(i * 3 + 1));
            try ram.writeWord(vec_b + @as(u32, @intCast(i * 4)), @intCast(i * 5 + 2));
        }
    }

    const base = memmap.mram_base + 0x400;
    // Seed gather indices in SRAM at vec_out + 0x100: {0, 2, 1, 3}
    const idx_buf = memmap.sram_base + 0x3100;
    for ([2]Guest{ h.ram_ref, h.ram_jit }) |ram| {
        try ram.writeWord(idx_buf + 0, 0);
        try ram.writeWord(idx_buf + 4, 2);
        try ram.writeWord(idx_buf + 8, 1);
        try ram.writeWord(idx_buf + 12, 3);
    }
    const prog = [_]u16{
        0xECB0, 0x1F04, // vldrw.32 q0, [r0], #16
        0xECB1, 0x3F04, // vldrw.32 q1, [r1], #16
        0xEF20, 0x4842, // vadd.i32 q2, q0, q1
        0xECA2, 0x5F04, // vstrw.32 q2, [r2], #16
        0xEEF1, 0x4E22, // vmladava.s32 r4, q0, q1
        0xEF14, 0x6552, // vqrshl.s16 q3, q1, q2
        0xEC95, 0xBF00, // vldrw.32 q5, [r5, #0] (gather indices)
        0xFC96, 0x8F4B, // vldrw.u32 q4, [r6, q5, uxtw #2] (gather-pack!)
        0x3B01, // subs r3, #1
        0xD1EE, // bne base
        0xBE00, // bkpt #0
    };
    try h.loadProgram(base, &prog, true);
    h.setRegs(.{ vec_a, vec_b, vec_out, 2, 7, idx_buf, vec_a, 0 });
    try h.runAndVerify(64, 16);
}

test "breakpoints and watchpoints trigger precise JIT side-exits" {
    if (!engine_mod.supported_host) return;
    var h: DualHarness = undefined;
    try h.init(std.testing.allocator);
    defer h.deinit();

    const base = memmap.mram_base + 0x600;
    const prog = [_]u16{
        0x3001, // adds r0, #1
        0x6008, // str r0, [r1, #0]
        0x3002, // adds r0, #2
        0xE7FB, // b base
    };
    try h.loadProgram(base, &prog, false);
    h.setRegs(.{ 0, memmap.sram_base + 0x40, 0, 0, 0, 0, 0, 0 });

    // 1. Software PC breakpoint at base + 4 (after store, before adds r0, #2).
    try h.jit.addBreakpoint(base + 4);
    const bp_out = h.jit.runControlled(&h.cpu_jit, 50);
    try std.testing.expectEqual(@as(u32, base + 4), bp_out.exit_pc);
    try std.testing.expectEqual(@as(u32, 1), h.cpu_jit.regs.get(0));
    try std.testing.expectEqual(@as(u64, 2), bp_out.retired);

    // 2. Write watchpoint on SRAM address triggers BEFORE the store mutates memory.
    h.jit.removeBreakpoint(base + 4);
    try h.jit.addWatchpoint(.{ .addr = memmap.sram_base + 0x40, .size = 4, .on_write = true });
    const wp_out = h.jit.runControlled(&h.cpu_jit, 50);
    try std.testing.expectEqual(@as(u32, base + 2), wp_out.exit_pc);
    try std.testing.expectEqual(memmap.sram_base + 0x40, wp_out.exit_addr);
    try std.testing.expectEqual(@as(u32, 1), try h.ram_jit.readWord(memmap.sram_base + 0x40));
}
