//! Crash deduplication and delta-debugging input minimizer (RA8EMU-1441).
//!
//! Computes stable crash signatures from fault kind, faulting PC/LR, SCB fault
//! class bits, and top call-stack frames, tracks unique crashes without host
//! file I/O, and shrinks crashing inputs via ddmin chunk deletion and byte
//! simplification.
const std = @import("std");

const oracle = @import("oracle.zig");

pub const RecordOutcome = enum {
    new_crash,
    shorter_repro,
    duplicate,
};

pub const CrashRecord = struct {
    signature: u64,
    kind: oracle.CrashKind,
    pc: u32,
    lr: u32,
    count: u64 = 1,
    first_exec: u64 = 0,
    best_input_len: usize = 0,
};

/// Compute a canonical deduplication signature for a crash.
pub fn crashSignature(info: *const oracle.CrashInfo) u64 {
    var hasher = std.hash.Wyhash.init(0xC8A5_4516);
    var buf: [4]u8 = undefined;

    std.mem.writeInt(u32, &buf, @backingInt(info.kind), .little);
    hasher.update(&buf);
    std.mem.writeInt(u32, &buf, info.pc, .little);
    hasher.update(&buf);
    std.mem.writeInt(u32, &buf, info.lr, .little);
    hasher.update(&buf);
    // Include fault class flags while ignoring volatile address-valid noise.
    std.mem.writeInt(u32, &buf, info.cfsr & 0xFFFF_7F7F, .little);
    hasher.update(&buf);

    const frames = @min(@as(usize, info.call_stack_len), info.call_stack.len);
    for (0..frames) |i| {
        std.mem.writeInt(u32, &buf, info.call_stack[i], .little);
        hasher.update(&buf);
    }
    return hasher.final();
}

/// Thread-local or coordinator-owned crash deduplicator.
pub const Deduplicator = struct {
    allocator: std.mem.Allocator,
    seen: std.AutoHashMapUnmanaged(u64, CrashRecord) = .empty,
    total_crashes: u64 = 0,

    pub fn init(allocator: std.mem.Allocator) Deduplicator {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Deduplicator) void {
        self.seen.deinit(self.allocator);
        self.* = undefined;
    }

    /// Record a crash observation and classify as new, shorter reproducer, or duplicate.
    pub fn record(
        self: *Deduplicator,
        info: *const oracle.CrashInfo,
        input_len: usize,
        exec_index: u64,
    ) error{OutOfMemory}!struct { signature: u64, outcome: RecordOutcome } {
        const sig = crashSignature(info);
        self.total_crashes += 1;
        if (self.seen.getPtr(sig)) |rec| {
            rec.count += 1;
            if (input_len < rec.best_input_len) {
                rec.best_input_len = input_len;
                return .{ .signature = sig, .outcome = .shorter_repro };
            }
            return .{ .signature = sig, .outcome = .duplicate };
        }
        try self.seen.put(self.allocator, sig, .{
            .signature = sig,
            .kind = info.kind,
            .pc = info.pc,
            .lr = info.lr,
            .count = 1,
            .first_exec = exec_index,
            .best_input_len = input_len,
        });
        return .{ .signature = sig, .outcome = .new_crash };
    }

    pub fn uniqueCount(self: *const Deduplicator) usize {
        return self.seen.count();
    }
};

/// Predicate callback used by `minimize`: returns true when `candidate` still
/// reproduces the target crash signature.
pub const ReproCheck = struct {
    context: *anyopaque,
    checkFn: *const fn (context: *anyopaque, candidate: []const u8) bool,

    pub fn matches(self: ReproCheck, candidate: []const u8) bool {
        return self.checkFn(self.context, candidate);
    }
};

/// Minimize a crashing input using ddmin chunk deletion followed by byte zeroing.
/// Caller owns the returned slice.
pub fn minimize(
    allocator: std.mem.Allocator,
    input: []const u8,
    check: ReproCheck,
    max_attempts: usize,
) error{OutOfMemory}![]u8 {
    var best = try allocator.dupe(u8, input);
    errdefer allocator.free(best);
    if (best.len <= 1 or max_attempts == 0) return best;

    const scratch = try allocator.alloc(u8, best.len);
    defer allocator.free(scratch);

    var attempts: usize = 0;
    best = try shrinkChunks(allocator, best, scratch, check, &attempts, max_attempts);
    simplifyBytes(best, check, &attempts, max_attempts);
    return best;
}

fn shrinkChunks(
    allocator: std.mem.Allocator,
    initial: []u8,
    scratch: []u8,
    check: ReproCheck,
    attempts: *usize,
    max_attempts: usize,
) error{OutOfMemory}![]u8 {
    var best = initial;
    var granularity: usize = 2;
    while (best.len > 1 and attempts.* < max_attempts) {
        const chunk_len = @max(best.len / granularity, 1);
        if (try tryDeleteChunk(allocator, best, chunk_len, scratch, check, attempts, max_attempts)) |next| {
            allocator.free(best);
            best = next;
            continue;
        }
        if (granularity >= best.len) break;
        granularity = @min(granularity * 2, best.len);
    }
    return best;
}

fn tryDeleteChunk(
    allocator: std.mem.Allocator,
    best: []const u8,
    chunk_len: usize,
    scratch: []u8,
    check: ReproCheck,
    attempts: *usize,
    max_attempts: usize,
) error{OutOfMemory}!?[]u8 {
    var pos: usize = 0;
    while (pos < best.len and attempts.* < max_attempts) {
        const end = @min(pos + chunk_len, best.len);
        const cand_len = best.len - (end - pos);
        if (cand_len > 0) {
            @memcpy(scratch[0..pos], best[0..pos]);
            @memcpy(scratch[pos..cand_len], best[end..]);
            attempts.* += 1;
            if (check.matches(scratch[0..cand_len])) return try allocator.dupe(u8, scratch[0..cand_len]);
        }
        pos = end;
    }
    return null;
}

fn simplifyBytes(best: []u8, check: ReproCheck, attempts: *usize, max_attempts: usize) void {
    for (best) |*slot| {
        if (attempts.* >= max_attempts) break;
        const orig = slot.*;
        if (orig == 0) continue;
        slot.* = 0;
        attempts.* += 1;
        if (!check.matches(best)) slot.* = orig;
    }
}

// --- tests ---

const MagicCtx = struct { needle: []const u8 };

fn containsMagic(context: *anyopaque, candidate: []const u8) bool {
    const magic: *const MagicCtx = @ptrCast(@alignCast(context));
    return std.mem.indexOf(u8, candidate, magic.needle) != null;
}

test "Deduplicator separates distinct crashes and prefers shorter reproducers" {
    const allocator = std.testing.allocator;
    var dedup = Deduplicator.init(allocator);
    defer dedup.deinit();

    const c1: oracle.CrashInfo = .{ .kind = .hard_fault, .pc = 0x0200_0100, .lr = 0x0200_0050, .sp = 0x2200_1000 };
    const c2: oracle.CrashInfo = .{ .kind = .bus_fault, .pc = 0x0200_0200, .lr = 0x0200_0050, .sp = 0x2200_1000 };

    const r1 = try dedup.record(&c1, 64, 1);
    try std.testing.expectEqual(RecordOutcome.new_crash, r1.outcome);
    const r2 = try dedup.record(&c1, 64, 2);
    try std.testing.expectEqual(RecordOutcome.duplicate, r2.outcome);
    const r3 = try dedup.record(&c1, 12, 3);
    try std.testing.expectEqual(RecordOutcome.shorter_repro, r3.outcome);
    const r4 = try dedup.record(&c2, 32, 4);
    try std.testing.expectEqual(RecordOutcome.new_crash, r4.outcome);
    try std.testing.expectEqual(@as(usize, 2), dedup.uniqueCount());
    try std.testing.expectEqual(@as(u64, 4), dedup.total_crashes);
}

test "minimize shrinks crashing payload down to the essential bytes" {
    const allocator = std.testing.allocator;
    var magic: MagicCtx = .{ .needle = "RA8!" };
    const check: ReproCheck = .{ .context = &magic, .checkFn = containsMagic };
    const input = "xxxx_noise_padding_RA8!_trailing_junk_123456";
    const minimal = try minimize(allocator, input, check, 256);
    defer allocator.free(minimal);
    try std.testing.expectEqualStrings("RA8!", minimal);
}
