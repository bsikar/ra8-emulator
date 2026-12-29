//! RTOS (`fw_rtos` / `_tx_*` ABI) thread stack canaries for a soak (RA8EMU-619, slice 2).
//!
//! The RTOS fills each new thread's stack with 0xEFEFEFEF before linking it
//! into `_tx_thread_created_ptr`'s circular list, so the lowest stack word
//! (`tx_thread_stack_start`) still holds the fill until the stack overruns.
//! Offsets match the `TX_THREAD` control-block layout on Cortex-M ports:
//! `tx_thread_created_next` sits after TX_THREAD_EXTENSION_1 (empty there)
//! and before EXTENSION_2, so TrustZone and single-zone builds share it.
//!
//! The list is re-read only when `_tx_thread_created_count` moves. Canaries
//! are rebuilt from the list then, so a deleted thread's reused stack is
//! never reported as an overrun.
const std = @import("std");

const max_words = @import("watch.zig").max_words;
const test_soak = @import("soak.zig");
const Watch = @import("watch.zig").Watch;

pub const created_ptr_symbol = "_tx_thread_created_ptr";
pub const created_count_symbol = "_tx_thread_created_count";
const stack_start_offset: u32 = 12;
const created_next_offset: u32 = 136;
/// TX_STACK_FILL without random stack filling.
pub const fill: u32 = 0xEFEF_EFEF;

pub const Threads = struct {
    /// Address of `_tx_thread_created_ptr`; null leaves threads unwatched.
    head: ?u32 = null,
    /// Address of `_tx_thread_created_count`; null re-reads every look.
    count_at: ?u32 = null,
    /// The count the canaries were last built from.
    seen: ?u32 = null,
    /// Byte offset of `tx_thread_stack_start` (overridden from DWARF when available).
    stack_start_offset: u32 = stack_start_offset,
    /// Byte offset of `tx_thread_created_next` (overridden from DWARF when available).
    created_next_offset: u32 = created_next_offset,

    /// Rebuild the stack canaries when the created count has moved.
    /// `memory` is anything with `readWord(address) !u32`.
    pub fn refresh(self: *Threads, watch: *Watch, memory: anytype) void {
        const head = self.head orelse return;
        if (self.count_at) |at| {
            const count = memory.readWord(at) catch return;
            if (self.seen == count) return;
            self.seen = count;
        }
        watch.drop(.stack_canary);
        const first = memory.readWord(head) catch return;
        var thread = first;
        var walked: usize = 0;
        while (thread != 0 and walked < max_words) : (walked += 1) {
            watchStack(watch, memory, thread, self.stack_start_offset);
            thread = memory.readWord(thread +% self.created_next_offset) catch return;
            if (thread == first) return;
        }
    }
};

/// Watch `thread`'s lowest stack word if it still holds the fill.
fn watchStack(watch: *Watch, memory: anytype, thread: u32, offset: u32) void {
    const start = memory.readWord(thread +% offset) catch return;
    for (watch.list()) |word| if (word.address == start) return;
    const now = memory.readWord(start) catch return;
    if (now != fill) return;
    watch.add(.{ .address = start, .expected = fill, .kind = .stack_canary }) catch return;
}

const test_soak_2 = test_soak;

const base: u32 = 0x2000_0000;
const test_head: u32 = base;
const test_count_at: u32 = base + 4;
const thread_a: u32 = base + 0x100;
const thread_b: u32 = base + 0x200;
const stack_a: u32 = base + 0x400;
const stack_b: u32 = base + 0x500;

/// 2 KiB of word memory at 0x2000_0000 holding a two-thread created list.
const Fake = struct {
    words: [512]u32 = @splat(0),

    fn at(self: *Fake, address: u32) *u32 {
        return &self.words[(address - base) / 4];
    }

    pub fn readWord(self: *const Fake, address: u32) !u32 {
        if (address < base or address >= base + 0x800) return error.Unmapped;
        return self.words[(address - base) / 4];
    }

    fn twoThreads() Fake {
        var memory: Fake = .{};
        memory.at(test_head).* = thread_a;
        memory.at(test_count_at).* = 2;
        memory.at(thread_a + test_soak_2.threads.stack_start_offset).* = stack_a;
        memory.at(thread_a + test_soak_2.threads.created_next_offset).* = thread_b;
        memory.at(thread_b + test_soak_2.threads.stack_start_offset).* = stack_b;
        memory.at(thread_b + test_soak_2.threads.created_next_offset).* = thread_a;
        memory.at(stack_a).* = test_soak_2.threads.fill;
        memory.at(stack_b).* = test_soak_2.threads.fill;
        return memory;
    }
};

fn armed() test_soak_2.Soak {
    var run: test_soak_2.Soak = .{ .armed = true };
    run.threads = .{ .head = test_head, .count_at = test_count_at };
    return run;
}

test "every created thread's filled stack start is watched" {
    var run = armed();
    var memory = Fake.twoThreads();
    run.check(&memory, 0);
    try std.testing.expectEqual(@as(usize, 2), run.watch.list().len);
    try std.testing.expectEqual(stack_a, run.watch.list()[0].address);
    try std.testing.expectEqual(stack_b, run.watch.list()[1].address);
    try std.testing.expect(run.event == null);
}

test "an overrun canary ends the soak naming its word" {
    var run = armed();
    var memory = Fake.twoThreads();
    run.check(&memory, 0);
    memory.at(stack_b).* = 0x1234_5678;
    run.check(&memory, 60_000_000_000);
    const event = run.event orelse return error.NoEvent;
    try std.testing.expectEqual(test_soak_2.Kind.stack_canary, event.kind);
    try std.testing.expectEqual(@as(?u32, stack_b), event.word);
    try std.testing.expectEqual(@as(u64, 60_000_000_000), event.at_ns);
}

test "a stack without the fill is not watched" {
    var run = armed();
    var memory = Fake.twoThreads();
    memory.at(stack_a).* = 0;
    run.check(&memory, 0);
    try std.testing.expectEqual(@as(usize, 1), run.watch.list().len);
    try std.testing.expectEqual(stack_b, run.watch.list()[0].address);
}

test "a deleted thread's stack is dropped when the count moves" {
    var run = armed();
    var memory = Fake.twoThreads();
    run.check(&memory, 0);
    memory.at(test_count_at).* = 1;
    memory.at(thread_a + test_soak_2.threads.created_next_offset).* = thread_a;
    run.check(&memory, 1);
    memory.at(stack_b).* = 0;
    run.check(&memory, 2);
    try std.testing.expect(run.event == null);
    try std.testing.expectEqual(@as(usize, 1), run.watch.list().len);
}

test "an unchanged count does not re-read the list" {
    var run = armed();
    var memory = Fake.twoThreads();
    run.check(&memory, 0);
    memory.at(test_head).* = 0;
    run.check(&memory, 1);
    try std.testing.expectEqual(@as(usize, 2), run.watch.list().len);
}

test "an empty list or no ThreadX watches nothing" {
    var none: test_soak_2.Soak = .{ .armed = true };
    var memory = Fake.twoThreads();
    none.check(&memory, 0);
    try std.testing.expectEqual(@as(usize, 0), none.watch.list().len);
    var run = armed();
    memory.at(test_head).* = 0;
    run.check(&memory, 0);
    try std.testing.expectEqual(@as(usize, 0), run.watch.list().len);
}
