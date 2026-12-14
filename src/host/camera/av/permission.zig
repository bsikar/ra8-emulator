//! The macOS camera permission (RA8EMU-502). AVFoundation keeps one answer
//! per app under System Settings > Privacy & Security > Camera; a denied or
//! restricted answer makes capture hand back nothing, so the webcam opener
//! reads it first and says how to fix it. When the status is not_determined,
//! host() asks AVFoundation via requestAccessForMediaType:completionHandler:,
//! which triggers the TCC prompt in an interactive session and immediately
//! yields denied under headless sshd instead of silently streaming black
//! frames. The Objective-C runtime and AVFoundation are loaded with dlopen at
//! run time, so the emulator builds and cross-compiles without a macOS SDK,
//! and the lookups sit behind `Runtime` so the mapping runs against fakes on
//! any host.
const builtin = @import("builtin");
const std = @import("std");

const privacy = @import("../webcam/privacy.zig");

/// AVAuthorizationStatus.
pub const Status = enum(isize) { not_determined = 0, restricted = 1, denied = 2, authorized = 3, _ };

pub const denied_message = "webcam blocked by macOS privacy settings: allow your terminal (or ra8_emulator) " ++
    "under System Settings > Privacy & Security > Camera, then run " ++
    "again";
pub const restricted_message = "webcam restricted on this Mac: Screen Time or a device management profile blocks" ++
    " the camera";

/// Not yet asked is not a refusal: macOS asks when capture starts.
pub fn verdict(answer: Status) privacy.Verdict {
    return switch (answer) {
        .authorized => .allowed,
        .denied, .restricted => .denied,
        else => .unset,
    };
}

/// Refuses, with the fix on `writer`, when the permission blocks the camera.
pub fn gate(answer: Status, writer: anytype) privacy.Error!void {
    const message = switch (answer) {
        .denied => denied_message,
        .restricted => restricted_message,
        else => return,
    };
    writer.print("{s}\n", .{message}) catch {};
    return error.PrivacyBlocked;
}

pub const ClassFn = *const fn ([*:0]const u8) callconv(.c) ?*anyopaque;
pub const SelectorFn = *const fn ([*:0]const u8) callconv(.c) ?*anyopaque;
/// objc_msgSend typed for +[AVCaptureDevice authorizationStatusForMediaType:].
pub const StatusSendFn = *const fn (*anyopaque, *anyopaque, *anyopaque) callconv(.c) isize;
/// objc_msgSend typed for +[AVCaptureDevice requestAccessForMediaType:completionHandler:].
pub const RequestSendFn = *const fn (*anyopaque, *anyopaque, *anyopaque, *anyopaque) callconv(.c) void;

/// The three runtime calls and the AVMediaTypeVideo string the read needs.
pub const Runtime = struct {
    class: ClassFn,
    selector: SelectorFn,
    send: StatusSendFn,
    video: ?*anyopaque,
};

/// The permission as `runtime` reports it; anything missing reads as not asked.
pub fn status(runtime: Runtime) Status {
    const device = runtime.class("AVCaptureDevice") orelse return .not_determined;
    const select = runtime.selector("authorizationStatusForMediaType:") orelse return .not_determined;
    const video = runtime.video orelse return .not_determined;
    return @fromBackingInt(@intCast(runtime.send(device, select, video)));
}

/// Resolves `runtime`'s status, calling `prompt` when not yet asked.
pub fn resolve(runtime: Runtime, prompt: *const fn (*anyopaque, *anyopaque, *anyopaque) Status) Status {
    const current = status(runtime);
    if (current != .not_determined) return current;
    const device = runtime.class("AVCaptureDevice") orelse return .not_determined;
    const select = runtime.selector("requestAccessForMediaType:completionHandler:") orelse return .not_determined;
    const video = runtime.video orelse return .not_determined;
    return prompt(device, select, video);
}

const RequestState = struct {
    sem: *anyopaque,
    signal: *const fn (*anyopaque) callconv(.c) isize,
    granted: std.atomic.Value(bool) = .init(false),
};

const BlockDescriptor = extern struct {
    reserved: usize = 0,
    size: usize = @sizeOf(RequestBlock),
};

const RequestBlock = extern struct {
    isa: *anyopaque,
    flags: c_int = 0,
    reserved: c_int = 0,
    invoke: *const fn (*RequestBlock, bool) callconv(.c) void,
    descriptor: *const BlockDescriptor,
    state: *RequestState,
};

const block_descriptor: BlockDescriptor = .{};

fn requestCallback(block: *RequestBlock, granted: bool) callconv(.c) void {
    block.state.granted.store(granted, .release);
    _ = block.state.signal(block.state.sem);
}

fn requestAccess(device: *anyopaque, select: *anyopaque, video: *anyopaque) Status {
    var objc = std.DynLib.open(objc_path) catch return .not_determined;
    var sys = std.DynLib.open(system_path) catch return .not_determined;
    const req_send = objc.lookup(RequestSendFn, "objc_msgSend") orelse return .not_determined;
    const sem_create = sys.lookup(
        *const fn (isize) callconv(.c) ?*anyopaque,
        "dispatch_semaphore_create",
    ) orelse return .not_determined;
    const sem_signal = sys.lookup(
        *const fn (*anyopaque) callconv(.c) isize,
        "dispatch_semaphore_signal",
    ) orelse return .not_determined;
    const sem_wait = sys.lookup(
        *const fn (*anyopaque, u64) callconv(.c) isize,
        "dispatch_semaphore_wait",
    ) orelse return .not_determined;
    const release = sys.lookup(
        *const fn (*anyopaque) callconv(.c) void,
        "dispatch_release",
    ) orelse return .not_determined;
    const stack_block = sys.lookup(*anyopaque, "_NSConcreteStackBlock") orelse return .not_determined;
    const sem = sem_create(0) orelse return .not_determined;
    defer release(sem);
    var state: RequestState = .{ .sem = sem, .signal = sem_signal };
    var block: RequestBlock = .{
        .isa = stack_block,
        .invoke = &requestCallback,
        .descriptor = &block_descriptor,
        .state = &state,
    };
    req_send(device, select, video, &block);
    _ = sem_wait(sem, ~@as(u64, 0));
    return if (state.granted.load(.acquire)) .authorized else .denied;
}

pub const objc_path = "/usr/lib/libobjc.A.dylib";
pub const avfoundation_path = "/System/Library/Frameworks/AVFoundation.framework/AVFoundation";
pub const system_path = "/usr/lib/libSystem.B.dylib";

/// This Mac's answer; not asked off macOS or when a library is missing.
/// The libraries stay loaded: the capture uses them next.
pub fn host() Status {
    if (builtin.os.tag != .macos) return .not_determined;
    var objc = std.DynLib.open(objc_path) catch return .not_determined;
    var av = std.DynLib.open(avfoundation_path) catch return .not_determined;
    const video = av.lookup(*const ?*anyopaque, "AVMediaTypeVideo") orelse return .not_determined;
    return resolve(.{
        .class = objc.lookup(ClassFn, "objc_getClass") orelse return .not_determined,
        .selector = objc.lookup(SelectorFn, "sel_registerName") orelse return .not_determined,
        .send = objc.lookup(StatusSendFn, "objc_msgSend") orelse return .not_determined,
        .video = video.*,
    }, requestAccess);
}
