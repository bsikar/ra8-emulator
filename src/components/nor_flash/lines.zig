//! The NOR part's two faces toward the chip: the command engine's contract
//! (periph/xspi/nor.zig) and the store's mapped window
//! (core/cpu/memory/mapped.zig).
const std = @import("std");

const Flash = @import("flash.zig").Flash;
const mapped = @import("ra8_chip").core.cpu.mapped;
const part = @import("flash.zig").part;
const xspi_nor = @import("ra8_chip").periph.xspi.nor;

pub fn nor(flash: *Flash) xspi_nor.Nor {
    return .{ .context = flash, .vtable = &nor_vtable, .page_len = part.page_len };
}

pub fn window(flash: *Flash) mapped.Mapped {
    return .{ .context = flash, .vtable = &window_vtable };
}

const nor_vtable: xspi_nor.Nor.VTable = .{
    .capacityFn = capacity,
    .jedecWordFn = jedecWord,
    .byteFn = byte,
    .programFn = program,
    .eraseFn = erase,
};

const window_vtable: mapped.Mapped.VTable = .{
    .resizeFn = resize,
    .readFn = read,
    .writeFn = write,
    .rawWriteFn = rawWrite,
};

fn of(context: *anyopaque) *Flash {
    return @ptrCast(@alignCast(context));
}

fn ofConst(context: *const anyopaque) *const Flash {
    return @ptrCast(@alignCast(context));
}

fn capacity(context: *const anyopaque) u32 {
    return ofConst(context).capacity;
}

fn jedecWord(context: *const anyopaque) u24 {
    return ofConst(context).jedecWord();
}

fn byte(context: *const anyopaque, address: u32) u8 {
    return ofConst(context).byte(address);
}

fn program(context: *anyopaque, address: u32, value: u8) bool {
    of(context).program(address, value) catch return false;
    return true;
}

fn erase(context: *anyopaque, address: u32) void {
    of(context).erase(address);
}

fn rawWrite(context: *anyopaque, address: u32, bytes: []const u8) void {
    of(context).rawWrite(address, bytes);
}

fn resize(context: *anyopaque, size: u32) mapped.Error!void {
    of(context).resize(size) catch return error.OutOfMemory;
}

fn read(context: *const anyopaque, address: u32, into: []u8) bool {
    return ofConst(context).readMapped(address, into);
}

fn write(context: *anyopaque, address: u32, bytes: []const u8) mapped.Error!bool {
    return of(context).writeMapped(address, bytes) catch error.OutOfMemory;
}

test "nor vtable exposes capacity, JEDEC id, byte program, and sector erase" {
    var flash = Flash.init(std.testing.allocator);
    defer flash.deinit();

    const iface = nor(&flash);
    try std.testing.expectEqual(flash.capacity, iface.capacity());
    try std.testing.expectEqual(flash.jedecWord(), iface.jedecWord());
    try std.testing.expectEqual(@as(u8, 0xFF), iface.byte(0x100));

    try std.testing.expect(iface.program(0x100, 0x5A));
    try std.testing.expectEqual(@as(u8, 0x5A), iface.byte(0x100));

    iface.erase(0x100);
    try std.testing.expectEqual(@as(u8, 0xFF), iface.byte(0x100));
}

test "window vtable supports resize, rawWrite, mapped write/read, and out-of-range refusal" {
    var flash = Flash.init(std.testing.allocator);
    defer flash.deinit();

    const win = window(&flash);
    try win.resize(64 * 1024);
    try std.testing.expectEqual(@as(u32, 64 * 1024), flash.capacity);

    win.rawWrite(0x20, &.{ 0xDE, 0xAD, 0xBE, 0xEF });
    var buf: [4]u8 = undefined;
    try std.testing.expect(win.read(0x20, &buf));
    try std.testing.expectEqualSlices(u8, &.{ 0xDE, 0xAD, 0xBE, 0xEF }, &buf);

    try std.testing.expect(try win.write(0x40, &.{ 0x11, 0x22 }));
    var two: [2]u8 = undefined;
    try std.testing.expect(win.read(0x40, &two));
    try std.testing.expectEqualSlices(u8, &.{ 0x11, 0x22 }, &two);

    // Out-of-range read returns false cleanly.
    try std.testing.expect(!win.read(64 * 1024, &two));
}
