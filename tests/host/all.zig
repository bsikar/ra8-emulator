//! Cross-module host tests that depend on chip/components/session/cli_app
//! and therefore stay outside src/host/ per ADR 0004.
test {
    _ = @import("session_files.zig");
    _ = @import("camera/image_file.zig");
    _ = @import("camera/video_file.zig");
    _ = @import("camera/pipe/input.zig");
    _ = @import("camera/pipe/windows.zig");
    _ = @import("camera/pipe_record.zig");
    _ = @import("camera/webcam/input.zig");
}
