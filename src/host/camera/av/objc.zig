//! The Objective-C runtime the macOS capture drives (RA8EMU-502), opened
//! at run time so builds and cross builds need no macOS SDK. `send*` cast
//! the one objc_msgSend to the shape each message needs. `delegateClass`
//! registers Ra8CaptureDelegate, an NSObject whose
//! captureOutput:didOutputSampleBuffer:fromConnection: is av_delegate's
//! didOutput; a later open finds the class already there and reuses it.
const builtin = @import("builtin");
const std = @import("std");

const delegate = @import("delegate.zig");

pub const Id = ?*anyopaque;
pub const Imp = *const fn (Id, Id, Id, Id, Id) callconv(.c) void;

pub const Runtime = struct {
    class: *const fn ([*:0]const u8) callconv(.c) Id,
    selector: *const fn ([*:0]const u8) callconv(.c) Id,
    msg_send: *const anyopaque,
    allocate_class: *const fn (Id, [*:0]const u8, usize) callconv(.c) Id,
    add_method: *const fn (Id, Id, Imp, [*:0]const u8) callconv(.c) u8,
    register_class: *const fn (Id) callconv(.c) void,
    dispose_class: *const fn (Id) callconv(.c) void,
};

pub fn send0(rt: Runtime, comptime R: type, recv: Id, sel: [*:0]const u8) R {
    const F = *const fn (Id, Id) callconv(.c) R;
    const f: F = @ptrCast(@alignCast(rt.msg_send));
    return f(recv, rt.selector(sel));
}

pub fn send1(rt: Runtime, comptime R: type, recv: Id, sel: [*:0]const u8, a: anytype) R {
    const F = *const fn (Id, Id, @TypeOf(a)) callconv(.c) R;
    const f: F = @ptrCast(@alignCast(rt.msg_send));
    return f(recv, rt.selector(sel), a);
}

pub fn send2(rt: Runtime, comptime R: type, recv: Id, sel: [*:0]const u8, a: anytype, b: anytype) R {
    const F = *const fn (Id, Id, @TypeOf(a), @TypeOf(b)) callconv(.c) R;
    const f: F = @ptrCast(@alignCast(rt.msg_send));
    return f(recv, rt.selector(sel), a, b);
}

/// [[cls alloc] init], or null when the class is missing or init refuses.
pub fn new(rt: Runtime, class_name: [*:0]const u8) Id {
    const cls = rt.class(class_name) orelse return null;
    const made = send0(rt, Id, cls, "alloc") orelse return null;
    return send0(rt, Id, made, "init");
}

const delegate_class = "Ra8CaptureDelegate";
pub const delegate_selector = "captureOutput:didOutputSampleBuffer:fromConnection:";
pub const delegate_types = "v@:@@@";

/// The delegate class, registered on first use; null when NSObject or the
/// selector is missing or the method won't attach.
pub fn delegateClass(rt: Runtime) Id {
    if (rt.class(delegate_class)) |cls| return cls;
    const base = rt.class("NSObject") orelse return null;
    const sel = rt.selector(delegate_selector) orelse return null;
    const cls = rt.allocate_class(base, delegate_class, 0) orelse return null;
    if (rt.add_method(cls, sel, delegate.didOutput, delegate_types) == 0) {
        rt.dispose_class(cls);
        return null;
    }
    rt.register_class(cls);
    return cls;
}

pub const objc_path = "/usr/lib/libobjc.A.dylib";

/// This Mac's runtime; null off macOS or when a call is missing. The
/// library stays loaded for the life of the process.
pub fn host() ?Runtime {
    if (builtin.os.tag != .macos) return null;
    var lib = std.DynLib.open(objc_path) catch return null;
    return .{
        .class = lib.lookup(@FieldType(Runtime, "class"), "objc_getClass") orelse return null,
        .selector = lib.lookup(@FieldType(Runtime, "selector"), "sel_registerName") orelse return null,
        .msg_send = lib.lookup(*const anyopaque, "objc_msgSend") orelse return null,
        .allocate_class = lib.lookup(
            @FieldType(Runtime, "allocate_class"),
            "objc_allocateClassPair",
        ) orelse return null,
        .add_method = lib.lookup(@FieldType(Runtime, "add_method"), "class_addMethod") orelse return null,
        .register_class = lib.lookup(
            @FieldType(Runtime, "register_class"),
            "objc_registerClassPair",
        ) orelse return null,
        .dispose_class = lib.lookup(@FieldType(Runtime, "dispose_class"), "objc_disposeClassPair") orelse return null,
    };
}

const objc = @This();
const av_delegate = delegate;

var object: u8 = 0;
var nsobject: u8 = 0;
var made_class: u8 = 0;
var registered = false;
var has_nsobject = true;
var add_ok: u8 = 1;
var allocs: u32 = 0;
var disposed: u32 = 0;
var added_imp: ?objc.Imp = null;
var added_types: []const u8 = "";
var last_sel: []const u8 = "";
var last_arg: usize = 0;

fn reset() void {
    registered = false;
    has_nsobject = true;
    add_ok = 1;
    allocs = 0;
    disposed = 0;
    added_imp = null;
}

fn class(name: [*:0]const u8) callconv(.c) Id {
    const text = std.mem.span(name);
    if (std.mem.eql(u8, text, "NSObject")) return if (has_nsobject) &nsobject else null;
    if (std.mem.eql(u8, text, objc.delegate_class)) return if (registered) &made_class else null;
    if (std.mem.eql(u8, text, "Thing")) return &object;
    return null;
}
fn selector(name: [*:0]const u8) callconv(.c) Id {
    return @ptrCast(@constCast(name));
}
fn msgSend(_: Id, sel: Id, arg: usize) callconv(.c) Id {
    last_sel = std.mem.span(@as([*:0]const u8, @ptrCast(sel.?)));
    last_arg = arg;
    return &object;
}
fn allocate(_: Id, _: [*:0]const u8, _: usize) callconv(.c) Id {
    allocs += 1;
    return &made_class;
}
fn addMethod(_: Id, _: Id, imp: objc.Imp, types: [*:0]const u8) callconv(.c) u8 {
    added_imp = imp;
    added_types = std.mem.span(types);
    return add_ok;
}
fn register(_: Id) callconv(.c) void {
    registered = true;
}
fn dispose(_: Id) callconv(.c) void {
    disposed += 1;
}

const test_rt: objc.Runtime = .{
    .class = class,
    .selector = selector,
    .msg_send = @ptrCast(&msgSend),
    .allocate_class = allocate,
    .add_method = addMethod,
    .register_class = register,
    .dispose_class = dispose,
};

test "a typed send passes the selector and argument" {
    try std.testing.expectEqual(@as(Id, &object), objc.send1(test_rt, Id, &object, "objectAtIndex:", @as(usize, 3)));
    try std.testing.expectEqualStrings("objectAtIndex:", last_sel);
    try std.testing.expectEqual(@as(usize, 3), last_arg);
}

test "new is alloc then init, and a missing class is null" {
    try std.testing.expectEqual(@as(Id, &object), objc.new(test_rt, "Thing"));
    try std.testing.expectEqualStrings("init", last_sel);
    try std.testing.expect(objc.new(test_rt, "Missing") == null);
}

test "the delegate class is registered once with didOutput" {
    reset();
    try std.testing.expectEqual(@as(Id, &made_class), objc.delegateClass(test_rt));
    try std.testing.expect(added_imp.? == av_delegate.didOutput);
    try std.testing.expectEqualStrings("v@:@@@", added_types);
    try std.testing.expectEqual(@as(Id, &made_class), objc.delegateClass(test_rt));
    try std.testing.expectEqual(@as(u32, 1), allocs);
}

test "a refused method disposes the class; no NSObject is null" {
    reset();
    add_ok = 0;
    try std.testing.expect(objc.delegateClass(test_rt) == null);
    try std.testing.expectEqual(@as(u32, 1), disposed);
    try std.testing.expect(!registered);
    reset();
    has_nsobject = false;
    try std.testing.expect(objc.delegateClass(test_rt) == null);
    try std.testing.expectEqual(@as(u32, 0), allocs);
}

test "off macOS there is no runtime" {
    if (builtin.os.tag == .macos) return error.SkipZigTest;
    try std.testing.expect(objc.host() == null);
}
