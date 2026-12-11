//! Running a Vela command stream against guest memory: register state, DMA
//! transfers (including internal SHRAM LUT loads), convolutions, pooling,
//! elementwise operators, and Ethos-U55-256 compute cycle accounting.
const std = @import("std");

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

pub const Error = vela.Error || dma.Error || minmax.Error || convop.Error;

/// Ethos-U55-256 peak MAC throughput per cycle (256 8x8 MACs/cycle).
pub const macs_per_cycle: u64 = 256;
/// Ethos-U55-256 elementwise/pool lane width per cycle.
pub const elem_lanes_per_cycle: u64 = 16;
/// Ethos-U55 AXI beat width in bytes (128-bit bus = 16 bytes/cycle).
pub const dma_bytes_per_cycle: u64 = 16;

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
    /// Total block operators executed.
    ops: u64 = 0,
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
    ops: u64 = 0,
};

fn setRegister(machine: *Machine, code: u10, word: u32) void {
    switch (code) {
        dma.set_dma0_src_region => machine.src = dma.Region.fromParam(vela.param(word)),
        dma.set_dma0_dst_region => machine.dst = dma.Region.fromParam(vela.param(word)),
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
    machine.cycles += @max(1, ceilDiv(elems * taps, elem_lanes_per_cycle));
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
    machine.cycles += @max(1, ceilDiv(elems, elem_lanes_per_cycle));
}

fn operate(machine: *Machine, memory: anytype, regions: *const dma.Regions, op: vela.Op, word: u32) Error!void {
    switch (op) {
        .conv, .depthwise => {
            const stats = try convop.runWithLut(std.heap.page_allocator, memory, regions, .{
                .bases = machine.state,
                .maps = machine.maps,
                .quant = machine.quant,
                .kernel = machine.kernel,
                .conv = machine.conv,
            }, op == .depthwise, &machine.lut_table);
            machine.elements += stats.elements;
            machine.macs += stats.macs;
            machine.ops += 1;
            machine.cycles += @max(1, ceilDiv(stats.macs, macs_per_cycle));
        },
        .pool => try runPool(machine, memory, regions, vela.param(word)),
        .elementwise => try runElem(machine, memory, regions, vela.param(word)),
        .dma_start => {
            const bytes = if (machine.dst.internal)
                try machine.lut_table.copyFromMemory(memory, regions, machine.src, machine.dst, machine.state.dma0)
            else
                try dma.copy(memory, regions, machine.src, machine.dst, machine.state.dma0);
            machine.moved += bytes;
            machine.cycles += ceilDiv(bytes, dma_bytes_per_cycle);
        },
        .stop, .irq, .dma_wait, .kernel_wait, .pmu_mask => {},
    }
}

/// Run `words` to their STOP against `memory`, with `regions` as BASEP.
pub fn run(memory: anytype, regions: *const dma.Regions, words: []const u32) Error!Result {
    const summary = try vela.walk(words);
    var machine = Machine{};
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
        .ops = machine.ops,
    };
}
