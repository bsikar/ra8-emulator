const api = @import("ra8_session").api;
const custom_part = @import("ra8_board").custom_part;
const served_card = @import("served_card.zig");

/// Borrowed startup input; CPU1 copies bytes before openInitial returns.
pub const Startup = struct {
    elf_bytes: ?[]const u8 = null,
    card: served_card.Options = .{},
    /// A complete SD snapshot read from an admitted immutable replay root.
    media: ?[]const u8 = null,
    /// Explicit machine description; null uses the harness's default.
    machine: ?*const api.Machine = null,
    /// Optional external custom board part layered on top of `machine`.
    custom_part: ?*const custom_part.CustomPart = null,
};
