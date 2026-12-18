//! The Info.plist a macOS build carries (RA8EMU-502). macOS kills a
//! command-line program that touches the camera unless the binary names why
//! in NSCameraUsageDescription. A plain executable has no bundle, so the
//! plist goes in the __TEXT,__info_plist section, which is where macOS
//! looks for an unbundled binary's Info.plist. Other hosts get nothing.
const builtin = @import("builtin");
const std = @import("std");

pub const section = "__TEXT,__info_plist";

pub const text =
    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n" ++
    "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" " ++
    "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n" ++
    "<plist version=\"1.0\">\n" ++
    "<dict>\n" ++
    "  <key>CFBundleIdentifier</key>\n" ++
    "  <string>io.github.bsikar.ra8-emulator</string>\n" ++
    "  <key>CFBundleName</key>\n" ++
    "  <string>ra8_emulator</string>\n" ++
    "  <key>CFBundleInfoDictionaryVersion</key>\n" ++
    "  <string>6.0</string>\n" ++
    "  <key>NSCameraUsageDescription</key>\n" ++
    "  <string>ra8_emulator feeds your webcam into the emulated board's camera when " ++
    "you run it with --camera-source webcam.</string>\n" ++
    "</dict>\n" ++
    "</plist>\n";

const bytes: [text.len]u8 = text.*;

comptime {
    if (builtin.os.tag == .macos) @export(&bytes, .{ .name = "ra8_info_plist", .section = section });
}

const plist = @This();

test "the plist says why the camera is used and names the program" {
    try std.testing.expect(std.mem.indexOf(u8, plist.text, "<key>NSCameraUsageDescription</key>") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist.text, "--camera-source webcam") != null);
    try std.testing.expect(std.mem.indexOf(u8, plist.text, "<key>CFBundleIdentifier</key>") != null);
}

test "the plist is one document with balanced tags in the info_plist section" {
    try std.testing.expect(std.mem.startsWith(u8, plist.text, "<?xml"));
    try std.testing.expect(std.mem.endsWith(u8, plist.text, "</plist>\n"));
    try std.testing.expectEqual(std.mem.count(u8, plist.text, "<key>"), std.mem.count(u8, plist.text, "</key>"));
    try std.testing.expectEqual(std.mem.count(u8, plist.text, "<string>"), std.mem.count(u8, plist.text, "</string>"));
    try std.testing.expectEqualStrings("__TEXT,__info_plist", plist.section);
}
