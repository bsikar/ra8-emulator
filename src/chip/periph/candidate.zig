//! A pending exception and the priority it would run at.
//!
//! Lower is more urgent, the architecture's convention (DDI0553 B3.6), kept
//! that way so the comparisons here read the way the manual does.
//!
//! This sits in its own file because the pick is no longer only a choice:
//! src/chip/periph/passed.zig wants the candidate that LOST, and asking
//! src/chip/periph/nvic/nvic.zig for the type would put the two files in a cycle.

const std = @import("std");

/// One exception that could be taken right now.
pub const Candidate = struct {
    number: u16 = 0,
    priority: u8 = 0,
    /// SysTick or PendSV pended in the Non-secure copy of ICSR (RA8EMU-438).
    non_secure: bool = false,
};

/// The more urgent of two candidates. Ties go to the lower exception number,
/// which is what the architecture does.
pub fn better(current: ?Candidate, candidate: Candidate) Candidate {
    const standing = current orelse return candidate;
    if (candidate.priority < standing.priority) return candidate;
    if (candidate.priority == standing.priority and candidate.number < standing.number) return candidate;
    return standing;
}

/// Which of two candidates loses, given the winner `better` returned. Null
/// when there was nothing to lose because `current` was empty.
pub fn loser(current: ?Candidate, candidate: Candidate, winner: Candidate) ?Candidate {
    const standing = current orelse return null;
    return if (winner.number == candidate.number) standing else candidate;
}

const test_candidate = @This();

test "the first candidate wins against nothing" {
    const won = test_candidate.better(null, .{ .number = 15, .priority = 0x40 });
    try std.testing.expectEqual(@as(u16, 15), won.number);
}

test "lower priority is more urgent" {
    const won = test_candidate.better(
        .{ .number = 14, .priority = 0xFF },
        .{ .number = 15, .priority = 0x40 },
    );
    try std.testing.expectEqual(@as(u16, 15), won.number);
}

test "a tie goes to the lower exception number" {
    const won = test_candidate.better(
        .{ .number = 15, .priority = 0x40 },
        .{ .number = 14, .priority = 0x40 },
    );
    try std.testing.expectEqual(@as(u16, 14), won.number);
}

test "nothing loses when there was no standing candidate" {
    const cand = test_candidate.Candidate{ .number = 15, .priority = 0x40 };
    try std.testing.expectEqual(@as(?test_candidate.Candidate, null), test_candidate.loser(null, cand, cand));
}

test "the loser is whichever one the winner is not" {
    const standing = test_candidate.Candidate{ .number = 14, .priority = 0xFF };
    const cand = test_candidate.Candidate{ .number = 15, .priority = 0x40 };
    const won = test_candidate.better(standing, cand);
    const lost = test_candidate.loser(standing, cand, won).?;
    try std.testing.expectEqual(@as(u16, 14), lost.number);
}

test "the standing candidate can be the one that loses nothing" {
    const standing = test_candidate.Candidate{ .number = 15, .priority = 0x40 };
    const cand = test_candidate.Candidate{ .number = 14, .priority = 0xFF };
    const won = test_candidate.better(standing, cand);
    const lost = test_candidate.loser(standing, cand, won).?;
    try std.testing.expectEqual(@as(u16, 15), won.number);
    try std.testing.expectEqual(@as(u16, 14), lost.number);
}
