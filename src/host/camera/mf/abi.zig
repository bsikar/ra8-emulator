//! The slice of Media Foundation the Windows webcam source speaks
//! (RA8EMU-501): the GUIDs, constants and vtable slots for device
//! enumeration and a synchronous IMFSourceReader, plus the four DLL
//! entry points. Plain data, so every host can test it; the externs exist
//! only when building for Windows.
const builtin = @import("builtin");
const std = @import("std");

pub const Guid = std.os.windows.GUID;
pub const HRESULT = i32;

/// The COM calling convention: stdcall on 32-bit x86, the platform's C
/// convention everywhere else. Spelled out rather than `.winapi` so the
/// wrappers and their fake-object tests also build on non-Windows ARM.
pub const cc: std.builtin.CallingConvention = if (builtin.cpu.arch == .x86) .winapi else .c;

pub fn succeeded(hr: HRESULT) bool {
    return hr >= 0;
}

/// MFStartup's version: MF_SDK_VERSION 2 over MF_API_VERSION 0x70.
pub const version: u32 = 0x0002_0070;
/// MFSTARTUP_LITE: no socket layer, which a capture reader never needs.
pub const startup_lite: u32 = 1;
/// MF_SOURCE_READER_FIRST_VIDEO_STREAM.
pub const first_video_stream: u32 = 0xFFFF_FFFC;
/// MF_SOURCE_READERF_ENDOFSTREAM in ReadSample's flags.
pub const end_of_stream: u32 = 0x2;

pub const devsource_source_type = Guid.parse("{c60ac5fe-252a-478f-a0ef-bc8fa5f7cad3}");
pub const devsource_vidcap = Guid.parse("{8ac3587a-4ae7-42d8-99e0-0a6013eef90f}");
pub const mt_major_type = Guid.parse("{48eba18e-f8c9-4687-bf11-0a74c9f96a8f}");
pub const mt_subtype = Guid.parse("{f7e34c9a-42e8-4714-b74b-cb29d72c35e5}");
pub const mt_frame_size = Guid.parse("{1652c33d-d6b2-4012-b834-72030849a37d}");
/// MF_SOURCE_READER_ENABLE_VIDEO_PROCESSING: lets the reader convert to
/// the subtype asked for when the camera only offers MJPG or NV12.
pub const reader_video_processing = Guid.parse("{fb394f3d-ccf1-42ee-bbb3-f9b845d5681d}");
pub const media_type_video = Guid.parse("{73646976-0000-0010-8000-00aa00389b71}");
pub const format_yuy2 = Guid.parse("{32595559-0000-0010-8000-00aa00389b71}");
pub const format_rgb32 = Guid.parse("{00000016-0000-0010-8000-00aa00389b71}");
pub const iid_media_source = Guid.parse("{279a808d-aec7-40c8-9c6b-a6b492c78a66}");

/// MF_MT_FRAME_SIZE packs width over height in one UINT64.
pub fn packSize(width: u32, height: u32) u64 {
    return (@as(u64, width) << 32) | height;
}

pub fn unpackSize(value: u64) struct { width: u32, height: u32 } {
    return .{ .width = @truncate(value >> 32), .height = @truncate(value) };
}

/// Vtable slots, counted from IUnknown's QueryInterface at 0.
pub const slot = struct {
    pub const release = 2;
    pub const get_uint64 = 8; // IMFAttributes
    pub const set_uint32 = 21;
    pub const set_uint64 = 22;
    pub const set_guid = 24;
    pub const activate_object = 33; // IMFActivate, after 33 attribute slots
    pub const shutdown_object = 34;
    pub const reader_get_current_media_type = 6; // IMFSourceReader
    pub const reader_set_current_media_type = 7;
    pub const reader_read_sample = 9;
    pub const sample_to_contiguous = 41; // IMFSample, after 33 attribute slots
    pub const buffer_lock = 3; // IMFMediaBuffer
    pub const buffer_unlock = 4;
};

/// Resolved Media Foundation and OLE32 entry points loaded at runtime on Windows.
pub const Api = struct {
    MFStartup: *const fn (u32, u32) callconv(cc) HRESULT,
    MFShutdown: *const fn () callconv(cc) HRESULT,
    MFCreateAttributes: *const fn (*?*anyopaque, u32) callconv(cc) HRESULT,
    MFCreateMediaType: *const fn (*?*anyopaque) callconv(cc) HRESULT,
    MFEnumDeviceSources: *const fn (*anyopaque, *?[*]?*anyopaque, *u32) callconv(cc) HRESULT,
    MFCreateSourceReaderFromMediaSource: *const fn (*anyopaque, ?*anyopaque, *?*anyopaque) callconv(cc) HRESULT,
    CoTaskMemFree: *const fn (?*anyopaque) callconv(cc) void,
};

const win_dl = if (builtin.os.tag == .windows) struct {
    const HMODULE = *opaque {};
    extern "kernel32" fn LoadLibraryA(name: [*:0]const u8) callconv(.winapi) ?HMODULE;
    extern "kernel32" fn FreeLibrary(module: HMODULE) callconv(.winapi) i32;
    extern "kernel32" fn GetProcAddress(module: HMODULE, name: [*:0]const u8) callconv(.winapi) ?*const anyopaque;

    fn lookup(module: HMODULE, comptime T: type, name: [:0]const u8) ?T {
        const proc = GetProcAddress(module, name.ptr) orelse return null;
        return @ptrCast(proc);
    }
} else struct {};

/// Loads the Media Foundation DLLs dynamically so headless Windows installations
/// without Media Foundation still start the emulator cleanly. The DLLs remain
/// loaded on success.
pub fn load() ?Api {
    if (builtin.os.tag != .windows) return null;
    var keep_libraries = false;
    const mfplat = win_dl.LoadLibraryA("mfplat.dll") orelse return null;
    defer if (!keep_libraries) {
        _ = win_dl.FreeLibrary(mfplat);
    };
    const mf = win_dl.LoadLibraryA("mf.dll") orelse return null;
    defer if (!keep_libraries) {
        _ = win_dl.FreeLibrary(mf);
    };
    const mfreadwrite = win_dl.LoadLibraryA("mfreadwrite.dll") orelse return null;
    defer if (!keep_libraries) {
        _ = win_dl.FreeLibrary(mfreadwrite);
    };
    const ole32 = win_dl.LoadLibraryA("ole32.dll") orelse return null;
    defer if (!keep_libraries) {
        _ = win_dl.FreeLibrary(ole32);
    };
    const resolved: Api = .{
        .MFStartup = win_dl.lookup(mfplat, @FieldType(Api, "MFStartup"), "MFStartup") orelse return null,
        .MFShutdown = win_dl.lookup(mfplat, @FieldType(Api, "MFShutdown"), "MFShutdown") orelse return null,
        .MFCreateAttributes = win_dl.lookup(
            mfplat,
            @FieldType(Api, "MFCreateAttributes"),
            "MFCreateAttributes",
        ) orelse return null,
        .MFCreateMediaType = win_dl.lookup(
            mfplat,
            @FieldType(Api, "MFCreateMediaType"),
            "MFCreateMediaType",
        ) orelse return null,
        .MFEnumDeviceSources = win_dl.lookup(
            mf,
            @FieldType(Api, "MFEnumDeviceSources"),
            "MFEnumDeviceSources",
        ) orelse return null,
        .MFCreateSourceReaderFromMediaSource = win_dl.lookup(
            mfreadwrite,
            @FieldType(Api, "MFCreateSourceReaderFromMediaSource"),
            "MFCreateSourceReaderFromMediaSource",
        ) orelse return null,
        .CoTaskMemFree = win_dl.lookup(ole32, @FieldType(Api, "CoTaskMemFree"), "CoTaskMemFree") orelse return null,
    };
    keep_libraries = true;
    return resolved;
}

const self_mod = @This();

test "the video subtypes share the FourCC base GUID" {
    try std.testing.expectEqual(@as(u32, 0x32595559), self_mod.format_yuy2.Data1);
    try std.testing.expectEqual(@as(u32, 0x16), self_mod.format_rgb32.Data1);
    try std.testing.expectEqual(@as(u32, 0x73646976), self_mod.media_type_video.Data1);
    const base = [8]u8{ 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71 };
    for ([_]self_mod.Guid{ self_mod.format_yuy2, self_mod.format_rgb32, self_mod.media_type_video }) |g| {
        try std.testing.expectEqual(@as(u16, 0x0000), g.Data2);
        try std.testing.expectEqual(@as(u16, 0x0010), g.Data3);
        try std.testing.expectEqualSlices(u8, &base, &g.Data4);
    }
}

test "attribute keys parse to the documented bytes" {
    try std.testing.expectEqual(@as(u32, 0x1652c33d), self_mod.mt_frame_size.Data1);
    try std.testing.expectEqual(@as(u16, 0xd6b2), self_mod.mt_frame_size.Data2);
    try std.testing.expectEqualSlices(
        u8,
        &.{
            0xb8,
            0x34,
            0x72,
            0x03,
            0x08,
            0x49,
            0xa3,
            0x7d,
        },
        &self_mod.mt_frame_size.Data4,
    );
    try std.testing.expectEqual(@as(u32, 0x8ac3587a), self_mod.devsource_vidcap.Data1);
    try std.testing.expectEqual(@as(u32, 0x279a808d), self_mod.iid_media_source.Data1);
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(self_mod.Guid));
}

test "frame size packs width over height and back" {
    try std.testing.expectEqual(@as(u64, 0x0000_0280_0000_01e0), self_mod.packSize(640, 480));
    const size = self_mod.unpackSize(self_mod.packSize(1920, 1080));
    try std.testing.expectEqual(@as(u32, 1920), size.width);
    try std.testing.expectEqual(@as(u32, 1080), size.height);
}

test "slots past IMFAttributes start after its 33 entries" {
    try std.testing.expectEqual(@as(usize, 33), self_mod.slot.activate_object);
    try std.testing.expectEqual(@as(usize, 33 + 8), self_mod.slot.sample_to_contiguous);
    try std.testing.expect(self_mod.succeeded(0) and self_mod.succeeded(1) and !self_mod.succeeded(-2147024891));
}
