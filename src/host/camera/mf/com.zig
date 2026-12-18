//! Calls into Media Foundation's COM objects through their vtables
//! (RA8EMU-501), no C headers: a COM pointer's first word is its vtable,
//! and each method takes the object as its first argument. The wrappers
//! cover only what the webcam reader uses; slots come from mf_abi.
const std = @import("std");

const abi = @import("abi.zig");

const Guid = abi.Guid;
const HRESULT = abi.HRESULT;

/// The function in `object`'s vtable at `index`, typed as `F`.
pub fn method(comptime F: type, object: *anyopaque, index: usize) F {
    const vtable: *const [*]const ?*const anyopaque = @ptrCast(@alignCast(object));
    return @ptrCast(@alignCast(vtable.*[index].?));
}

pub fn release(object: *anyopaque) void {
    _ = method(*const fn (*anyopaque) callconv(abi.cc) u32, object, abi.slot.release)(object);
}

pub fn setGuid(attributes: *anyopaque, key: *const Guid, value: *const Guid) HRESULT {
    const F = *const fn (*anyopaque, *const Guid, *const Guid) callconv(abi.cc) HRESULT;
    return method(F, attributes, abi.slot.set_guid)(attributes, key, value);
}

pub fn setUint32(attributes: *anyopaque, key: *const Guid, value: u32) HRESULT {
    const F = *const fn (*anyopaque, *const Guid, u32) callconv(abi.cc) HRESULT;
    return method(F, attributes, abi.slot.set_uint32)(attributes, key, value);
}

pub fn setUint64(attributes: *anyopaque, key: *const Guid, value: u64) HRESULT {
    const F = *const fn (*anyopaque, *const Guid, u64) callconv(abi.cc) HRESULT;
    return method(F, attributes, abi.slot.set_uint64)(attributes, key, value);
}

pub fn getUint64(attributes: *anyopaque, key: *const Guid, value: *u64) HRESULT {
    const F = *const fn (*anyopaque, *const Guid, *u64) callconv(abi.cc) HRESULT;
    return method(F, attributes, abi.slot.get_uint64)(attributes, key, value);
}

/// IMFActivate::ActivateObject: the media source behind a device.
pub fn activate(activator: *anyopaque, iid: *const Guid, out: *?*anyopaque) HRESULT {
    const F = *const fn (*anyopaque, *const Guid, *?*anyopaque) callconv(abi.cc) HRESULT;
    return method(F, activator, abi.slot.activate_object)(activator, iid, out);
}

pub fn shutdown(activator: *anyopaque) HRESULT {
    const F = *const fn (*anyopaque) callconv(abi.cc) HRESULT;
    return method(F, activator, abi.slot.shutdown_object)(activator);
}

pub fn setCurrentMediaType(reader: *anyopaque, stream: u32, media_type: *anyopaque) HRESULT {
    const F = *const fn (*anyopaque, u32, ?*u32, *anyopaque) callconv(abi.cc) HRESULT;
    return method(F, reader, abi.slot.reader_set_current_media_type)(reader, stream, null, media_type);
}

pub fn getCurrentMediaType(reader: *anyopaque, stream: u32, out: *?*anyopaque) HRESULT {
    const F = *const fn (*anyopaque, u32, *?*anyopaque) callconv(abi.cc) HRESULT;
    return method(F, reader, abi.slot.reader_get_current_media_type)(reader, stream, out);
}

/// One synchronous IMFSourceReader::ReadSample; `sample` stays null on a
/// gap or at the end of the stream.
pub fn readSample(reader: *anyopaque, stream: u32, flags: *u32, sample: *?*anyopaque) HRESULT {
    const F = *const fn (*anyopaque, u32, u32, ?*u32, *u32, ?*i64, *?*anyopaque) callconv(abi.cc) HRESULT;
    var timestamp: i64 = 0;
    return method(F, reader, abi.slot.reader_read_sample)(reader, stream, 0, null, flags, &timestamp, sample);
}

pub fn toContiguous(sample: *anyopaque, buffer: *?*anyopaque) HRESULT {
    const F = *const fn (*anyopaque, *?*anyopaque) callconv(abi.cc) HRESULT;
    return method(F, sample, abi.slot.sample_to_contiguous)(sample, buffer);
}

/// IMFMediaBuffer::Lock: the bytes stay valid until unlock.
pub fn lock(buffer: *anyopaque, bytes: *?[*]u8, length: *u32) HRESULT {
    const F = *const fn (*anyopaque, *?[*]u8, ?*u32, *u32) callconv(abi.cc) HRESULT;
    return method(F, buffer, abi.slot.buffer_lock)(buffer, bytes, null, length);
}

pub fn unlock(buffer: *anyopaque) HRESULT {
    const F = *const fn (*anyopaque) callconv(abi.cc) HRESULT;
    return method(F, buffer, abi.slot.buffer_unlock)(buffer);
}

const mf = abi;
const com = @This();

const Fake = extern struct {
    vtable: [*]const ?*const anyopaque,
    hit: usize = 0,
    value: u64 = 0,
};

fn note(self: *anyopaque, slot: usize) *Fake {
    const fake: *Fake = @ptrCast(@alignCast(self));
    fake.hit = slot;
    return fake;
}

fn test_release(self: *anyopaque) callconv(mf.cc) u32 {
    _ = note(self, mf.slot.release);
    return 0;
}

fn test_setUint64(self: *anyopaque, key: *const mf.Guid, value: u64) callconv(mf.cc) mf.HRESULT {
    _ = key;
    note(self, mf.slot.set_uint64).value = value;
    return 0;
}

fn test_getUint64(self: *anyopaque, key: *const mf.Guid, value: *u64) callconv(mf.cc) mf.HRESULT {
    _ = key;
    _ = note(self, mf.slot.get_uint64);
    value.* = mf.packSize(320, 240);
    return 0;
}

fn test_lock(self: *anyopaque, bytes: *?[*]u8, max: ?*u32, length: *u32) callconv(mf.cc) mf.HRESULT {
    _ = note(self, mf.slot.buffer_lock);
    if (max != null) return -1;
    bytes.* = @ptrCast(@constCast("YUYV"));
    length.* = 4;
    return 0;
}

fn table() [42]?*const anyopaque {
    var entries: [42]?*const anyopaque = @splat(null);
    entries[mf.slot.release] = @ptrCast(&test_release);
    entries[mf.slot.set_uint64] = @ptrCast(&test_setUint64);
    entries[mf.slot.get_uint64] = @ptrCast(&test_getUint64);
    entries[mf.slot.buffer_lock] = @ptrCast(&test_lock);
    return entries;
}

test "wrappers land on their slots with the object first" {
    const entries = table();
    var fake = Fake{ .vtable = &entries };
    try std.testing.expectEqual(@as(mf.HRESULT, 0), com.setUint64(&fake, &mf.mt_frame_size, mf.packSize(640, 480)));
    try std.testing.expectEqual(@as(usize, mf.slot.set_uint64), fake.hit);
    try std.testing.expectEqual(mf.packSize(640, 480), fake.value);
    var got: u64 = 0;
    _ = com.getUint64(&fake, &mf.mt_frame_size, &got);
    try std.testing.expectEqual(@as(u32, 320), mf.unpackSize(got).width);
    com.release(&fake);
    try std.testing.expectEqual(@as(usize, mf.slot.release), fake.hit);
}

test "test_lock hands back the buffer bytes and skips the max length" {
    const entries = table();
    var fake = Fake{ .vtable = &entries };
    var bytes: ?[*]u8 = null;
    var length: u32 = 0;
    try std.testing.expectEqual(@as(mf.HRESULT, 0), com.lock(&fake, &bytes, &length));
    try std.testing.expectEqualStrings("YUYV", bytes.?[0..length]);
}
