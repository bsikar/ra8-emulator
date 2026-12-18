//! ra8_usbip: the board's full-speed USB device exported to usbip hosts
//! (ADR 0004 section 2, knowledge base article RA8EMU-A-2). It imports the
//! board, the chip (the USBFS device model it drives) and the host.
const attach = @import("attach.zig");
const board = @import("board.zig");
const bridge = @import("bridge.zig");
const client = @import("client.zig");
const control = @import("control.zig");
pub const exported = @import("exported.zig");
const listen = @import("listen.zig");
const run = @import("run.zig");
const server = @import("server.zig");
const session = @import("session.zig");
const urb = @import("urb.zig");
pub const wire = @import("wire.zig");

test {
    _ = attach;
    _ = board;
    _ = bridge;
    _ = client;
    _ = control;
    _ = exported;
    _ = listen;
    _ = run;
    _ = server;
    _ = session;
    _ = urb;
    _ = wire;
}
