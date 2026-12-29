//! Native JIT execution engine, block cache, and W^X runtime loop
//! (RA8EMU-1426, RA8EMU-1428, RA8EMU-1430, RA8EMU-1431).
const builtin = @import("builtin");
const std = @import("std");

const arena_mod = @import("arena.zig");
const bridge = @import("runtime_bridge.zig");
const Cpu = @import("../cpu.zig").Cpu;
const guards = @import("guards.zig");
const invalidate = @import("invalidate.zig");
const lower = @import("lower.zig");
const Stop = @import("../cpu.zig").Stop;
const Store = @import("../memory/store.zig").Store;
const trampoline = @import("trampoline.zig");

pub const max_blocks: usize = 2048;

pub const Stats = struct {
    compiled_blocks: u64 = 0,
    native_entries: u64 = 0,
    fallback_steps: u64 = 0,
    fault_bailouts: u64 = 0,
    breakpoint_exits: u64 = 0,
    watchpoint_exits: u64 = 0,
    smc_invalidations: u64 = 0,
    arena_resets: u64 = 0,
};

pub const RunOutcome = struct {
    stop: Stop = .count,
    exit_reason: trampoline.ExitReason = .none,
    exit_pc: u32 = 0,
    exit_addr: u32 = 0,
    retired: u64 = 0,
};

const CompiledBlock = struct {
    start_pc: u32 = 0,
    end_pc: u32 = 0,
    code_ptr: usize = 0,
    exec_count: u16 = 0,
    tracked: bool = false,
    valid: bool = false,
};

pub const supported_host: bool = switch (builtin.os.tag) {
    .linux, .macos, .freebsd, .netbsd, .openbsd => builtin.cpu.arch == .x86_64 or builtin.cpu.arch == .aarch64,
    else => false,
};

pub const Engine = struct {
    arena: arena_mod.Arena = .{},
    invalidation: invalidate.Tracker = undefined,
    breakpoints: guards.Breakpoints = .{},
    watchpoints: guards.Watchpoints = .{},
    fast_read: trampoline.FastPageTable = @splat(.{}),
    fast_write: trampoline.FastPageTable = @splat(.{}),
    dispatch: trampoline.DispatchTable = @splat(.{}),
    blocks: [max_blocks]CompiledBlock = @splat(.{}),
    block_count: usize = 0,
    trampoline_entry: usize = 0,
    exit_stub: usize = 0,
    fallback_stub: usize = 0,
    store: ?*Store = null,
    store_attached: bool = false,
    recording: bool = false,
    allow_mve: bool = true,
    stats: Stats = .{},

    pub fn init(self: *Engine, arena_capacity: usize) arena_mod.Error!void {
        self.* = .{};
        self.invalidation.init();
        self.arena = try arena_mod.Arena.init(arena_capacity);
        errdefer self.arena.deinit();
        try self.emitRuntimeStubs();
    }

    pub fn deinit(self: *Engine) void {
        self.detachStore();
        self.arena.deinit();
    }

    pub fn attachStore(self: *Engine, store: *Store) error{TooManyCaches}!void {
        self.detachStore();
        try store.fanMut().attach(&self.invalidation.lines);
        self.store = store;
        self.store_attached = true;
        self.clearFastTlbs();
    }

    fn detachStore(self: *Engine) void {
        if (self.store) |s| {
            if (self.store_attached) s.fanMut().detach(&self.invalidation.lines);
        }
        self.store = null;
        self.store_attached = false;
        self.clearFastTlbs();
    }

    /// Enable or disable deterministic time-travel write recording mode.
    pub fn setRecording(self: *Engine, enabled: bool) void {
        self.recording = enabled;
        if (enabled) trampoline.clearFastPages(&self.fast_write);
    }

    pub fn addBreakpoint(self: *Engine, pc: u32) error{Full}!void {
        if (try self.breakpoints.add(pc)) self.invalidatePage(pc);
    }

    pub fn removeBreakpoint(self: *Engine, pc: u32) void {
        if (self.breakpoints.remove(pc)) self.invalidatePage(pc);
    }

    pub fn addWatchpoint(self: *Engine, wp: guards.Watchpoint) error{Full}!void {
        try self.watchpoints.add(wp);
        self.clearFastTlbs();
    }

    pub fn clearWatchpoints(self: *Engine) void {
        self.watchpoints.clear();
        self.clearFastTlbs();
    }

    pub fn clearFastTlbs(self: *Engine) void {
        trampoline.clearFastPages(&self.fast_read);
        trampoline.clearFastPages(&self.fast_write);
    }

    pub fn invalidatePage(self: *Engine, addr: u32) void {
        if (self.invalidation.invalidatePage(addr)) |span| self.evictSpan(span);
        self.clearFastTlbs();
    }

    pub fn invalidateAll(self: *Engine) void {
        self.invalidation.clear();
        trampoline.clearDispatch(&self.dispatch);
        self.clearFastTlbs();
        for (self.blocks[0..self.block_count]) |*b| {
            b.valid = false;
        }
        self.block_count = 0;
        self.stats.arena_resets += 1;
        self.arena.reset() catch {
            self.trampoline_entry = 0;
            self.exit_stub = 0;
            self.fallback_stub = 0;
            return;
        };
        self.emitRuntimeStubs() catch {
            self.trampoline_entry = 0;
            self.exit_stub = 0;
            self.fallback_stub = 0;
        };
    }

    /// Execute up to `budget` architectural slots with bit-exact parity to `Cpu.run`.
    pub fn run(self: *Engine, cpu: *Cpu, budget: u64) Stop {
        return self.runLoop(cpu, budget, false).stop;
    }

    /// Execute up to `budget` slots, stopping immediately on breakpoint or watchpoint side-exits.
    pub fn runControlled(self: *Engine, cpu: *Cpu, budget: u64) RunOutcome {
        return self.runLoop(cpu, budget, true);
    }

    fn resolveNativeCode(self: *Engine, cpu: *Cpu) ?usize {
        if (!bridge.canRunNative(cpu) or !self.canEnterNative()) return null;
        const code_ptr = self.lookupOrCompile(cpu, cpu.regs.pc) orelse return null;
        return if (self.canEnterNative()) code_ptr else null;
    }

    fn runLoop(self: *Engine, cpu: *Cpu, budget: u64, stop_on_debug: bool) RunOutcome {
        var left = budget;
        var total_retired: u64 = 0;
        if (self.store) |st| if (st.trail() != null) self.setRecording(true);
        var ctx: trampoline.RuntimeContext = .{};
        self.wireContext(&ctx);

        while (left > 0) {
            self.pollInvalidation();
            const code_ptr = self.resolveNativeCode(cpu) orelse {
                if (self.stepOnceOrStop(cpu, &left, &total_retired)) |out| return out;
                continue;
            };
            ctx.exit_stub_ptr = self.exit_stub;
            ctx.syncFromCpu(cpu, left);
            self.stats.native_entries += 1;
            const enter: trampoline.EnterFn = @ptrFromInt(self.trampoline_entry);
            enter(&ctx, code_ptr);
            const ran = ctx.syncToCpu(cpu, left);
            left -= ran;
            total_retired += ran;

            if (self.handleSideExit(cpu, &ctx, &left, &total_retired, stop_on_debug)) |out| return out;
        }
        return .{ .stop = .count, .exit_pc = cpu.regs.pc, .retired = total_retired };
    }

    fn handleSideExit(
        self: *Engine,
        cpu: *Cpu,
        ctx: *const trampoline.RuntimeContext,
        left: *u64,
        total_retired: *u64,
        stop_on_debug: bool,
    ) ?RunOutcome {
        return switch (ctx.reason()) {
            .none, .block_miss => null,
            .self_modifying => blk: {
                self.pollInvalidation();
                break :blk null;
            },
            .breakpoint => blk: {
                self.stats.breakpoint_exits += 1;
                if (stop_on_debug) break :blk .{
                    .stop = .{ .breakpoint = ctx.exit_pc },
                    .exit_reason = .breakpoint,
                    .exit_pc = ctx.exit_pc,
                    .retired = total_retired.*,
                };
                break :blk self.stepOnceOrStop(cpu, left, total_retired);
            },
            .watchpoint => blk: {
                self.stats.watchpoint_exits += 1;
                if (stop_on_debug) break :blk .{
                    .stop = .count,
                    .exit_reason = .watchpoint,
                    .exit_pc = ctx.exit_pc,
                    .exit_addr = ctx.exit_addr,
                    .retired = total_retired.*,
                };
                break :blk self.stepOnceOrStop(cpu, left, total_retired);
            },
            .fault => blk: {
                self.stats.fault_bailouts += 1;
                break :blk self.stepOnceOrStop(cpu, left, total_retired);
            },
            .budget_low, .fallback, .checkpoint => self.stepOnceOrStop(cpu, left, total_retired),
        };
    }

    fn stepOnceOrStop(self: *Engine, cpu: *Cpu, left: *u64, total_retired: *u64) ?RunOutcome {
        if (left.* == 0) return null;
        self.stats.fallback_steps += 1;
        if (cpu.step()) |stopped| {
            return .{ .stop = stopped, .exit_pc = cpu.regs.pc, .retired = total_retired.* };
        }
        left.* -= 1;
        total_retired.* += 1;
        return null;
    }

    fn wireContext(self: *Engine, ctx: *trampoline.RuntimeContext) void {
        ctx.engine_ptr = @intFromPtr(self);
        ctx.fast_read_ptr = @intFromPtr(&self.fast_read[0]);
        ctx.fast_write_ptr = @intFromPtr(&self.fast_write[0]);
        ctx.dispatch_ptr = @intFromPtr(&self.dispatch[0]);
        ctx.mem_read_fn = @intFromPtr(&bridge.memReadCb);
        ctx.mem_write_fn = @intFromPtr(&bridge.memWriteCb);
        ctx.mve_exec_fn = @intFromPtr(&bridge.mveExecCb);
        ctx.exit_stub_ptr = self.exit_stub;
    }

    fn canEnterNative(self: *const Engine) bool {
        return self.trampoline_entry != 0 and self.exit_stub != 0 and self.arena.isExecutable();
    }

    fn emitRuntimeStubs(self: *Engine) arena_mod.Error!void {
        try bridge.emitRuntimeStubs(self);
    }

    fn lookupOrCompile(self: *Engine, cpu: *Cpu, pc: u32) ?usize {
        const idx = trampoline.dispatchIndex(pc);
        const slot = &self.dispatch[idx];
        if (slot.guest_pc == pc and slot.code_ptr != 0) {
            return if (slot.code_ptr == self.fallback_stub) null else slot.code_ptr;
        }
        return self.compileBlock(cpu, pc);
    }

    fn compileBlock(self: *Engine, cpu: *Cpu, pc: u32) ?usize {
        const blk = lower.lowerBlock(cpu.bus, pc, .{
            .allow_mve = self.allow_mve,
            .breakpoints = self.breakpoints.slice(),
        });
        if (blk.len == 0) return null;
        if (blk.executableCount() == 0 and blk.ops[0].kind == .fallback) {
            if (self.fallback_stub != 0) self.cacheFallback(pc, blk.end_pc);
            return null;
        }

        var scratch: [8192]u8 = undefined;
        const code = bridge.emitNative(&scratch, &blk) orelse return null;

        if (self.block_count >= max_blocks or self.arena.remaining() < code.len + 32) {
            self.invalidateAll();
        }
        if (!self.canEnterNative()) return null;
        self.arena.unsealWrite() catch return null;
        var sealed = false;
        defer if (!sealed) {
            self.arena.sealExec() catch |err| {
                std.log.warn("jit: failed to reseal code arena: {s}", .{@errorName(err)});
            };
        };
        const slot_mem = self.arena.emit(code) catch return null;
        self.arena.sealExec() catch return null;
        sealed = true;

        const code_ptr = @intFromPtr(slot_mem.ptr);
        const tracked = self.invalidation.trackBlock(blk.start_pc, blk.end_pc);
        self.evictFastWriteRange(blk.start_pc, blk.end_pc);
        self.blocks[self.block_count] = .{
            .start_pc = blk.start_pc,
            .end_pc = blk.end_pc,
            .code_ptr = code_ptr,
            .exec_count = @intCast(blk.executableCount()),
            .tracked = tracked,
            .valid = true,
        };
        self.block_count += 1;
        self.stats.compiled_blocks += 1;
        self.dispatch[trampoline.dispatchIndex(pc)] = .{ .guest_pc = pc, .code_ptr = code_ptr };
        return code_ptr;
    }

    fn cacheFallback(self: *Engine, pc: u32, end_pc: u32) void {
        if (self.block_count >= max_blocks) return;
        const tracked = self.invalidation.trackBlock(pc, end_pc);
        self.evictFastWriteRange(pc, end_pc);
        self.blocks[self.block_count] = .{
            .start_pc = pc,
            .end_pc = end_pc,
            .code_ptr = self.fallback_stub,
            .exec_count = 0,
            .tracked = tracked,
            .valid = true,
        };
        self.block_count += 1;
        self.dispatch[trampoline.dispatchIndex(pc)] = .{ .guest_pc = pc, .code_ptr = self.fallback_stub };
    }

    fn pollInvalidation(self: *Engine) void {
        const span = self.invalidation.pollDirty() orelse return;
        self.stats.smc_invalidations += 1;
        self.evictSpan(span);
    }

    fn evictSpan(self: *Engine, span: invalidate.DirtySpan) void {
        for (self.blocks[0..self.block_count]) |*b| {
            if (!b.valid) continue;
            if (!b.tracked or self.invalidation.overlapsSpan(b.start_pc, b.end_pc, span)) {
                b.valid = false;
                self.invalidation.untrackBlock(b.start_pc, b.end_pc);
                const d_idx = trampoline.dispatchIndex(b.start_pc);
                if (self.dispatch[d_idx].guest_pc == b.start_pc) self.dispatch[d_idx] = .{};
            }
        }
    }

    fn evictFastWriteRange(self: *Engine, start: u32, end: u32) void {
        if (end <= start) return;
        var page = start & ~trampoline.fast_page_mask;
        const last = (end - 1) & ~trampoline.fast_page_mask;
        while (true) {
            trampoline.invalidateFastPage(&self.fast_write, page);
            if (page == last) break;
            page +%= trampoline.fast_page_size;
        }
    }
};

test "Engine initializes and compiles native stubs cleanly" {
    if (!supported_host) return;
    var eng: Engine = undefined;
    try eng.init(64 * 1024);
    defer eng.deinit();
    try std.testing.expect(eng.trampoline_entry != 0);
    try std.testing.expect(eng.exit_stub != 0);
    try std.testing.expect(eng.arena.isExecutable());
}

test "compileBlock reseals arena to executable when emit fails with ArenaFull" {
    if (!supported_host) return;
    var ram: test_ram.Ram = .{};
    ram.putHalf(test_ram.code, 0x2005); // movs r0, #5
    ram.putHalf(test_ram.code + 2, 0x3007); // adds r0, #7
    ram.putHalf(test_ram.code + 4, 0xE7FE); // b .
    var cpu = try test_ram.boot(&ram);

    var eng: Engine = undefined;
    try eng.init(4096);
    defer eng.deinit();

    const orig_mem = eng.arena.mem;
    const stubs_used = eng.arena.used();
    // Leave just enough room for invalidateAll() to re-emit runtime stubs,
    // but too little for the compiled native block so arena.emit() fails.
    {
        defer eng.arena.mem = orig_mem;
        eng.arena.mem = orig_mem[0 .. stubs_used + 8];
        try std.testing.expectEqual(@as(?usize, null), eng.compileBlock(&cpu, test_ram.code));
        try std.testing.expect(eng.arena.isExecutable());
        try std.testing.expect(eng.trampoline_entry != 0);
    }

    // With capacity restored, native execution succeeds without a W^X fault.
    _ = eng.run(&cpu, 2);
    try std.testing.expectEqual(@as(u32, 12), cpu.regs.get(0));
    try std.testing.expect(eng.stats.native_entries >= 1);
}

test "runLoop falls back to interpreter when trampoline is null or invalidateAll rebuild fails" {
    if (!supported_host) return;
    var ram: test_ram.Ram = .{};
    ram.putHalf(test_ram.code, 0x2005); // movs r0, #5
    ram.putHalf(test_ram.code + 2, 0x3007); // adds r0, #7
    ram.putHalf(test_ram.code + 4, 0xE7FE); // b .
    var cpu = try test_ram.boot(&ram);

    var eng: Engine = undefined;
    try eng.init(4096);
    defer eng.deinit();

    // Case 1: trampoline_entry is already zero before entering runLoop.
    const saved_entry = eng.trampoline_entry;
    eng.trampoline_entry = 0;
    try std.testing.expectEqual(@as(?usize, null), eng.compileBlock(&cpu, test_ram.code));
    _ = eng.run(&cpu, 1);
    try std.testing.expectEqual(@as(u32, 5), cpu.regs.get(0));
    try std.testing.expectEqual(@as(u64, 0), eng.stats.native_entries);
    try std.testing.expectEqual(@as(u64, 1), eng.stats.fallback_steps);

    // Case 2: trampoline_entry is non-zero entering runLoop, then compileBlock
    // triggers invalidateAll() whose emitRuntimeStubs() fails and zeroes it.
    eng.trampoline_entry = saved_entry;
    const orig_mem = eng.arena.mem;
    {
        defer eng.arena.mem = orig_mem;
        eng.arena.mem = orig_mem[0..16];
        eng.arena.cursor = 16;
        _ = eng.run(&cpu, 1);
    }
    try std.testing.expectEqual(@as(usize, 0), eng.trampoline_entry);
    try std.testing.expectEqual(@as(u32, 12), cpu.regs.get(0));
    try std.testing.expectEqual(@as(u64, 0), eng.stats.native_entries);
    try std.testing.expectEqual(@as(u64, 2), eng.stats.fallback_steps);
}

const test_ram = @import("../exception/test_ram.zig");
