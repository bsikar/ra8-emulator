//! CLI coverage flag parsing, run-time capture, and host file report export.
pub const capture = @import("capture.zig");
pub const flags = @import("flags.zig");
pub const writer = @import("writer.zig");

pub const Capture = capture.Capture;
pub const Options = flags.Options;
pub const parse = flags.parse;
pub const writeReports = writer.writeReports;

// --- tests ---

test {
    _ = flags;
    _ = writer;
    _ = capture;
}
