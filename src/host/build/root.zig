//! Backend build execution primitives; no Session or frontend dependencies.
pub const diagnostic = @import("diagnostic.zig");
pub const pipe = @import("pipe.zig");
pub const process = @import("process.zig");
pub const queue = @import("queue.zig");
pub const request = @import("request.zig");
const runner = @import("runner.zig");
pub const source = @import("source.zig");

pub const Runner = runner.Runner;

test {
    _ = diagnostic;
    _ = pipe;
    _ = process;
    _ = queue;
    _ = request;
    _ = runner;
    _ = source;
}
