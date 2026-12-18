//! EXC_RETURN: the value exception entry leaves in LR, and the one a handler
//! branches to when it returns.
//!
//! Bits 31:24 all set is what marks a branch target as an exception return.
//! Below that, bits 6:0 say which stack the frame is on and what it holds.
//! The core makes the default-stacking forms. ES names the state the
//! exception was taken to and S the stack the frame is on: both set or both
//! clear for an exception in the running state, S clear and ES set for a
//! Secure exception that preempted Non-secure code, and S set with ES clear
//! for a Non-secure exception that preempted Secure code, whose frame
//! carries the callee registers and integrity signature (callee.zig).

const std = @import("std");

/// Bits 31:7, always set in a valid EXC_RETURN.
pub const res1: u32 = 0xFFFF_FF80;

pub const bits = struct {
    /// The exception was taken to the Secure state.
    pub const es: u32 = 1 << 0;
    /// The frame is on the Process stack (Thread mode only).
    pub const spsel: u32 = 1 << 2;
    /// Return to Thread mode; clear returns to Handler mode.
    pub const mode: u32 = 1 << 3;
    /// Set for a basic frame, clear when an FP context was stacked too.
    pub const ftype: u32 = 1 << 4;
    /// Default callee-register stacking rules.
    pub const dcrs: u32 = 1 << 5;
    /// The frame is on a Secure stack.
    pub const s: u32 = 1 << 6;
    /// Bit 1 is reserved and must be clear.
    pub const reserved: u32 = 1 << 1;
};

/// The bits every value `forEntry` makes carries; ES and S are set on top
/// for a Secure exception and a Secure stack, and FType unless an FP
/// context was stacked.
const fixed: u32 = res1 | bits.dcrs;

/// Where an exception return goes.
pub const Target = struct {
    thread: bool,
    psp: bool,
    /// The frame is the extended one, with S0-S15 and FPSCR (FType clear).
    fp: bool = false,
    /// The exception was taken to the Secure state (ES).
    secure: bool = true,
    /// The frame is on a Secure stack (S).
    secure_stack: bool = true,
};

/// Whether a value written to the PC in Handler mode is an exception return.
pub fn marks(value: u32) bool {
    return value >> 24 == 0xFF;
}

/// LR on entry, from the mode and stack the processor was on when the
/// exception was taken.
pub fn forEntry(from: Target) u32 {
    var value = fixed;
    if (from.thread) value |= bits.mode;
    if (from.psp) value |= bits.spsel;
    if (!from.fp) value |= bits.ftype;
    if (from.secure) value |= bits.es;
    if (from.secure_stack) value |= bits.s;
    return value;
}

/// The return a value asks for, or null for one the core cannot honour.
/// Handler mode on the Process stack is never valid.
pub fn decode(value: u32) ?Target {
    if (value & fixed != fixed) return null;
    if (value & bits.reserved != 0) return null;
    const es = value & bits.es != 0;
    const s = value & bits.s != 0;
    const target: Target = .{
        .thread = value & bits.mode != 0,
        .psp = value & bits.spsel != 0,
        .fp = value & bits.ftype == 0,
        .secure = es,
        .secure_stack = s,
    };
    // Handler mode on PSP is invalid when S == ES; when S != ES, SPSEL carries
    // CONTROL[ES].SPSEL which may be set while preempting a Handler in state S.
    if (!target.thread and target.psp and target.secure == target.secure_stack) return null;
    return target;
}

const exc_return = @This();

test "entry makes the Secure basic-frame values for each mode and stack" {
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFF9), exc_return.forEntry(.{ .thread = true, .psp = false }));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFD), exc_return.forEntry(.{ .thread = true, .psp = true }));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFF1), exc_return.forEntry(.{ .thread = false, .psp = false }));
}

test "decode gives back what entry encoded" {
    for ([_]exc_return.Target{
        .{ .thread = true, .psp = false },
        .{ .thread = true, .psp = true },
        .{ .thread = false, .psp = false },
        .{ .thread = true, .psp = false, .fp = true },
        .{ .thread = true, .psp = true, .fp = true },
        .{ .thread = false, .psp = false, .fp = true },
    }) |target| {
        try std.testing.expectEqual(target, exc_return.decode(exc_return.forEntry(target)).?);
    }
}

test "decode turns away the forms the core does not make" {
    try std.testing.expectEqual(
        @as(?exc_return.Target, null),
        exc_return.decode(0xFFFF_FFFF),
    ); // reserved bit 1: LR at reset
    try std.testing.expectEqual(@as(?exc_return.Target, null), exc_return.decode(0xFFFF_FFF5)); // Handler on the PSP
    try std.testing.expectEqual(@as(?exc_return.Target, null), exc_return.decode(0xFFFF_FF79)); // bit 7 clear
}

test "decode takes a Non-secure exception over Secure code (S set, ES clear)" {
    const target = exc_return.decode(0xFFFF_FFF8).?;
    try std.testing.expect(!target.secure);
    try std.testing.expect(target.secure_stack);
    try std.testing.expect(target.thread);

    // Cross-state Handler preemption with CONTROL_NS.SPSEL == 1 is valid.
    const h = exc_return.decode(0xFFFF_FFF4).?;
    try std.testing.expect(!h.secure);
    try std.testing.expect(h.secure_stack);
    try std.testing.expect(!h.thread);
    try std.testing.expect(h.psp);
}

test "only bits 31:24 all set mark an exception return" {
    try std.testing.expect(exc_return.marks(0xFFFF_FFF9));
    try std.testing.expect(exc_return.marks(0xFF00_0000));
    try std.testing.expect(!exc_return.marks(0xFEFF_FFFF));
    try std.testing.expect(!exc_return.marks(0x2000_0101));
}

test "an FP context clears FType" {
    try std.testing.expectEqual(
        @as(u32, 0xFFFF_FFE9),
        exc_return.forEntry(.{ .thread = true, .psp = false, .fp = true }),
    );
    try std.testing.expectEqual(
        @as(u32, 0xFFFF_FFED),
        exc_return.forEntry(.{ .thread = true, .psp = true, .fp = true }),
    );
    try std.testing.expectEqual(
        @as(u32, 0xFFFF_FFE1),
        exc_return.forEntry(.{ .thread = false, .psp = false, .fp = true }),
    );
    try std.testing.expect(exc_return.decode(0xFFFF_FFE9).?.fp);
    try std.testing.expect(!exc_return.decode(0xFFFF_FFF9).?.fp);
}

test "a Non-secure exception clears S and ES and decodes back" {
    try std.testing.expectEqual(
        @as(u32, 0xFFFF_FFB8),
        exc_return.forEntry(.{ .thread = true, .psp = false, .secure = false, .secure_stack = false }),
    );
    try std.testing.expectEqual(
        @as(u32, 0xFFFF_FFBC),
        exc_return.forEntry(.{ .thread = true, .psp = true, .secure = false, .secure_stack = false }),
    );
    try std.testing.expectEqual(
        @as(u32, 0xFFFF_FFB0),
        exc_return.forEntry(.{ .thread = false, .psp = false, .secure = false, .secure_stack = false }),
    );
    try std.testing.expectEqual(
        @as(u32, 0xFFFF_FFAC),
        exc_return.forEntry(.{ .thread = true, .psp = true, .fp = true, .secure = false, .secure_stack = false }),
    );
    const target = exc_return.decode(0xFFFF_FFBC).?;
    try std.testing.expect(!target.secure and target.thread and target.psp and !target.fp);
}

test "a Secure exception over Non-secure code keeps ES and clears S" {
    const target: exc_return.Target = .{ .thread = true, .psp = false, .secure = true, .secure_stack = false };
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFB9), exc_return.forEntry(target));
    try std.testing.expectEqual(target, exc_return.decode(0xFFFF_FFB9).?);
}
