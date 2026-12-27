//! TFLM / CMSIS-NN float corpus (RA8EMU-321): float kernel shapes (fused
//! fully connected, add/mul with ReLU, max, int8 dequantize, round-to-nearest
//! requantize, F16 dot product, F32->F16 narrow, abs-and-scale) written as
//! plain Zig loops so LLVM picks the Helium float paths. Sizes come from SRAM
//! at run time; each result goes to SRAM 0x22000100.

const results: [*]volatile u32 = @ptrFromInt(0x2200_0100);
const knob: *volatile u32 = @ptrFromInt(0x2200_0080);
const counts = [_]u32{ 0, 1, 5, 8, 13, 32 };
const fa: *[64]f32 = @ptrFromInt(0x2200_1000);
const fb: *[64]f32 = @ptrFromInt(0x2200_1100);
const fd: *[64]f32 = @ptrFromInt(0x2200_1200);
const ha: *[64]f16 = @ptrFromInt(0x2200_1300);
const hb: *[64]f16 = @ptrFromInt(0x2200_1380);
const qi: *[64]i32 = @ptrFromInt(0x2200_1400);
const qb: *[64]i8 = @ptrFromInt(0x2200_1500);
var slot: usize = 0;

fn store(x: u32) void {
    results[slot] = x;
    slot += 1;
}

fn bits(x: f32) u32 {
    return @bitCast(x);
}

fn asWords(comptime T: type, buf: *const [64]T, n: usize) []const u32 {
    const words: *const [64]u32 = @ptrCast(buf);
    return words[0..n];
}

noinline fn fullyConnected(d: *[4]f32, x: []const f32, w: []const f32) void {
    for (d, 0..) |*o, row| {
        var s: f32 = 0.5;
        for (x, 0..) |xi, i| s = @mulAdd(f32, xi, w[row * 16 + i % 16], s);
        o.* = s;
    }
}

noinline fn relu(d: []f32) void {
    for (d) |*o| o.* = @max(o.*, 0.0);
}

noinline fn addMul(d: []f32, a: []const f32, b: []const f32) void {
    for (d, a, b) |*o, x, y| o.* = (x + y) * 0.75 - x * y;
}

noinline fn maxF32(a: []const f32) f32 {
    var m: f32 = -1.0e30;
    for (a) |x| m = @max(m, x);
    return m;
}

noinline fn dequant(d: []f32, q: []const i8) void {
    for (d, q) |*o, x| o.* = @as(f32, @floatFromInt(@as(i32, x) - 3)) * 0.0703125;
}

noinline fn requant(d: []i32, a: []const f32) void {
    for (d, a) |*o, x| o.* = @intFromFloat(@round(x * 16.0));
}

noinline fn dotF16(a: []const f16, b: []const f16) u32 {
    var s: f16 = 0;
    for (a, b) |x, y| s = @mulAdd(f16, x, y, s);
    return @as(u16, @bitCast(s));
}

noinline fn narrow(d: []f16, a: []const f32) void {
    for (d, a) |*o, x| o.* = @floatCast(x);
}

noinline fn scaleBy(d: []f32, k: f32) void {
    for (d) |*o| o.* = @abs(o.*) * k;
}

noinline fn sumBits(p: []const u32) u32 {
    var s: u32 = 0;
    for (p) |x| s = (s ^ x) *% 0x0100_0193;
    return s;
}

fn fill() void {
    for (0..64) |i| {
        const v: f32 = @floatFromInt(i);
        fa[i] = v * 0.375 - 5.0;
        fb[i] = 2.25 - v * 0.1875;
        ha[i] = @floatCast(v * 0.125 - 1.5);
        hb[i] = @floatCast(0.75 - v * 0.0625);
        qb[i] = @bitCast(@as(u8, @truncate(@as(u32, @intCast(i)) *% 29 +% 7)));
    }
}

export fn main() void {
    for (counts) |c| {
        knob.* = c;
        const n: usize = knob.*;
        fill();
        fullyConnected(fd[0..4], fa[0..n], fb[0..]);
        store(sumBits(asWords(f32, fd, 4)));
        addMul(fd[0..n], fa[0..n], fb[0..n]);
        relu(fd[0..n]);
        store(sumBits(asWords(f32, fd, n)));
        store(bits(maxF32(fa[0..n])));
        dequant(fd[0..n], qb[0..n]);
        store(sumBits(asWords(f32, fd, n)));
        requant(qi[0..n], fa[0..n]);
        store(sumBits(asWords(i32, qi, n)));
        store(dotF16(ha[0..n], hb[0..n]));
        narrow(hb[0..n], fb[0..n]);
        store(dotF16(ha[0..n], hb[0..n]));
        scaleBy(fb[0..n], 1.0 / 3.0);
        store(sumBits(asWords(f32, fb, n)));
    }
    store(0x0F9C_0DE5);
}
