//! Cross-module host tests that depend on chip/components/session/cli_app
//! and therefore stay outside src/host/ per ADR 0004.
test {
    _ = @import("session_files_test.zig");
    _ = @import("camera/image_file_test.zig");
    _ = @import("camera/video_file_test.zig");
    _ = @import("camera/pipe/input_test.zig");
    _ = @import("camera/pipe/windows_test.zig");
    _ = @import("camera/pipe_record_test.zig");
    _ = @import("camera/webcam/input_test.zig");
}
