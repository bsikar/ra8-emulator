const std = @import("std");

const regex = @import("ra8").host.workspace.regex;

test "regex matches literals, wildcards, escapes, and anchors" {
    const p1 = try regex.Program.compile("hello\\.world", false);
    try std.testing.expect(p1.isMatch("say hello.world!"));
    try std.testing.expect(!p1.isMatch("say helloXworld!"));

    const p2 = try regex.Program.compile("a.c", false);
    try std.testing.expect(p2.isMatch("abc"));
    try std.testing.expect(!p2.isMatch("a\nc"));

    const p3 = try regex.Program.compile("^foo.*bar$", false);
    const m3 = p3.find("foo 123 bar").?;
    try std.testing.expectEqual(@as(usize, 0), m3.start);
    try std.testing.expectEqual(@as(usize, 11), m3.end);
    try std.testing.expect(p3.find("x foo bar") == null);
    try std.testing.expect(p3.find("foo bar y") == null);
    try std.testing.expect(p3.findFrom("foo bar", 1) == null);
}

test "regex supports character classes, shorthands, negation, and case folding" {
    const p1 = try regex.Program.compile("[a-z]+_[0-9]+", false);
    const m1 = p1.find("ID=gpio_42;").?;
    try std.testing.expectEqualStrings("gpio_42", "ID=gpio_42;"[m1.start..m1.end]);

    const p2 = try regex.Program.compile("[^0-9]+", false);
    const m2 = p2.find("123abc456").?;
    try std.testing.expectEqualStrings("abc", "123abc456"[m2.start..m2.end]);

    const p3 = try regex.Program.compile("\\w+\\s+\\d+", false);
    const m3 = p3.find("const val = reg_0\t 99;").?;
    try std.testing.expectEqualStrings("reg_0\t 99", "const val = reg_0\t 99;"[m3.start..m3.end]);

    const p4 = try regex.Program.compile("\\D+\\S+", false);
    try std.testing.expect(p4.isMatch("ab!"));
    try std.testing.expect(!p4.isMatch("123"));

    const p5 = try regex.Program.compile("[a-f]+", true);
    const m5 = p5.find("0xDeAdBeEf").?;
    try std.testing.expectEqualStrings("DeAdBeEf", "0xDeAdBeEf"[m5.start..m5.end]);

    const p6 = try regex.Program.compile("[^a]+", true);
    const m6 = p6.find("AaBbc").?;
    try std.testing.expectEqualStrings("Bbc", "AaBbc"[m6.start..m6.end]);
}

test "regex supports alternation, grouping, and quantifiers" {
    const p1 = try regex.Program.compile("cat|dog|bird", false);
    const m1 = p1.find("a dog ran").?;
    try std.testing.expectEqualStrings("dog", "a dog ran"[m1.start..m1.end]);

    const p2 = try regex.Program.compile("(?:ra|ek)8(d2|m1)?", true);
    const m2 = p2.find("board EK8D2 ready").?;
    try std.testing.expectEqualStrings("EK8D2", "board EK8D2 ready"[m2.start..m2.end]);

    const p3 = try regex.Program.compile("0x[0-9a-fA-F]{4,8}", false);
    const m3 = p3.find("addr=0x20001000").?;
    try std.testing.expectEqualStrings("0x20001000", "addr=0x20001000"[m3.start..m3.end]);
    try std.testing.expect(p3.find("addr=0x12") == null);

    const p4 = try regex.Program.compile("foo.*?bar", false);
    try std.testing.expect(p4.isMatch("foo123bar"));
}

test "regex avoids catastrophic backtracking and infinite epsilon loops" {
    const evil1 = try regex.Program.compile("(a+)+b", false);
    try std.testing.expect(!evil1.isMatch("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));
    try std.testing.expect(evil1.isMatch("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaab"));

    const evil2 = try regex.Program.compile("(a|aa)+b", false);
    try std.testing.expect(!evil2.isMatch("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"));

    const eps = try regex.Program.compile("(a*)*", false);
    const m = eps.find("aaa").?;
    try std.testing.expectEqual(@as(usize, 0), m.start);
    try std.testing.expectEqual(@as(usize, 3), m.end);

    const empty_alt = try regex.Program.compile("(|a)*", false);
    const m2 = empty_alt.find("aa").?;
    try std.testing.expectEqual(@as(usize, 0), m2.start);
    try std.testing.expectEqual(@as(usize, 2), m2.end);
}

test "regex rejects malformed patterns cleanly" {
    const invalid = [_][]const u8{
        "",
        "(unclosed",
        "unmatched)",
        "[unclosed",
        "[z-a]",
        "*leading",
        "+leading",
        "?leading",
        "trailing\\",
        "a**",
    };
    for (invalid) |pat| {
        try std.testing.expectError(error.InvalidPattern, regex.Program.compile(pat, false));
    }
}
