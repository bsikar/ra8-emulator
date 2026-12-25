//! Cortex-M85 dual-issue pipeline stall approximations & unified CycleEngine
//! (RA8EMU-1464).
//!
//! Combines `WaitStateModel` + `L1CacheModel` + an in-order dual-issue
//! superscalar approximation:
//! - Dual-issue pairing of independent ALU/ALU and ALU/Load-Store pairs.
//! - 1-cycle load-use hazard stall when an immediate consumer reads a load's Rd.
//! - Multi-cycle execution latencies for MUL, DIV, FP, MVE, barriers, system ops.
//! - 64-entry 2-bit saturating Branch History Table (3-cycle mispredict flush).
//! - Synchronized DWT `CYCCNT` 32-bit wrapping cycle counter mirror.
const std = @import("std");

const cache_model = @import("cache_model.zig");
const wait_state = @import("wait_state.zig");

const mispredict_penalty: u32 = 3;
const load_use_penalty: u32 = 1;

pub const OpClass = enum(u4) {
    alu,
    mul,
    div,
    load,
    store,
    branch_not_taken,
    branch_taken,
    fp_alu,
    mve_vec,
    barrier,
    system,
};

const InstrInfo = struct {
    pc: u32,
    class: OpClass,
    rd: ?u5 = null,
    rn: ?u5 = null,
    rm: ?u5 = null,
    mem_addr: ?u32 = null,
    mem_bytes: u16 = 4,
    is_32bit: bool = false,
};

/// 64-entry 2-bit saturating Branch History Table.
const BranchPredictor = struct {
    /// 0 = strongly NT, 1 = weakly NT, 2 = weakly T, 3 = strongly T.
    bht: [64]u2 = @splat(1),

    pub fn reset(self: *BranchPredictor) void {
        self.bht = @splat(1);
    }

    /// Predict branch at `pc`, update counter with actual `taken` outcome,
    /// and return `true` if the prediction missed.
    fn predictAndUpdate(self: *BranchPredictor, pc: u32, taken: bool) bool {
        const idx: usize = @intCast((pc >> 1) & 0x3F);
        const state = self.bht[idx];
        const predicted_taken = state >= 2;
        if (taken) {
            self.bht[idx] = if (state == 3) 3 else state + 1;
        } else {
            self.bht[idx] = if (state == 0) 0 else state - 1;
        }
        return predicted_taken != taken;
    }
};

const PipelineStats = struct {
    instructions: u64 = 0,
    cycles: u64 = 0,
    dual_issued: u64 = 0,
    icache_stalls: u64 = 0,
    dcache_stalls: u64 = 0,
    load_use_stalls: u64 = 0,
    branch_stalls: u64 = 0,
    structural_stalls: u64 = 0,
    branch_total: u64 = 0,
    branch_mispredicts: u64 = 0,

    /// Cycles per instruction scaled by 1000 (e.g. 850 = 0.850 CPI).
    pub fn cpiMilli(self: PipelineStats) u32 {
        if (self.instructions == 0) return 0;
        const scaled = (@as(u128, self.cycles) * 1000) / self.instructions;
        return @intCast(@min(scaled, std.math.maxInt(u32)));
    }

    /// Percentage of retired instructions that dual-issued, in basis points.
    pub fn dualIssueBps(self: PipelineStats) u32 {
        if (self.instructions == 0) return 0;
        const scaled = (@as(u128, self.dual_issued) * 10_000) / self.instructions;
        return @intCast(@min(scaled, std.math.maxInt(u32)));
    }
};

/// In-order Cortex-M85 dual-issue pipeline stall tracker.
const PipelineModel = struct {
    predictor: BranchPredictor = .{},
    stats: PipelineStats = .{},
    prev_valid: bool = false,
    prev_class: OpClass = .alu,
    prev_rd: ?u5 = null,
    prev_was_second_slot: bool = false,

    pub fn reset(self: *PipelineModel) void {
        self.predictor.reset();
        self.stats = .{};
        self.prev_valid = false;
        self.prev_class = .alu;
        self.prev_rd = null;
        self.prev_was_second_slot = false;
    }

    pub fn retire(self: *PipelineModel, instr: InstrInfo, fetch_stall: u32, data_stall: u32) u32 {
        self.stats.instructions += 1;
        self.stats.icache_stalls += fetch_stall;
        self.stats.dcache_stalls += data_stall;

        const lu_stall = self.loadUseStall(instr);
        const br_stall = self.branchStall(instr);
        const struct_stall = extraExecLatency(instr.class);
        self.stats.load_use_stalls += lu_stall;
        self.stats.branch_stalls += br_stall;
        self.stats.structural_stalls += struct_stall;

        const total_stalls = fetch_stall +| data_stall +| lu_stall +| br_stall +| struct_stall;
        const can_pair = total_stalls == 0 and self.canDualIssue(instr);

        const cycles: u32 = if (can_pair) 0 else 1 +| total_stalls;
        if (can_pair) self.stats.dual_issued += 1;
        self.stats.cycles += cycles;

        self.prev_valid = true;
        self.prev_class = instr.class;
        self.prev_rd = instr.rd;
        self.prev_was_second_slot = can_pair;
        return cycles;
    }

    fn loadUseStall(self: PipelineModel, instr: InstrInfo) u32 {
        if (!self.prev_valid or self.prev_class != .load) return 0;
        const rd = self.prev_rd orelse return 0;
        if (readsReg(instr, rd)) return load_use_penalty;
        return 0;
    }

    fn branchStall(self: *PipelineModel, instr: InstrInfo) u32 {
        const taken = switch (instr.class) {
            .branch_taken => true,
            .branch_not_taken => false,
            else => return 0,
        };
        self.stats.branch_total += 1;
        if (self.predictor.predictAndUpdate(instr.pc, taken)) {
            self.stats.branch_mispredicts += 1;
            return mispredict_penalty;
        }
        return 0;
    }

    fn canDualIssue(self: PipelineModel, instr: InstrInfo) bool {
        if (!self.prev_valid or self.prev_was_second_slot) return false;
        const pair_ok = switch (self.prev_class) {
            .alu => instr.class == .alu or instr.class == .load or instr.class == .store,
            .load, .store => instr.class == .alu,
            else => false,
        };
        if (!pair_ok) return false;
        if (self.prev_rd) |prev_rd| {
            if (readsReg(instr, prev_rd)) return false;
            if (instr.rd) |cur_rd| {
                if (cur_rd == prev_rd) return false;
            }
        }
        return true;
    }
};

fn readsReg(instr: InstrInfo, reg: u5) bool {
    if (instr.rn) |rn| if (rn == reg) return true;
    if (instr.rm) |rm| if (rm == reg) return true;
    return false;
}

fn extraExecLatency(class: OpClass) u32 {
    return switch (class) {
        .alu, .load, .store, .branch_not_taken, .branch_taken => 0,
        .mul, .mve_vec => 1,
        .fp_alu, .system => 2,
        .barrier => 3,
        .div => 5,
    };
}

/// Top-level Cortex-M85 optional cycle-accurate timing engine.
/// Disabled (`enabled = false`) preserves ideal 1-cycle-per-instruction mode.
pub const CycleEngine = struct {
    enabled: bool = false,
    wait_states: wait_state.WaitStateModel = .{},
    cache: cache_model.L1CacheModel = .{},
    pipeline: PipelineModel = .{},
    dwt_cyccnt: u32 = 0,
    dwt_cyccnt_enabled: bool = true,

    pub fn initIdeal() CycleEngine {
        return .{
            .enabled = false,
            .wait_states = .{ .enabled = false, .profile = wait_state.Profile.ideal },
        };
    }

    pub fn initAccurate(profile: wait_state.Profile, icache: bool, dcache: bool) CycleEngine {
        return .{
            .enabled = true,
            .wait_states = .{ .enabled = true, .profile = profile },
            .cache = .{ .icache_enabled = icache, .dcache_enabled = dcache },
        };
    }

    pub fn reset(self: *CycleEngine) void {
        self.wait_states.resetStats();
        self.cache.reset();
        self.pipeline.reset();
        self.dwt_cyccnt = 0;
    }

    /// Retire one instruction and advance `dwt_cyccnt` by elapsed cycles.
    pub fn retire(self: *CycleEngine, instr: InstrInfo) u32 {
        if (!self.enabled) {
            self.pipeline.stats.instructions += 1;
            self.pipeline.stats.cycles += 1;
            if (self.dwt_cyccnt_enabled) self.dwt_cyccnt +%= 1;
            return 1;
        }
        const fetch = self.cache.fetch(instr.pc, &self.wait_states);
        var data_stall: u32 = 0;
        if (instr.mem_addr) |addr| {
            if (instr.class == .load or instr.class == .store) {
                const d = self.cache.data(addr, instr.class == .store, instr.mem_bytes, &self.wait_states);
                data_stall = d.stall_cycles;
            }
        }
        const elapsed = self.pipeline.retire(instr, fetch.stall_cycles, data_stall);
        if (self.dwt_cyccnt_enabled) self.dwt_cyccnt +%= elapsed;
        return elapsed;
    }
};

test "independent ALU pair in ITCM dual-issues in 1 cycle total" {
    var eng = CycleEngine.initAccurate(wait_state.Profile.ra8d2_1ghz, true, true);
    const c0 = eng.retire(.{ .pc = 0x0000_0000, .class = .alu, .rd = 0, .rn = 1, .rm = 2 });
    const c1 = eng.retire(.{ .pc = 0x0000_0004, .class = .alu, .rd = 3, .rn = 4, .rm = 5 });
    try std.testing.expectEqual(@as(u32, 1), c0);
    try std.testing.expectEqual(@as(u32, 0), c1);
    try std.testing.expectEqual(@as(u64, 1), eng.pipeline.stats.dual_issued);
    try std.testing.expectEqual(@as(u32, 1), eng.dwt_cyccnt);
}

test "RAW dependency prevents dual-issue and load-use adds 1 stall cycle" {
    var eng = CycleEngine.initAccurate(wait_state.Profile.ra8d2_1ghz, true, true);
    const c_load = eng.retire(.{
        .pc = 0x0000_0000,
        .class = .load,
        .rd = 2,
        .rn = 1,
        .mem_addr = 0x2000_0000,
    });
    const c_use = eng.retire(.{ .pc = 0x0000_0004, .class = .alu, .rd = 3, .rn = 2, .rm = 4 });
    try std.testing.expectEqual(@as(u32, 1), c_load);
    try std.testing.expectEqual(@as(u32, 2), c_use);
    try std.testing.expectEqual(@as(u64, 1), eng.pipeline.stats.load_use_stalls);
    try std.testing.expectEqual(@as(u64, 0), eng.pipeline.stats.dual_issued);
}

test "branch predictor warms up on steady taken loop and avoids flush stalls" {
    var eng = CycleEngine.initAccurate(wait_state.Profile.ra8d2_1ghz, true, true);
    var first_cycles: u32 = 0;
    var steady_cycles: u32 = 0;
    for (0..8) |i| {
        const c = eng.retire(.{ .pc = 0x0000_0020, .class = .branch_taken });
        if (i == 0) first_cycles = c else steady_cycles = c;
    }
    try std.testing.expectEqual(@as(u32, 1 + mispredict_penalty), first_cycles);
    try std.testing.expectEqual(@as(u32, 1), steady_cycles);
    try std.testing.expectEqual(@as(u64, 1), eng.pipeline.stats.branch_mispredicts);
}

test "ideal mode charges 1 cycle per instruction regardless of OSPI XIP address" {
    var eng = CycleEngine.initIdeal();
    for (0..10) |i| {
        const c = eng.retire(.{
            .pc = 0x8000_0000 + @as(u32, @intCast(i * 32)),
            .class = .load,
            .rd = 0,
            .mem_addr = 0x6800_0000 + @as(u32, @intCast(i * 32)),
        });
        try std.testing.expectEqual(@as(u32, 1), c);
    }
    try std.testing.expectEqual(@as(u32, 10), eng.dwt_cyccnt);
    try std.testing.expectEqual(@as(u64, 10), eng.pipeline.stats.cycles);
}

test "PipelineStats and retire saturate without overflowing on extreme counts" {
    const stats: PipelineStats = .{ .instructions = 1, .cycles = std.math.maxInt(u64), .dual_issued = std.math.maxInt(u64) };
    try std.testing.expectEqual(std.math.maxInt(u32), stats.cpiMilli());
    try std.testing.expectEqual(std.math.maxInt(u32), stats.dualIssueBps());
    var model: PipelineModel = .{};
    const elapsed = model.retire(.{ .pc = 0x0200_0000, .class = .alu }, std.math.maxInt(u32), 16);
    try std.testing.expectEqual(std.math.maxInt(u32), elapsed);
}
