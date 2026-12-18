//! Armv8.1-M low-overhead loops: DLS, WLS and LE.
//!
//! The RA8D2 core is a Cortex-M85, and a compiler told to target one emits
//! these three instructions for an ordinary counted loop, `memcpy` and
//! `memset` included. A Cortex-M33 model is Armv8.0-M and rejects
//! the encoding and a real image stops in its C startup before it reaches
//! main(). They are decoded here and stepped by the Zig core in
//! src/chip/core/cpu/ops/lob.zig, which is far more honest than telling a
//! compiler not to emit them.
//!
//! LETP and the rest of the tail-predicated family belong to MVE and are
//! deliberately absent: predication changes how the loop body executes, not
//! just how it counts, so stepping the counter alone would run the body wrong
//! and look like it worked.

const std = @import("std");

pub const Kind = enum { dls, wls, le };

pub const Instruction = struct {
    kind: Kind,
    /// Rn for DLS and WLS. LE reads LR and leaves this zero.
    source: u4 = 0,
    /// Branch distance in bytes: forward for WLS, backward for LE.
    offset: u32 = 0,
};

/// The encoding, grouped rather than left loose so the decoder below reads as
/// the thing it implements.
pub const encoding = struct {
    /// Both halfwords, so a caller knows how far to step past one.
    pub const width: u32 = 4;
    /// DLS and WLS share a first halfword: 0xF04n, with n the source register.
    pub const setup_mask: u16 = 0xFFF0;
    pub const setup: u16 = 0xF040;
    pub const source_mask: u16 = 0x000F;
    /// LE has no source register, so its Rn field reads as 0xF.
    pub const le_first: u16 = 0xF00F;
    /// LETP, the MVE tail-predicated loop end. Named to be refused, not run.
    pub const letp_first: u16 = 0xF01F;
    /// The second halfword tells the two apart: 0xE001 sets a counter and
    /// stays put, 0xCxxx carries a branch.
    pub const dls_second: u16 = 0xE001;
    pub const branch_mask: u16 = 0xF000;
    pub const branch: u16 = 0xC000;
    /// The branch distance sits in bits [10:1], already scaled by two, with
    /// bit 11 as the halfword LSB. Doubling that count gives bytes.
    pub const distance_mask: u16 = 0x07FE;
    pub const distance_lsb: u4 = 11;
};

/// The instruction at a PC, or null when those four bytes are something else.
/// Null is the important answer: it leaves a genuine undefined encoding a
/// fault, rather than quietly stepping over it.
pub fn decode(first: u16, second: u16) ?Instruction {
    if (second & encoding.branch_mask == encoding.branch) {
        if (second & 1 == 0) return null;
        const distance = branchDistance(second);
        if (first == encoding.le_first) return .{ .kind = .le, .offset = distance };
        if (first & encoding.setup_mask == encoding.setup) return .{
            .kind = .wls,
            .source = @truncate(first & encoding.source_mask),
            .offset = distance,
        };
        return null;
    }
    if (second == encoding.dls_second and first & encoding.setup_mask == encoding.setup) {
        return .{ .kind = .dls, .source = @truncate(first & encoding.source_mask) };
    }
    return null;
}

fn branchDistance(second: u16) u32 {
    const halfwords: u32 = (second & encoding.distance_mask) |
        ((second >> encoding.distance_lsb) & 1);
    return halfwords * 2;
}

/// What one of these does to the machine: where the core goes next, and the
/// loop counter when it changes. A null `lr` means the instruction left the
/// counter alone, which is not the same as writing it back unchanged.
pub const Step = struct {
    next_pc: u32,
    lr: ?u32 = null,
};

pub fn step(instruction: Instruction, pc: u32, source: u32, lr: u32) Step {
    const after = pc +% encoding.width;
    return switch (instruction.kind) {
        // DLS loads the counter and falls through: the loop always runs once.
        .dls => .{ .next_pc = after, .lr = source },
        // WLS is DLS with the zero-trip case: a count of zero skips the body
        // entirely rather than wrapping to four billion iterations.
        .wls => if (source == 0)
            .{ .next_pc = after +% instruction.offset }
        else
            .{ .next_pc = after, .lr = source },
        // LE decrements first and branches only on a non-zero result, which
        // is what makes `DLS LR, Rn` run the body exactly Rn times: the last
        // iteration has already executed by the time the counter reaches
        // zero. Decrementing after the branch test instead runs the body once
        // too often, and against a memcpy that is a silent overrun rather
        // than a fault. LR at zero on entry falls through untouched rather
        // than wrapping to four billion.
        .le => if (lr == 0)
            .{ .next_pc = after }
        else if (lr == 1)
            .{ .next_pc = after, .lr = 0 }
        else
            .{ .next_pc = after -% instruction.offset, .lr = lr - 1 },
    };
}

/// How often the run needed this. Reported at the end so a run that leans on
/// the hook says so, instead of the CPU model's gap passing unnoticed.
pub const Loops = struct {
    stepped: usize = 0,

    pub fn quiet(self: Loops) bool {
        return self.stepped == 0;
    }
};

const lob = @This();

test "DLS decodes with its source register" {
    // f040 e001  dls lr, r0
    const zero = lob.decode(0xF040, 0xE001).?;
    try std.testing.expectEqual(lob.Kind.dls, zero.kind);
    try std.testing.expectEqual(@as(u4, 0), zero.source);
    // f043 e001  dls lr, r3 ... f04e e001  dls lr, lr
    try std.testing.expectEqual(@as(u4, 3), lob.decode(0xF043, 0xE001).?.source);
    try std.testing.expectEqual(@as(u4, 14), lob.decode(0xF04E, 0xE001).?.source);
}

test "LE decodes its backward distance" {
    // The three at the top of the generated loop nest, at 0x02, 0x08 and
    // 0x0e, every one of them branching to 0x00.
    const cases = [_]struct { second: u16, bytes: u32 }{
        .{ .second = 0xC803, .bytes = 6 },
        .{ .second = 0xC007, .bytes = 12 },
        .{ .second = 0xC809, .bytes = 18 },
        .{ .second = 0xC00D, .bytes = 24 },
        .{ .second = 0xC80F, .bytes = 30 },
        .{ .second = 0xC025, .bytes = 72 },
    };
    for (cases) |case| {
        const decoded = lob.decode(0xF00F, case.second).?;
        try std.testing.expectEqual(lob.Kind.le, decoded.kind);
        try std.testing.expectEqual(case.bytes, decoded.offset);
    }
}

test "WLS decodes its source register and its forward distance" {
    // f042 c007  wls lr, r2, +12   and   f041 c801  wls lr, r1, +2
    const twelve = lob.decode(0xF042, 0xC007).?;
    try std.testing.expectEqual(lob.Kind.wls, twelve.kind);
    try std.testing.expectEqual(@as(u4, 2), twelve.source);
    try std.testing.expectEqual(@as(u32, 12), twelve.offset);

    const two = lob.decode(0xF041, 0xC801).?;
    try std.testing.expectEqual(@as(u4, 1), two.source);
    try std.testing.expectEqual(@as(u32, 2), two.offset);
}

test "WLS and LE require hw2 bit zero" {
    try std.testing.expect(lob.decode(0xF040, 0xC004) == null);
    try std.testing.expect(lob.decode(0xF00F, 0xC004) == null);
}

test "anything else stays undecoded, so it stays a fault" {
    // LETP: an MVE tail-predicated loop end. Refused on purpose, because
    // counting its iterations right would still run the body wrong.
    try std.testing.expect(lob.decode(lob.encoding.letp_first, 0xC007) == null);
    // A plain 32-bit data-processing encoding, and a 16-bit pair that
    // happens to sit where the second halfword is read.
    try std.testing.expect(lob.decode(0xF04F, 0x0300) == null);
    try std.testing.expect(lob.decode(0xBF00, 0xBF00) == null);
    // The DLS second halfword under a first halfword that is not the setup.
    try std.testing.expect(lob.decode(0xF00F, 0xE001) == null);
}

test "DLS loads the counter and falls through" {
    const taken = lob.step(.{ .kind = .dls, .source = 0 }, 0x2200_0100, 7, 0xDEAD);
    try std.testing.expectEqual(@as(u32, 0x2200_0104), taken.next_pc);
    try std.testing.expectEqual(@as(?u32, 7), taken.lr);
}

test "WLS skips the body on a zero trip count" {
    const wls = lob.Instruction{ .kind = .wls, .source = 1, .offset = 12 };
    const skipped = lob.step(wls, 0x2200_0100, 0, 0xDEAD);
    try std.testing.expectEqual(@as(u32, 0x2200_0110), skipped.next_pc);
    // The counter is left alone: WLS that skips never wrote LR.
    try std.testing.expectEqual(@as(?u32, null), skipped.lr);

    const entered = lob.step(wls, 0x2200_0100, 3, 0xDEAD);
    try std.testing.expectEqual(@as(u32, 0x2200_0104), entered.next_pc);
    try std.testing.expectEqual(@as(?u32, 3), entered.lr);
}

test "LE counts down and falls out on the iteration that empties the counter" {
    const le = lob.Instruction{ .kind = .le, .offset = 8 };
    const again = lob.step(le, 0x2200_0100, 0, 3);
    try std.testing.expectEqual(@as(u32, 0x2200_00FC), again.next_pc);
    try std.testing.expectEqual(@as(?u32, 2), again.lr);

    // The decrement happens first, so a counter of one does NOT branch: the
    // body it would have gone back for has already run. Branching here is
    // the off-by-one that makes a copy loop write one element too many.
    const last = lob.step(le, 0x2200_0100, 0, 1);
    try std.testing.expectEqual(@as(u32, 0x2200_0104), last.next_pc);
    try std.testing.expectEqual(@as(?u32, 0), last.lr);

    // Zero on entry falls through untouched rather than wrapping.
    const done = lob.step(le, 0x2200_0100, 0, 0);
    try std.testing.expectEqual(@as(u32, 0x2200_0104), done.next_pc);
    try std.testing.expectEqual(@as(?u32, null), done.lr);
}

test "DLS LR, Rn runs the body exactly Rn times" {
    // dls lr, r0 / a two-halfword body / le back over it. This is the shape
    // GCC emits for a counted copy, and the count has to land exactly.
    const dls = lob.Instruction{ .kind = .dls, .source = 0 };
    const le = lob.Instruction{ .kind = .le, .offset = 6 };
    const top: u32 = 0x2200_0100;
    const end = top + lob.encoding.width + 2;

    for ([_]u32{ 1, 2, 4, 17 }) |count| {
        var lr = lob.step(dls, top, count, 0).lr.?;
        var body: u32 = 1;
        while (body < 64) {
            const taken = lob.step(le, end, 0, lr);
            if (taken.lr) |value| lr = value;
            if (taken.next_pc == end + lob.encoding.width) break;
            body += 1;
        }
        try std.testing.expectEqual(count, body);
        try std.testing.expectEqual(@as(u32, 0), lr);
    }
}

test "the counter is reported only when the hook was used" {
    var loops = lob.Loops{};
    try std.testing.expect(loops.quiet());
    loops.stepped += 1;
    try std.testing.expect(!loops.quiet());
}
