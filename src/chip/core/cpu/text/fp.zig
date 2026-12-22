//! Armv8-M floating-point instruction text printers.
const Instr = @import("../instr.zig").Instr;
const text = @import("text.zig");

const v81m = @import("test_v81m.zig");

fn freg(out: *text.Text, r: u5, d: bool) void {
    out.put("{s}{d}", .{ if (d) "d" else "s", r });
}
fn reg(lo: u5, ext: u5, d: bool) u5 {
    return if (d) ext << 4 | lo else lo << 1 | ext;
}
fn fpRd(i: Instr, d: bool) u5 {
    return reg(@intCast(i.hw2 >> 12 & 0xF), @intCast(i.hw1 >> 6 & 1), d);
}
fn fpRn(i: Instr, d: bool) u5 {
    return reg(@intCast(i.hw1 & 0xF), @intCast(i.hw2 >> 7 & 1), d);
}
fn fpRm(i: Instr, d: bool) u5 {
    return reg(@intCast(i.hw2 & 0xF), @intCast(i.hw2 >> 5 & 1), d);
}
fn wide(i: Instr) bool {
    return i.hw2 & 0x0F10 != 0x0900 and i.hw2 >> 8 & 1 == 1;
}
fn fmt(d: bool) []const u8 {
    return if (d) ".f64" else ".f32";
}
fn fmtOf(i: Instr, d: bool) []const u8 {
    return if (i.hw2 & 0x0F10 == 0x0900) ".f16" else fmt(d);
}

pub fn arith(i: Instr, o: *text.Text) void {
    const k: u3 = @intCast((i.hw1 >> 5 & 4) | (i.hw1 >> 4 & 3));
    const neg = i.hw2 >> 6 & 1 == 1;
    const m: []const u8 = switch (k) {
        0 => if (neg) "vmls" else "vmla",
        1 => if (neg) "vnmla" else "vnmls",
        2 => if (neg) "vnmul" else "vmul",
        3 => if (neg) "vsub" else "vadd",
        4 => "vdiv",
        5 => if (neg) "vfnma" else "vfnms",
        6 => if (neg) "vfms" else "vfma",
        else => unreachable,
    };
    const d = wide(i);
    const rd = fpRd(i, d);
    o.put("{s}{s} ", .{ m, fmtOf(i, d) });
    freg(o, rd, d);
    o.put(", ", .{});
    if (k < 2 or k >= 5) {
        freg(o, rd, d);
        o.put(", ", .{});
    }
    freg(o, fpRn(i, d), d);
    o.put(", ", .{});
    freg(o, fpRm(i, d), d);
}
fn halfValue(bits: u16) f32 {
    const sign: u32 = @as(u32, bits >> 15) << 31;
    var exp: i32 = @intCast(bits >> 10 & 0x1F);
    var frac: u32 = bits & 0x03FF;
    if (exp == 0 and frac != 0) {
        exp = -14;
        while (frac & 0x400 == 0) {
            frac <<= 1;
            exp -= 1;
        }
        frac &= 0x3FF;
        exp += 127;
    } else if (exp == 0) {
        exp = 0;
    } else if (exp == 31) {
        exp = 255;
    } else {
        exp += 112;
    }
    const raw = sign | @as(u32, @intCast(exp)) << 23 | frac << 13;
    return @bitCast(raw);
}
pub fn unary(i: Instr, o: *text.Text) void {
    const op: u4 = @truncate(i.hw1);
    const d = wide(i);
    if (i.hw2 & 0x00F0 == 0) {
        unaryImmediate(i, o, d);
        return;
    }
    const m: []const u8 = switch (op) {
        0 => if (i.hw2 & 0xC0 == 0xC0) "vabs" else "vmov",
        1 => if (i.hw2 & 0xC0 == 0xC0) "vsqrt" else "vneg",
        else => "vmov",
    };
    o.put("{s}{s} ", .{ m, fmtOf(i, d) });
    freg(o, fpRd(i, d), d);
    o.put(", ", .{});
    freg(o, fpRm(i, d), d);
}

fn unaryImmediate(i: Instr, o: *text.Text, d: bool) void {
    o.put("vmov{s} ", .{fmtOf(i, d)});
    freg(o, fpRd(i, d), d);
    const imm8: u8 = @intCast((i.hw1 & 0xF) << 4 | (i.hw2 & 0xF));
    const sign: u64 = imm8 >> 7;
    const b: u64 = imm8 >> 6 & 1;
    const half = i.hw2 & 0x0F10 == 0x0900;
    const ebits: u6 = if (d) 11 else if (half) 5 else 8;
    const fbits: u6 = if (d) 52 else if (half) 10 else 23;
    const repeated: u64 = if (b == 1) (@as(u64, 1) << (ebits - 3)) - 1 else 0;
    const exp = (b ^ 1) << (ebits - 1) | repeated << 2 | (imm8 >> 4 & 3);
    const frac = @as(u64, imm8 & 0xF) << (fbits - 4);
    if (d) {
        const value: f64 = @bitCast(sign << 63 | exp << 52 | frac);
        putImmFloat(o, value);
    } else if (half) {
        const raw: u16 = @intCast(sign << 15 | exp << 10 | frac);
        putImmFloat(o, halfValue(raw));
    } else {
        const bits = sign << 31 | exp << 23 | frac;
        const value: f32 = @bitCast(@as(u32, @truncate(bits)));
        putImmFloat(o, value);
    }
}

fn putImmFloat(o: *text.Text, value: anytype) void {
    if (@trunc(value) == value) o.put(", #{d}.0", .{value}) else o.put(", #{d}", .{value});
}
pub fn system(i: Instr, o: *text.Text) void {
    if (i.hw2 & 0x0FFF == 0x0A10) {
        const id: u4 = @truncate(i.hw1);
        const rt = i.hw2 >> 12;
        const load = i.hw1 >> 4 & 1 == 1;
        const names = [_][]const u8{
            "",
            "fpscr",
            "fpscr_nzcvqc",
            "",
            "",
            "",
            "",
            "",
            "",
            "",
            "",
            "",
            "vpr",
            "p0",
            "fpcxt_ns",
            "fpcxt_s",
        };
        if (load and rt == 15 and id == 1) {
            o.put("vmrs apsr_nzcv, fpscr", .{});
        } else if (load) {
            o.put("vmrs {s}, {s}", .{ text.names[rt], names[id] });
        } else {
            o.put("vmsr {s}, {s}", .{ names[id], text.names[rt] });
        }
        return;
    }
    const d = wide(i);
    const zero = i.hw1 & 1 == 1;
    o.put("vcmp{s}{s} ", .{ if (i.hw2 >> 7 & 1 == 1) "e" else "", fmtOf(i, d) });
    freg(o, fpRd(i, d), d);
    o.put(", ", .{});
    if (zero) o.put("#0.0", .{}) else freg(o, fpRm(i, d), d);
}
pub fn convert(i: Instr, o: *text.Text) void {
    const k: u4 = @truncate(i.hw1);
    const sz = i.hw2 >> 8 & 1 == 1;
    switch (k) {
        7 => convertPrecision(i, o, sz),
        8, 12, 13 => convertInt(i, o, k, sz),
        10, 11, 14, 15 => convertFixed(i, o, k, sz),
        2, 3 => convertHalf(i, o, k, sz),
        else => {},
    }
}

fn convertPrecision(i: Instr, o: *text.Text, sz: bool) void {
    o.put("vcvt{s}{s} ", .{ fmt(!sz), fmt(sz) });
    freg(o, fpRd(i, !sz), !sz);
    o.put(", ", .{});
    freg(o, fpRm(i, sz), sz);
}

fn convertInt(i: Instr, o: *text.Text, k: u4, sz: bool) void {
    if (k == 8) {
        o.put("vcvt{s}.{s} ", .{ fmt(sz), if (i.hw2 >> 7 & 1 == 1) "s32" else "u32" });
        freg(o, fpRd(i, sz), sz);
        o.put(", ", .{});
        freg(o, fpRm(i, false), false);
        return;
    }
    o.put("{s}.{s}{s} ", .{ if (i.hw2 >> 7 & 1 == 1) "vcvt" else "vcvtr", if (k == 12) "u32" else "s32", fmt(sz) });
    freg(o, fpRd(i, false), false);
    o.put(", ", .{});
    freg(o, fpRm(i, sz), sz);
}

fn convertFixed(i: Instr, o: *text.Text, k: u4, sz: bool) void {
    const dest = fpRd(i, sz);
    const width: u6 = if (i.hw2 >> 7 & 1 == 1) 32 else 16;
    const imm5: u6 = @intCast((i.hw2 & 0xF) << 1 | (i.hw2 >> 5 & 1));
    const fbits = width - imm5;
    const sign = if (i.hw1 & 1 == 1) "u" else "s";
    const bits = if (width == 16) "16" else "32";
    if (k == 14 or k == 15) {
        o.put("vcvt.{s}{s}{s} ", .{ sign, bits, fmt(sz) });
    } else {
        o.put("vcvt{s}.{s}{s} ", .{ fmt(sz), sign, bits });
    }
    freg(o, dest, sz);
    o.put(", ", .{});
    freg(o, dest, sz);
    o.put(", #{d}", .{fbits});
}

fn convertHalf(i: Instr, o: *text.Text, k: u4, sz: bool) void {
    const op = if (i.hw2 >> 7 & 1 == 1) "vcvtt" else "vcvtb";
    if (k == 2) {
        o.put("{s}{s}.f16 ", .{ op, fmt(sz) });
        freg(o, fpRd(i, sz), sz);
        o.put(", ", .{});
        freg(o, fpRm(i, false), false);
        return;
    }
    o.put("{s}.f16.f{d} ", .{ op, if (sz) @as(u8, 64) else 32 });
    freg(o, fpRd(i, false), false);
    o.put(", ", .{});
    freg(o, fpRm(i, sz), sz);
}
pub fn directed(i: Instr, o: *text.Text) void {
    const h = i.hw1;
    const d = wide(i);
    const is_sel = h & 0xFF80 == 0xFE00;
    const maxmin = h & 0xFFB0 == 0xFE80;
    if (is_sel) {
        const cc = [_][]const u8{ "eq", "vs", "ge", "gt" };
        o.put("vsel{s}{s} ", .{ cc[(h >> 4) & 3], fmtOf(i, d) });
    } else if (maxmin) {
        o.put("{s}{s} ", .{ if (i.hw2 >> 6 & 1 == 1) "vminnm" else "vmaxnm", fmtOf(i, d) });
    } else if (h & 0xFFBC == 0xFEBC) {
        const round = [_][]const u8{ "a", "n", "p", "m" };
        o.put("vcvt{s}.{s}{s} ", .{ round[h & 3], if (i.hw2 >> 7 & 1 == 1) "s32" else "u32", fmtOf(i, d) });
    } else if (h & 0xFFBF == 0xEEB6) {
        o.put("{s}{s} ", .{ if (i.hw2 >> 7 & 1 == 1) "vrintr" else "vrintz", fmtOf(i, d) });
    } else if (h & 0xFFBF == 0xEEB7) {
        o.put("vrintx{s} ", .{fmtOf(i, d)});
    } else {
        const round = [_][]const u8{ "a", "n", "p", "m" };
        o.put("vrint{s}{s} ", .{ round[h & 3], fmtOf(i, d) });
    }
    freg(o, fpRd(i, if (h & 0xFFBC == 0xFEBC) false else d), if (h & 0xFFBC == 0xFEBC) false else d);
    o.put(", ", .{});
    if (is_sel or maxmin) {
        freg(o, fpRn(i, d), d);
        o.put(", ", .{});
    }
    freg(o, fpRm(i, d), d);
}
pub fn move(i: Instr, o: *text.Text) void {
    const core = i.hw1 & 0xFFE0 == 0xEE00;
    const to = i.hw1 >> 4 & 1 == 1;
    if (core) {
        const r = text.names[i.hw2 >> 12];
        const f: u5 = @intCast((i.hw1 & 0xF) << 1 | (i.hw2 >> 7 & 1));
        if (to) {
            o.put("vmov {s}, ", .{r});
            freg(o, f, false);
        } else {
            o.put("vmov ", .{});
            freg(o, f, false);
            o.put(", {s}", .{r});
        }
        return;
    }
    const d = wide(i);
    const r = text.names[i.hw2 >> 12];
    const r2 = text.names[i.hw1 & 0xF];
    const f = fpRm(i, d);
    if (to) {
        o.put("vmov {s}, {s}, ", .{ r, r2 });
        freg(o, f, d);
        if (!d) {
            o.put(", ", .{});
            freg(o, f + 1, false);
        }
    } else {
        o.put("vmov ", .{});
        freg(o, f, d);
        if (!d) {
            o.put(", ", .{});
            freg(o, f + 1, false);
        }
        o.put(", {s}, {s}", .{ r, r2 });
    }
}
pub fn mem(i: Instr, o: *text.Text) void {
    const p = i.hw1 >> 8 & 1 == 1;
    const u = i.hw1 >> 7 & 1 == 1;
    const w = i.hw1 >> 5 & 1 == 1;
    const load = i.hw1 >> 4 & 1 == 1;
    const rn_index: u4 = @truncate(i.hw1);
    const rn = text.names[rn_index];
    const half = i.hw2 & 0x0F00 == 0x0900;
    const d = !half and i.hw2 >> 8 & 1 == 1;
    const rd = fpRd(i, d);
    if (i.hw2 & 0x0F80 == 0x0F80) {
        memSystem(i, o, load, rn);
    } else if (p and !w) {
        o.put("{s}{s} ", .{ if (load) "vldr" else "vstr", if (half) ".16" else fmt(d) });
        freg(o, rd, d);
        o.put(", [{s}", .{rn});
    } else {
        memMultiple(i, o, rn_index, rn, rd, d, p, u, w, load);
        return;
    }
    putMemOffset(o, i.hw2 & 0xFF, half, u);
}

fn memSystem(i: Instr, o: *text.Text, load: bool, rn: []const u8) void {
    const id: u4 = @intCast((i.hw1 >> 3 & 8) | (i.hw2 >> 12));
    const names = [_][]const u8{
        "", "fpscr", "fpscr_nzcvqc", "", "",    "",   "",         "",
        "", "",      "",             "", "vpr", "p0", "fpccr_ns", "fpcxt_s",
    };
    o.put("{s} {s}, [{s}", .{ if (load) "vldr" else "vstr", names[id], rn });
}

fn memMultiple(
    i: Instr,
    o: *text.Text,
    rn_index: u4,
    rn: []const u8,
    rd: u5,
    d: bool,
    p: bool,
    u: bool,
    w: bool,
    load: bool,
) void {
    putMemMultiplePrefix(o, rn_index, rn, p, u, w, load);
    const count: u5 = if (d) @intCast((i.hw2 & 0xFF) / 2) else @intCast(i.hw2 & 0xFF);
    o.put("{{", .{});
    freg(o, rd, d);
    o.put("-", .{});
    freg(o, rd + count - 1, d);
    o.put("}}", .{});
}

fn putMemMultiplePrefix(
    o: *text.Text,
    rn_index: u4,
    rn: []const u8,
    p: bool,
    u: bool,
    w: bool,
    load: bool,
) void {
    const push = rn_index == 13 and w and !load and p and !u;
    const pop = rn_index == 13 and w and load and !p and u;
    if (push or pop) {
        o.put("{s} ", .{if (push) "vpush" else "vpop"});
        return;
    }
    const mode = memMultiMode(p, u);
    o.put("{s}{s} {s}{s}, ", .{ if (load) "vldm" else "vstm", mode, rn, if (w) "!" else "" });
}

fn memMultiMode(p: bool, u: bool) []const u8 {
    if (!p) return if (u) "ia" else "da";
    return if (u) "ib" else "db";
}

fn putMemOffset(o: *text.Text, imm: u16, half: bool, u: bool) void {
    const offset: u32 = @as(u32, imm) * @as(u32, if (half) 2 else 4);
    if (offset != 0) {
        o.put(", ", .{});
        if (u) o.imm(offset) else o.signedImm(0 -% offset);
    }
    o.put("]", .{});
}

test "floating arithmetic group" {
    try v81m.expectTexts(&.{.{ .hw1 = 0xEE30, .hw2 = 0x0A81, .text = "vadd.f32 s0, s1, s2" }});
}

test "unary FP group" {
    try v81m.expectTexts(&.{.{ .hw1 = 0xEEF0, .hw2 = 0x0A41, .text = "vmov.f32 s1, s2" }});
}

test "FP system compare group" {
    try v81m.expectTexts(&.{.{ .hw1 = 0xEEB4, .hw2 = 0x0A60, .text = "vcmp.f32 s0, s1" }});
}

test "FP conversion group" {
    try v81m.expectTexts(&.{.{ .hw1 = 0xEEB7, .hw2 = 0x0AE0, .text = "vcvt.f64.f32 d0, s1" }});
}

test "directed FP selection group" {
    try v81m.expectTexts(&.{.{ .hw1 = 0xFE00, .hw2 = 0x0A81, .text = "vseleq.f32 s0, s1, s2" }});
}

test "core to FP register move group" {
    try v81m.expectTexts(&.{.{ .hw1 = 0xEE00, .hw2 = 0x2A90, .text = "vmov s1, r2" }});
}

test "FP memory group" {
    try v81m.expectTexts(&.{.{ .hw1 = 0xED90, .hw2 = 0x1A01, .text = "vldr.f32 s2, [r0, #4]" }});
}

test "FP unary absolute operation" {
    try v81m.expectTexts(&.{.{ .hw1 = 0xEEB0, .hw2 = 0x0BC1, .text = "vabs.f64 d0, d1" }});
}

test "FP status transfer" {
    try v81m.expectTexts(&.{.{ .hw1 = 0xEEF1, .hw2 = 0x0A10, .text = "vmrs r0, fpscr" }});
}

test "FP int and fixed conversion syntax" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xEEBD, .hw2 = 0x0AE0, .text = "vcvt.s32.f32 s0, s1" },
        .{ .hw1 = 0xEEBE, .hw2 = 0x0AC8, .text = "vcvt.s32.f32 s0, s0, #16" },
        .{ .hw1 = 0xEEBB, .hw2 = 0x1B44, .text = "vcvt.f64.u16 d1, d1, #8" },
        .{ .hw1 = 0xEEB2, .hw2 = 0x0A60, .text = "vcvtb.f32.f16 s0, s1" },
    });
}

test "directed FP rounding syntax" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xFE80, .hw2 = 0x0A81, .text = "vmaxnm.f32 s0, s1, s2" },
        .{ .hw1 = 0xFEBC, .hw2 = 0x0AE0, .text = "vcvta.s32.f32 s0, s1" },
        .{ .hw1 = 0xFEB8, .hw2 = 0x0A60, .text = "vrinta.f32 s0, s1" },
        .{ .hw1 = 0xEEB6, .hw2 = 0x0A60, .text = "vrintz.f32 s0, s1" },
    });
}

test "FP single register pair transfer" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xEC41, .hw2 = 0x0A11, .text = "vmov s2, s3, r0, r1" },
        .{ .hw1 = 0xEC55, .hw2 = 0x4A1F, .text = "vmov r4, r5, s30, s31" },
    });
}

test "FP store syntax" {
    try v81m.expectTexts(&.{.{ .hw1 = 0xEDC0, .hw2 = 0x0A01, .text = "vstr.f32 s1, [r0, #4]" }});
}

test "FP system register spellings" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xEEE1, .hw2 = 0x0A10, .text = "vmsr fpscr, r0" },
        .{ .hw1 = 0xEEF1, .hw2 = 0xFA10, .text = "vmrs apsr_nzcv, fpscr" },
        .{ .hw1 = 0xEEFC, .hw2 = 0x0A10, .text = "vmrs r0, vpr" },
    });
}

test "FP compare with zero" {
    try v81m.expectTexts(&.{.{ .hw1 = 0xEEB5, .hw2 = 0x1A40, .text = "vcmp.f32 s2, #0.0" }});
}

test "FP double register move" {
    try v81m.expectTexts(&.{.{ .hw1 = 0xEC47, .hw2 = 0x6B13, .text = "vmov d3, r6, r7" }});
}

test "FP multiple and negative-offset memory syntax" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xECC2, .hw2 = 0x1A03, .text = "vstmia r2, {s3-s5}" },
        .{ .hw1 = 0xED11, .hw2 = 0x1B02, .text = "vldr.f64 d1, [r1, #-8]" },
    });
}

test "FP immediate move expands the encoded value" {
    try v81m.expectTexts(&.{.{ .hw1 = 0xEEB7, .hw2 = 0x0A00, .text = "vmov.f32 s0, #1.0" }});
}

test "FP half immediate move expands to its decimal value" {
    try v81m.expectTexts(&.{.{ .hw1 = 0xEEB7, .hw2 = 0x3900, .text = "vmov.f16 s6, #1.0" }});
}

test "FP directed double select and rounded conversion" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xFE31, .hw2 = 0x0B02, .text = "vselgt.f64 d0, d1, d2" },
        .{ .hw1 = 0xFEBF, .hw2 = 0x0B41, .text = "vcvtm.u32.f64 s0, d1" },
    });
}

test "FP stack aliases" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xED2D, .hw2 = 0x0B04, .text = "vpush {d0-d1}" },
        .{ .hw1 = 0xECBD, .hw2 = 0x0B04, .text = "vpop {d0-d1}" },
    });
}

test "FP arithmetic double precision" {
    try v81m.expectTexts(&.{.{ .hw1 = 0xEE33, .hw2 = 0x2B44, .text = "vsub.f64 d2, d3, d4" }});
}

test "float from integer conversion" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xEEB8, .hw2 = 0x0AE0, .text = "vcvt.f32.s32 s0, s1" },
        .{ .hw1 = 0xEEB8, .hw2 = 0x0B60, .text = "vcvt.f64.u32 d0, s1" },
    });
}

test "half precision groups use S registers and the f16 suffix" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xEE30, .hw2 = 0x0981, .text = "vadd.f16 s0, s1, s2" },
        .{ .hw1 = 0xEEB0, .hw2 = 0x09E0, .text = "vabs.f16 s0, s1" },
        .{ .hw1 = 0xFE00, .hw2 = 0x0981, .text = "vseleq.f16 s0, s1, s2" },
    });
}

test "half precision memory transfer" {
    try v81m.expectTexts(&.{.{ .hw1 = 0xEDC0, .hw2 = 0x0903, .text = "vstr.16 s1, [r0, #6]" }});
}

test "FP conversion and directed forms preserve rounding and register widths" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xEEB8, .hw2 = 0x1B60, .text = "vcvt.f64.u32 d1, s1" },
        .{ .hw1 = 0xEEB2, .hw2 = 0x0B60, .text = "vcvtb.f64.f16 d0, s1" },
        .{ .hw1 = 0xEEB3, .hw2 = 0x0AE0, .text = "vcvtt.f16.f32 s0, s1" },
        .{ .hw1 = 0xFEBC, .hw2 = 0x09E0, .text = "vcvta.s32.f16 s0, s1" },
        .{ .hw1 = 0xFEB9, .hw2 = 0x0960, .text = "vrintn.f16 s0, s1" },
    });
}

test "FP transfers name FPSCR aliases and context registers" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xEEF2, .hw2 = 0x3A10, .text = "vmrs r3, fpscr_nzcvqc" },
        .{ .hw1 = 0xEEED, .hw2 = 0x1A10, .text = "vmsr p0, r1" },
        .{ .hw1 = 0xEEEE, .hw2 = 0x5A10, .text = "vmsr fpcxt_ns, r5" },
    });
}

test "double immediate FP move expands the represented value" {
    try v81m.expectTexts(&.{.{ .hw1 = 0xEEB8, .hw2 = 0x1B00, .text = "vmov.f64 d1, #-2.0" }});
}

test "negative multiply add mnemonic follows the encoded operation" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xEE10, .hw2 = 0x0A40, .text = "vnmla.f32 s0, s0, s0, s0" },
        .{ .hw1 = 0xEE90, .hw2 = 0x0A40, .text = "vfnma.f32 s0, s0, s0, s0" },
    });
}
