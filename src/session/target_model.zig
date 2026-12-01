//! Pure-Zig target model re-exported from ra8-firmware (RA8EMU-1372).
const target_model = @import("ra8_target_model");

pub const board = target_model.board;
pub const bus = target_model.bus;
pub const device = target_model.device;
pub const seam_symbols = target_model.seam_symbols;
pub const sysc = target_model.sysc;
