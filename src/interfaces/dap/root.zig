//! Debug Adapter Protocol over the embedding API (RA8EMU-1254).
pub const adapter = @import("adapter.zig");
pub const framing = @import("framing.zig");
pub const inspection = @import("inspection.zig");
pub const points = @import("points.zig");
pub const protocol = @import("protocol.zig");
pub const reverse = @import("reverse.zig");

test {
    _ = framing;
    _ = points;
    _ = protocol;
}
