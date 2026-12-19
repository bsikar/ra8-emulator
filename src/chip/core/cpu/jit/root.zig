//! Native x86_64 & AArch64 JIT dynamic binary translator for Armv8.1-M
//! (RA8EMU-1425..1434).
pub const a64_asm = @import("a64_asm.zig");
pub const arena = @import("arena.zig");
pub const checkpoint = @import("checkpoint.zig");
pub const diff_fuzz = @import("diff_fuzz.zig");
pub const emit_aarch64 = @import("emit_aarch64.zig");
pub const emit_x86_64 = @import("emit_x86_64.zig");
pub const emit_x86_64_alu = @import("emit_x86_64_alu.zig");
pub const emit_x86_64_mem = @import("emit_x86_64_mem.zig");
pub const engine = @import("engine.zig");
pub const guards = @import("guards.zig");
pub const invalidate = @import("invalidate.zig");
pub const ir = @import("ir.zig");
pub const lower = @import("lower.zig");
pub const lower_t16 = @import("lower_t16.zig");
pub const lower_t32 = @import("lower_t32.zig");
pub const mve_kernels = @import("mve_kernels.zig");
pub const runtime_bridge = @import("runtime_bridge.zig");
pub const trampoline = @import("trampoline.zig");
pub const x86_asm = @import("x86_asm.zig");
pub const x86_asm_ext = @import("x86_asm_ext.zig");

pub const Engine = engine.Engine;
pub const Stats = engine.Stats;
pub const RunOutcome = engine.RunOutcome;
pub const Bridge = checkpoint.Bridge;

// --- tests ---

test {
    _ = a64_asm;
    _ = arena;
    _ = checkpoint;
    _ = diff_fuzz;
    _ = emit_aarch64;
    _ = emit_x86_64;
    _ = emit_x86_64_alu;
    _ = emit_x86_64_mem;
    _ = engine;
    _ = guards;
    _ = invalidate;
    _ = ir;
    _ = lower;
    _ = lower_t16;
    _ = lower_t32;
    _ = mve_kernels;
    _ = runtime_bridge;
    _ = trampoline;
    _ = x86_asm;
    _ = x86_asm_ext;
}
