//! Coverage-guided snapshot-reset firmware fuzzer session module
//! (RA8EMU-1435..1443). Pure in-memory (no host file I/O — ADR 0004 D20).
const std = @import("std");

pub const corpus = @import("corpus.zig");
pub const coverage = @import("coverage.zig");
pub const engine = @import("engine.zig");
pub const inject = @import("inject.zig");
pub const mutator = @import("mutator.zig");
pub const oracle = @import("oracle.zig");
pub const smoke = @import("smoke.zig");
pub const snapshot = @import("snapshot.zig");
pub const trace = @import("trace.zig");
pub const triage = @import("triage.zig");
pub const types = @import("types.zig");

test {
    std.testing.refAllDecls(@This());
}
