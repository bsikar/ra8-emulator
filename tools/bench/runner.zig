//! Benchmark execution engine over Store, BoardBus, Cpu, and BlockCache (RA8EMU-1417).
const std = @import("std");

const board_mod = @import("ra8_board");
const chip = @import("ra8_chip");
const workloads = @import("workloads.zig");

const BlockCache = chip.core.cpu.block_cache.BlockCache;
const BoardBus = chip.core.cpu.board_bus.BoardBus;
const Cpu = chip.core.cpu.cpu.Cpu;
const DecodeCache = chip.core.cpu.decode.cache.DecodeCache;
const FastBus = chip.core.cpu.memory.tlb.FastBus;
const Guest = chip.core.cpu.memory.guest.Guest;
const GuestBus = chip.core.cpu.memory.guest.bus.GuestBus;
const mem_load = chip.core.cpu.memory.load;
const memmap = chip.core.memmap;
const registry = chip.periph.registry;
const Store = chip.core.cpu.memory.store.Store;

pub const ref_mhz_480: f64 = 480.0;
pub const ref_mhz_1000: f64 = 1000.0;

pub const Result = struct {
    name: []const u8,
    retired: u64,
    elapsed_ns: u64,
    mips: f64,
    ratio_480mhz: f64,
    ratio_1ghz: f64,
    formed: u64,
    reused: u64,
    stale: u64,
    dropped: u64,
};

pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    spec: workloads.Spec,
    scale: u64,
    fast_mem: bool,
) !Result {
    const budget = spec.default_budget * scale;
    var store = try Store.init(null);
    defer store.deinit();
    const ram: Guest = .{ .store = &store };

    var periph = registry.Bus.init(allocator);
    defer periph.deinit();

    var board: BoardBus = .{
        .memory = GuestBus.of(&ram, fast_mem),
        .periph = &periph,
    };

    const cache = try allocator.create(BlockCache);
    defer allocator.destroy(cache);
    cache.init();
    try store.fanMut().attach(&cache.lines);
    defer store.fanMut().detach(&cache.lines);

    var decoded: DecodeCache = .{};
    var cpu: Cpu = .{
        .bus = board.view(),
        .decoded = &decoded,
        .blocks = cache,
    };
    board.scs.attachFp(&cpu.fp, true);
    var fast_bus: FastBus = undefined;
    if (fast_mem) cpu.attachFastTlb(&fast_bus, &store, null);
    defer if (fast_mem) cpu.detachFastTlb(&fast_bus);

    if (spec.kind == .elf_nnf) {
        return runElfNnf(allocator, io, spec.name, ram, &cpu, cache, budget);
    }

    const prep = try workloads.prepare(spec.kind, ram);
    try cpu.reset(prep.vector_base);
    if (prep.enable_fpu) cpu.fp.cpacr = 0x00F0_0000;
    if (spec.kind == .mve_vector) {
        cpu.regs.set(4, prep.init_r0);
    } else {
        cpu.regs.set(0, prep.init_r0);
        cpu.regs.set(1, prep.init_r1);
        cpu.regs.set(2, prep.init_r2);
        cpu.regs.set(3, prep.init_r3);
    }

    const start_ns = std.Io.Clock.awake.now(io).nanoseconds;
    const stop = cpu.run(budget);
    const end_ns = std.Io.Clock.awake.now(io).nanoseconds;
    if (stop != .count and stop != .breakpoint) return error.BenchmarkFault;
    return finish(spec.name, cpu.retired, start_ns, end_ns, cache);
}

fn runElfNnf(
    allocator: std.mem.Allocator,
    io: std.Io,
    name: []const u8,
    ram: Guest,
    cpu: *Cpu,
    cache: *BlockCache,
    budget: u64,
) !Result {
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, "examples/fpu/nnf.elf", allocator, .limited(4 << 20));
    defer allocator.free(bytes);
    const image = try board_mod.image.elf.Image.init(bytes);
    const loaded = try board_mod.image.load.read(image);
    _ = try mem_load.image(ram, loaded.image());
    const vector = loaded.vector_base orelse memmap.mram_base;

    try cpu.reset(vector);
    const entry_sp = cpu.regs.msp;
    const entry_pc = cpu.regs.pc;
    const start_ns = std.Io.Clock.awake.now(io).nanoseconds;
    var left = budget;
    while (left > 0) {
        const chunk = @min(left, 4096);
        const stop = cpu.run(chunk);
        if (stop != .count) return error.BenchmarkFault;
        left -= chunk;
        const hw = cpu.bus.readHalf(cpu.regs.pc) catch 0;
        if (hw == 0xE7FE) {
            try ram.writeWord(memmap.sram_base, 0);
            cpu.regs.msp = entry_sp;
            cpu.regs.pc = entry_pc;
        }
    }
    const end_ns = std.Io.Clock.awake.now(io).nanoseconds;
    return finish(name, cpu.retired, start_ns, end_ns, cache);
}

fn finish(name: []const u8, retired: u64, start_ns: i96, end_ns: i96, cache: *const BlockCache) Result {
    const diff: u64 = if (end_ns > start_ns) @intCast(end_ns - start_ns) else 1;
    const secs = @as(f64, @floatFromInt(diff)) / 1_000_000_000.0;
    const mips = @as(f64, @floatFromInt(retired)) / secs / 1_000_000.0;
    return .{
        .name = name,
        .retired = retired,
        .elapsed_ns = diff,
        .mips = mips,
        .ratio_480mhz = mips / ref_mhz_480,
        .ratio_1ghz = mips / ref_mhz_1000,
        .formed = cache.formed,
        .reused = cache.reused,
        .stale = cache.stale,
        .dropped = cache.dropped,
    };
}
