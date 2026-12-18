//! Host opt-in pseudoterminal subsystem.
const manager = @import("manager.zig");
pub const pty = @import("pty.zig");

pub const Manager = manager.Manager;

test {
    _ = manager;
    _ = pty;
}
