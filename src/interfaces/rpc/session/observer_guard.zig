//! Backwards-compatible facade over `capability_guard.zig` (RA8EMU-1504).
const capability_guard = @import("capability_guard.zig");

pub const isReadOnlyMethod = capability_guard.isReadOnlyMethod;
pub const wrapAll = capability_guard.wrapAll;
