//! Running a Vela command stream against guest memory: register state, DMA
//! transfers (including internal SHRAM LUT loads), convolutions, pooling,
//! elementwise operators, and Ethos-U55-256 compute cycle accounting.
const builtin = @import("builtin");
const std = @import("std");

const heap = if (builtin.single_threaded) std.heap.page_allocator else std.heap.smp_allocator;

const addsub = @import("addsub.zig");
const avgpool = @import("avgpool.zig");
const bitop = @import("bitop.zig");
const convop = @import("convop.zig");
const dma = @import("dma.zig");
const fm = @import("fm.zig");
const lut = @import("lut.zig");
const minmax = @import("minmax.zig");
const mul = @import("mul.zig");
const pool = @import("pool.zig");
const quant = @import("quant.zig");
const reducesum = @import("reducesum.zig");
const regs = @import("regs.zig");
const vela = @import("vela.zig");

const chip_root = @import("../../../root.zig");

pub const Error = vela.Error || dma.Error || minmax.Error || convop.Error;

/// Default Ethos-U55-256 peak MAC throughput per cycle (256 8x8 MACs/cycle).
pub const default_macs_per_cycle: u64 = 256;

pub const Config = struct {
    macs_per_cycle: u64 = default_macs_per_cycle,
};
/// Ethos-U55-256 elementwise/pool lane width per cycle.
const elem_lanes_per_cycle: u64 = 16;
/// Ethos-U55 AXI beat width in bytes (128-bit bus = 16 bytes/cycle).
const dma_bytes_per_cycle: u64 = 16;

pub const Result = struct {
    summary: vela.Summary,
    /// Bytes every DMA_START in the program moved, together.
    moved: u64 = 0,
    state: regs.State = .{},
    /// The feature-map registers as the program left them.
    maps: fm.State = .{},
    /// The scale, activation and stride registers as the program left them.
    quant: quant.State = .{},
    /// Output elements all block operators wrote.
    elements: u64 = 0,
    /// Total MACs executed by CONV and DEPTHWISE operators.
    macs: u64 = 0,
    /// Total Ethos-U55-256 compute + DMA cycles estimated for this stream.
    cycles: u64 = 0,
    /// Active compute + DMA cycles executed by the NPU.
    active_cycles: u64 = 0,
    /// Stall cycles spent waiting on DMA/kernel synchronization or external AXI waits.
    stall_cycles: u64 = 0,
    /// Total block operators executed.
    ops: u64 = 0,
    /// Number of NPU_OP_IRQ commands executed.
    irq_count: u32 = 0,
    /// Bitwise OR of all NPU_OP_IRQ 16-bit parameter masks executed.
    irq_mask: u16 = 0,
};

const Machine = struct {
    state: regs.State = .{},
    maps: fm.State = .{},
    quant: quant.State = .{},
    kernel: pool.State = .{},
    conv: convop.State = .{},
    src: dma.Region = .{},
    dst: dma.Region = .{},
    lut_table: lut.Table = .{},
    moved: u64 = 0,
    elements: u64 = 0,
    macs: u64 = 0,
    cycles: u64 = 0,
    active_cycles: u64 = 0,
    stall_cycles: u64 = 0,
    pending_dma_cycles: u64 = 0,
    ops: u64 = 0,
    macs_per_cycle: u64 = default_macs_per_cycle,
    irq_count: u32 = 0,
    irq_mask: u16 = 0,
};

fn setRegister(machine: *Machine, code: u10, word: u32) void {
    switch (code) {
        dma.set_dma0_src_region => machine.src = dma.Region.fromParam(vela.param(word)),
        dma.set_dma0_dst_region => machine.dst = dma.Region.fromParam(vela.param(word)),
        dma.set_dma0_size0 => machine.state.dma0.size0 = vela.param(word),
        dma.set_dma0_size1 => machine.state.dma0.size1 = vela.param(word),
        else => if (fm.apply(&machine.maps, code, vela.param(word)) == .not_modelled and
            quant.applyCmd0(&machine.quant, code, vela.param(word)) == .not_modelled)
        {
            if (pool.apply(&machine.kernel, code, vela.param(word)) == .not_modelled) {
                _ = convop.apply(&machine.conv, code, vela.param(word));
            }
        },
    }
}

fn ceilDiv(n: u64, d: u64) u64 {
    return if (n == 0) 0 else (n + d - 1) / d;
}

fn isExternalRegion(regions: *const dma.Regions, reg: dma.Region) bool {
    if (reg.internal or reg.index >= regions.len) return false;
    const base = regions[reg.index];
    return base >= 0x6000_0000 and base < 0xA000_0000;
}

fn runPool(machine: *Machine, memory: anytype, regions: *const dma.Regions, mode: u16) Error!void {
    const inputs = pool.Inputs{
        .bases = machine.state,
        .maps = machine.maps,
        .quant = machine.quant,
        .kernel = machine.kernel,
    };
    const elems = try switch (mode) {
        avgpool.mode_average => avgpool.runWithLut(memory, regions, inputs, &machine.lut_table),
        reducesum.mode_reduce_sum => reducesum.run(memory, regions, inputs, &machine.lut_table),
        else => pool.runWithLut(memory, regions, mode, inputs, &machine.lut_table),
    };
    const taps: u64 = if (mode == reducesum.mode_reduce_sum)
        @as(u64, machine.maps.ifm.depth_m1) + 1
    else
        (@as(u64, machine.kernel.width_m1) + 1) * (@as(u64, machine.kernel.height_m1) + 1);
    machine.elements += elems;
    machine.ops += 1;
    const cyc = @max(1, ceilDiv(elems * taps, elem_lanes_per_cycle));
    machine.cycles += cyc;
    machine.active_cycles += cyc;
}

fn runElem(machine: *Machine, memory: anytype, regions: *const dma.Regions, mode: u16) Error!void {
    const inputs = minmax.Inputs{ .bases = machine.state, .maps = machine.maps, .quant = machine.quant };
    const elems = try switch (mode) {
        mul.mode_mul => mul.runWithLut(memory, regions, inputs, &machine.lut_table),
        addsub.mode_add, addsub.mode_sub => addsub.runWithLut(memory, regions, mode, inputs, &machine.lut_table),
        bitop.mode_clz, bitop.mode_shr, bitop.mode_shl => bitop.run(memory, regions, mode, inputs, &machine.lut_table),
        else => minmax.runWithLut(memory, regions, mode, inputs, &machine.lut_table),
    };
    machine.elements += elems;
    machine.ops += 1;
    const cyc = @max(1, ceilDiv(elems, elem_lanes_per_cycle));
    machine.cycles += cyc;
    machine.active_cycles += cyc;
}

fn operate(machine: *Machine, memory: anytype, regions: *const dma.Regions, op: vela.Op, word: u32) Error!void {
    switch (op) {
        .conv, .depthwise => {
            const stats = try convop.runWithLut(heap, memory, regions, .{
                .bases = machine.state,
                .maps = machine.maps,
                .quant = machine.quant,
                .kernel = machine.kernel,
                .conv = machine.conv,
            }, op == .depthwise, &machine.lut_table);
            machine.elements += stats.elements;
            machine.macs += stats.macs;
            machine.ops += 1;
            const cyc = @max(1, ceilDiv(stats.macs, machine.macs_per_cycle));
            machine.cycles += cyc;
            machine.active_cycles += cyc;
        },
        .pool => try runPool(machine, memory, regions, vela.param(word)),
        .elementwise => try runElem(machine, memory, regions, vela.param(word)),
        .dma_start => {
            const bytes = if (machine.dst.internal)
                try machine.lut_table.copyFromMemory(memory, regions, machine.src, machine.dst, machine.state.dma0)
            else
                try dma.copy(memory, regions, machine.src, machine.dst, machine.state.dma0);
            machine.moved += bytes;
            const dma_cyc = ceilDiv(bytes, dma_bytes_per_cycle);
            machine.cycles += dma_cyc;
            machine.active_cycles += dma_cyc;
            machine.pending_dma_cycles += dma_cyc;
            if (isExternalRegion(regions, machine.src) or isExternalRegion(regions, machine.dst)) {
                machine.stall_cycles += dma_cyc;
            }
        },
        .dma_wait => {
            machine.stall_cycles += machine.pending_dma_cycles;
            machine.pending_dma_cycles = 0;
        },
        .kernel_wait => {
            if (machine.pending_dma_cycles > 0) {
                machine.stall_cycles += machine.pending_dma_cycles;
                machine.pending_dma_cycles = 0;
            }
        },
        .irq => {
            machine.irq_count +%= 1;
            machine.irq_mask |= vela.param(word);
        },
        .stop, .pmu_mask => {},
    }
}

/// Run `words` to their STOP against `memory`, with `regions` as BASEP (256 MACs/cc default).
pub fn run(memory: anytype, regions: *const dma.Regions, words: []const u32) Error!Result {
    return runWithConfig(memory, regions, words, .{});
}

/// Run `words` to their STOP using explicit NPU microarchitecture parameters.
pub fn runWithConfig(memory: anytype, regions: *const dma.Regions, words: []const u32, cfg: Config) Error!Result {
    const summary = try vela.walk(words);
    var machine = Machine{ .macs_per_cycle = @max(@as(u64, 1), cfg.macs_per_cycle) };
    var index: usize = 0;
    while (index < summary.words) {
        const word = words[index];
        if (word & vela.mode_mask == vela.mode_payload32) {
            if (regs.apply(&machine.state, word, words[index + 1]) == .not_modelled) {
                const code: u10 = @truncate(word & vela.opcode_mask);
                _ = quant.applyCmd1(&machine.quant, code, vela.param(word), words[index + 1]);
            }
            index += 2;
            continue;
        }
        index += 1;
        const code: u10 = @truncate(word & vela.opcode_mask);
        if (vela.isCmd0Set(code)) {
            setRegister(&machine, code, word);
            continue;
        }
        try operate(&machine, memory, regions, @fromBackingInt(@intCast(code)), word);
    }
    return .{
        .summary = summary,
        .moved = machine.moved,
        .state = machine.state,
        .maps = machine.maps,
        .quant = machine.quant,
        .elements = machine.elements,
        .macs = machine.macs,
        .cycles = machine.cycles,
        .active_cycles = machine.active_cycles,
        .stall_cycles = machine.stall_cycles,
        .ops = machine.ops,
        .irq_count = machine.irq_count,
        .irq_mask = machine.irq_mask,
    };
}

test "a DMA-only program moves its bytes between regions and stops" {
    var memory = Memory{};
    for (memory.bytes[0x10..0x50], 0..) |*b, i| {
        b.* = @truncate(i + 1);
    }
    const result = try test_vela.run.run(&memory, &test_regions, &(dma_program ++ [_]u32{0x0000_0000}));
    try std.testing.expectEqual(@as(u64, 0x40), result.moved);
    try std.testing.expectEqualSlices(u8, memory.bytes[0x10..0x50], memory.bytes[0x820..0x860]);
    try std.testing.expectEqual(@as(u64, 0x40), result.state.dma0.len);
    try std.testing.expectEqual(@as(usize, 2), result.summary.register_sets);
}

test "a program with an operator stops before claiming it ran" {
    var memory = Memory{};
    const words = dma_program ++ [_]u32{ 0x0000_0003, 0x0000_0000 }; // DEPTHWISE, STOP
    try std.testing.expectError(error.OperatorNotModelled, test_vela.run.run(&memory, &test_regions, &words));
}

test "a malformed stream is refused before anything moves" {
    var memory = Memory{};
    @memset(memory.bytes[0..0x100], 0x5A);
    try std.testing.expectError(error.NoStop, test_vela.run.run(&memory, &test_regions, &dma_program));
    try std.testing.expectEqual(@as(u8, 0), memory.bytes[0x820]);
}

test "a DMA the memory refuses surfaces as Refused" {
    var memory = Memory{};
    const far: test_vela.dma.Regions = .{ 0x1000, 0x9000, 0, 0, 0, 0, 0, 0 };
    try std.testing.expectError(error.Refused, test_vela.run.run(&memory, &far, &(dma_program ++ [_]u32{0x0000_0000})));
}

/// A real Vela 3.12.0 stream (ethos-u55-256): TFLite MAXIMUM, int8 1x4x4x8,
/// both inputs and the output at scale 0.05, zero point -3. IFM at region 1
/// offset 0x00, IFM2 at 0x80, and the OFM written in place over the IFM.
/// The 324 bytes after the 32-byte driver header, as Vela emitted them.
const vela_max = [_]u32{
    0x00004024, 0x00000001, 0x0001010F, 0x00004000, 0x00000000, 0x00004001,
    0x00000000, 0x00004002, 0x00000000, 0x00004003, 0x00000000, 0x0003010B,
    0x0003010C, 0x0003010A, 0x00070104, 0x00004006, 0x00000001, 0x00004005,
    0x00000020, 0x00004004, 0x00000008, 0xFFFD0109, 0x00010105, 0x00000107,
    0x0001011F, 0x00004010, 0x00000000, 0x00004011, 0x00000000, 0x00004012,
    0x00000000, 0x00004013, 0x00000000, 0x0003011B, 0x0003011C, 0x0003011A,
    0x00030112, 0x00030111, 0x00070113, 0x00004016, 0x00000001, 0x00004015,
    0x00000020, 0x00004014, 0x00000008, 0xFFFD0118, 0x00010114, 0x00000125,
    0xFF800126, 0x007F0127, 0x00030116, 0x00030115, 0x00070117, 0x002E010D,
    0x002E012D, 0x000A018D, 0x00000124, 0x0001018F, 0x00004080, 0x00000080,
    0x00004081, 0x00000000, 0x00004082, 0x00000000, 0x00004083, 0x00000000,
    0x0003018B, 0x0003018C, 0x0003018A, 0x00004086, 0x00000001, 0x00004085,
    0x00000020, 0x00004084, 0x00000008, 0xFFFD0189, 0x00010185, 0x00000180,
    0x0000012F, 0x00040006, 0xFFFF0000,
};

test "a Vela-compiled MAXIMUM runs to its STOP and writes the larger of each pair" {
    var memory = Memory{};
    var a: [128]i8 = undefined;
    var b: [128]i8 = undefined;
    for (&a, &b, 0..) |*x, *y, i| {
        x.* = @bitCast(@as(u8, @truncate(i * 37 + 11)));
        y.* = @bitCast(@as(u8, @truncate(i * 91 + 200)));
    }
    @memcpy(memory.bytes[0x800..0x880], std.mem.asBytes(&a));
    @memcpy(memory.bytes[0x880..0x900], std.mem.asBytes(&b));
    const result = try test_vela.run.run(&memory, &test_regions, &vela_max);
    try std.testing.expectEqual(@as(u64, 128), result.elements);
    for (a, b, 0..) |x, y, i| {
        try std.testing.expectEqual(@max(x, y), @as(i8, @bitCast(memory.bytes[0x800 + i])));
    }
}

/// A real Vela 3.12.0 stream (ethos-u55-256): TFLite MAX_POOL_2D, 2x2 kernel,
/// stride 2, VALID, int8 1x4x4x8 in and 1x2x2x8 out, scale 0.05 and zero
/// point -3 on both. IFM at region 1 offset 0x00, OFM at 0x80. The 256
/// bytes after the 32-byte driver header, as Vela emitted them.
const vela_maxpool = [_]u32{
    0x0001010F, 0x00004000, 0x00000000, 0x00004001, 0x00000000, 0x00004002,
    0x00000000, 0x00004003, 0x00000000, 0x0003010B, 0x0003010C, 0x0003010A,
    0x00070104, 0x00004006, 0x00000001, 0x00004005, 0x00000020, 0x00004004,
    0x00000008, 0xFFFD0109, 0x00010105, 0x00000107, 0x00000100, 0x00000101,
    0x00000103, 0x00000102, 0x0001011F, 0x00004010, 0x00000080, 0x00004011,
    0x00000000, 0x00004012, 0x00000000, 0x00004013, 0x00000000, 0x0001011B,
    0x0001011C, 0x0001011A, 0x00010112, 0x00010111, 0x00070113, 0x00004016,
    0x00000001, 0x00004015, 0x00000010, 0x00004014, 0x00000008, 0xFFFD0118,
    0x00010114, 0x00010121, 0x00010120, 0x00030122, 0x00000125, 0xFF800126,
    0x007F0127, 0x00010116, 0x00010115, 0x00070117, 0x000A010D, 0x001E012D,
    0x00000124, 0x0000012F, 0x00000005, 0xFFFF0000,
};

test "a Vela-compiled MAX_POOL_2D writes the largest of each 2x2 window" {
    var memory = Memory{};
    var x: [4][4][8]i8 = undefined;
    for (0..4) |h| {
        for (0..4) |w| {
            for (0..8) |c| {
                x[h][w][c] = @bitCast(@as(u8, @truncate(h * 71 + w * 29 + c * 13 + 5)));
            }
        }
    }
    @memcpy(memory.bytes[0x800..0x880], std.mem.asBytes(&x));
    const result = try test_vela.run.run(&memory, &test_regions, &vela_maxpool);
    try std.testing.expectEqual(@as(u64, 32), result.elements);
    for (0..2) |h| {
        for (0..2) |w| {
            for (0..8) |c| {
                const want = @max(
                    @max(x[2 * h][2 * w][c], x[2 * h][2 * w + 1][c]),
                    @max(x[2 * h + 1][2 * w][c], x[2 * h + 1][2 * w + 1][c]),
                );
                const got: i8 = @bitCast(memory.bytes[0x880 + h * 16 + w * 8 + c]);
                try std.testing.expectEqual(want, got);
            }
        }
    }
}

/// A real Vela 3.12.0 stream (ethos-u55-256): a per-channel int8 1x1
/// CONV_2D, 8 channels in and 6 out over 4x4, IFM zero point -5, OFM zero
/// point 7. It DMAs flash 0x40 (0xA0 bytes: the scale records, then the
/// weight stream) from region 0 to region 1 offset 0xE0, then runs the
/// conv with the IFM at region 1 offset 0x00 and the OFM at 0x80. The 336
/// bytes after the 32-byte driver header, as Vela emitted them.
const vela_conv = [_]u32{
    0x00000130, 0x00004030, 0x00000040, 0x00010131, 0x00004031, 0x000000E0,
    0x00004032, 0x000000A0, 0x00000010, 0x0001010F, 0x00004000, 0x00000000,
    0x00004001, 0x00000000, 0x00004002, 0x00000000, 0x00004003, 0x00000000,
    0x0003010B, 0x0003010C, 0x0003010A, 0x00070104, 0x00004006, 0x00000001,
    0x00004005, 0x00000020, 0x00004004, 0x00000008, 0xFFFB0109, 0x00010105,
    0x00000107, 0x00000100, 0x00000101, 0x00000103, 0x00000102, 0x0001011F,
    0x00004010, 0x00000080, 0x00004011, 0x00000000, 0x00004012, 0x00000000,
    0x00004013, 0x00000000, 0x0003011B, 0x0003011C, 0x0003011A, 0x00030112,
    0x00030111, 0x00050113, 0x00004016, 0x00000001, 0x00004015, 0x00000018,
    0x00004014, 0x00000006, 0x00070118, 0x00010114, 0x00000121, 0x00000120,
    0x00040122, 0x00010128, 0x00004020, 0x00000120, 0x00004021, 0x00000060,
    0x00010129, 0x00004022, 0x000000E0, 0x00004023, 0x00000040, 0x00000125,
    0xFF800126, 0x007F0127, 0x00030116, 0x00030115, 0x00070117, 0x000A010D,
    0x001E012D, 0x00000124, 0x0000012F, 0x00000011, 0x00000002, 0xFFFF0000,
};

fn hexBytes(comptime hex: []const u8) [hex.len / 2]u8 {
    var out: [hex.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, hex) catch |err| @panic(@errorName(err));
    return out;
}

/// The 0xA0 flash bytes the conv's DMA reads, from Vela's flash tensor.
const conv_flash = hexBytes("d605000000e823385327d10a000000df8793742870f6ffffff255fee73264405" ++
    "000000335b42432626fbffffffb6555d61" ++
    "28f7000000000175c74e2600000000680150f11d2c98615f4f1fff6e4e1e5eed5cccbbab7bcb8a4a2a9a491908d8b75717" ++
    "571656d80030d8f7f8a6c00b4afca60780113f1eed57008003710d42a47e6b53c98183d437004070830d9652fb7a000002" ++
    "00fffff33f80ffffffffffffff");

const conv_ifm = hexBytes("cd47e21bf735d896cb211e7bbeec729c33756a2d64b2412c017e58b57b5adf32" ++
    "48b8c2aff674e3d76cf08f2743f07280" ++
    "5dc24cf82642651b23ee8db09d489cafb939cfff2e0dfbe271b34babfa24cac6ab83c3b1266b8636e71476e69e5163c3" ++
    "1522a18385251e781935f793d61730d1a06bba84e8832898cfd638612d10ba29");

/// TFLite Micro's double-rounding output for that IFM (tflite-runtime
/// agrees on every byte).
const conv_ofm = hexBytes("e116e403f4134a0a800cf28b3aece3db0cc1d4146ca0f63abf197f1217ede6db" ++
    "7f043680170c50e71780c31c384906" ++
    "3aec0530d8fa49db230732248ebe2f4bf7017f272fcee2e78b1e047f00eb7fef0a70e302f4eef54fcd00561f1e8020fd14");

test "a Vela-compiled int8 CONV_2D runs its DMA and conv and writes TFLite Micro's output" {
    var memory = Memory{};
    @memcpy(memory.bytes[0x40..0xE0], &conv_flash);
    @memcpy(memory.bytes[0x800..0x880], &conv_ifm);
    const result = try test_vela.run.run(&memory, &test_regions, &vela_conv);
    try std.testing.expectEqual(@as(u64, 0xA0), result.moved);
    try std.testing.expectEqual(@as(u64, 96), result.elements);
    try std.testing.expectEqualSlices(u8, &conv_ofm, memory.bytes[0x880..0x8E0]);
}

test "a conv whose scale records run short is refused" {
    var memory = Memory{};
    @memcpy(memory.bytes[0x40..0xE0], &conv_flash);
    var words = vela_conv;
    words[70] = 0x00000032; // SCALE_LENGTH 0x40 -> 0x32: five records
    try std.testing.expectError(error.BadScales, test_vela.run.run(&memory, &test_regions, &words));
}

const test_vela = chip_root.periph.npu.vela;

/// A flat 4 KiB memory at bus address 0x1000 that refuses everything else.
const Memory = struct {
    bytes: [4096]u8 = @splat(0),

    const base: u32 = 0x1000;

    fn slot(self: *Memory, address: u32, len: usize) error{Refused}![]u8 {
        if (address < base or address - base + len > self.bytes.len) return error.Refused;
        return self.bytes[address - base ..][0..len];
    }

    pub fn read(self: *Memory, address: u32, into: []u8) error{Refused}!void {
        @memcpy(into, try self.slot(address, into.len));
    }

    pub fn write(self: *Memory, address: u32, bytes: []const u8) error{Refused}!void {
        @memcpy(try self.slot(address, bytes.len), bytes);
    }
};

const test_regions: test_vela.dma.Regions = .{ 0x1000, 0x1800, 0, 0, 0, 0, 0, 0 };

/// Region 0 to region 1, 0x40 bytes from offset 0x10 to offset 0x20.
const dma_program = [_]u32{
    0x0000_0130, // DMA0_SRC_REGION region 0
    0x0001_0131, // DMA0_DST_REGION region 1
    0x0000_4030, 0x0000_0010, // DMA0_SRC
    0x0000_4031, 0x0000_0020, // DMA0_DST
    0x0000_4032, 0x0000_0040, // DMA0_LEN
    0x0000_0010, // DMA_START
    0x0000_0011, // DMA_WAIT
};

test "runWithConfig scales CONV compute cycles 4x between Ethos-U55-64 and Ethos-U55-256" {
    var mem_64 = Memory{};
    @memcpy(mem_64.bytes[0x40..0xE0], &conv_flash);
    @memcpy(mem_64.bytes[0x800..0x880], &conv_ifm);
    var mem_256 = mem_64;

    const r64 = try test_vela.run.runWithConfig(&mem_64, &test_regions, &vela_conv, .{ .macs_per_cycle = 64 });
    const r256 = try test_vela.run.runWithConfig(&mem_256, &test_regions, &vela_conv, .{ .macs_per_cycle = 256 });
    try std.testing.expectEqual(@as(u64, 768), r64.macs);
    try std.testing.expectEqual(@as(u64, 768), r256.macs);
    const dma_cyc: u64 = 0xA0 / 16;
    try std.testing.expectEqual(@as(u64, 12), r64.active_cycles - dma_cyc);
    try std.testing.expectEqual(@as(u64, 3), r256.active_cycles - dma_cyc);
    try std.testing.expectEqual(@as(u64, 4), (r64.active_cycles - dma_cyc) / (r256.active_cycles - dma_cyc));
}

test "NPU_OP_IRQ records irq_count and ORs irq_mask into Result" {
    var memory = Memory{};
    const words = [_]u32{
        (0x0012 << 16) | 0x0001,
        (0x00A0 << 16) | 0x0001,
        0x0000_0000,
    };
    const res = try test_vela.run.run(&memory, &test_regions, &words);
    try std.testing.expectEqual(@as(u32, 2), res.irq_count);
    try std.testing.expectEqual(@as(u16, 0x00B2), res.irq_mask);
}
