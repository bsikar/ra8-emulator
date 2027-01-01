//! Debug Adapter Protocol over the embedding API (RA8EMU-1254).
pub const adapter = @import("adapter.zig");
pub const errors = @import("errors.zig");
pub const framing = @import("framing.zig");
pub const inspect_fmt = @import("inspect_fmt.zig");
pub const inspection = @import("inspection.zig");
pub const output = @import("output.zig");
pub const point_eval = @import("point_eval.zig");
pub const points = @import("points.zig");
pub const protocol = @import("protocol.zig");
pub const reverse = @import("reverse.zig");
pub const source_map = @import("source_map.zig");

test {
    _ = errors;
    _ = framing;
    _ = inspect_fmt;
    _ = output;
    _ = point_eval;
    _ = points;
    _ = protocol;
    _ = source_map;
}
