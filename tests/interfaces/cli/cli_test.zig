//! Aggregator for remaining non-inlined CLI and cross-module session tests.
test {
    _ = @import("../../session/touch_spec_test.zig");
    _ = @import("../../session/rtc/start_test.zig");
    _ = @import("realtime_test.zig");
    _ = @import("../../session/fault_file_test.zig");
    _ = @import("frames/out_test.zig");
    _ = @import("audio_tone_test.zig");
}
