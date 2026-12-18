//! Opens and closes the macOS webcam (RA8EMU-502) over the Objective-C
//! runtime: device N of devicesWithMediaType:video, its input, a session
//! at the 640x480 preset, and a video data output asking for 640x480 2vuy
//! cropped to fill, that drops late frames and hands each sample to Ra8CaptureDelegate on
//! its own dispatch queue. The delegate feeds the sink attached here. Any
//! step that fails releases what was made and detaches the sink.
const std = @import("std");

const delegate = @import("delegate.zig");
const frame = @import("frame.zig");
const objc = @import("objc.zig");

const Id = objc.Id;

/// The AVFoundation and CoreVideo constants and the libdispatch call.
pub const Symbols = struct {
    video: Id, // AVMediaTypeVideo
    preset: Id, // AVCaptureSessionPreset640x480
    format_key: Id, // kCVPixelBufferPixelFormatTypeKey
    width_key: Id, // kCVPixelBufferWidthKey
    height_key: Id, // kCVPixelBufferHeightKey
    scaling_key: Id, // AVVideoScalingModeKey
    aspect_fill: Id, // AVVideoScalingModeResizeAspectFill
    queue_create: *const fn ([*:0]const u8, Id) callconv(.c) Id,
};

pub const width = 640;
pub const height = 480;
const queue_label = "ra8.camera";

pub const OpenError = error{ NoDevice, NoInput, NoSession, NoOutput };

pub const Session = struct {
    rt: objc.Runtime,
    input: Id = null,
    session: Id = null,
    output: Id = null,
    sink_object: Id = null,
    queue: Id = null,
    running: bool = false,

    /// Stops the capture, detaches the sink, and releases every object.
    pub fn close(self: *Session) void {
        if (self.running) objc.send0(self.rt, void, self.session, "stopRunning");
        self.running = false;
        delegate.detach();
        for ([_]*Id{ &self.output, &self.input, &self.sink_object, &self.session, &self.queue }) |slot| {
            if (slot.*) |object| objc.send0(self.rt, void, object, "release");
            slot.* = null;
        }
    }
};

/// Device `index` running into `sink`.
pub fn open(rt: objc.Runtime, syms: Symbols, index: usize, sink: *delegate.Sink) OpenError!Session {
    var self: Session = .{ .rt = rt };
    errdefer self.close();
    self.input = try input(rt, syms, index);
    self.session = objc.new(rt, "AVCaptureSession") orelse return error.NoSession;
    if (objc.send1(rt, u8, self.session, "canSetSessionPreset:", syms.preset) != 0) {
        objc.send1(rt, void, self.session, "setSessionPreset:", syms.preset);
    }
    if (objc.send1(rt, u8, self.session, "canAddInput:", self.input) == 0) return error.NoInput;
    objc.send1(rt, void, self.session, "addInput:", self.input);
    try output(&self, syms, sink);
    objc.send0(rt, void, self.session, "startRunning");
    self.running = true;
    return self;
}

/// An owned (retained) input for device `index`.
fn input(rt: objc.Runtime, syms: Symbols, index: usize) OpenError!Id {
    const devices = objc.send1(
        rt,
        Id,
        rt.class("AVCaptureDevice"),
        "devicesWithMediaType:",
        syms.video,
    ) orelse return error.NoDevice;
    if (index >= objc.send0(rt, usize, devices, "count")) return error.NoDevice;
    const device = objc.send1(rt, Id, devices, "objectAtIndex:", index) orelse return error.NoDevice;
    const made = objc.send2(
        rt,
        Id,
        rt.class("AVCaptureDeviceInput"),
        "deviceInputWithDevice:error:",
        device,
        @as(Id, null),
    ) orelse return error.NoInput;
    return objc.send0(rt, Id, made, "retain");
}

fn output(self: *Session, syms: Symbols, sink: *delegate.Sink) OpenError!void {
    const rt = self.rt;
    self.output = objc.new(rt, "AVCaptureVideoDataOutput") orelse return error.NoOutput;
    // A camera with no 640x480 preset (a 1080p FaceTime camera) still
    // sends 640x480, cropped to 4:3 as a VGA sensor sees it: the output
    // scales to the size it is asked for, and the Mailbox takes no other
    // (RA8EMU-727).
    const settings = objc.send1(
        rt,
        Id,
        rt.class("NSMutableDictionary"),
        "dictionaryWithCapacity:",
        @as(usize, 4),
    ) orelse return error.NoOutput;
    for ([_]struct {
        Id,
        u32,
    }{
        .{ syms.format_key, frame.cv_2vuy },
        .{ syms.width_key, width },
        .{ syms.height_key, height },
    }) |entry| {
        const number = objc.send1(
            rt,
            Id,
            rt.class(
                "NSNumber",
            ),
            "numberWithUnsignedInt:",
            entry[1],
        ) orelse return error.NoOutput;
        objc.send2(rt, void, settings, "setObject:forKey:", number, entry[0]);
    }
    objc.send2(rt, void, settings, "setObject:forKey:", syms.aspect_fill, syms.scaling_key);
    objc.send1(rt, void, self.output, "setVideoSettings:", settings);
    objc.send1(rt, void, self.output, "setAlwaysDiscardsLateVideoFrames:", @as(u8, 1));
    const cls = objc.delegateClass(rt) orelse return error.NoOutput;
    const made = objc.send0(rt, Id, cls, "alloc") orelse return error.NoOutput;
    self.sink_object = objc.send0(rt, Id, made, "init") orelse return error.NoOutput;
    self.queue = syms.queue_create(queue_label, null) orelse return error.NoOutput;
    delegate.attach(sink);
    objc.send2(rt, void, self.output, "setSampleBufferDelegate:queue:", self.sink_object, self.queue);
    if (objc.send1(rt, u8, self.session, "canAddOutput:", self.output) == 0) return error.NoOutput;
    objc.send1(rt, void, self.session, "addOutput:", self.output);
}

const session = @This();
const test_Id = objc.Id;
const av_frame = frame;

var objects: [10]u8 = undefined;
var log_buf: [64][]const u8 = undefined;
var log_len: usize = 0;
var device_count: usize = 1;
var refuse_output = false;
var numbers: [4]u32 = undefined;
var number_len: usize = 0;
var keys: [4]usize = undefined;
var key_len: usize = 0;
var scaling: usize = 0;
var queue: u8 = 0;

fn reset() void {
    log_len = 0;
    number_len = 0;
    key_len = 0;
    device_count = 1;
    refuse_output = false;
}

fn logged(sel: []const u8) usize {
    var n: usize = 0;
    for (log_buf[0..log_len]) |s| {
        n += @intFromBool(std.mem.eql(u8, s, sel));
    }
    return n;
}

fn class(_: [*:0]const u8) callconv(.c) test_Id {
    return &objects[0];
}
fn selector(name: [*:0]const u8) callconv(.c) test_Id {
    return @ptrCast(@constCast(name));
}
fn msgSend(_: test_Id, sel: test_Id, a: usize, b: usize) callconv(.c) usize {
    const name = std.mem.span(@as([*:0]const u8, @ptrCast(sel.?)));
    log_buf[log_len] = name;
    log_len += 1;
    if (std.mem.eql(u8, name, "count")) return device_count;
    if (std.mem.eql(u8, name, "numberWithUnsignedInt:")) {
        numbers[number_len] = @truncate(a);
        number_len += 1;
    }
    if (std.mem.eql(u8, name, "setObject:forKey:")) {
        keys[key_len] = b;
        key_len += 1;
        if (b == @intFromPtr(test_syms.scaling_key)) scaling = a;
    }
    if (std.mem.eql(u8, name, "canAddOutput:")) return @intFromBool(!refuse_output);
    if (std.mem.startsWith(u8, name, "can")) return 1;
    return @intFromPtr(&objects[1]);
}
fn allocate(_: test_Id, _: [*:0]const u8, _: usize) callconv(.c) test_Id {
    return &objects[2];
}
fn addMethod(_: test_Id, _: test_Id, _: objc.Imp, _: [*:0]const u8) callconv(.c) u8 {
    return 1;
}
fn noop(_: test_Id) callconv(.c) void {}
fn queueCreate(label: [*:0]const u8, _: test_Id) callconv(.c) test_Id {
    std.debug.assert(std.mem.eql(u8, std.mem.span(label), session.queue_label));
    return &queue;
}

const test_rt: objc.Runtime = .{
    .class = class,
    .selector = selector,
    .msg_send = @ptrCast(&msgSend),
    .allocate_class = allocate,
    .add_method = addMethod,
    .register_class = noop,
    .dispose_class = noop,
};
const test_syms: session.Symbols = .{
    .video = &objects[3],
    .preset = &objects[4],
    .format_key = &objects[5],
    .width_key = &objects[6],
    .height_key = &objects[7],
    .scaling_key = &objects[8],
    .aspect_fill = &objects[9],
    .queue_create = queueCreate,
};

fn testSink(box: *av_frame.Mailbox) delegate.Sink {
    return .{ .media = undefined, .box = box };
}

test "open builds the session, asks for 640x480 2vuy and starts running" {
    reset();
    var box = try av_frame.Mailbox.init(std.testing.allocator, .uyvy, 2, 1);
    defer box.deinit();
    var s = testSink(&box);
    var opened = try session.open(test_rt, test_syms, 0, &s);
    const expected_sels = [_][]const u8{
        "devicesWithMediaType:",
        "objectAtIndex:",
        "deviceInputWithDevice:error:",
        "retain",
        "setSessionPreset:",
        "addInput:",
        "setVideoSettings:",
        "setAlwaysDiscardsLateVideoFrames:",
        "setSampleBufferDelegate:queue:",
        "addOutput:",
        "startRunning",
    };
    for (expected_sels) |sel| {
        try std.testing.expectEqual(@as(usize, 1), logged(sel));
    }
    // The output scales any camera to the Mailbox's size (RA8EMU-727).
    try std.testing.expectEqualSlices(
        u32,
        &.{
            av_frame.cv_2vuy,
            session.width,
            session.height,
        },
        numbers[0..number_len],
    );
    try std.testing.expectEqualSlices(
        usize,
        &.{
            @intFromPtr(test_syms.format_key),
            @intFromPtr(test_syms.width_key),
            @intFromPtr(test_syms.height_key),
            @intFromPtr(test_syms.scaling_key),
        },
        keys[0..key_len],
    );
    try std.testing.expectEqual(@intFromPtr(test_syms.aspect_fill), scaling);
    try std.testing.expect(opened.running);
    opened.close();
    try std.testing.expectEqual(@as(usize, 1), logged("stopRunning"));
    try std.testing.expectEqual(@as(usize, 5), logged("release"));
}

test "an index past the last camera is NoDevice and makes nothing" {
    reset();
    device_count = 1;
    var box = try av_frame.Mailbox.init(std.testing.allocator, .uyvy, 2, 1);
    defer box.deinit();
    var s = testSink(&box);
    try std.testing.expectError(error.NoDevice, session.open(test_rt, test_syms, 1, &s));
    try std.testing.expectEqual(@as(usize, 0), logged("release"));
    try std.testing.expectEqual(@as(usize, 0), logged("stopRunning"));
}

test "a refused output releases what was made and never starts" {
    reset();
    refuse_output = true;
    var box = try av_frame.Mailbox.init(std.testing.allocator, .uyvy, 2, 1);
    defer box.deinit();
    var s = testSink(&box);
    try std.testing.expectError(error.NoOutput, session.open(test_rt, test_syms, 0, &s));
    try std.testing.expectEqual(@as(usize, 0), logged("startRunning"));
    try std.testing.expectEqual(@as(usize, 0), logged("stopRunning"));
    try std.testing.expectEqual(@as(usize, 5), logged("release"));
    delegate.didOutput(null, null, null, null, null);
}
