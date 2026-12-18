//! Firmware-side corruption a soak watches (RA8EMU-619).
//!
//! A `--run-for` soak keeps a short list of words the firmware should never
//! change: a ThreadX thread's stack-canary fill, a heap guard word. Each
//! boundary reads them once, beside the latched-fault check, and the first
//! word found changed is the soak's event. An empty list reads nothing, so a
//! run with nothing to watch costs nothing. An unreadable word is not a
//! change: the run report has the same view of a word it cannot read.
const std = @import("std");

const Kind = @import("soak.zig").Kind;
const test_soak = @import("soak.zig");

/// Words one soak can watch; plenty for a firmware's threads and heaps.
pub const max_words = 64;

/// One watched word and the value it should keep.
pub const Word = struct {
    address: u32,
    expected: u32,
    kind: Kind,
};

/// The first watched word found changed: what it was and where.
pub const Changed = struct {
    kind: Kind,
    address: u32,
};

pub const Watch = struct {
    words: [max_words]Word = undefined,
    len: usize = 0,

    /// Watch `word` from now on. A full list refuses rather than drops one.
    pub fn add(self: *Watch, word: Word) error{Full}!void {
        if (self.len == max_words) return error.Full;
        self.words[self.len] = word;
        self.len += 1;
    }

    /// The words being watched.
    pub fn list(self: *const Watch) []const Word {
        return self.words[0..self.len];
    }

    /// Stop watching every word of `kind`, keeping the rest in order.
    pub fn drop(self: *Watch, kind: Kind) void {
        var kept: usize = 0;
        for (self.list()) |word| {
            if (word.kind == kind) continue;
            self.words[kept] = word;
            kept += 1;
        }
        self.len = kept;
    }

    /// The first word that no longer holds its value, or null when every
    /// readable word does. `memory` is anything with `readWord(address) !u32`.
    pub fn changed(self: *const Watch, memory: anytype) ?Changed {
        for (self.list()) |word| {
            const now = memory.readWord(word.address) catch continue;
            if (now != word.expected) return .{ .kind = word.kind, .address = word.address };
        }
        return null;
    }
};

const test_soak_2 = test_soak;

/// Four words of memory at 0x2000_0000; anything else is unreadable.
const Fake = struct {
    words: [4]u32 = .{ 0xEFEF_EFEF, 0xEFEF_EFEF, 0xFEED_FACE, 0 },

    pub fn readWord(self: *const Fake, address: u32) !u32 {
        if (address < 0x2000_0000 or address >= 0x2000_0010) return error.Unmapped;
        return self.words[(address - 0x2000_0000) / 4];
    }
};

fn watchTwo() !test_soak_2.watch.Watch {
    var watch: test_soak_2.watch.Watch = .{};
    try watch.add(.{ .address = 0x2000_0004, .expected = 0xEFEF_EFEF, .kind = .stack_canary });
    try watch.add(.{ .address = 0x2000_0008, .expected = 0xFEED_FACE, .kind = .heap_guard });
    return watch;
}

test "an empty watch never finds a change" {
    const watch: test_soak_2.watch.Watch = .{};
    try std.testing.expect(watch.changed(&Fake{}) == null);
}

test "words that hold their values are not a change" {
    const watch = try watchTwo();
    try std.testing.expect(watch.changed(&Fake{}) == null);
}

test "the first changed word names its kind and address" {
    const watch = try watchTwo();
    var memory = Fake{};
    memory.words[2] = 0;
    const found = watch.changed(&memory) orelse return error.NoChange;
    try std.testing.expectEqual(test_soak_2.Kind.heap_guard, found.kind);
    try std.testing.expectEqual(@as(u32, 0x2000_0008), found.address);
    memory.words[1] = 0x1234;
    try std.testing.expectEqual(test_soak_2.Kind.stack_canary, watch.changed(&memory).?.kind);
}

test "an unreadable word is skipped, not a change" {
    var watch: test_soak_2.watch.Watch = .{};
    try watch.add(.{ .address = 0x1000_0000, .expected = 1, .kind = .stack_canary });
    try std.testing.expect(watch.changed(&Fake{}) == null);
}

test "a full watch refuses another word" {
    var watch: test_soak_2.watch.Watch = .{};
    for (0..test_soak_2.watch.max_words) |_| {
        try watch.add(.{ .address = 0, .expected = 0, .kind = .heap_guard });
    }
    try std.testing.expectError(error.Full, watch.add(.{ .address = 0, .expected = 0, .kind = .heap_guard }));
}

test "an armed soak ends on a changed word and names it" {
    var state = test_soak_2.Soak{ .armed = true, .watch = try watchTwo() };
    var memory = Fake{};
    state.check(&memory, 5);
    try std.testing.expect(!state.ended());
    memory.words[1] = 0;
    state.check(&memory, 120_000_000_000);
    const event = state.event orelse return error.NoEvent;
    try std.testing.expectEqual(test_soak_2.Kind.stack_canary, event.kind);
    var buffer: [128]u8 = undefined;
    var stream: std.Io.Writer = .fixed(&buffer);
    try state.line(&stream);
    try std.testing.expectEqualStrings(
        "soak: stopped on stack canary overwritten at 120.000000000 s virtual, core 0, word 0x20000004\n",
        stream.buffered(),
    );
}

test "an unarmed soak reads nothing" {
    var state = test_soak_2.Soak{ .watch = try watchTwo() };
    var memory = Fake{};
    memory.words[1] = 0;
    state.check(&memory, 1);
    try std.testing.expect(!state.ended());
}

test "drop forgets one kind and keeps the rest in order" {
    var watch = try watchTwo();
    try watch.add(.{ .address = 0x2000_0000, .expected = 0xEFEF_EFEF, .kind = .stack_canary });
    watch.drop(.stack_canary);
    try std.testing.expectEqual(@as(usize, 1), watch.list().len);
    try std.testing.expectEqual(test_soak_2.Kind.heap_guard, watch.list()[0].kind);
}
