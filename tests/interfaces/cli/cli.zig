//! Aggregator for remaining non-inlined CLI and cross-module session tests.
test {
    _ = @import("../../session/touch_spec.zig");
    _ = @import("../../session/rtc/start.zig");
    _ = @import("realtime.zig");
    _ = @import("../../session/fault_file.zig");
    _ = @import("frames/out.zig");
    _ = @import("audio_tone.zig");
}
