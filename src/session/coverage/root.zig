//! Session coverage mapping and LCOV/JSON/MC-DC reporting (`ra8_session.step_hook.coverage`).
//!
//! Pure in-memory / stream-writer reporting with zero host filesystem I/O (ADR 0004 D20).
pub const json_report = @import("json_report.zig");
pub const lcov = @import("lcov.zig");
pub const mapper = @import("mapper.zig");
pub const mcdc_report = @import("mcdc_report.zig");

// --- tests ---

test {
    _ = mapper;
    _ = lcov;
    _ = json_report;
    _ = mcdc_report;
}
