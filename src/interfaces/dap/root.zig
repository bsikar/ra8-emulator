//! Debug Adapter Protocol over the embedding API (RA8EMU-1254).
pub const adapter = @import("adapter.zig");
pub const data_points = @import("data_points.zig");
pub const eval_ops = @import("eval_ops.zig");
pub const format = @import("format.zig");
pub const framing = @import("framing.zig");
pub const inspection = @import("inspection.zig");
pub const memory_ops = @import("memory_ops.zig");
pub const output = @import("output.zig");
pub const points = @import("points.zig");
pub const protocol = @import("protocol.zig");
pub const reverse = @import("reverse.zig");
pub const stepping = @import("stepping.zig");

test {
    _ = data_points;
    _ = eval_ops;
    _ = format;
    _ = framing;
    _ = memory_ops;
    _ = points;
    _ = protocol;
    _ = stepping;
}
