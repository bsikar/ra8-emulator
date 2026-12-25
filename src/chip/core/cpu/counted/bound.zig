//! How many more trips of a bounded poll take the path the last one took
//! (RA8EMU-602).
//!
//! The watch hands over one trip: its decoded instructions, the registers
//! before each, and how every register and RAM word moved between this
//! trip's head and the last one's (its delta). This follows each moving
//! value through the trip. MOV, ADD and SUB keep a value affine, and so
//! does a whole-word load or store of it. Anything else that touches one
//! refuses the trip: an opaque op, a byte access, an address base, BX, a
//! push, or an instruction the table does not know. A value that stood
//! still for two trips is not proof it never moves (an LSR of a counter
//! does that), which is why the trip is followed and not just compared.
//!
//! A decision can only change through the flags. A flag setter fed by a
//! moving value is fine when a later setter in the same trip replaces all of
//! its flags before anything reads them (dead). Flags that reach the head
//! are not dead: a skip ends there with the traced trip's xPSR, so they have
//! to be the ones every skipped trip leaves. A live setter must be a CMP,
//! ADD, SUB or MOVS of one moving
//! value against a still one; its flags then stay put until the value
//! reaches one of a few points around that still value or the sign and
//! carry boundaries. The answer is the whole trips strictly before the
//! nearest such point. CBZ and CBNZ on a moving value decide the same way
//! as a compare of it with zero, with no flags to follow (RA8EMU-610).
//!
//! This only checks that the deltas hang together through the trip's code;
//! the watch checks the concrete ones (three heads, two equal steps)
//! before it asks.
const std = @import("std");

const td = @import("../trip_decode.zig");

const chip_root = @import("../../../root.zig");

pub const max_words: usize = 8;
/// The largest per-trip step followed; anything faster is refused.
const max_delta: i64 = 0xFFFF;
const unbounded: u64 = std.math.maxInt(u64);

pub const Word = struct { address: u32, delta: i64 };

pub const Trace = struct {
    steps: []const td.Step,
    /// R0..R15 before each step, in the traced trip.
    regs: []const [16]u32,
    /// How each register moved from the last trip's head to this one's.
    head: [16]i64,
    /// How each RAM word that changed moved, at most `max_words` of them.
    words: []const Word,
};

const Slot = struct { address: u32, now: i64, head: i64 };

const State = struct {
    trace: Trace,
    taint: [16]i64,
    slots: [max_words]Slot = undefined,
    used: usize = 0,
    bound: u64 = unbounded,

    fn of(self: *const State, r: ?u4) i64 {
        const reg = r orelse return 0;
        return if (reg == 15) 0 else self.taint[reg];
    }

    fn find(self: *const State, address: u32, size: u3) ?usize {
        if (size == 0) return null;
        const lo: u64 = address;
        const hi: u64 = lo + size;
        for (self.slots[0..self.used], 0..) |slot, k| {
            const slo: u64 = slot.address;
            if (lo < slo + 4 and slo < hi) return k;
        }
        return null;
    }

    fn wordTaint(self: *const State, address: u32, size: u3) ?i64 {
        const k = self.find(address, size) orelse return 0;
        const slot = self.slots[k];
        if (slot.now == 0 and slot.head == 0) return 0;
        if (size != 4 or slot.address != address) return null;
        return slot.now;
    }

    fn setWord(self: *State, address: u32, size: u3, t: i64) bool {
        if (self.find(address, size)) |k| {
            if (self.slots[k].address != address or size != 4) return t == 0 and self.slots[k].now == 0;
            self.slots[k].now = t;
            return true;
        }
        if (t == 0) return true;
        if (self.used == max_words or size != 4) return false;
        self.slots[self.used] = .{ .address = address, .now = t, .head = 0 };
        self.used += 1;
        return true;
    }
};

/// Whole trips after the traced one that take its path, `unbounded` when no
/// decision depends on a moving value, or null when the trip cannot be
/// counted.
pub fn trips(trace: Trace) ?u64 {
    if (trace.steps.len == 0 or trace.steps.len != trace.regs.len) return null;
    if (trace.words.len > max_words) return null;
    if (trace.head[13] != 0 or trace.head[14] != 0 or trace.head[15] != 0) return null;
    var state = State{ .trace = trace, .taint = trace.head };
    for (trace.words) |word| {
        if (word.address % 4 != 0) return null;
        state.slots[state.used] = .{ .address = word.address, .now = word.delta, .head = word.delta };
        state.used += 1;
    }
    for (trace.steps, 0..) |_, i| {
        if (!step(&state, i)) return null;
    }
    if (!std.mem.eql(i64, &state.taint, &trace.head)) return null;
    for (state.slots[0..state.used]) |slot| {
        if (slot.now != slot.head) return null;
    }
    return state.bound;
}

fn step(self: *State, i: usize) bool {
    const s = self.trace.steps[i];
    const now = self.trace.regs[i];
    switch (s.form) {
        .unknown => return false,
        .hint, .branch, .cond_branch => {},
        .call => self.taint[14] = 0,
        .cbz => return zeroTest(self, s, now),
        .bx => return self.of(s.rm) == 0,
        .opaque_alu => {
            if (self.of(s.rn) != 0 or self.of(s.rm) != 0) return false;
            if (s.rd) |rd| self.taint[rd] = 0;
        },
        .move, .add, .sub, .compare => return arithmetic(self, i, s, now),
        .load => return load(self, s, now),
        .store => return store(self, s, now),
        .push => return push(self, s, now),
        .pop => return pop(self, s, now),
    }
    return true;
}

fn arithmetic(self: *State, i: usize, s: td.Step, now: [16]u32) bool {
    const a = if (s.form == .move) 0 else self.of(s.rn);
    const b = self.of(s.rm);
    const other: u32 = if (s.rm) |rm| now[rm] else s.imm;
    const result: i64 = switch (s.form) {
        .move => b,
        .add => std.math.add(i64, a, b) catch return false,
        .sub, .compare => std.math.sub(i64, a, b) catch return false,
        else => return false,
    };
    if (s.sets_flags and (a != 0 or b != 0) and !dead(self.trace.steps, i)) {
        if (!boundFlagged(self, s, now, a, b, other)) return false;
    }
    if (s.form != .compare) self.taint[s.rd orelse return false] = result;
    return true;
}

fn boundFlagged(self: *State, s: td.Step, now: [16]u32, a: i64, b: i64, other: u32) bool {
    if (a != 0 and b != 0) return false;
    const moving = if (a != 0) a else b;
    if (moving > max_delta or moving < -max_delta) return false;
    const x = if (a != 0) now[s.rn orelse return false] else other;
    const still: u32 = switch (s.form) {
        .move => 0,
        .add => 0 -% (if (a != 0) other else now[s.rn orelse return false]),
        else => if (a != 0) other else now[s.rn orelse return false],
    };
    self.bound = @min(self.bound, limit(x, moving, still));
    return true;
}

/// CBZ or CBNZ: a moving value's branch can only flip near zero.
fn zeroTest(self: *State, s: td.Step, now: [16]u32) bool {
    const moving = self.of(s.rn);
    if (moving == 0) return true;
    if (moving > max_delta or moving < -max_delta) return false;
    const rn = s.rn orelse return false;
    self.bound = @min(self.bound, limit(now[rn], moving, 0));
    return true;
}

/// Whether nothing reads the flags step `i` sets before something sets them
/// again before this trip ends. Flags reaching its head remain observable.
/// Only ADDS, SUBS and CMP write all of NZCV: a MOVS or a logical op after
/// step `i` leaves its carry and overflow standing, so the scan goes on.
fn dead(steps: []const td.Step, i: usize) bool {
    for (steps[i + 1 ..]) |next| {
        if (next.reads_flags) return false;
        if (next.sets_flags and writesAll(next.form)) return true;
    }
    return false;
}

fn writesAll(form: td.Form) bool {
    return form == .add or form == .sub or form == .compare;
}

/// Trips after the traced one before `x`, moving by `delta` a trip, reaches a
/// point where the flags of comparing it with `still` could change.
pub fn limit(x: u32, delta: i64, still: u32) u64 {
    if (delta == 0) return unbounded;
    const pace: u64 = @abs(delta);
    const points = [_]u32{
        still -% 1,           still,                still +% 1,
        still +% 0x7FFF_FFFF, still +% 0x8000_0000, still +% 0x8000_0001,
        0x7FFF_FFFF,          0x8000_0000,          0xFFFF_FFFF,
        0,
    };
    var best: u64 = unbounded;
    for (points) |point| {
        const dist: u64 = if (delta > 0) point -% x else x -% point;
        if (dist == 0) continue;
        best = @min(best, (dist - 1) / pace);
    }
    return best;
}

fn addressOf(s: td.Step, now: [16]u32) ?u32 {
    const rn = s.rn orelse return null;
    const base = now[rn];
    return if (s.post_index) base else base +% s.imm;
}

fn load(self: *State, s: td.Step, now: [16]u32) bool {
    const rd = s.rd orelse return false;
    const rn = s.rn orelse return false;
    if (rn == 15) {
        self.taint[rd] = 0;
        return true;
    }
    if (self.of(s.rn) != 0) return false;
    const addr = addressOf(s, now) orelse return false;
    const t = self.wordTaint(addr, s.size) orelse return false;
    if (rd == 15 and t != 0) return false;
    self.taint[rd] = t;
    return true;
}

fn store(self: *State, s: td.Step, now: [16]u32) bool {
    const rn = s.rn orelse return false;
    if (rn == 15 or self.of(s.rn) != 0) return false;
    const addr = addressOf(s, now) orelse return false;
    return self.setWord(addr, s.size, self.of(s.rd));
}

fn push(self: *State, s: td.Step, now: [16]u32) bool {
    const list: u16 = @truncate(s.imm);
    var at = now[13] -% 4 * @as(u32, @popCount(list));
    for (0..16) |r| {
        if (list & (@as(u16, 1) << @intCast(r)) == 0) continue;
        if (self.taint[r] != 0) return false;
        if (!self.setWord(at, 4, 0)) return false;
        at +%= 4;
    }
    return true;
}

fn pop(self: *State, s: td.Step, now: [16]u32) bool {
    const list: u16 = @truncate(s.imm);
    var at = now[13];
    for (0..16) |r| {
        if (list & (@as(u16, 1) << @intCast(r)) == 0) continue;
        const t = self.wordTaint(at, 4) orelse return false;
        if (r == 15 and t != 0) return false;
        if (r != 15) self.taint[r] = t;
        at +%= 4;
    }
    return true;
}

const test_td = chip_root.core.cpu.cpu.trip_decode;

const cb = @This();

const max = 8;

/// A trip under test: narrow encodings, and the registers before each.
const Trip = struct {
    steps: [max]test_td.Step = undefined,
    regs: [max][16]u32 = undefined,
    len: usize = 0,
    head: [16]i64 = @splat(0),

    fn add(self: *Trip, hw: u16, before: [16]u32) void {
        self.steps[self.len] = test_td.decode(hw, 0);
        self.regs[self.len] = before;
        self.len += 1;
    }

    fn trips(self: *const Trip, words: []const cb.Word) ?u64 {
        return cb.trips(.{
            .steps = self.steps[0..self.len],
            .regs = self.regs[0..self.len],
            .head = self.head,
            .words = words,
        });
    }
};

fn test_regs(pairs: []const [2]u32) [16]u32 {
    var out: [16]u32 = @splat(0);
    out[13] = 0x2200_0F00;
    for (pairs) |pair| {
        out[pair[0]] = pair[1];
    }
    return out;
}

/// NZCV, in that order from bit 3, of ADDS (`a + b`) or of SUBS and CMP
/// (`a - b`), worked out apart from the core and from `limit`.
fn flags(a: u32, b: u32, subtract: bool) u4 {
    const wide: u64 = if (subtract) @as(u64, a) + ~b + 1 else @as(u64, a) + b;
    const result: u32 = @truncate(wide);
    const n: u4 = @intCast(result >> 31);
    const z: u4 = @intFromBool(result == 0);
    const c: u4 = @intFromBool(wide >> 32 != 0);
    const sign = if (subtract) (a ^ b) & (a ^ result) else ~(a ^ b) & (a ^ result);
    return n << 3 | z << 2 | c << 1 | @as(u4, @intCast(sign >> 31));
}

/// The slow way round: how many trips after the traced one a setter fed
/// `x`, moving by `delta` a trip, leaves the `kept` flags it left in the
/// traced trip. Counts no further than `most`.
fn slowTrips(x: u32, delta: i32, other: u32, subtract: bool, kept: u4, most: u64) u64 {
    const traced = flags(x, other, subtract) & kept;
    var now = x;
    var count: u64 = 0;
    while (count < most) : (count += 1) {
        now +%= @as(u32, @bitCast(delta));
        if (flags(now, other, subtract) & kept != traced) break;
    }
    return count;
}

const nzcv: u4 = 0b1111;

test "a flag setter whose flags reach the loop head is bounded" {
    // adds r3,#1 ; b loop. A skip ends at the head with the traced xPSR, so
    // these flags are live although nothing in the loop reads them.
    var trip = Trip{};
    trip.head[3] = 1;
    trip.add(0x3301, test_regs(&.{.{ 3, 0x7FFF_FFF0 }}));
    trip.add(0xE7FD, test_regs(&.{.{ 3, 0x7FFF_FFF1 }}));
    // Stepped one at a time, N and V first change on the 15th trip after,
    // when 0x7FFF_FFFF + 1 goes negative: 14 trips keep the traced flags.
    const slow = slowTrips(0x7FFF_FFF0, 1, 1, false, nzcv, 100);
    try std.testing.expectEqual(@as(u64, 14), slow);
    // The bound stops strictly before the guard point one short of that
    // (0x7FFF_FFFE), so it is the 13 trips before it: never past `slow`.
    try std.testing.expectEqual(@as(?u64, slow - 1), trip.trips(&.{}));
}

test "a setter that leaves carry and overflow standing does not make them dead" {
    // adds r3,#1 ; movs r1,#5 ; b loop. MOVS rewrites N and Z only, so the
    // head still sees the C and V of the ADDS, and its carry out at the wrap.
    var trip = Trip{};
    trip.head[3] = 1;
    trip.add(0x3301, test_regs(&.{.{ 3, 0xFFFF_FFF0 }}));
    trip.add(0x2105, test_regs(&.{.{ 3, 0xFFFF_FFF1 }}));
    trip.add(0xE7FC, test_regs(&.{ .{ 3, 0xFFFF_FFF1 }, .{ 1, 5 } }));
    const slow = slowTrips(0xFFFF_FFF0, 1, 1, false, 0b0011, 100);
    try std.testing.expectEqual(@as(u64, 14), slow);
    try std.testing.expectEqual(@as(?u64, slow - 1), trip.trips(&.{}));
    // The same with a reader of that carry inside the trip: bcc loop.
    trip.steps[2] = test_td.decode(0xD3FC, 0);
    try std.testing.expectEqual(@as(?u64, slow - 1), trip.trips(&.{}));
}

test "only a later flag setter in the same trip makes flags dead" {
    // The first ADDS may cross a boundary, but the last ADDS flags reach
    // the head. Wrapping to the first setter cannot make them dead.
    var trip = Trip{};
    trip.head[3] = 1;
    trip.head[4] = 1;
    trip.add(0x3301, test_regs(&.{ .{ 3, 10 }, .{ 4, 0x7FFF_FFF0 } }));
    trip.add(0x3401, test_regs(&.{ .{ 3, 11 }, .{ 4, 0x7FFF_FFF0 } }));
    trip.add(0xE7FC, test_regs(&.{ .{ 3, 11 }, .{ 4, 0x7FFF_FFF1 } }));
    // R3 at 10 is 2^31 trips from any boundary, so only R4's ADDS can bound
    // this: 14 trips keep its flags, and the bound stops one guard point
    // short of that.
    const slow = slowTrips(0x7FFF_FFF0, 1, 1, false, nzcv, 100);
    try std.testing.expectEqual(@as(u64, 14), slow);
    try std.testing.expectEqual(@as(?u64, slow - 1), trip.trips(&.{}));
    // With R4 still, the first ADDS stays dead and nothing bounds the trip.
    trip.head[4] = 0;
    trip.steps[1] = test_td.decode(0x2C01, 0);
    trip.regs[2] = test_regs(&.{ .{ 3, 11 }, .{ 4, 0x7FFF_FFF0 } });
    try std.testing.expectEqual(@as(?u64, cb.unbounded), trip.trips(&.{}));
}

test "an up-count to a register limit stops short of the limit" {
    // adds r0,#1 ; cmp r0,r1 ; bls loop. The ADDS flags are dead.
    var trip = Trip{};
    trip.head[0] = 1;
    trip.add(0x3001, test_regs(&.{ .{ 0, 10 }, .{ 1, 100 } }));
    trip.add(0x4288, test_regs(&.{ .{ 0, 11 }, .{ 1, 100 } }));
    trip.add(0xD9FC, test_regs(&.{ .{ 0, 11 }, .{ 1, 100 } }));
    // The compare sees 11 now; 99 is 88 trips off, so 87 are safe.
    try std.testing.expectEqual(@as(?u64, 87), trip.trips(&.{}));
}

test "a down-count whose SUBS feeds BNE is bounded by the SUBS itself" {
    // subs r2,#1 ; bne loop
    var trip = Trip{};
    trip.head[2] = -1;
    trip.add(0x3A01, test_regs(&.{.{ 2, 50 }}));
    trip.add(0xD1FD, test_regs(&.{.{ 2, 49 }}));
    try std.testing.expectEqual(@as(?u64, 47), trip.trips(&.{}));
}

test "a counter kept in a stack word, as internal_ns_ipc_recv keeps it" {
    // ldr r3,[r7,#20] ; adds r3,#1 ; str r3,[r7,#20] ; ldr r3,[r7,#20] ;
    // ldr r2,[pc,#12] ; cmp r3,r2 ; bls loop
    const frame: u32 = 0x2200_0E00;
    var trip = Trip{};
    trip.head[3] = 1;
    trip.add(0x697B, test_regs(&.{ .{ 7, frame }, .{ 3, 41 } }));
    trip.add(0x3301, test_regs(&.{ .{ 7, frame }, .{ 3, 41 } }));
    trip.add(0x617B, test_regs(&.{ .{ 7, frame }, .{ 3, 42 } }));
    trip.add(0x697B, test_regs(&.{ .{ 7, frame }, .{ 3, 42 } }));
    trip.add(0x4A03, test_regs(&.{ .{ 7, frame }, .{ 3, 42 } }));
    trip.add(0x4293, test_regs(&.{ .{ 7, frame }, .{ 3, 42 }, .{ 2, 999_999 } }));
    trip.add(0xD9E4, test_regs(&.{ .{ 7, frame }, .{ 3, 42 }, .{ 2, 999_999 } }));
    const words = [_]cb.Word{.{ .address = frame + 20, .delta = 1 }};
    try std.testing.expectEqual(@as(?u64, 999_998 - 42 - 1), trip.trips(&words));
}

test "a poll whose decisions read nothing that moves is unbounded" {
    // adds r0,#1 ; ldr r3,[r5] ; cmp r3,r2 ; bne loop
    var trip = Trip{};
    trip.head[0] = 1;
    trip.add(0x3001, test_regs(&.{ .{ 0, 5 }, .{ 5, 0x2200_0100 } }));
    trip.add(0x682B, test_regs(&.{ .{ 0, 6 }, .{ 5, 0x2200_0100 } }));
    trip.add(0x4293, test_regs(&.{ .{ 0, 6 }, .{ 5, 0x2200_0100 } }));
    trip.add(0xD1FB, test_regs(&.{ .{ 0, 6 }, .{ 5, 0x2200_0100 } }));
    try std.testing.expectEqual(@as(?u64, cb.unbounded), trip.trips(&.{}));
}

test "a shift of the counter or a moving base is refused" {
    var shifted = Trip{};
    shifted.head[0] = 1;
    shifted.add(0x3001, test_regs(&.{.{ 0, 5 }}));
    shifted.add(0x0A03, test_regs(&.{.{ 0, 6 }})); // lsrs r3,r0,#8
    shifted.add(0xD1FC, test_regs(&.{.{ 0, 6 }}));
    try std.testing.expectEqual(@as(?u64, null), shifted.trips(&.{}));

    var tested = Trip{};
    tested.head[0] = 1;
    tested.add(0x3001, test_regs(&.{.{ 0, 5 }}));
    tested.add(0xB900, test_regs(&.{.{ 0, 6 }})); // cbnz r0
    // A CBNZ on the counter is bounded like a compare with zero (RA8EMU-610).
    try std.testing.expectEqual(@as(?u64, cb.limit(6, 1, 0)), tested.trips(&.{}));

    var walked = Trip{};
    walked.head[0] = 4;
    walked.add(0x6801, test_regs(&.{.{ 0, 0x2200_0000 }})); // ldr r1,[r0]
    walked.add(0x3004, test_regs(&.{.{ 0, 0x2200_0000 }})); // adds r0,#4
    walked.add(0xE7FC, test_regs(&.{.{ 0, 0x2200_0004 }}));
    try std.testing.expectEqual(@as(?u64, null), walked.trips(&.{}));
}

test "a value that starts moving inside the trip, or a moving SP, is refused" {
    // mov r1,r0 ; adds r0,#1 ; b loop. R1 copies the counter, so it moves
    // between trips although the head said it stood still.
    var trip = Trip{};
    trip.head[0] = 1;
    trip.add(0x4601, test_regs(&.{.{ 0, 10 }}));
    trip.add(0x3001, test_regs(&.{ .{ 0, 10 }, .{ 1, 10 } }));
    trip.add(0xE7FC, test_regs(&.{ .{ 0, 11 }, .{ 1, 10 } }));
    try std.testing.expectEqual(@as(?u64, null), trip.trips(&.{}));
    trip.head[1] = 1;
    // The copy now hangs together, but the ADDS flags reach the head and
    // move at the sign boundary: 10 + n + 1 first goes negative on trip
    // 0x7FFF_FFFF - 10, so every trip up to the one before keeps them.
    const exact: u32 = 0x7FFF_FFFF - 10 - 1;
    const traced = flags(10, 1, false);
    try std.testing.expectEqual(traced, flags(10 + exact, 1, false));
    try std.testing.expect(traced != flags(10 + exact + 1, 1, false));
    try std.testing.expectEqual(@as(u64, 4096), slowTrips(10, 1, 1, false, nzcv, 4096));
    try std.testing.expectEqual(@as(u64, 4096), slowTrips(10 + exact - 4096, 1, 1, false, nzcv, 5000));
    // One guard point short of that, as everywhere.
    try std.testing.expectEqual(@as(?u64, exact - 1), trip.trips(&.{}));
    trip.head[13] = 4;
    try std.testing.expectEqual(@as(?u64, null), trip.trips(&.{}));
}

test "limit stops before the still value, the sign boundary and the wrap" {
    try std.testing.expectEqual(@as(u64, 7), cb.limit(10, 1, 19));
    try std.testing.expectEqual(@as(u64, 0), cb.limit(18, 1, 19));
    try std.testing.expectEqual(@as(u64, 2), cb.limit(0x7FFF_FFFC, 1, 0xFFFF_0000));
    try std.testing.expectEqual(@as(u64, 4), cb.limit(10, -2, 0));
    try std.testing.expectEqual(@as(u64, 1), cb.limit(0xFFFF_FFFD, 1, 3));
    try std.testing.expectEqual(cb.unbounded, cb.limit(5, 0, 5));
}

test "a CBZ on the down-counter, as txm_fault_cpu1's main polls" {
    // cbz r1,out ; ldr r5,[r2] ; cmp r5,r4 ; bne skip ; skip: subs r1,#1 ; b loop
    const shared: u32 = 0x2210_0000;
    const mark: u32 = 0x5A5A_0001;
    var trip = Trip{};
    trip.head[1] = -1;
    trip.add(0xB181, test_regs(&.{ .{ 1, 1000 }, .{ 2, shared }, .{ 4, mark } }));
    trip.add(0x6815, test_regs(&.{ .{ 1, 1000 }, .{ 2, shared }, .{ 4, mark } }));
    trip.add(0x42A5, test_regs(&.{ .{ 1, 1000 }, .{ 2, shared }, .{ 4, mark } }));
    trip.add(0xD109, test_regs(&.{ .{ 1, 1000 }, .{ 2, shared }, .{ 4, mark } }));
    trip.add(0x3901, test_regs(&.{ .{ 1, 1000 }, .{ 2, shared }, .{ 4, mark } }));
    trip.add(0xE7EF, test_regs(&.{ .{ 1, 999 }, .{ 2, shared }, .{ 4, mark } }));
    // The CBZ alone: zero is 1000 trips off and one is 999, so 998 are safe.
    try std.testing.expectEqual(@as(u64, 998), cb.limit(1000, -1, 0));
    // The SUBS flags reach the head through `b loop`, and CBZ reads none, so
    // they bound the trip too. Stepped, Z first sets on trip 999 (1 - 1),
    // so 998 trips keep the traced flags; its guard point is two, not one.
    const slow = slowTrips(1000, -1, 1, true, nzcv, 5000);
    try std.testing.expectEqual(@as(u64, 998), slow);
    try std.testing.expectEqual(@as(?u64, slow - 1), trip.trips(&.{}));
}

test "a CBNZ on a moving value sitting at zero allows no trips" {
    // cbnz r0,out ; adds r0,#1 ; b loop
    var trip = Trip{};
    trip.head[0] = 1;
    trip.add(0xB908, test_regs(&.{.{ 0, 0 }}));
    trip.add(0x3001, test_regs(&.{.{ 0, 0 }}));
    trip.add(0xE7FC, test_regs(&.{.{ 0, 1 }}));
    try std.testing.expectEqual(@as(?u64, 0), trip.trips(&.{}));
}

test "a CBZ on a value faster than the followed pace is refused" {
    // cbz r0,out ; b loop, with the head saying r0 moves 0x10000 a trip
    var trip = Trip{};
    trip.head[0] = 0x1_0000;
    trip.add(0xB108, test_regs(&.{.{ 0, 5 }}));
    trip.add(0xE7FD, test_regs(&.{.{ 0, 5 }}));
    try std.testing.expectEqual(@as(?u64, null), trip.trips(&.{}));
}

test "counted bound handles live MOVS of moving register without null-rn panic" {
    // ADDS r0, #1 (0x3001); MOVS r1, r0 (0x0001: form=.move, sets_flags=true, rn=null); B back (0xE7FC)
    var t: Trip = .{};
    t.head[0] = 1;
    t.head[1] = 1;
    t.add(0x3001, test_regs(&.{.{ 0, 10 }}));
    t.add(0x0001, test_regs(&.{.{ 0, 11 }}));
    t.add(0xE7FC, test_regs(&.{ .{ 0, 11 }, .{ 1, 11 } }));
    const bound = t.trips(&.{}) orelse return error.ExpectedBound;
    try std.testing.expect(bound > 0);
}

test "counted bound State.find detects top-of-memory 0xFFFF_FFFC slot without u32 wraparound" {
    var st = State{
        .trace = .{ .steps = &.{}, .regs = &.{}, .head = @splat(0), .words = &.{} },
        .taint = @splat(0),
    };
    st.slots[0] = .{ .address = 0xFFFF_FFFC, .now = 1, .head = 1 };
    st.used = 1;
    try std.testing.expectEqual(@as(?usize, 0), st.find(0xFFFF_FFFC, 4));
    try std.testing.expectEqual(@as(?usize, 0), st.find(0xFFFF_FFFD, 1));
    try std.testing.expectEqual(@as(?usize, null), st.find(0xFFFF_FFFC, 0));
    try std.testing.expectEqual(@as(?i64, 1), st.wordTaint(0xFFFF_FFFC, 4));
    try std.testing.expectEqual(@as(?i64, null), st.wordTaint(0xFFFF_FFFD, 1));
}

test "counted bound refuses overflowing i64 deltas cleanly instead of panicking" {
    var t: Trip = .{};
    t.head[0] = std.math.maxInt(i64);
    t.head[1] = 1;
    // ADD r0, r0, r1 (0x4408) -> a + b overflows i64 -> must return null.
    t.add(0x4408, test_regs(&.{ .{ 0, 1 }, .{ 1, 1 } }));
    try std.testing.expectEqual(@as(?u64, null), t.trips(&.{}));
}
