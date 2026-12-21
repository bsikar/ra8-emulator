//! Walking a real Vela command stream: which words are commands, which are
//! payloads, and what the program asks the NPU to do before it stops.
const std = @import("std");

/// Element addresses and storage formats.
pub const addr = @import("addr.zig");

/// Elementwise CLZ, SHR and SHL.
pub const bitop = @import("bitop.zig");

/// What NPU_OP_DMA_START copies, kept beside the walk so root.zig stays one line.
pub const dma = @import("dma.zig");

/// The IFM, IFM2 and OFM shape, precision and region registers.
pub const fm = @import("fm.zig");

/// How the NPU model hands a non-stand-in stream to the runner.
pub const hook = @import("hook.zig");

/// Internal 2 KiB SHRAM lookup table memory and activation finalization.
pub const lut = @import("lut.zig");

/// Elementwise MIN and MAX.
pub const minmax = @import("minmax.zig");

/// MAX pooling.
pub const pool = @import("pool.zig");

/// REDUCE_SUM pooling.
pub const reducesum = @import("reducesum.zig");

/// The scale, activation and stride registers.
pub const quant = @import("quant.zig");

/// What each cmd1 register set does to the register state.
pub const regs = @import("regs.zig");

/// The loop that runs a stream's register sets and DMA against memory.
pub const run = @import("run.zig");

/// The per-channel scale-and-bias records a convolution reads.
pub const bias = @import("bias.zig");

/// The compressed weight stream a convolution reads.
pub const weights = @import("weights.zig");

/// The order a decoded weight stream walks the OHWI volume in.
pub const order = @import("order.zig");

/// OFM output scaling under the three rounding modes.
pub const round = @import("round.zig");

/// The int8 convolution datapath.
pub const conv = @import("conv.zig");

/// NPU_OP_CONV: the registers turned into a datapath call.
pub const convop = @import("convop.zig");

/// Elementwise MUL, ADD and SUB.
pub const addsub = @import("addsub.zig");
pub const mul = @import("mul.zig");

/// AVERAGE pooling.
pub const avgpool = @import("avgpool.zig");

pub const opcode_mask: u32 = 0x03FF;
pub const mode_mask: u32 = 0xC000;
pub const mode_payload32: u32 = 0x4000;
pub const first_cmd0_set: u10 = 0x100;
pub const last_cmd0_set: u10 = 0x18F;

/// The cmd0 opcodes the Ethos-U55 defines (ethos_u55_regs.py `cmd0`).
pub const Op = enum(u10) {
    stop = 0x000,
    irq = 0x001,
    conv = 0x002,
    depthwise = 0x003,
    pool = 0x005,
    elementwise = 0x006,
    dma_start = 0x010,
    dma_wait = 0x011,
    kernel_wait = 0x012,
    pmu_mask = 0x013,
};

/// What a walk found in the program.
pub const Summary = struct {
    words: usize = 0,
    register_writes: usize = 0,
    register_sets: usize = 0,
    conv: usize = 0,
    depthwise: usize = 0,
    pool: usize = 0,
    elementwise: usize = 0,
    dma_starts: usize = 0,
    waits: usize = 0,
    irqs: usize = 0,
    stop_mask: u16 = 0,

    pub fn operations(self: Summary) usize {
        return self.conv + self.depthwise + self.pool + self.elementwise;
    }
};

pub const Error = error{ Truncated, UnknownMode, UnknownOpcode, NoStop };

/// The 16-bit parameter of a command word.
pub fn param(word: u32) u16 {
    return @truncate(word >> 16);
}

fn count(summary: *Summary, op: Op, word: u32) void {
    switch (op) {
        .stop => summary.stop_mask = param(word),
        .irq => summary.irqs += 1,
        .conv => summary.conv += 1,
        .depthwise => summary.depthwise += 1,
        .pool => summary.pool += 1,
        .elementwise => summary.elementwise += 1,
        .dma_start => summary.dma_starts += 1,
        .dma_wait, .kernel_wait => summary.waits += 1,
        .pmu_mask => {},
    }
}

/// Whether a cmd0 opcode sets a register rather than running something.
pub fn isCmd0Set(code: u10) bool {
    return code >= first_cmd0_set and code <= last_cmd0_set;
}

/// Walk `words` from the first command to the STOP.
pub fn walk(words: []const u32) Error!Summary {
    var summary = Summary{};
    var index: usize = 0;
    while (index < words.len) {
        const word = words[index];
        const mode = word & mode_mask;
        if (mode == mode_payload32) {
            if (index + 1 >= words.len) return error.Truncated;
            summary.register_writes += 1;
            index += 2;
            continue;
        }
        if (mode != 0) return error.UnknownMode;
        const code: u10 = @truncate(word & opcode_mask);
        index += 1;
        if (isCmd0Set(code)) {
            summary.register_sets += 1;
            continue;
        }
        const op = std.enums.fromInt(Op, code) orelse return error.UnknownOpcode;
        count(&summary, op, word);
        if (op == .stop) {
            summary.words = index;
            return summary;
        }
    }
    return error.NoStop;
}

const vela = @This();

/// cmd1 NPU_SET_IFM_BASE0 (0x000) with its payload, the way Vela emits it.
const set_ifm_base0 = [_]u32{ 0x0000_4000, 0x0000_1000 };

/// cmd1 NPU_SET_DMA0_SRC (0x030) and NPU_SET_DMA0_LEN (0x032).
const set_dma = [_]u32{ 0x0000_4030, 0x0000_2000, 0x0000_4032, 0x0000_0100 };

test "a program of register writes, a DMA and a conv walks to its STOP" {
    const words = set_dma ++ [_]u32{0x0000_0010} ++ // NPU_OP_DMA_START
        [_]u32{0x0000_0011} ++ // NPU_OP_DMA_WAIT
        set_ifm_base0 ++ [_]u32{0x0000_0002} ++ // NPU_OP_CONV
        [_]u32{0x0000_0012} ++ // NPU_OP_KERNEL_WAIT
        [_]u32{0xFFFF_0000}; // NPU_OP_STOP, mask 0xFFFF
    const summary = try vela.walk(&words);
    try std.testing.expectEqual(@as(usize, words.len), summary.words);
    try std.testing.expectEqual(@as(usize, 3), summary.register_writes);
    try std.testing.expectEqual(@as(usize, 1), summary.dma_starts);
    try std.testing.expectEqual(@as(usize, 1), summary.conv);
    try std.testing.expectEqual(@as(usize, 2), summary.waits);
    try std.testing.expectEqual(@as(u16, 0xFFFF), summary.stop_mask);
}

test "each block operation counts once" {
    const words = [_]u32{ 0x0000_0002, 0x0000_0003, 0x0000_0005, 0x0000_0006, 0x0000_0001, 0x0000_0000 };
    const summary = try vela.walk(&words);
    try std.testing.expectEqual(@as(usize, 4), summary.operations());
    try std.testing.expectEqual(@as(usize, 1), summary.irqs);
}

test "a payload word that looks like STOP is skipped, not obeyed" {
    const words = [_]u32{ 0x0000_4000, 0x0000_0000, 0x0000_0006, 0x0000_0000 };
    const summary = try vela.walk(&words);
    try std.testing.expectEqual(@as(usize, 4), summary.words);
    try std.testing.expectEqual(@as(usize, 1), summary.elementwise);
}

test "words after the STOP are not part of the program" {
    const words = [_]u32{ 0x0000_0000, 0xDEAD_BEEF };
    try std.testing.expectEqual(@as(usize, 1), (try vela.walk(&words)).words);
}

test "a cmd1 at the end with no payload is truncated" {
    try std.testing.expectError(error.Truncated, vela.walk(&[_]u32{0x0000_4000}));
}

test "a program that never stops is refused" {
    try std.testing.expectError(error.NoStop, vela.walk(&[_]u32{ 0x0000_0002, 0x0000_0012 }));
}

test "modes and opcodes Vela never emits are refused" {
    try std.testing.expectError(error.UnknownMode, vela.walk(&[_]u32{0x0000_8000}));
    try std.testing.expectError(error.UnknownOpcode, vela.walk(&[_]u32{0x0000_0004}));
}

test "the stand-in program's first word is not a Vela command" {
    // cmd.zig's marker sits in the top half; its bottom half is an
    // opcode the stand-in defines, never a Vela cmd0.
    try std.testing.expectEqual(@as(u16, 0xABCD), vela.param(0xABCD_0001));
}

test "cmd0 register sets, such as the DMA region commands, are counted and passed over" {
    // NPU_SET_DMA0_SRC_REGION (0x130) region 1, _DST_REGION (0x131) region 2,
    // NPU_SET_IFM_PAD_TOP (0x100), then NPU_OP_DMA_START and STOP.
    const words = [_]u32{ 0x0001_0130, 0x0002_0131, 0x0000_0100, 0x0000_0010, 0x0000_0000 };
    const summary = try vela.walk(&words);
    try std.testing.expectEqual(@as(usize, 3), summary.register_sets);
    try std.testing.expectEqual(@as(usize, 1), summary.dma_starts);
    try std.testing.expectEqual(@as(usize, 5), summary.words);
}

test "the cmd0 register-set range is 0x100 to 0x18F" {
    try std.testing.expect(vela.isCmd0Set(0x100));
    try std.testing.expect(vela.isCmd0Set(0x18F));
    try std.testing.expect(!vela.isCmd0Set(0x0FF));
    try std.testing.expect(!vela.isCmd0Set(0x190));
    try std.testing.expectError(error.UnknownOpcode, vela.walk(&[_]u32{0x0000_0190}));
}

test {
    _ = addr;
    _ = addsub;
    _ = avgpool;
    _ = bias;
    _ = bitop;
    _ = conv;
    _ = convop;
    _ = dma;
    _ = fm;
    _ = hook;
    _ = lut;
    _ = minmax;
    _ = mul;
    _ = order;
    _ = pool;
    _ = quant;
    _ = reducesum;
    _ = regs;
    _ = round;
    _ = run;
    _ = weights;
}
