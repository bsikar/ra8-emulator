//! The gate checks its own arithmetic: what counts as a function, where one
//! ends, and how many lines a file has.
const std = @import("std");
const gate = @import("gate");

test "a function spans from its declaration to the brace that closes it" {
    const src =
        \\const std = @import("std");
        \\
        \\pub fn two(a: u32) u32 {
        \\    return a;
        \\}
        \\
        \\fn four() void {
        \\    if (true) {
        \\        return;
        \\    }
        \\}
        \\
    ;
    var scanner = gate.Scanner.init(src);

    const first = scanner.next().?;
    try std.testing.expectEqualStrings("two", first.name);
    try std.testing.expectEqual(@as(usize, 3), first.start_line);
    try std.testing.expectEqual(@as(usize, 3), first.lines);

    const second = scanner.next().?;
    try std.testing.expectEqualStrings("four", second.name);
    try std.testing.expectEqual(@as(usize, 7), second.start_line);
    try std.testing.expectEqual(@as(usize, 5), second.lines);

    try std.testing.expect(scanner.next() == null);
}

test "a method inside a container is its own function, a nested one is not" {
    const src =
        \\pub const Block = struct {
        \\    value: u32 = 0,
        \\
        \\    pub fn read(self: Block) u32 {
        \\        const helper = struct {
        \\            fn double(v: u32) u32 {
        \\                return v * 2;
        \\            }
        \\        };
        \\        return helper.double(self.value);
        \\    }
        \\};
        \\
    ;
    var scanner = gate.Scanner.init(src);

    const method = scanner.next().?;
    try std.testing.expectEqualStrings("read", method.name);
    try std.testing.expectEqual(@as(usize, 8), method.lines);
    try std.testing.expect(scanner.next() == null);
}

test "a declaration without a body is not a function" {
    try std.testing.expect(gate.declaredName("extern fn engine_open(arch: u32) c_int;") == null);
    try std.testing.expect(gate.declaredName("pub const Hook = *const fn (u64) void;") == null);
    try std.testing.expect(gate.declaredName("const total = fn_count(list);") == null);
    try std.testing.expect(gate.declaredName("    // fn read(self: Block) u32 {") == null);
}

test "a declaration with a body names itself, however it is qualified" {
    try std.testing.expectEqualStrings("run", gate.declaredName("fn run() void {").?);
    try std.testing.expectEqualStrings("run", gate.declaredName("pub fn run() void {").?);
    try std.testing.expectEqualStrings("run", gate.declaredName("pub inline fn run() void {").?);
    try std.testing.expectEqualStrings("run", gate.declaredName("pub export fn run(").?);
}

test "the last line counts whether or not the file ends in a newline" {
    try std.testing.expectEqual(@as(usize, 0), gate.countLines(""));
    try std.testing.expectEqual(@as(usize, 1), gate.countLines("one\n"));
    try std.testing.expectEqual(@as(usize, 1), gate.countLines("one"));
    try std.testing.expectEqual(@as(usize, 2), gate.countLines("one\ntwo"));
    try std.testing.expectEqual(@as(usize, 2), gate.countLines("one\ntwo\n"));
}

test "countProductionLines stops at the first column-0 test block" {
    const src =
        \\const std = @import("std");
        \\
        \\pub fn add(a: u32, b: u32) u32 {
        \\    return a + b;
        \\}
        \\
        \\test { _ = add; }
        \\
        \\test "adds {braces} cleanly" {
        \\    try std.testing.expectEqual(@as(u32, 3), add(helper(), 2));
        \\}
        \\
        \\fn helper() u32 {
        \\    return 1;
        \\}
        \\
        \\test add {
        \\    try std.testing.expectEqual(@as(u32, 5), add(2, 3));
        \\}
        \\
    ;
    try std.testing.expectEqual(@as(usize, 19), gate.countLines(src));
    try std.testing.expectEqual(@as(usize, 5), gate.countProductionLines(src));
    try std.testing.expect(gate.pubAfterFirstTest(src) == null);
}

test "countProductionLines keeps trailing blank lines when there is no test block" {
    const src =
        \\pub fn ok() void {}
        \\
        \\
    ;
    try std.testing.expectEqual(@as(usize, 2), gate.countProductionLines(src));
    try std.testing.expect(gate.pubAfterFirstTest(src) == null);
}

test "pubAfterFirstTest flags top-level pub declarations below first test block" {
    const src =
        \\pub fn ok() void {}
        \\
        \\test "anchor" {
        \\    ok();
        \\}
        \\
        \\pub fn bad() void {}
        \\
    ;
    try std.testing.expectEqual(@as(?usize, 7), gate.pubAfterFirstTest(src));
}

test "non-column-0 and non-block test forms do not start the test tail" {
    const src =
        \\pub fn ok() void {}
        \\  test "indented" {
        \\// test "commented" {
        \\test "no brace" // {
        \\test_helper() {
        \\pub fn still_counted() void {}
        \\
    ;
    try std.testing.expectEqual(@as(usize, 6), gate.countProductionLines(src));
    try std.testing.expect(gate.pubAfterFirstTest(src) == null);
}

test "first test block forms include anonymous, named, and identifier" {
    try std.testing.expectEqual(@as(?usize, 3), gate.pubAfterFirstTest("test {\n}\npub const a = 1;\n"));
    try std.testing.expectEqual(@as(?usize, 3), gate.pubAfterFirstTest("test \"n\" {\n}\npub fn b() void {}\n"));
    try std.testing.expectEqual(@as(?usize, 3), gate.pubAfterFirstTest("test ident {\n}\npub var c: u8 = 0;\n"));
    try std.testing.expectEqual(@as(usize, 1), gate.countProductionLines("const x = 1;\n\ntest{\n}\nfn h() void {}\n"));
}

test "hasForbiddenTestSuffix rejects *_test.zig except arch_test.zig" {
    try std.testing.expect(gate.hasForbiddenTestSuffix("tests/foo_test.zig"));
    try std.testing.expect(gate.hasForbiddenTestSuffix("src/bar_test.zig"));
    try std.testing.expect(!gate.hasForbiddenTestSuffix("tests/foo.zig"));
    try std.testing.expect(!gate.hasForbiddenTestSuffix("src/chip/core/riscv/arch_test.zig"));
}
