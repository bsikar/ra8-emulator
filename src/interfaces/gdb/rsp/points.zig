//! The remote protocol's breakpoint and watchpoint requests, `Z` to set
//! and `z` to clear, answered against one core's stop machine.
//!
//! `Z0` and `Z1` (software and hardware breaks) are the same thing here:
//! an address execution stops at, kept in the break table. `Z2`, `Z3` and
//! `Z4` are write, read and access watchpoints over `length` bytes, kept
//! in the watch table. The requests are `Ztype,address,length`.
const std = @import("std");

const ra8_session = @import("ra8_session");

const stop_machine = @import("ra8_session").stop_machine;
const watch_table = @import("ra8_session").watch.table;

pub const Error = error{NoSpace};

const request_error = "E00";
const table_full = "E0E";

const Request = struct {
    kind: u8,
    address: u32,
    length: u32,
};

/// The reply to a `Z` or `z` request. A type this stub does not know gets
/// the empty reply so gdb falls back.
pub fn answer(machine: *stop_machine.Machine, request: []const u8, out: []u8) Error![]const u8 {
    if (request.len < 2 or (request[0] != 'Z' and request[0] != 'z')) return copy(out, request_error);
    const parsed = parse(request) orelse return copy(out, request_error);
    const set = request[0] == 'Z';
    return switch (parsed.kind) {
        '0', '1' => if (set) addBreak(machine, parsed, out) else removeBreak(machine, parsed, out),
        '2', '3', '4' => if (set) addWatch(machine, parsed, out) else removeWatch(machine, parsed, out),
        else => out[0..0],
    };
}

fn parse(request: []const u8) ?Request {
    if (request.len < 2) return null;
    var fields = std.mem.splitScalar(u8, request[1..], ',');
    const kind = fields.next() orelse return null;
    const address = fields.next() orelse return null;
    const length = fields.next() orelse return null;
    if (kind.len != 1) return null;
    const end = std.mem.indexOfScalar(u8, length, ';') orelse length.len;
    if (end == length.len and fields.next() != null) return null;
    return .{
        .kind = kind[0],
        .address = parseStrictHex(address) orelse return null,
        .length = parseStrictHex(length[0..end]) orelse return null,
    };
}

fn parseStrictHex(text: []const u8) ?u32 {
    if (text.len == 0) return null;
    for (text) |ch| if (!std.ascii.isHex(ch)) return null;
    return std.fmt.parseInt(u32, text, 16) catch null;
}

/// gdb re-inserts its breaks on every resume, so a second set on the same
/// address is already true and answered OK.
fn addBreak(machine: *stop_machine.Machine, request: Request, out: []u8) Error![]const u8 {
    _ = machine.addBreak(.{ .address = request.address }) catch |err| return switch (err) {
        error.AlreadySet => copy(out, "OK"),
        error.TableFull => copy(out, table_full),
        error.NoSuchBreak => copy(out, request_error),
    };
    return copy(out, "OK");
}

fn removeBreak(machine: *stop_machine.Machine, request: Request, out: []u8) Error![]const u8 {
    const id = machine.breaks.find(request.address) orelse return copy(out, request_error);
    machine.breaks.remove(id) catch return copy(out, request_error);
    return copy(out, "OK");
}

fn addWatch(machine: *stop_machine.Machine, request: Request, out: []u8) Error![]const u8 {
    const span = watch_table.Watch.span(
        request.address,
        request.length,
        kindOf(
            request.kind,
        ),
    ) catch return copy(
        out,
        request_error,
    );
    _ = machine.addWatch(span) catch return copy(out, table_full);
    return copy(out, "OK");
}

fn removeWatch(machine: *stop_machine.Machine, request: Request, out: []u8) Error![]const u8 {
    const span = watch_table.Watch.span(
        request.address,
        request.length,
        kindOf(
            request.kind,
        ),
    ) catch return copy(
        out,
        request_error,
    );
    for (machine.watches.entries()) |slot| {
        if (slot.watch.first != span.first or slot.watch.last != span.last or slot.watch.kind != span.kind) continue;
        machine.watches.remove(slot.id) catch return copy(out, request_error);
        return copy(out, "OK");
    }
    return copy(out, request_error);
}

fn kindOf(kind: u8) watch_table.Kind {
    return switch (kind) {
        '2' => .write,
        '3' => .read,
        else => .access,
    };
}

fn copy(out: []u8, text: []const u8) Error![]const u8 {
    if (text.len > out.len) return Error.NoSpace;
    @memcpy(out[0..text.len], text);
    return out[0..text.len];
}

// Z0 and Z1 both set a break, a second set is already true, and z0 clears it.
test "Z0 and Z1 set breaks and z0 clears them" {
    var machine = stop_machine.Machine{};
    var out: [8]u8 = undefined;
    try std.testing.expectEqualStrings("OK", try answer(&machine, "Z0,22000008,2", &out));
    try std.testing.expectEqualStrings("OK", try answer(&machine, "Z0,22000008,2", &out));
    try std.testing.expectEqualStrings("OK", try answer(&machine, "Z1,22000010,2", &out));
    try std.testing.expectEqual(@as(usize, 2), machine.breaks.entries().len);
    try std.testing.expect(machine.breaks.find(0x2200_0008) != null);
    try std.testing.expectEqualStrings("OK", try answer(&machine, "z0,22000008,2", &out));
    try std.testing.expect(machine.breaks.find(0x2200_0008) == null);
    try std.testing.expectEqualStrings("E00", try answer(&machine, "z0,22000008,2", &out));
}

// Z2, Z3 and Z4 are write, read and access watches over the length given.
test "Z2, Z3 and Z4 set watches of the right kind and span" {
    var machine = stop_machine.Machine{};
    var out: [8]u8 = undefined;
    try std.testing.expectEqualStrings("OK", try answer(&machine, "Z2,22000054,4", &out));
    try std.testing.expectEqualStrings("OK", try answer(&machine, "Z3,22000060,1", &out));
    try std.testing.expectEqualStrings("OK", try answer(&machine, "Z4,22000070,2", &out));
    const set = machine.watches.entries();
    try std.testing.expectEqual(@as(usize, 3), set.len);
    try std.testing.expectEqual(ra8_session.watch.table.Kind.write, set[0].watch.kind);
    try std.testing.expectEqual(@as(u32, 0x2200_0057), set[0].watch.last);
    try std.testing.expectEqual(ra8_session.watch.table.Kind.read, set[1].watch.kind);
    try std.testing.expectEqual(ra8_session.watch.table.Kind.access, set[2].watch.kind);
}

// z2 only clears the watch with the same address, length and kind.
test "z2 clears the matching watch and nothing else" {
    var machine = stop_machine.Machine{};
    var out: [8]u8 = undefined;
    _ = try answer(&machine, "Z2,22000054,4", &out);
    _ = try answer(&machine, "Z3,22000054,4", &out);
    try std.testing.expectEqualStrings("E00", try answer(&machine, "z2,22000054,2", &out));
    try std.testing.expectEqualStrings("OK", try answer(&machine, "z2,22000054,4", &out));
    const left = machine.watches.entries();
    try std.testing.expectEqual(@as(usize, 1), left.len);
    try std.testing.expectEqual(ra8_session.watch.table.Kind.read, left[0].watch.kind);
}

// An unknown type is unsupported; a malformed request or empty span is an error.
test "unknown types, bad requests and empty watches" {
    var machine = stop_machine.Machine{};
    var out: [8]u8 = undefined;
    try std.testing.expectEqualStrings("", try answer(&machine, "Z9,22000000,2", &out));
    try std.testing.expectEqualStrings("E00", try answer(&machine, "Z0,2200zz00,2", &out));
    try std.testing.expectEqualStrings("E00", try answer(&machine, "Z0,22000000", &out));
    try std.testing.expectEqualStrings("E00", try answer(&machine, "Z2,22000000,0", &out));
    try std.testing.expectEqualStrings("OK", try answer(&machine, "Z0,22000000,2;X1,0", &out));
}

test "Z/z rejects non-Z prefix, non-hex signs/underscores, and trailing comma garbage" {
    var machine = ra8_session.stop_machine.Machine{};
    var out: [32]u8 = undefined;
    try std.testing.expectEqualStrings("E00", try answer(&machine, "X0,1000,2", &out));
    try std.testing.expectEqualStrings("E00", try answer(&machine, "Z0,+1000,2", &out));
    try std.testing.expectEqualStrings("E00", try answer(&machine, "Z0,1_000,2", &out));
    try std.testing.expectEqualStrings("E00", try answer(&machine, "Z0,1000,+2", &out));
    try std.testing.expectEqualStrings("E00", try answer(&machine, "Z0,1000,2,extra", &out));
    try std.testing.expectEqualStrings("OK", try answer(&machine, "Z0,1000,2;X4,deadbeef", &out));
    try std.testing.expect(machine.breaks.find(0x1000) != null);
}
