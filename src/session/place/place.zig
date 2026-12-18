//! Where in memory to look, as the command line spells it.
//!
//! `--dump-mem` takes a place rather than a bare address, because the thing
//! worth reading is rarely at an address known in advance. A filesystem
//! keeps the geometry it computes its sector numbers from inside a struct
//! it reached through a pointer: the struct's address changes run to run,
//! the offset into it does not. A place is therefore a base, an optional
//! single dereference, and an offset applied after it:
//!
//! ```
//! 0x22000058         the words at that address
//! g_eoh_err          the words at that global
//! @s_open+0x40       the words 0x40 past whatever s_open points at
//! *0x22000058        gdb's spelling of an address; the star is dropped
//! ```
//!
//! Parsing is all this file does. Resolving a name to an address and
//! reading a word behind it need the image and the core, and belong to
//! whoever holds them.
const std = @import("std");

pub const limits = struct {
    /// Words printed when the command line names no count.
    pub const default_words: u32 = 4;
    /// The most one dump will print. A struct worth reading this way is a
    /// mount or a descriptor, tens of words rather than a region.
    pub const max_words: u32 = 64;
    /// How many words share one printed line.
    pub const per_line: u32 = 4;
};

pub const Error = error{ EmptyPlace, BadOffset };

/// A place, parsed. `name` and `address` are alternatives: a place either
/// starts at a symbol or at a literal, never both.
pub const Place = struct {
    /// The symbol the base comes from, or null when the base is a literal.
    name: ?[]const u8 = null,
    /// The literal base, meaningful only when `name` is null.
    address: u32 = 0,
    /// Read a word at the base and take that as the base instead.
    deref: bool = false,
    /// Added after the dereference, never before: the offset is into the
    /// struct the pointer found, not into the pointer.
    offset: i32 = 0,

    /// The address this place names, once its base is known.
    ///
    /// Wrapping, so a negative offset off a low base says what the
    /// arithmetic says rather than trapping: a dump is a diagnostic, and a
    /// wrapped address simply will not read.
    pub fn apply(self: Place, base: u32) u32 {
        return @bitCast(@as(i32, @bitCast(base)) +% self.offset);
    }
};

/// Parse a place. A name is anything that is not a number, so an offset is
/// found first and the rest decided by whether it parses as one.
pub fn parse(text: []const u8) Error!Place {
    var found = Place{};
    var body = text;
    // gdb spells an address place `*EXPR` (`break *0x22000040`, `info line
    // *main`). The star only says "this is an address", so it is dropped.
    if (body.len > 0 and body[0] == '*') body = body[1..];
    if (body.len > 0 and body[0] == '@') {
        found.deref = true;
        body = body[1..];
    }
    if (body.len == 0) return error.EmptyPlace;

    // From the second byte on: a leading sign belongs to the base, and a
    // symbol name never carries one.
    if (std.mem.indexOfAny(u8, body[1..], "+-")) |at| {
        const cut = at + 1;
        found.offset = std.fmt.parseInt(i32, body[cut..], 0) catch return error.BadOffset;
        body = body[0..cut];
    }
    if (std.fmt.parseInt(u32, body, 0) catch null) |literal| {
        found.address = literal;
    } else {
        found.name = body;
    }
    return found;
}

/// How many words a dump prints, given what the command line asked for.
pub fn words(asked: ?u32) u32 {
    const want = asked orelse limits.default_words;
    return @min(want, limits.max_words);
}

/// Does the word at this index open a line?
pub fn startsLine(index: u32) bool {
    return index % limits.per_line == 0;
}

/// Does a line end after the word at this index?
///
/// The last word ends its line whether or not it fills one, so a dump
/// never leaves a row hanging without a newline.
pub fn endsLine(index: u32, total: u32) bool {
    if (index + 1 == total) return true;
    return (index + 1) % limits.per_line == 0;
}

const test_self = @This();

const test_place = test_self;

test "a bare hex address is a literal base" {
    const found = try test_place.parse("0x22000058");
    try std.testing.expect(found.name == null);
    try std.testing.expectEqual(@as(u32, 0x22000058), found.address);
    try std.testing.expect(!found.deref);
    try std.testing.expectEqual(@as(i32, 0), found.offset);
}

test "a decimal address is a literal base too" {
    const found = try test_place.parse("1024");
    try std.testing.expect(found.name == null);
    try std.testing.expectEqual(@as(u32, 1024), found.address);
}

test "anything that is not a number is a symbol name" {
    const found = try test_place.parse("g_eoh_err");
    try std.testing.expect(found.name != null);
    try std.testing.expectEqualStrings("g_eoh_err", found.name.?);
    try std.testing.expectEqual(@as(u32, 0), found.address);
}

test "a leading at sign asks for one dereference" {
    const found = try test_place.parse("@s_open");
    try std.testing.expect(found.deref);
    try std.testing.expectEqualStrings("s_open", found.name.?);
}

test "an offset is taken off the end and the name keeps the rest" {
    const found = try test_place.parse("@s_open+0x40");
    try std.testing.expect(found.deref);
    try std.testing.expectEqualStrings("s_open", found.name.?);
    try std.testing.expectEqual(@as(i32, 0x40), found.offset);
}

test "a negative offset parses as one" {
    const found = try test_place.parse("0x22000100-8");
    try std.testing.expectEqual(@as(u32, 0x22000100), found.address);
    try std.testing.expectEqual(@as(i32, -8), found.offset);
}

test "an offset applies after the base, wrapping rather than trapping" {
    const found = try test_place.parse("@m+0x40");
    try std.testing.expectEqual(@as(u32, 0x220010A0), found.apply(0x22001060));
    const back = try test_place.parse("x-16");
    try std.testing.expectEqual(@as(u32, 0xFFFFFFF0), back.apply(0));
}

test "a place with nothing to it is refused" {
    try std.testing.expectError(error.EmptyPlace, test_place.parse(""));
    try std.testing.expectError(error.EmptyPlace, test_place.parse("@"));
}

test "an offset that is not a number is refused" {
    try std.testing.expectError(error.BadOffset, test_place.parse("s_open+zz"));
}

test "the word count falls back to the default and is capped" {
    try std.testing.expectEqual(test_place.limits.default_words, test_place.words(null));
    try std.testing.expectEqual(@as(u32, 7), test_place.words(7));
    try std.testing.expectEqual(test_place.limits.max_words, test_place.words(1000));
}

test "lines open every fourth word and close on the fourth or the last" {
    try std.testing.expect(test_place.startsLine(0));
    try std.testing.expect(!test_place.startsLine(1));
    try std.testing.expect(test_place.startsLine(4));
    try std.testing.expect(test_place.endsLine(3, 8));
    try std.testing.expect(!test_place.endsLine(1, 8));
    try std.testing.expect(test_place.endsLine(5, 6));
}

test "a leading star is gdb's address spelling and changes nothing" {
    const literal = try test_place.parse("*0x2200005E");
    try std.testing.expect(literal.name == null);
    try std.testing.expectEqual(@as(u32, 0x2200005E), literal.address);
    try std.testing.expect(!literal.deref);
    const named = try test_place.parse("*main+4");
    try std.testing.expectEqualStrings("main", named.name.?);
    try std.testing.expectEqual(@as(i32, 4), named.offset);
    try std.testing.expect(!named.deref);
}

test "a star with nothing after it is an empty place" {
    try std.testing.expectError(error.EmptyPlace, test_place.parse("*"));
}
