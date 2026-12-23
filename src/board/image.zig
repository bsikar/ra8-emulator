//! The image loader, as `ra8_board.image`: ELF and .fwapp images read into
//! the chip's loaded-image value, and the pages an image asks to have
//! mapped. The index file for src/board/image.
const std = @import("std");

pub const elf = @import("image/elf.zig");
pub const fwapp = @import("image/fwapp.zig");
pub const load = @import("image/load.zig");
pub const pages = @import("image/pages.zig");

test {
    std.testing.refAllDecls(@This());
}
