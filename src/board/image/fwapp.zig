//! The emulator's reader for the `.fwapp` module container (RA8EMU-54).
//!
//! A dynamically loadable application module reaches the board as a `.fwapp` file: a fixed header
//! (eight little-endian words, a 32-byte app id, a 32-byte display name, a
//! 64-byte Ed25519 signature) followed by the module's code and data. The
//! format is ra8-firmware's (libs/ra8_app/inc/ra8_appimg.h, revision 1), and
//! this file mirrors its admission rules word for word so the emulator refuses
//! exactly what the firmware's loader refuses. It reads the words
//! little-endian explicitly rather than overlaying a struct, so the answer
//! does not depend on the host. It does not check the signature: that is the
//! firmware's verifier, running inside the emulated board.
const std = @import("std");

const module_place = @import("ra8_chip").core.module_place;

pub const magic: u32 = 0x46574150; // "FWAP"
pub const version: u32 = 1;
const api_version_current: u32 = 1;
const segment_max: u32 = 0x0010_0000;
const stack_min: u32 = 0x0000_0400;

pub const app_id_width = 32;
pub const name_width = 32;
pub const signature_width = 64;
pub const words = 8;
pub const header_len = words * 4 + app_id_width + name_width + signature_width;
/// Where the signature starts, which is where the signed prefix ends.
const signature_offset = words * 4 + app_id_width + name_width;

pub const Capability = struct {
    pub const display: u32 = 0x1;
    pub const storage: u32 = 0x2;
    pub const network: u32 = 0x4;
    pub const known: u32 = 0x7;
};

pub const Error = error{
    /// Magic, revision, capability bits or a text field is malformed.
    Validation,
    /// The app needs a newer API generation than the firmware publishes.
    Unsupported,
    /// A declared size or the entry offset is outside its range.
    OutOfRange,
    /// Shorter than the header, or than the payload the header declares.
    ShortImage,
};

pub const Header = struct {
    entry_offset: u32,
    code_size: u32,
    data_size: u32,
    stack_size: u32,
    min_api_version: u32,
    capabilities: u32,
    app_id: [app_id_width]u8,
    display_name: [name_width]u8,

    /// The app id up to its NUL.
    pub fn id(self: *const Header) []const u8 {
        return text(&self.app_id);
    }

    /// The display name up to its NUL.
    pub fn name(self: *const Header) []const u8 {
        return text(&self.display_name);
    }

    /// Header plus the code and data it declares.
    pub fn imageLen(self: Header) usize {
        return header_len + @as(usize, self.code_size) + @as(usize, self.data_size);
    }
};

fn text(field: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, field, 0) orelse field.len;
    return field[0..end];
}

fn word(bytes: []const u8, index: usize) u32 {
    return std.mem.readInt(u32, bytes[index * 4 ..][0..4], .little);
}

/// Read and prove a header from the head of a file image. On any refusal
/// there is no header to hold.
pub fn parse(bytes: []const u8) Error!Header {
    if (bytes.len < header_len) return Error.ShortImage;
    if (word(bytes, 0) != magic) return Error.Validation;
    if (word(bytes, 1) != version) return Error.Validation;
    var header: Header = .{
        .entry_offset = word(bytes, 2),
        .code_size = word(bytes, 3),
        .data_size = word(bytes, 4),
        .stack_size = word(bytes, 5),
        .min_api_version = word(bytes, 6),
        .capabilities = word(bytes, 7),
        .app_id = undefined,
        .display_name = undefined,
    };
    @memcpy(&header.app_id, bytes[words * 4 ..][0..app_id_width]);
    @memcpy(&header.display_name, bytes[words * 4 + app_id_width ..][0..name_width]);
    try checkIdentity(header);
    try checkSizes(header, bytes.len);
    return header;
}

fn checkIdentity(header: Header) Error!void {
    if ((header.capabilities & ~Capability.known) != 0) return Error.Validation;
    if (std.mem.indexOfScalar(u8, &header.app_id, 0) == null) return Error.Validation;
    if (std.mem.indexOfScalar(u8, &header.display_name, 0) == null) return Error.Validation;
    if (header.app_id[0] == 0) return Error.Validation;
    if (header.min_api_version > api_version_current) return Error.Unsupported;
}

fn checkSizes(header: Header, len: usize) Error!void {
    if (header.code_size == 0 or header.code_size > segment_max) return Error.OutOfRange;
    if (header.data_size > segment_max) return Error.OutOfRange;
    if (header.stack_size < stack_min or header.stack_size > segment_max) return Error.OutOfRange;
    if (header.entry_offset >= header.code_size) return Error.OutOfRange;
    if (len < header.imageLen()) return Error.ShortImage;
}

/// The module's code, right after the header.
pub fn code(header: Header, bytes: []const u8) []const u8 {
    return bytes[header_len..][0..header.code_size];
}

/// The module's initialised data, right after its code.
pub fn data(header: Header, bytes: []const u8) []const u8 {
    return bytes[header_len + header.code_size ..][0..header.data_size];
}

/// The module as the chip places it (src/chip/core/module_place.zig).
pub fn module(header: Header, bytes: []const u8) module_place.Module {
    return .{ .code = code(header, bytes), .data = data(header, bytes), .entry_offset = header.entry_offset };
}

const test_code_len = 16;
const test_data_len = 8;
const test_image_len = header_len + test_code_len + test_data_len;

fn testPut(bytes: []u8, index: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[index * 4 ..][0..4], value, .little);
}

/// A valid hello-world container: 16 bytes of code, 8 of data.
fn testSample() [test_image_len]u8 {
    var bytes = @as([test_image_len]u8, @splat(0));
    const header_words = [_]u32{
        magic,
        version,
        4,
        test_code_len,
        test_data_len,
        0x800,
        1,
        Capability.display,
    };
    for (header_words, 0..) |value, index| {
        testPut(&bytes, index, value);
    }
    @memcpy(bytes[32..][0..9], "com.hello");
    @memcpy(bytes[64..][0..5], "Hello");
    for (bytes[header_len..], 0..) |*byte, index| {
        byte.* = @intCast(index + 1);
    }
    return bytes;
}

test "the header is 160 bytes with the signature last" {
    try std.testing.expectEqual(@as(usize, 160), header_len);
    try std.testing.expectEqual(@as(usize, 96), signature_offset);
}

test "a valid container parses and its fields are read" {
    const bytes = testSample();
    const header = try parse(&bytes);
    try std.testing.expectEqualStrings("com.hello", header.id());
    try std.testing.expectEqualStrings("Hello", header.name());
    try std.testing.expectEqual(@as(u32, 4), header.entry_offset);
    try std.testing.expectEqual(@as(usize, test_image_len), header.imageLen());
    try std.testing.expectEqual(@as(u8, 1), code(header, &bytes)[0]);
    try std.testing.expectEqual(@as(usize, test_data_len), data(header, &bytes).len);
    try std.testing.expectEqual(@as(u8, test_code_len + 1), data(header, &bytes)[0]);
}

test "wrong magic, revision, capability or text is a validation refusal" {
    var bytes = testSample();
    testPut(&bytes, 0, 0x50415746);
    try std.testing.expectError(error.Validation, parse(&bytes));
    bytes = testSample();
    testPut(&bytes, 1, 2);
    try std.testing.expectError(error.Validation, parse(&bytes));
    bytes = testSample();
    testPut(&bytes, 7, 0x8);
    try std.testing.expectError(error.Validation, parse(&bytes));
    bytes = testSample();
    @memset(bytes[32..64], 'x');
    try std.testing.expectError(error.Validation, parse(&bytes));
    bytes = testSample();
    @memset(bytes[32..64], 0);
    try std.testing.expectError(error.Validation, parse(&bytes));
}

test "an app asking for a newer API is unsupported" {
    var bytes = testSample();
    testPut(&bytes, 6, api_version_current + 1);
    try std.testing.expectError(error.Unsupported, parse(&bytes));
}

test "sizes and the entry are held to their ranges" {
    const cases = [_]struct { index: usize, value: u32 }{
        .{ .index = 3, .value = 0 },
        .{ .index = 3, .value = segment_max + 1 },
        .{ .index = 4, .value = segment_max + 1 },
        .{ .index = 5, .value = stack_min - 1 },
        .{ .index = 5, .value = segment_max + 1 },
        .{ .index = 2, .value = test_code_len },
    };
    for (cases) |case| {
        var bytes = testSample();
        testPut(&bytes, case.index, case.value);
        try std.testing.expectError(error.OutOfRange, parse(&bytes));
    }
}

test "a file shorter than its header or its payload is short" {
    const bytes = testSample();
    try std.testing.expectError(error.ShortImage, parse(bytes[0 .. header_len - 1]));
    try std.testing.expectError(error.ShortImage, parse(bytes[0 .. test_image_len - 1]));
}
