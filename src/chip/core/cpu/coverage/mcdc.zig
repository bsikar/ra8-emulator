//! DO-178C Level B / IEC 61508 SIL 3 Modified Condition/Decision Coverage (MC/DC).
//!
//! Tracks decision evaluations as `(outcome_mask, decision_result)` observations
//! and verifies exact unique-cause independence pairs: condition `i` is
//! independently covered iff there exist two recorded evaluations differing ONLY
//! in condition bit `i` (`(a.mask ^ b.mask) == (1 << i)`) and producing opposite
//! decision outcomes (`a.result != b.result`).
const std = @import("std");

const max_conditions: u8 = 16;
const max_observations_per_decision: usize = 64;
const decision_capacity: usize = 256;

/// Concrete independence pair witnessing that a condition independently affects
/// the decision outcome.
const IndependencePair = struct {
    true_mask: u32,
    false_mask: u32,
};

/// Verification status for one atomic condition inside a decision.
pub const ConditionStatus = struct {
    index: u8,
    true_seen: bool,
    false_seen: bool,
    independently_covered: bool,
    pair: ?IndependencePair,
};

/// Verification status for one tracked decision.
pub const DecisionStatus = struct {
    decision_id: u32,
    cond_count: u8,
    evaluations: u64,
    true_hits: u64,
    false_hits: u64,
    decision_covered: bool,
    mcdc_covered: bool,
    conditions_covered: u8,
    conditions: [max_conditions]ConditionStatus,

    pub fn conditionSlice(self: *const DecisionStatus) []const ConditionStatus {
        return self.conditions[0..self.cond_count];
    }
};

/// Aggregate MC/DC verification summary across all tracked decisions.
pub const Summary = struct {
    decisions_total: u32 = 0,
    decisions_covered: u32 = 0,
    conditions_total: u32 = 0,
    conditions_covered: u32 = 0,
    total_evaluations: u64 = 0,
    overflow_decisions: u64 = 0,
    overflow_observations: u64 = 0,

    pub fn passed(self: Summary) bool {
        return self.decisions_total > 0 and self.decisions_covered == self.decisions_total;
    }
};

const Observation = struct {
    mask: u32 = 0,
    result: bool = false,
    count: u64 = 0,
};

const DecisionSlot = struct {
    occupied: bool = false,
    decision_id: u32 = 0,
    cond_count: u8 = 0,
    evaluations: u64 = 0,
    true_hits: u64 = 0,
    false_hits: u64 = 0,
    obs_len: usize = 0,
    observations: [max_observations_per_decision]Observation = @splat(.{}),

    fn record(self: *DecisionSlot, norm_mask: u32, result: bool, overflow_obs: *u64) void {
        self.evaluations +|= 1;
        if (result) {
            self.true_hits +|= 1;
        } else {
            self.false_hits +|= 1;
        }
        for (self.observations[0..self.obs_len]) |*obs| {
            if (obs.mask == norm_mask and obs.result == result) {
                obs.count +|= 1;
                return;
            }
        }
        if (self.obs_len >= max_observations_per_decision) {
            overflow_obs.* +|= 1;
            return;
        }
        self.observations[self.obs_len] = .{ .mask = norm_mask, .result = result, .count = 1 };
        self.obs_len += 1;
    }

    fn verify(self: *const DecisionSlot) DecisionStatus {
        var out: DecisionStatus = .{
            .decision_id = self.decision_id,
            .cond_count = self.cond_count,
            .evaluations = self.evaluations,
            .true_hits = self.true_hits,
            .false_hits = self.false_hits,
            .decision_covered = self.true_hits > 0 and self.false_hits > 0,
            .mcdc_covered = false,
            .conditions_covered = 0,
            .conditions = undefined,
        };
        var idx: u8 = 0;
        while (idx < max_conditions) : (idx += 1) {
            out.conditions[idx] = .{
                .index = idx,
                .true_seen = false,
                .false_seen = false,
                .independently_covered = false,
                .pair = null,
            };
        }
        var c: u8 = 0;
        while (c < self.cond_count) : (c += 1) {
            const status = self.verifyCondition(c);
            out.conditions[c] = status;
            if (status.independently_covered) out.conditions_covered += 1;
        }
        out.mcdc_covered = self.cond_count > 0 and
            out.decision_covered and
            out.conditions_covered == self.cond_count;
        return out;
    }

    fn verifyCondition(self: *const DecisionSlot, cond_index: u8) ConditionStatus {
        const bit: u32 = @as(u32, 1) << @intCast(cond_index);
        var true_seen = false;
        var false_seen = false;
        const obs = self.observations[0..self.obs_len];
        for (obs) |entry| {
            if ((entry.mask & bit) != 0) {
                true_seen = true;
            } else {
                false_seen = true;
            }
        }
        const pair = findIndependencePair(obs, bit);
        return .{
            .index = cond_index,
            .true_seen = true_seen,
            .false_seen = false_seen,
            .independently_covered = pair != null,
            .pair = pair,
        };
    }
};

fn findIndependencePair(obs: []const Observation, bit: u32) ?IndependencePair {
    for (obs, 0..) |a, i| {
        if (!a.result) continue;
        for (obs, 0..) |b, j| {
            if (i == j or b.result) continue;
            if ((a.mask ^ b.mask) == bit) {
                return .{ .true_mask = a.mask, .false_mask = b.mask };
            }
        }
    }
    return null;
}

/// Fixed-capacity MC/DC decision tracker supporting up to 256 decisions.
pub const McdcTracker = struct {
    pub const capacity: usize = decision_capacity;

    enabled: bool = false,
    decision_limit: usize = decision_capacity,
    decisions: [decision_capacity]DecisionSlot = @splat(.{}),
    decisions_used: usize = 0,
    overflow_decisions: u64 = 0,
    overflow_observations: u64 = 0,

    pub fn enable(self: *McdcTracker) void {
        self.enabled = true;
    }

    pub fn disable(self: *McdcTracker) void {
        self.enabled = false;
    }

    pub fn reset(self: *McdcTracker) void {
        const was_enabled = self.enabled;
        const limit = self.decision_limit;
        self.* = .{ .enabled = was_enabled, .decision_limit = limit };
    }

    /// Record one decision evaluation. Zero overhead when disabled.
    pub inline fn recordConditionOutcome(
        self: *McdcTracker,
        decision_id: u32,
        cond_count: u8,
        outcome_mask: u32,
        decision_result: bool,
    ) void {
        if (!self.enabled) return;
        self.recordSlow(decision_id, cond_count, outcome_mask, decision_result);
    }

    /// Verify one tracked decision by ID, or null if not recorded.
    pub fn verifyDecision(self: *const McdcTracker, decision_id: u32) ?DecisionStatus {
        for (self.decisions[0..self.decisions_used]) |*slot| {
            if (slot.occupied and slot.decision_id == decision_id) {
                return slot.verify();
            }
        }
        return null;
    }

    /// Compute aggregate MC/DC summary over all tracked decisions.
    pub fn summary(self: *const McdcTracker) Summary {
        var out: Summary = .{
            .overflow_decisions = self.overflow_decisions,
            .overflow_observations = self.overflow_observations,
        };
        for (self.decisions[0..self.decisions_used]) |*slot| {
            if (!slot.occupied) continue;
            const status = slot.verify();
            out.decisions_total += 1;
            if (status.mcdc_covered) out.decisions_covered += 1;
            out.conditions_total += status.cond_count;
            out.conditions_covered += status.conditions_covered;
            out.total_evaluations +|= status.evaluations;
        }
        return out;
    }

    /// Copy verified decision statuses sorted by `decision_id` into `buf`.
    pub fn snapshotDecisions(self: *const McdcTracker, buf: []DecisionStatus) []const DecisionStatus {
        var count: usize = 0;
        for (self.decisions[0..self.decisions_used]) |*slot| {
            if (!slot.occupied) continue;
            if (count >= buf.len) break;
            buf[count] = slot.verify();
            count += 1;
        }
        std.mem.sort(DecisionStatus, buf[0..count], {}, decisionLessThan);
        return buf[0..count];
    }

    fn recordSlow(
        self: *McdcTracker,
        decision_id: u32,
        cond_count: u8,
        outcome_mask: u32,
        decision_result: bool,
    ) void {
        if (cond_count == 0 or cond_count > max_conditions) return;
        const valid_mask: u32 = (@as(u32, 1) << @intCast(cond_count)) - 1;
        const norm_mask = outcome_mask & valid_mask;
        for (self.decisions[0..self.decisions_used]) |*slot| {
            if (slot.occupied and slot.decision_id == decision_id) {
                if (slot.cond_count == cond_count) {
                    slot.record(norm_mask, decision_result, &self.overflow_observations);
                }
                return;
            }
        }
        const limit = @min(self.decision_limit, decision_capacity);
        if (self.decisions_used >= limit) {
            self.overflow_decisions +|= 1;
            return;
        }
        const slot = &self.decisions[self.decisions_used];
        slot.* = .{ .occupied = true, .decision_id = decision_id, .cond_count = cond_count };
        self.decisions_used += 1;
        slot.record(norm_mask, decision_result, &self.overflow_observations);
    }
};

fn decisionLessThan(_: void, lhs: DecisionStatus, rhs: DecisionStatus) bool {
    return lhs.decision_id < rhs.decision_id;
}

test "disabled MC/DC tracker ignores evaluations" {
    var tracker: McdcTracker = .{};
    tracker.recordConditionOutcome(1, 2, 0b11, true);
    try std.testing.expectEqual(@as(usize, 0), tracker.decisions_used);
    try std.testing.expectEqual(@as(?DecisionStatus, null), tracker.verifyDecision(1));
}

test "two-condition AND achieves 100% MC/DC with 3 minimal independence vectors" {
    var tracker: McdcTracker = .{};
    tracker.enable();
    tracker.recordConditionOutcome(10, 2, 0b11, true);
    tracker.recordConditionOutcome(10, 2, 0b10, false);
    tracker.recordConditionOutcome(10, 2, 0b01, false);

    const status = tracker.verifyDecision(10) orelse return error.TestUnexpectedResult;
    try std.testing.expect(status.decision_covered);
    try std.testing.expect(status.mcdc_covered);
    try std.testing.expectEqual(@as(u8, 2), status.conditions_covered);
    try std.testing.expectEqual(@as(u32, 0b11), status.conditions[0].pair.?.true_mask);
    try std.testing.expectEqual(@as(u32, 0b10), status.conditions[0].pair.?.false_mask);
    try std.testing.expectEqual(@as(u32, 0b11), status.conditions[1].pair.?.true_mask);
    try std.testing.expectEqual(@as(u32, 0b01), status.conditions[1].pair.?.false_mask);
}

test "branch and condition coverage without independence pair fails MC/DC" {
    var tracker: McdcTracker = .{};
    tracker.enable();
    tracker.recordConditionOutcome(20, 2, 0b11, true);
    tracker.recordConditionOutcome(20, 2, 0b00, false);

    const status = tracker.verifyDecision(20) orelse return error.TestUnexpectedResult;
    try std.testing.expect(status.decision_covered);
    try std.testing.expect(!status.mcdc_covered);
    try std.testing.expectEqual(@as(u8, 0), status.conditions_covered);
    try std.testing.expect(status.conditions[0].true_seen and status.conditions[0].false_seen);
    try std.testing.expect(!status.conditions[0].independently_covered);
    try std.testing.expect(!status.conditions[1].independently_covered);
}

test "three-condition decision (A && B) || C verifies partial and full MC/DC" {
    var tracker: McdcTracker = .{};
    tracker.enable();
    tracker.recordConditionOutcome(30, 3, 0b011, true);
    tracker.recordConditionOutcome(30, 3, 0b010, false);
    tracker.recordConditionOutcome(30, 3, 0b001, false);

    const partial = tracker.verifyDecision(30) orelse return error.TestUnexpectedResult;
    try std.testing.expect(!partial.mcdc_covered);
    try std.testing.expectEqual(@as(u8, 2), partial.conditions_covered);
    try std.testing.expect(!partial.conditions[2].independently_covered);

    tracker.recordConditionOutcome(30, 3, 0b110, true);
    const full = tracker.verifyDecision(30) orelse return error.TestUnexpectedResult;
    try std.testing.expect(full.mcdc_covered);
    try std.testing.expectEqual(@as(u8, 3), full.conditions_covered);
    try std.testing.expect(tracker.summary().passed());
}

test "snapshot sorts decisions and reset clears tracked state" {
    var tracker: McdcTracker = .{ .decision_limit = 4 };
    tracker.enable();
    tracker.recordConditionOutcome(99, 1, 0b0, false);
    tracker.recordConditionOutcome(99, 1, 0b1, true);
    tracker.recordConditionOutcome(5, 1, 0b0, false);

    var buf: [4]DecisionStatus = undefined;
    const list = tracker.snapshotDecisions(&buf);
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqual(@as(u32, 5), list[0].decision_id);
    try std.testing.expectEqual(@as(u32, 99), list[1].decision_id);

    const sum = tracker.summary();
    try std.testing.expectEqual(@as(u32, 2), sum.decisions_total);
    try std.testing.expectEqual(@as(u32, 1), sum.decisions_covered);
    try std.testing.expect(!sum.passed());

    tracker.reset();
    try std.testing.expect(tracker.enabled);
    try std.testing.expectEqual(@as(usize, 0), tracker.decisions_used);
}

test "mcdc clamps oversized decision_limit to capacity without OOB panic" {
    var tracker: McdcTracker = .{ .enabled = true, .decision_limit = McdcTracker.capacity + 16 };
    for (0..McdcTracker.capacity + 4) |i| {
        tracker.recordConditionOutcome(@intCast(i), 1, 1, true);
    }
    try std.testing.expectEqual(McdcTracker.capacity, tracker.decisions_used);
    try std.testing.expectEqual(@as(u64, 4), tracker.overflow_decisions);
}
