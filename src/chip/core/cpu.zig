//! The Zig CPU core (RA8EMU-10), as `ra8_chip.core.cpu`. The index file for
//! src/chip/core/cpu; its memory, exception model, FPU, MVE and disassembler
//! each have an index of their own.
const fetch_guard_mod = @import("cpu/fetch_guard.zig");

pub const alignment = @import("cpu/alignment.zig");
pub const block_cache = @import("cpu/block/cache.zig");
pub const board_bus = @import("cpu/board_bus.zig");
pub const boot = @import("cpu/boot.zig");
pub const bus = @import("cpu/bus.zig");
pub const choice = @import("cpu/choice.zig");
pub const cond = @import("cpu/cond.zig");
pub const conformance = @import("cpu/conformance/all.zig");
pub const cortex = @import("cpu/cortex.zig");
pub const coverage = @import("cpu/coverage/root.zig");
pub const cpu = @import("cpu/cpu.zig");
pub const decode = @import("cpu/decode/decode.zig");
pub const exception = @import("cpu/exception/all.zig");
pub const exclusive_peer = @import("cpu/exclusive_peer.zig");
pub const flags = @import("cpu/flags.zig");
pub const fpu = @import("cpu/fpu/all.zig");
pub const instr = @import("cpu/instr.zig");
pub const it_state = @import("cpu/it_state.zig");
pub const jit = @import("cpu/jit/root.zig");
pub const mapped = @import("cpu/memory/mapped.zig");
pub const memory = @import("cpu/memory/all.zig");
pub const mve = @import("cpu/mve/all.zig");
pub const op = @import("cpu/op.zig");
pub const ops = @import("cpu/ops.zig");
pub const regs = @import("cpu/regs.zig");
pub const reset = @import("cpu/reset.zig");
pub const sau_source = @import("cpu/sau_source.zig");
pub const scs_files = @import("cpu/scs_files.zig");
pub const scs_route = @import("cpu/scs_route.zig");
pub const shift = @import("cpu/shift.zig");
pub const snapshot = @import("cpu/snapshot.zig");
pub const sysreg = @import("cpu/sysreg.zig");
pub const text = @import("cpu/text/all.zig");
pub const thumb_imm = @import("cpu/thumb_imm.zig");

test {
    _ = alignment;
    _ = block_cache;
    _ = board_bus;
    _ = boot;
    _ = bus;
    _ = choice;
    _ = cond;
    _ = conformance;
    _ = cortex;
    _ = coverage;
    _ = cpu;
    _ = decode;
    _ = exception;
    _ = exclusive_peer;
    _ = fetch_guard_mod;
    _ = flags;
    _ = fpu;
    _ = instr;
    _ = it_state;
    _ = jit;
    _ = memory;
    _ = mve;
    _ = op;
    _ = ops;
    _ = reset;
    _ = sau_source;
    _ = scs_files;
    _ = scs_route;
    _ = shift;
    _ = snapshot;
    _ = sysreg;
    _ = text;
    _ = thumb_imm;
}
