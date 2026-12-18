//! MIPI: the CSI-2 receiver, the DSI host and the D-PHY they share.
pub const csi = @import("csi/csi.zig");
pub const dsi = @import("dsi/dsi.zig");
pub const phy = @import("phy/phy.zig");

test {
    _ = csi;
    _ = dsi;
    _ = phy;
}
