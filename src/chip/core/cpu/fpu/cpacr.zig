//! IsCPEnabled() for the FPU and MVE (RA8EMU-145), as the Arm ARM (DDI0553)
//! pseudocode for CheckCPEnabled() decides it: CP10 governs both, and CP11
//! must be programmed to match it, so only CP10 is read.
//!
//! A Non-secure access is refused first when NSACR.CP10 is clear, and that
//! refusal is taken to Secure. Otherwise the CPACR of the current Security
//! state grants the access by privilege. The reserved CPACR encoding 0b10
//! is UNPREDICTABLE; it is taken as no access, as QEMU takes it. CPPWR is
//! not modelled.
//!
//! This is the pure decision. Raising UsageFault.NOCP from it, through
//! src/chip/core/cpu/exception/fault.zig, is the wiring half of RA8EMU-145.

const std = @import("std");

/// The coprocessor number of the FPU and MVE.
pub const cp: u5 = 10;

/// CPACR.CP10, the access a coprocessor field grants.
pub const Access = enum(u2) {
    none = 0b00,
    privileged = 0b01,
    reserved = 0b10,
    full = 0b11,
};

/// The CP10 field of a CPACR value.
pub fn access(cpacr: u32) Access {
    return @fromBackingInt(@intCast(@as(u2, @truncate(cpacr >> (cp * 2)))));
}

/// What the check needs: the CPACR of the current Security state, NSACR,
/// and the state the instruction runs in.
pub const Request = struct {
    cpacr: u32,
    nsacr: u32 = 0,
    privileged: bool,
    secure: bool = true,
};

/// Whether the access runs and, when it does not, whether the NOCP fault
/// is taken to Secure.
pub const Verdict = struct {
    enabled: bool,
    to_secure: bool = false,
};

pub const allowed: Verdict = .{ .enabled = true };
pub const refused: Verdict = .{ .enabled = false };

/// IsCPEnabled(10, privileged, secure).
pub fn check(req: Request) Verdict {
    if (!req.secure and req.nsacr & (@as(u32, 1) << cp) == 0) {
        return .{ .enabled = false, .to_secure = true };
    }
    return switch (access(req.cpacr)) {
        .full => allowed,
        .privileged => if (req.privileged) allowed else refused,
        .none, .reserved => refused,
    };
}

/// The CPACR value that gives CP10 and CP11 full access, as SystemInit
/// writes it.
pub const full_access: u32 = 0x00F0_0000;

const test_cpacr = @This();

const Row = struct {
    cpacr: u32,
    nsacr: u32 = 0,
    privileged: bool,
    secure: bool = true,
    enabled: bool,
    to_secure: bool = false,
};

fn field(a: u2) u32 {
    return @as(u32, a) << 20;
}

const rows = [_]Row{
    // Secure: CPACR alone decides.
    .{ .cpacr = field(0b00), .privileged = true, .enabled = false },
    .{ .cpacr = field(0b00), .privileged = false, .enabled = false },
    .{ .cpacr = field(0b01), .privileged = true, .enabled = true },
    .{ .cpacr = field(0b01), .privileged = false, .enabled = false },
    .{ .cpacr = field(0b10), .privileged = true, .enabled = false },
    .{ .cpacr = field(0b11), .privileged = true, .enabled = true },
    .{ .cpacr = field(0b11), .privileged = false, .enabled = true },
    // Non-secure without NSACR.CP10: refused to Secure whatever CPACR says.
    .{ .cpacr = field(0b11), .privileged = true, .secure = false, .enabled = false, .to_secure = true },
    .{ .cpacr = field(0b00), .privileged = true, .secure = false, .enabled = false, .to_secure = true },
    // Non-secure with NSACR.CP10: CPACR_NS decides, faults stay Non-secure.
    .{ .cpacr = field(0b11), .nsacr = 1 << 10, .privileged = false, .secure = false, .enabled = true },
    .{ .cpacr = field(0b01), .nsacr = 1 << 10, .privileged = false, .secure = false, .enabled = false },
    .{ .cpacr = field(0b01), .nsacr = 1 << 10, .privileged = true, .secure = false, .enabled = true },
    .{ .cpacr = field(0b00), .nsacr = 1 << 10, .privileged = true, .secure = false, .enabled = false },
};

test "IsCPEnabled(10) follows the pseudocode for every CPACR, NSACR and mode" {
    for (rows, 0..) |row, i| {
        const got = test_cpacr.check(.{
            .cpacr = row.cpacr,
            .nsacr = row.nsacr,
            .privileged = row.privileged,
            .secure = row.secure,
        });
        errdefer std.debug.print("row {d}\n", .{i});
        try std.testing.expectEqual(row.enabled, got.enabled);
        try std.testing.expectEqual(row.to_secure, got.to_secure);
    }
}

test "only CP10 is read: CP11 and the other fields change nothing" {
    const noise: u32 = 0xFFCF_FFFF; // every field but CP10
    try std.testing.expect(!test_cpacr.check(.{ .cpacr = noise, .privileged = true }).enabled);
    try std.testing.expect(test_cpacr.check(.{ .cpacr = field(0b11), .privileged = false }).enabled);
    try std.testing.expectEqual(test_cpacr.Access.full, test_cpacr.access(test_cpacr.full_access));
}

test "reset CPACR leaves the FPU off" {
    try std.testing.expectEqual(test_cpacr.Access.none, test_cpacr.access(0));
    try std.testing.expect(!test_cpacr.check(.{ .cpacr = 0, .privileged = true }).enabled);
}
