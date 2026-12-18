//! A conformance vector: one encoding, one input, and the result the Arm ARM
//! (DDI0553) pseudocode says that encoding must produce. The pseudocode is the
//! oracle, Armv8.1-M included.
//!
//! A vector compares outputs bit for bit with `std.meta.eql`, so a float
//! result is carried as its bit pattern, never as an `f32` or `f64`: a NaN
//! payload or a signed zero is part of what the pseudocode specifies.
const std = @import("std");

/// One vector for an operation that takes `In` and produces `Out`.
pub fn Vector(comptime In: type, comptime Out: type) type {
    return struct {
        /// The encoding this vector exercises, spelled the way the coverage
        /// table lists it, for example "VADD (floating-point)".
        encoding: []const u8,
        /// What the vector checks, quoted when it fails.
        name: []const u8,
        input: In,
        expect: Out,
    };
}

pub const Error = error{ConformanceMismatch};

/// The index of the first vector whose result is not the expected one, or
/// null when every vector holds.
fn firstMismatch(
    comptime In: type,
    comptime Out: type,
    op: *const fn (In) Out,
    vectors: []const Vector(In, Out),
) ?usize {
    for (vectors, 0..) |v, i| {
        if (!std.meta.eql(op(v.input), v.expect)) return i;
    }
    return null;
}

/// Runs every vector through `op` and fails on the first mismatch, printing
/// the encoding, the vector's name, and what came back against what the
/// pseudocode expects.
pub fn expectAll(
    comptime In: type,
    comptime Out: type,
    op: *const fn (In) Out,
    vectors: []const Vector(In, Out),
) Error!void {
    const i = firstMismatch(In, Out, op, vectors) orelse return;
    const v = vectors[i];
    std.debug.print("conformance: {s} ({s}): got {any}, expected {any}\n", .{
        v.encoding,
        v.name,
        op(v.input),
        v.expect,
    });
    return error.ConformanceMismatch;
}

/// The encoding names a vector set covers, one per vector, in order, so a
/// suite can hand them to the coverage check without knowing `In` or `Out`.
pub fn encodingsOf(
    comptime In: type,
    comptime Out: type,
    comptime vectors: []const Vector(In, Out),
) [vectors.len][]const u8 {
    var names: [vectors.len][]const u8 = undefined;
    for (vectors, 0..) |v, i| {
        names[i] = v.encoding;
    }
    return names;
}

const vector = @This();

const test_In = struct { a: u32, b: u32 };

const V = vector.Vector(test_In, u32);

fn add(in: test_In) u32 {
    return in.a +% in.b;
}

const good = [_]V{
    .{ .encoding = "ADD T1", .name = "small", .input = .{ .a = 1, .b = 2 }, .expect = 3 },
    .{ .encoding = "ADD T1", .name = "wraps", .input = .{ .a = 0xFFFF_FFFF, .b = 1 }, .expect = 0 },
};

const bad = [_]V{
    .{ .encoding = "ADD T1", .name = "holds", .input = .{ .a = 2, .b = 2 }, .expect = 4 },
    .{ .encoding = "ADD T2", .name = "wrong on purpose", .input = .{ .a = 2, .b = 2 }, .expect = 5 },
};

test "every vector holds, so there is no mismatch" {
    try std.testing.expectEqual(@as(?usize, null), vector.firstMismatch(test_In, u32, add, &good));
    try vector.expectAll(test_In, u32, add, &good);
}

test "the first wrong vector is the one reported" {
    try std.testing.expectEqual(@as(?usize, 1), vector.firstMismatch(test_In, u32, add, &bad));
}

test "a float result is compared by its bits, so the zero's sign counts" {
    const Neg = vector.Vector(u32, u32);
    const flip = struct {
        fn f(bits: u32) u32 {
            return bits ^ 0x8000_0000;
        }
    }.f;
    const zero = [_]Neg{.{
        .encoding = "VNEG (floating-point)",
        .name = "+0 to -0",
        .input = 0,
        .expect = 0x8000_0000,
    }};
    const plus = [_]Neg{.{ .encoding = "VNEG (floating-point)", .name = "not +0", .input = 0, .expect = 0 }};
    try std.testing.expectEqual(@as(?usize, null), vector.firstMismatch(u32, u32, flip, &zero));
    try std.testing.expectEqual(@as(?usize, 0), vector.firstMismatch(u32, u32, flip, &plus));
}

test "the encodings of a vector set come back in order" {
    const names = vector.encodingsOf(test_In, u32, &bad);
    try std.testing.expectEqual(@as(usize, 2), names.len);
    try std.testing.expectEqualStrings("ADD T1", names[0]);
    try std.testing.expectEqualStrings("ADD T2", names[1]);
}
