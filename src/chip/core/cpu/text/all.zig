//! The Zig core's disassembler (RA8EMU-17), built on the decode table.
pub const disasm = @import("disasm.zig");
pub const mve = @import("mve/mve.zig");
pub const table = @import("table.zig");
pub const text = @import("text.zig");

test {
    _ = disasm;
    _ = table;
    _ = text;
}
