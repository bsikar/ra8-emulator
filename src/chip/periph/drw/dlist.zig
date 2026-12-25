//! The DRW display list: the same register writes, fetched from memory
//! instead of taken from the CPU (HUM Ch 62.6, TES D/AVE list format).
//!
//! Split out of drw.zig because it is a different thing: that file is a
//! register window and a rasterizer, this is a reader walking words in
//! memory and saying which register each one is for. It decides nothing
//! about pixels; drw.zig executes what comes back exactly as it executes a
//! CPU write, so an ORIGIN entry in a list triggers a render the same way.
//!
//! The encoding is the one the ra8_drw builder emits and the bench confirmed
//! for issue #247: a one-index tag (bit 15 set, the register index in the
//! low byte) followed by one value word, and end-of-list words whose low
//! byte is 0xFF with the argument in byte 1. Multi-index packing was never
//! observed, so the reader stops on it rather than guessing.
const std = @import("std");

const Guest = @import("../../core/cpu/memory/guest/guest.zig").Guest;

pub const encoding = struct {
    pub const index_mask: u32 = 0xFF;
    pub const one_index: u32 = 0x0000_8000;
    pub const end_of_list: u32 = 0xFF;
    pub const argument_shift: u5 = 8;
    /// Wait for the pipeline and cache, then keep reading.
    pub const argument_wait: u32 = 2;
    /// A DLISTSTART entry inside a list is a jump, which is where this
    /// reader stops.
    pub const dliststart_index: u32 = 50;
    pub const bytes_per_word: u32 = 4;
    /// A bound on the fetch, so a corrupt list cannot spin the run.
    pub const max_words: u32 = 4096;
};

/// Why the reader stopped, as against handing back another entry.
pub const Stop = enum {
    /// An end-of-list word, or a jump this reader does not follow.
    ended,
    /// A word the memory would not give up.
    fault,
    /// Multi-index packing, or a list longer than the fetch bound: both are
    /// encodings this model will not invent the pixels for.
    unmodelled,
};

/// One register write the list asked for: the register's index, which is its
/// byte offset over four, and the value.
pub const Entry = struct {
    index: u32,
    value: u32,
};

/// A cursor over one list.
pub const Reader = struct {
    memory: Guest,
    cursor: u32,
    fetched: u32 = 0,

    pub fn init(memory: Guest, at: u32) Reader {
        return .{ .memory = memory, .cursor = at };
    }

    const FetchError = error{ Limit, Fault };

    /// The next register write, or why there is not one.
    pub fn next(self: *Reader) union(enum) { entry: Entry, stop: Stop } {
        while (true) {
            const tag = self.word() catch |err| return .{ .stop = stopFor(err) };
            if (tag & encoding.one_index != 0) {
                const index = tag & encoding.index_mask;
                if (index == encoding.dliststart_index) return .{ .stop = .ended };
                const value = self.word() catch |err| return .{ .stop = stopFor(err) };
                return .{ .entry = .{ .index = index, .value = value } };
            }
            if (classifyControl(tag)) |stop| return .{ .stop = stop };
        }
    }

    fn classifyControl(tag: u32) ?Stop {
        if (tag & encoding.index_mask != encoding.end_of_list) return .unmodelled;
        const argument = tag >> encoding.argument_shift & encoding.index_mask;
        if (argument == encoding.argument_wait) return null;
        return .ended;
    }

    fn stopFor(err: FetchError) Stop {
        return switch (err) {
            error.Limit => .unmodelled,
            error.Fault => .fault,
        };
    }

    fn word(self: *Reader) FetchError!u32 {
        if (self.fetched >= encoding.max_words) return error.Limit;
        self.fetched += 1;
        const value = self.memory.readWord(self.cursor) catch return error.Fault;
        self.cursor +%= encoding.bytes_per_word;
        return value;
    }
};

test "dlist decodes one_index entries, skips wait words, and stops on end_of_list" {
    const wait = encoding.end_of_list | (encoding.argument_wait << encoding.argument_shift);
    var mem: TestGuestMem = .{ .count = 5 };
    mem.words[0] = wait;
    mem.words[1] = encoding.one_index | 7;
    mem.words[2] = 0xCAFE_BABE;
    mem.words[3] = encoding.end_of_list;
    mem.words[4] = 0;

    var reader = Reader.init(mem.guest(), mem.base);
    const first = reader.next();
    try std.testing.expectEqual(Entry{ .index = 7, .value = 0xCAFE_BABE }, first.entry);
    try std.testing.expectEqual(@as(u32, 3), reader.fetched);
    try std.testing.expectEqual(Stop.ended, reader.next().stop);
}

test "dlist stops cleanly on dliststart jump and unmodelled multi-index tags" {
    var mem: TestGuestMem = .{ .count = 3 };
    mem.words[0] = encoding.one_index | encoding.dliststart_index;
    mem.words[1] = 0xDEAD_BEEF;
    mem.words[2] = 0x0000_0003;

    var r1 = Reader.init(mem.guest(), mem.base);
    try std.testing.expectEqual(Stop.ended, r1.next().stop);
    try std.testing.expectEqual(@as(u32, 1), r1.fetched);

    var r2 = Reader.init(mem.guest(), mem.base + 8);
    try std.testing.expectEqual(Stop.unmodelled, r2.next().stop);
}

test "dlist reports bus faults on tag word and on one_index value word" {
    var mem: TestGuestMem = .{ .count = 2 };
    mem.words[0] = encoding.one_index | 3;
    mem.words[1] = 0x1234_5678;

    mem.fault_at = mem.base;
    var r1 = Reader.init(mem.guest(), mem.base);
    try std.testing.expectEqual(Stop.fault, r1.next().stop);

    mem.fault_at = mem.base + 4;
    var r2 = Reader.init(mem.guest(), mem.base);
    try std.testing.expectEqual(Stop.fault, r2.next().stop);
}

test "dlist max_words spin guard bounds both wait-word loops and two-word entries" {
    const wait = encoding.end_of_list | (encoding.argument_wait << encoding.argument_shift);
    var wait_mem: TestGuestMem = .{ .repeat_word = wait };
    var rw = Reader.init(wait_mem.guest(), 0x2000_0000);
    try std.testing.expectEqual(Stop.unmodelled, rw.next().stop);
    try std.testing.expectEqual(encoding.max_words, rw.fetched);

    var entry_mem: TestGuestMem = .{ .repeat_word = encoding.one_index | 4 };
    var re = Reader.init(entry_mem.guest(), 0x2000_0000);
    var entries: u32 = 0;
    while (true) {
        switch (re.next()) {
            .entry => entries += 1,
            .stop => |why| {
                try std.testing.expectEqual(Stop.unmodelled, why);
                break;
            },
        }
    }
    try std.testing.expectEqual(encoding.max_words / 2, entries);
    try std.testing.expectEqual(encoding.max_words, re.fetched);
}

test "dlist cursor wraps cleanly across 32-bit address boundary" {
    var mem: TestGuestMem = .{ .wrap = true };
    mem.words[0] = encoding.one_index | 12;
    mem.words[1] = 0x55AA_1234;
    mem.words[2] = encoding.end_of_list;

    var reader = Reader.init(mem.guest(), 0xFFFF_FFFC);
    try std.testing.expectEqual(Entry{ .index = 12, .value = 0x55AA_1234 }, reader.next().entry);
    try std.testing.expectEqual(@as(u32, 4), reader.cursor);
    try std.testing.expectEqual(Stop.ended, reader.next().stop);
}

const TestGuestMem = struct {
    words: [16]u32 = @splat(0),
    base: u32 = 0x2000_0000,
    count: usize = 0,
    repeat_word: ?u32 = null,
    fault_at: ?u32 = null,
    wrap: bool = false,

    fn guest(self: *TestGuestMem) Guest {
        return .{
            .store = undefined,
            .read_fn = readFn,
            .read_ctx = self,
        };
    }

    fn readFn(ctx: *anyopaque, addr: u32, out: []u8) error{Unmapped}!void {
        const self: *TestGuestMem = @ptrCast(@alignCast(ctx));
        if (self.fault_at) |bad| {
            if (addr == bad) return error.Unmapped;
        }
        if (out.len != 4) return error.Unmapped;
        if (self.repeat_word) |w| {
            std.mem.writeInt(u32, out[0..4], w, .little);
            return;
        }
        if (self.wrap) {
            const idx: usize = switch (addr) {
                0xFFFF_FFFC => 0,
                0 => 1,
                4 => 2,
                else => return error.Unmapped,
            };
            std.mem.writeInt(u32, out[0..4], self.words[idx], .little);
            return;
        }
        if (addr < self.base or (addr - self.base) % 4 != 0) return error.Unmapped;
        const idx = (addr - self.base) / 4;
        if (idx >= self.count) return error.Unmapped;
        std.mem.writeInt(u32, out[0..4], self.words[idx], .little);
    }
};
