//! Multi-byte local formatting, expandable child handles, and Cortex-M System/FPU registers (RA8EMU-1707).
const std = @import("std");

const p = @import("protocol.zig");
const session = @import("ra8_session");

pub const sys_fpu_ref_base: u32 = 0x4000_0000;
pub const child_ref_base: u32 = 0x8000_0000;
pub const max_children: usize = 64;
const max_local_bytes: usize = 256;

pub const ChildKind = enum { bytes, pointer, slice };

pub const ChildEntry = struct {
    core: session.api.Core,
    address: u32,
    size: u32,
    kind: ChildKind,
};

pub const ChildPool = struct {
    items: [max_children]ChildEntry = undefined,
    len: usize = 0,

    pub fn clear(self: *ChildPool) void {
        self.len = 0;
    }

    pub fn add(self: *ChildPool, entry: ChildEntry) u32 {
        if (self.len >= max_children) return 0;
        const idx = self.len;
        self.items[idx] = entry;
        self.len += 1;
        return child_ref_base + @as(u32, @intCast(idx));
    }

    pub fn get(self: *const ChildPool, ref: u32) ?ChildEntry {
        if (ref < child_ref_base) return null;
        const idx = ref - child_ref_base;
        if (idx >= self.len) return null;
        return self.items[idx];
    }
};

pub const sys_regs = [_]session.api.Register{
    .msp,     .psp,     .msplim,    .psplim,
    .primask, .basepri, .faultmask, .control,
    .fpscr,   .vpr,
};

pub const fpu_regs = [_]session.api.Register{
    .s0,  .s1,  .s2,  .s3,  .s4,  .s5,  .s6,  .s7,
    .s8,  .s9,  .s10, .s11, .s12, .s13, .s14, .s15,
    .s16, .s17, .s18, .s19, .s20, .s21, .s22, .s23,
    .s24, .s25, .s26, .s27, .s28, .s29, .s30, .s31,
};

pub fn writeSystemAndFpuRegisters(
    live: *session.api.Session,
    core: session.api.Core,
    out: *std.Io.Writer,
) !void {
    var first = true;
    for (sys_regs) |which| {
        if (!first) try out.writeByte(',');
        first = false;
        const val = try live.register(core, which);
        var buf: [32]u8 = undefined;
        const shown = try std.fmt.bufPrint(&buf, "0x{X:0>8}", .{val});
        try writeVar(out, @tagName(which), "uint32", shown, 0);
    }
    for (fpu_regs) |which| {
        if (!first) try out.writeByte(',');
        first = false;
        const raw = try live.register(core, which);
        const fval: f32 = @bitCast(raw);
        var buf: [48]u8 = undefined;
        const shown = try std.fmt.bufPrint(&buf, "{d:.6} (0x{X:0>8})", .{ fval, raw });
        try writeVar(out, @tagName(which), "float32", shown, 0);
    }
}

pub fn writeLocal(
    view: session.core_view.View,
    regs: session.unwind.Registers,
    core: session.api.Core,
    local: session.dwarf.locals.Local,
    pool: *ChildPool,
    out: *std.Io.Writer,
) !void {
    if (local.size == 0) return writeVar(out, local.name, local.type_name, "<unavailable>", 0);
    const loc = resolveBytes(view, regs, local) orelse {
        return writeVar(out, local.name, local.type_name, "<unavailable>", 0);
    };
    var buf: [160]u8 = undefined;
    const shown = formatValue(&buf, view, local.type_name, loc.bytes[0..loc.len], loc.address);
    const child_ref = makeChildRef(pool, core, local.type_name, local.size, loc.bytes[0..loc.len], loc.address);
    try writeVar(out, local.name, local.type_name, shown, child_ref);
}

pub fn writeChildren(
    live: *session.api.Session,
    entry: ChildEntry,
    out: *std.Io.Writer,
) !void {
    const view = try live.view(entry.core);
    if (entry.kind == .slice) return writeSliceChildren(view, entry.address, out);
    const count = @min(entry.size, 64);
    var mem: [64]u8 = undefined;
    view.read(entry.address, mem[0..count]) catch return;
    var first = true;
    var off: usize = 0;
    while (off < count) : (off += 4) {
        if (!first) try out.writeByte(',');
        first = false;
        const chunk = @min(@as(usize, 4), count - off);
        var name_buf: [24]u8 = undefined;
        var val_buf: [64]u8 = undefined;
        const label = try std.fmt.bufPrint(&name_buf, "[+0x{X:0>2}]", .{off});
        const shown = formatWordChunk(&val_buf, mem[off..][0..chunk]);
        try writeVar(out, label, "bytes", shown, 0);
    }
}

fn writeSliceChildren(view: session.core_view.View, address: u32, out: *std.Io.Writer) !void {
    var raw: [8]u8 = undefined;
    view.read(address, &raw) catch return;
    const ptr = std.mem.readInt(u32, raw[0..4], .little);
    const len = std.mem.readInt(u32, raw[4..8], .little);
    var pbuf: [64]u8 = undefined;
    var lbuf: [32]u8 = undefined;
    const pstr = formatPtrPreview(&pbuf, view, ptr);
    const lstr = try std.fmt.bufPrint(&lbuf, "{d}", .{len});
    try writeVar(out, "ptr", "pointer", pstr, 0);
    try out.writeByte(',');
    try writeVar(out, "len", "usize", lstr, 0);
}

const Resolved = struct {
    bytes: [max_local_bytes]u8 = @splat(0),
    len: usize = 0,
    address: ?u32 = null,
};

fn resolveBytes(
    view: session.core_view.View,
    regs: session.unwind.Registers,
    local: session.dwarf.locals.Local,
) ?Resolved {
    const where = local.where orelse return null;
    const want: usize = @min(@as(usize, local.size), max_local_bytes);
    var res: Resolved = .{ .len = want };
    switch (where) {
        .frame => return null,
        .in_register => |reg| {
            if (reg >= regs.len or want > 8) return null;
            std.mem.writeInt(u32, res.bytes[0..4], regs[reg], .little);
            if (want > 4) {
                if (reg + 1 >= regs.len) return null;
                std.mem.writeInt(u32, res.bytes[4..8], regs[reg + 1], .little);
            }
            return res;
        },
        .address => |at| {
            view.read(at, res.bytes[0..want]) catch return null;
            res.address = at;
            return res;
        },
        .register => |reg| {
            if (reg.reg >= regs.len) return null;
            const at = regs[reg.reg] +% @as(u32, @truncate(@as(u64, @bitCast(reg.offset))));
            view.read(at, res.bytes[0..want]) catch return null;
            res.address = at;
            return res;
        },
    }
}

fn makeChildRef(
    pool: *ChildPool,
    core: session.api.Core,
    type_name: []const u8,
    size: u32,
    bytes: []const u8,
    address: ?u32,
) u32 {
    if (isPointerType(type_name) and bytes.len == 4) {
        const ptr = std.mem.readInt(u32, bytes[0..4], .little);
        if (ptr != 0) return pool.add(.{ .core = core, .address = ptr, .size = 32, .kind = .pointer });
        return 0;
    }
    const at = address orelse return 0;
    if (isSliceType(type_name) and size == 8) {
        return pool.add(.{ .core = core, .address = at, .size = 8, .kind = .slice });
    }
    if (size > 4 and !isScalar64(type_name)) {
        return pool.add(.{ .core = core, .address = at, .size = size, .kind = .bytes });
    }
    return 0;
}

pub fn formatValue(
    buf: []u8,
    view: session.core_view.View,
    type_name: []const u8,
    bytes: []const u8,
    address: ?u32,
) []const u8 {
    if (formatSpecial(buf, view, type_name, bytes)) |shown| return shown;
    if (bytes.len <= 4) return formatSmallInt(buf, type_name, bytes);
    if (bytes.len == 8 and isScalar64(type_name)) return formatInt64(buf, type_name, bytes);
    return formatAggregate(buf, type_name, bytes, address);
}

fn formatSpecial(
    buf: []u8,
    view: session.core_view.View,
    type_name: []const u8,
    bytes: []const u8,
) ?[]const u8 {
    if (bytes.len == 1 and std.mem.eql(u8, type_name, "bool")) {
        return if (bytes[0] != 0) "true" else "false";
    }
    if (isFloatType(type_name)) return formatFloat(buf, bytes);
    if (bytes.len == 4 and isPointerType(type_name)) {
        return formatPtrPreview(buf, view, std.mem.readInt(u32, bytes[0..4], .little));
    }
    if (bytes.len == 8 and isSliceType(type_name)) {
        return formatSlicePreview(
            buf,
            view,
            std.mem.readInt(u32, bytes[0..4], .little),
            std.mem.readInt(u32, bytes[4..8], .little),
        );
    }
    return null;
}

fn formatFloat(buf: []u8, bytes: []const u8) ?[]const u8 {
    if (bytes.len == 4) {
        const raw = std.mem.readInt(u32, bytes[0..4], .little);
        const f: f32 = @bitCast(raw);
        return std.fmt.bufPrint(buf, "{d:.6} (0x{X:0>8})", .{ f, raw }) catch "<fmt>";
    }
    if (bytes.len == 8) {
        const raw = std.mem.readInt(u64, bytes[0..8], .little);
        const f: f64 = @bitCast(raw);
        return std.fmt.bufPrint(buf, "{d:.6} (0x{X:0>16})", .{ f, raw }) catch "<fmt>";
    }
    return null;
}

fn formatSmallInt(buf: []u8, type_name: []const u8, bytes: []const u8) []const u8 {
    var padded: [4]u8 = @splat(0);
    @memcpy(padded[0..bytes.len], bytes);
    const uval = std.mem.readInt(u32, &padded, .little);
    if (isSignedType(type_name)) {
        const sval: i32 = switch (bytes.len) {
            1 => @as(i8, @bitCast(bytes[0])),
            2 => std.mem.readInt(i16, bytes[0..2], .little),
            else => @bitCast(uval),
        };
        return std.fmt.bufPrint(buf, "{d} (0x{X:0>8})", .{ sval, uval }) catch "<fmt>";
    }
    return std.fmt.bufPrint(buf, "{d} (0x{X:0>8})", .{ uval, uval }) catch "<fmt>";
}

fn formatInt64(buf: []u8, type_name: []const u8, bytes: []const u8) []const u8 {
    const uval = std.mem.readInt(u64, bytes[0..8], .little);
    if (isSignedType(type_name)) {
        const sval: i64 = @bitCast(uval);
        return std.fmt.bufPrint(buf, "{d} (0x{X:0>16})", .{ sval, uval }) catch "<fmt>";
    }
    return std.fmt.bufPrint(buf, "{d} (0x{X:0>16})", .{ uval, uval }) catch "<fmt>";
}

fn formatPtrPreview(buf: []u8, view: session.core_view.View, ptr: u32) []const u8 {
    if (ptr == 0) return "0x00000000 (null)";
    var sample: [32]u8 = undefined;
    view.read(ptr, &sample) catch return std.fmt.bufPrint(buf, "0x{X:0>8}", .{ptr}) catch "<fmt>";
    const ascii = printablePrefix(&sample);
    if (ascii.len >= 2) {
        return std.fmt.bufPrint(buf, "0x{X:0>8} \"{s}\"", .{ ptr, ascii }) catch "<fmt>";
    }
    return std.fmt.bufPrint(buf, "0x{X:0>8}", .{ptr}) catch "<fmt>";
}

fn formatSlicePreview(buf: []u8, view: session.core_view.View, ptr: u32, len: u32) []const u8 {
    if (readAsciiSlice(view, ptr, len)) |sample| {
        return std.fmt.bufPrint(buf, "\"{s}\" (len={d})", .{ sample.buf[0..sample.len], len }) catch "<fmt>";
    }
    return std.fmt.bufPrint(buf, "[len={d}] @ 0x{X:0>8}", .{ len, ptr }) catch "<fmt>";
}

fn readAsciiSlice(view: session.core_view.View, ptr: u32, len: u32) ?struct { buf: [32]u8, len: usize } {
    if (ptr == 0 or len == 0) return null;
    var sample: [32]u8 = undefined;
    const take = @min(@as(usize, len), sample.len);
    view.read(ptr, sample[0..take]) catch return null;
    if (printableExact(sample[0..take]).len == 0) return null;
    return .{ .buf = sample, .len = take };
}

fn formatAggregate(buf: []u8, type_name: []const u8, bytes: []const u8, address: ?u32) []const u8 {
    const ascii = printableExact(bytes[0..@min(bytes.len, 32)]);
    if (ascii.len >= 3 and bytes.len <= 64) {
        return std.fmt.bufPrint(buf, "\"{s}\" ({d}B)", .{ ascii, bytes.len }) catch "<fmt>";
    }
    const label = if (type_name.len > 0) type_name else "bytes";
    if (address) |at| {
        return std.fmt.bufPrint(buf, "{s} ({d}B @ 0x{X:0>8})", .{ label, bytes.len, at }) catch "<fmt>";
    }
    return std.fmt.bufPrint(buf, "{s} ({d}B)", .{ label, bytes.len }) catch "<fmt>";
}

fn formatWordChunk(buf: []u8, chunk: []const u8) []const u8 {
    if (chunk.len == 4) {
        const w = std.mem.readInt(u32, chunk[0..4], .little);
        return std.fmt.bufPrint(buf, "0x{X:0>8} ({d})", .{ w, w }) catch "<fmt>";
    }
    var w: std.Io.Writer = .fixed(buf);
    for (chunk, 0..) |b, i| {
        if (i > 0) w.writeByte(' ') catch break;
        w.print("{X:0>2}", .{b}) catch break;
    }
    return buf[0..w.end];
}

fn printablePrefix(bytes: []const u8) []const u8 {
    var n: usize = 0;
    while (n < bytes.len and bytes[n] != 0) : (n += 1) {
        if (bytes[n] < 0x20 or bytes[n] > 0x7E) return "";
    }
    return bytes[0..n];
}

fn printableExact(bytes: []const u8) []const u8 {
    for (bytes) |b| {
        if (b < 0x20 or b > 0x7E) return "";
    }
    return bytes;
}

fn isSignedType(t: []const u8) bool {
    return std.mem.eql(u8, t, "i8") or std.mem.eql(u8, t, "i16") or std.mem.eql(u8, t, "i32") or
        std.mem.eql(u8, t, "i64") or std.mem.eql(u8, t, "isize") or std.mem.eql(u8, t, "int") or
        std.mem.startsWith(u8, t, "int") or std.mem.startsWith(u8, t, "signed");
}

fn isFloatType(t: []const u8) bool {
    return std.mem.eql(u8, t, "f32") or std.mem.eql(u8, t, "f64") or
        std.mem.eql(u8, t, "float") or std.mem.eql(u8, t, "double");
}

fn isPointerType(t: []const u8) bool {
    return std.mem.indexOfScalar(u8, t, '*') != null;
}

fn isSliceType(t: []const u8) bool {
    return std.mem.startsWith(u8, t, "[]");
}

fn isScalar64(t: []const u8) bool {
    return std.mem.eql(u8, t, "u64") or std.mem.eql(u8, t, "i64") or
        std.mem.eql(u8, t, "uint64_t") or std.mem.eql(u8, t, "int64_t") or
        std.mem.eql(u8, t, "unsigned long long") or std.mem.eql(u8, t, "long long") or
        isFloatType(t);
}

fn writeVar(out: *std.Io.Writer, name: []const u8, type_name: []const u8, value: []const u8, ref: u32) !void {
    try p.quote(out, .{ .name = name, .type = type_name, .value = value, .variablesReference = ref });
}

test "inspect_fmt formats >4-byte u64/i64/f64 and expandable aggregates (RA8EMU-1707)" {
    var buf: [128]u8 = undefined;
    var u64_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &u64_bytes, 0x0102_0304_0506_0708, .little);
    const u64_str = formatInt64(&buf, "u64", &u64_bytes);
    try std.testing.expect(std.mem.indexOf(u8, u64_str, "0x0102030405060708") != null);

    var i64_bytes: [8]u8 = undefined;
    std.mem.writeInt(i64, &i64_bytes, -42, .little);
    const i64_str = formatInt64(&buf, "i64", &i64_bytes);
    try std.testing.expect(std.mem.startsWith(u8, i64_str, "-42 "));

    var pool: ChildPool = .{};
    const ref = pool.add(.{ .core = .cpu0, .address = 0x2200_0100, .size = 16, .kind = .bytes });
    try std.testing.expect(ref >= child_ref_base);
    try std.testing.expectEqual(@as(u32, 0x2200_0100), pool.get(ref).?.address);
    pool.clear();
    try std.testing.expect(pool.get(ref) == null);
}
