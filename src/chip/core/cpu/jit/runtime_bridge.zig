//! C-ABI runtime memory and MVE helper callbacks bridging native JIT code to
//! `Cpu.bus`, `FastTlb`, `CodeLines`, and `Watchpoints` (RA8EMU-1428, 1430, 1431).
const builtin = @import("builtin");
const std = @import("std");

const a64_asm = @import("a64_asm.zig");
const arena_mod = @import("arena.zig");
const Cpu = @import("../cpu.zig").Cpu;
const emit_a64 = @import("emit_aarch64.zig");
const emit_x86 = @import("emit_x86_64.zig");
const engine_mod = @import("engine.zig");
const ir = @import("ir.zig");
const it_state = @import("../it_state.zig");
const mve_kernels = @import("mve_kernels.zig");
const regs_mod = @import("../regs.zig");
const tlb = @import("../memory/tlb.zig");
const trampoline = @import("trampoline.zig");
const x86_asm = @import("x86_asm.zig");

const Engine = engine_mod.Engine;
const RuntimeContext = trampoline.RuntimeContext;

fn canFastRead(eng: *const Engine, cpu: *const Cpu) bool {
    if (eng.store == null or eng.watchpoints.hasRead()) return false;
    return cpu.mpu == null and cpu.bus.gate == null;
}

fn canFastWrite(eng: *const Engine, cpu: *const Cpu, addr: u32) bool {
    const s = eng.store orelse return false;
    if (eng.recording or eng.watchpoints.hasWrite()) return false;
    if (s.trail() != null or s.sramEcc() != null) return false;
    if (cpu.mpu != null or cpu.bus.gate != null or cpu.bus.peer != null) return false;
    return !eng.invalidation.pageHasCode(addr);
}

fn fillFastRead(eng: *Engine, addr: u32) void {
    const s = eng.store orelse return;
    if (s.sramEcc() != null) return;
    const page = addr & ~trampoline.fast_page_mask;
    const entry = tlb.resolvePage(s, page) orelse return;
    if (entry.limit < trampoline.fast_page_size) return;
    const idx: usize = (page >> trampoline.fast_page_shift) & (trampoline.fast_page_count - 1);
    eng.fast_read[idx] = .{ .tag = page, .host = @intFromPtr(entry.host) };
}

fn fillFastWrite(eng: *Engine, addr: u32) void {
    const s = eng.store orelse return;
    const page = addr & ~trampoline.fast_page_mask;
    const entry = tlb.resolvePage(s, page) orelse return;
    if (!entry.writable or entry.limit < trampoline.fast_page_size) return;
    const idx: usize = (page >> trampoline.fast_page_shift) & (trampoline.fast_page_count - 1);
    eng.fast_write[idx] = .{ .tag = page, .host = @intFromPtr(entry.host) };
}

fn decodeMemWidth(raw: u32) ?ir.MemWidth {
    if (raw > @backingInt(ir.MemWidth.u32)) return null;
    return @fromBackingInt(@as(u3, @intCast(raw)));
}

pub fn memReadCb(ctx: *RuntimeContext, addr: u32, width_raw: u32) callconv(.c) u64 {
    const cpu: *Cpu = @ptrFromInt(ctx.cpu_ptr);
    const eng: *Engine = @ptrFromInt(ctx.engine_ptr);
    const width = decodeMemWidth(width_raw) orelse {
        ctx.exit_reason = @backingInt(trampoline.ExitReason.fallback);
        return 0;
    };
    const size = width.byteSize();

    if (eng.watchpoints.matches(addr, size, false)) {
        ctx.exit_reason = @backingInt(trampoline.ExitReason.watchpoint);
        ctx.exit_addr = addr;
        return 0;
    }
    if ((addr & (size - 1)) != 0) {
        ctx.exit_reason = @backingInt(trampoline.ExitReason.fallback);
        return 0;
    }
    var buf: [4]u8 = @splat(0);
    cpu.bus.read(addr, buf[0..size]) catch {
        ctx.exit_reason = @backingInt(trampoline.ExitReason.fault);
        ctx.exit_addr = addr;
        return 0;
    };
    if (canFastRead(eng, cpu)) fillFastRead(eng, addr);
    const val: u32 = switch (width) {
        .u8 => buf[0],
        .s8 => @bitCast(@as(i32, @as(i8, @bitCast(buf[0])))),
        .u16 => std.mem.readInt(u16, buf[0..2], .little),
        .s16 => @bitCast(@as(i32, std.mem.readInt(i16, buf[0..2], .little))),
        .u32 => std.mem.readInt(u32, &buf, .little),
    };
    return 1 | (@as(u64, val) << 32);
}

pub fn memWriteCb(ctx: *RuntimeContext, addr: u32, width_raw: u32, val: u32) callconv(.c) u32 {
    const cpu: *Cpu = @ptrFromInt(ctx.cpu_ptr);
    const eng: *Engine = @ptrFromInt(ctx.engine_ptr);
    const width = decodeMemWidth(width_raw) orelse {
        ctx.exit_reason = @backingInt(trampoline.ExitReason.fallback);
        return 0;
    };
    const size = width.byteSize();

    if (eng.watchpoints.matches(addr, size, true)) {
        ctx.exit_reason = @backingInt(trampoline.ExitReason.watchpoint);
        ctx.exit_addr = addr;
        return 0;
    }
    if ((addr & (size - 1)) != 0) {
        ctx.exit_reason = @backingInt(trampoline.ExitReason.fallback);
        return 0;
    }
    var buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &buf, val, .little);
    cpu.bus.write(addr, buf[0..size]) catch {
        ctx.exit_reason = @backingInt(trampoline.ExitReason.fault);
        ctx.exit_addr = addr;
        return 0;
    };
    if (eng.invalidation.lines.dirty) return 2;
    if (canFastWrite(eng, cpu, addr)) fillFastWrite(eng, addr);
    return 1;
}

pub fn mveExecCb(ctx: *RuntimeContext, hw1: u32, hw2: u32, kind_raw: u32) callconv(.c) u32 {
    const cpu: *Cpu = @ptrFromInt(ctx.cpu_ptr);
    const eng: *Engine = @ptrFromInt(ctx.engine_ptr);
    const kind: ir.MveKind = @fromBackingInt(@intCast(@as(u3, @truncate(kind_raw))));
    if (kind == .fp_pure) {
        return mve_kernels.exec(ctx, cpu, @truncate(hw1), @truncate(hw2), kind);
    }
    if (kind == .fp_core and eng.recording and (hw1 & 0x0010) == 0 and (hw1 & 0xFE00) == 0xEC00) {
        ctx.exit_reason = @backingInt(trampoline.ExitReason.fallback);
        return 0;
    }
    if (eng.watchpoints.hasRead() or eng.watchpoints.hasWrite()) {
        ctx.exit_reason = @backingInt(trampoline.ExitReason.fallback);
        return 0;
    }
    const base_reg: u4 = @intCast(hw1 & 0xF);
    const addr_hint = ctx.regs[base_reg];
    const ok = mve_kernels.exec(ctx, cpu, @truncate(hw1), @truncate(hw2), kind);
    if (ok == 0) return 0;
    if (kind == .vldrw_contig and canFastRead(eng, cpu)) {
        fillFastRead(eng, addr_hint);
    } else if (kind == .vstrw_contig) {
        if (eng.invalidation.lines.dirty) return 2;
        if (canFastWrite(eng, cpu, addr_hint)) fillFastWrite(eng, addr_hint);
    } else if (kind == .fp_core and eng.invalidation.lines.dirty) {
        return 2;
    }
    return 1;
}

fn resealArena(arena: *arena_mod.Arena) void {
    arena.sealExec() catch return;
}

pub fn emitRuntimeStubs(self: *Engine) arena_mod.Error!void {
    if (!engine_mod.supported_host) return;
    try self.arena.unsealWrite();
    var sealed = false;
    errdefer if (!sealed) resealArena(&self.arena);
    var buf: [256]u8 = undefined;
    if (comptime builtin.cpu.arch == .x86_64) {
        var a = x86_asm.Buf.init(&buf);
        emit_x86.emitTrampolineEntry(&a) catch return error.ArenaFull;
        self.trampoline_entry = @intFromPtr((try self.arena.emit(a.bytes())).ptr);

        var b = x86_asm.Buf.init(&buf);
        emit_x86.emitExitStub(&b) catch return error.ArenaFull;
        self.exit_stub = @intFromPtr((try self.arena.emit(b.bytes())).ptr);

        var c = x86_asm.Buf.init(&buf);
        emitX86FallbackStub(&c) catch return error.ArenaFull;
        self.fallback_stub = @intFromPtr((try self.arena.emit(c.bytes())).ptr);
    } else if (comptime builtin.cpu.arch == .aarch64) {
        var a = a64_asm.Buf.init(&buf);
        emit_a64.emitTrampolineEntry(&a) catch return error.ArenaFull;
        self.trampoline_entry = @intFromPtr((try self.arena.emit(a.bytes())).ptr);

        var b = a64_asm.Buf.init(&buf);
        emit_a64.emitExitStub(&b) catch return error.ArenaFull;
        self.exit_stub = @intFromPtr((try self.arena.emit(b.bytes())).ptr);
        self.fallback_stub = 0;
    }
    try self.arena.sealExec();
    sealed = true;
}

fn emitX86FallbackStub(a: *x86_asm.Buf) x86_asm.Error!void {
    const off = trampoline.offsets;
    try a.movMImm32(.rbx, @intCast(off.exit_reason), @backingInt(trampoline.ExitReason.fallback));
    try a.movMR(false, .rbx, @intCast(off.exit_pc), .rax);
    try a.movMR(false, .rbx, @intCast(off.regs + 15 * 4), .rax);
    try a.movRM(true, .rdx, .rbx, @intCast(off.exit_stub_ptr));
    try a.jmpReg(.rdx);
}

pub fn emitNative(scratch: []u8, blk: *const ir.BlockIr) ?[]const u8 {
    if (comptime builtin.cpu.arch == .x86_64) {
        var a = x86_asm.Buf.init(scratch);
        emit_x86.emitBlock(&a, blk) catch return null;
        return a.bytes();
    } else if (comptime builtin.cpu.arch == .aarch64) {
        var a = a64_asm.Buf.init(scratch);
        emit_a64.emitBlock(&a, blk) catch return null;
        return a.bytes();
    }
    return null;
}

pub fn canRunNative(cpu: *const Cpu) bool {
    if (!engine_mod.supported_host) return false;
    const xpsr = cpu.regs.xpsr;
    if ((xpsr & regs_mod.xpsr_bits.thumb) == 0) return false;
    if ((xpsr & regs_mod.xpsr_bits.bti) != 0) return false;
    if (it_state.get(xpsr) != 0) return false;
    return cpu.source == null and
        cpu.quiet == null and
        cpu.waiting == null and
        cpu.fetch_guard == null and
        cpu.until == null and
        cpu.cut == null and
        cpu.retire_listener == null and
        cpu.attribution == null and
        cpu.mpu == null and
        cpu.bus.gate == null;
}

test "runtime_bridge canRunNative checks thumb, BTI, IT, and slow-path hooks" {
    var ram: TestRam = .{};
    var cpu = try test_ram.boot(&ram);
    if (!engine_mod.supported_host) {
        try std.testing.expect(!canRunNative(&cpu));
        return;
    }
    try std.testing.expect(canRunNative(&cpu));

    cpu.regs.xpsr &= ~regs_mod.xpsr_bits.thumb;
    try std.testing.expect(!canRunNative(&cpu));
    cpu.regs.xpsr |= regs_mod.xpsr_bits.thumb;

    cpu.regs.xpsr |= regs_mod.xpsr_bits.bti;
    try std.testing.expect(!canRunNative(&cpu));
    cpu.regs.xpsr &= ~regs_mod.xpsr_bits.bti;

    cpu.regs.xpsr = it_state.put(cpu.regs.xpsr, 0x08);
    try std.testing.expect(!canRunNative(&cpu));
    cpu.regs.xpsr = it_state.put(cpu.regs.xpsr, 0);

    cpu.waiting = .interrupt;
    try std.testing.expect(!canRunNative(&cpu));
    cpu.waiting = null;
    try std.testing.expect(canRunNative(&cpu));
}

test "runtime_bridge memReadCb covers widths, sign extension, watchpoints, faults, and invalid width" {
    var ram: TestRam = .{};
    var cpu = try test_ram.boot(&ram);
    ram.putWord(test_ram.base + 0x20, 0x8001_FF80);

    var eng: Engine = .{};
    eng.invalidation.init();
    var ctx = makeCtx(&cpu, &eng);

    const r_u8 = memReadCb(&ctx, test_ram.base + 0x20, @backingInt(ir.MemWidth.u8));
    try std.testing.expectEqual(@as(u64, 1 | (@as(u64, 0x80) << 32)), r_u8);

    const r_s8 = memReadCb(&ctx, test_ram.base + 0x20, @backingInt(ir.MemWidth.s8));
    try std.testing.expectEqual(@as(u64, 1 | (@as(u64, 0xFFFF_FF80) << 32)), r_s8);

    const r_u16 = memReadCb(&ctx, test_ram.base + 0x22, @backingInt(ir.MemWidth.u16));
    try std.testing.expectEqual(@as(u64, 1 | (@as(u64, 0x8001) << 32)), r_u16);

    const r_s16 = memReadCb(&ctx, test_ram.base + 0x22, @backingInt(ir.MemWidth.s16));
    try std.testing.expectEqual(@as(u64, 1 | (@as(u64, 0xFFFF_8001) << 32)), r_s16);

    const r_u32 = memReadCb(&ctx, test_ram.base + 0x20, @backingInt(ir.MemWidth.u32));
    try std.testing.expectEqual(@as(u64, 1 | (@as(u64, 0x8001_FF80) << 32)), r_u32);

    // Invalid width falls back safely without panicking.
    try std.testing.expectEqual(@as(u64, 0), memReadCb(&ctx, test_ram.base + 0x20, 5));
    try std.testing.expectEqual(@backingInt(trampoline.ExitReason.fallback), ctx.exit_reason);

    // Unaligned read falls back.
    ctx.exit_reason = 0;
    try std.testing.expectEqual(@as(u64, 0), memReadCb(&ctx, test_ram.base + 0x21, @backingInt(ir.MemWidth.u32)));
    try std.testing.expectEqual(@backingInt(trampoline.ExitReason.fallback), ctx.exit_reason);

    // Unmapped address reports fault and records exit_addr.
    ctx.exit_reason = 0;
    try std.testing.expectEqual(@as(u64, 0), memReadCb(&ctx, 0x5000_0000, @backingInt(ir.MemWidth.u32)));
    try std.testing.expectEqual(@backingInt(trampoline.ExitReason.fault), ctx.exit_reason);
    try std.testing.expectEqual(@as(u32, 0x5000_0000), ctx.exit_addr);

    // Watchpoint triggers before memory read.
    try eng.watchpoints.add(.{ .addr = test_ram.base + 0x20, .size = 4, .on_read = true, .on_write = false });
    ctx.exit_reason = 0;
    try std.testing.expectEqual(@as(u64, 0), memReadCb(&ctx, test_ram.base + 0x20, @backingInt(ir.MemWidth.u32)));
    try std.testing.expectEqual(@backingInt(trampoline.ExitReason.watchpoint), ctx.exit_reason);
}

test "runtime_bridge memWriteCb covers writes, watchpoints, faults, SMC dirty code 2, and invalid width" {
    var ram: TestRam = .{};
    var cpu = try test_ram.boot(&ram);
    var eng: Engine = .{};
    eng.invalidation.init();
    var ctx = makeCtx(&cpu, &eng);

    try std.testing.expectEqual(@as(u32, 1), memWriteCb(&ctx, test_ram.base + 0x24, @backingInt(ir.MemWidth.u32), 0x1122_3344));
    try std.testing.expectEqual(@as(u32, 0x1122_3344), ram.word(test_ram.base + 0x24));

    // Invalid width falls back safely without panicking.
    try std.testing.expectEqual(@as(u32, 0), memWriteCb(&ctx, test_ram.base + 0x24, 7, 0));
    try std.testing.expectEqual(@backingInt(trampoline.ExitReason.fallback), ctx.exit_reason);

    // Unaligned write falls back.
    ctx.exit_reason = 0;
    try std.testing.expectEqual(@as(u32, 0), memWriteCb(&ctx, test_ram.base + 0x25, @backingInt(ir.MemWidth.u16), 0xAA));
    try std.testing.expectEqual(@backingInt(trampoline.ExitReason.fallback), ctx.exit_reason);

    // Bus fault records fault exit reason and address.
    ctx.exit_reason = 0;
    try std.testing.expectEqual(@as(u32, 0), memWriteCb(&ctx, 0x5000_0004, @backingInt(ir.MemWidth.u32), 1));
    try std.testing.expectEqual(@backingInt(trampoline.ExitReason.fault), ctx.exit_reason);
    try std.testing.expectEqual(@as(u32, 0x5000_0004), ctx.exit_addr);

    // Self-modifying code dirty flag returns 2.
    eng.invalidation.lines.dirty = true;
    try std.testing.expectEqual(@as(u32, 2), memWriteCb(&ctx, test_ram.base + 0x24, @backingInt(ir.MemWidth.u8), 0x99));
    try std.testing.expectEqual(@as(u32, 0x1122_3399), ram.word(test_ram.base + 0x24));

    // Write watchpoint traps before mutating RAM.
    try eng.watchpoints.add(.{ .addr = test_ram.base + 0x24, .size = 4, .on_read = false, .on_write = true });
    ctx.exit_reason = 0;
    try std.testing.expectEqual(@as(u32, 0), memWriteCb(&ctx, test_ram.base + 0x24, @backingInt(ir.MemWidth.u32), 0));
    try std.testing.expectEqual(@backingInt(trampoline.ExitReason.watchpoint), ctx.exit_reason);
    try std.testing.expectEqual(@as(u32, 0x1122_3399), ram.word(test_ram.base + 0x24));
}

test "runtime_bridge mveExecCb falls back on watchpoints and recording fp_core stores" {
    var ram: TestRam = .{};
    var cpu = try test_ram.boot(&ram);
    var eng: Engine = .{};
    eng.invalidation.init();
    var ctx = makeCtx(&cpu, &eng);

    // Recording mode forces fallback for fp_core VSTR/VSTM (hw1 & 0xFE00 == 0xEC00, bit 4 == 0).
    eng.recording = true;
    try std.testing.expectEqual(@as(u32, 0), mveExecCb(&ctx, 0xED00, 0x0A00, @backingInt(ir.MveKind.fp_core)));
    try std.testing.expectEqual(@backingInt(trampoline.ExitReason.fallback), ctx.exit_reason);

    // Active watchpoint forces fallback for memory MVE ops.
    eng.recording = false;
    ctx.exit_reason = 0;
    try eng.watchpoints.add(.{ .addr = test_ram.base, .size = 4, .on_read = true, .on_write = false });
    try std.testing.expectEqual(@as(u32, 0), mveExecCb(&ctx, 0xEC90, 0x0E00, @backingInt(ir.MveKind.vldrw_contig)));
    try std.testing.expectEqual(@backingInt(trampoline.ExitReason.fallback), ctx.exit_reason);
}

test "runtime_bridge emitRuntimeStubs seals arena on success and re-seals on ArenaFull" {
    if (!engine_mod.supported_host) return;
    var eng: Engine = undefined;
    try eng.init(64 * 1024);
    defer eng.deinit();
    try std.testing.expect(eng.arena.isExecutable());
    try std.testing.expect(eng.trampoline_entry != 0);
    try std.testing.expect(eng.exit_stub != 0);

    // Exhaust the arena so emitRuntimeStubs hits ArenaFull and verify W^X re-sealing.
    eng.arena.cursor = eng.arena.capacity();
    try std.testing.expectError(error.ArenaFull, emitRuntimeStubs(&eng));
    try std.testing.expect(eng.arena.isExecutable());
}

const test_ram = @import("../exception/test_ram.zig");

const TestRam = test_ram.Ram;

fn makeCtx(cpu: *Cpu, eng: *Engine) RuntimeContext {
    return .{
        .cpu_ptr = @intFromPtr(cpu),
        .engine_ptr = @intFromPtr(eng),
    };
}
