//! The target description gdb asks for with
//! `qXfer:features:read:<annex>:offset,length`, and the slicing that answers
//! it a window at a time.
//!
//! `target.xml` declares the 17 M-profile core registers (`r0..r12, sp, lr,
//! pc, xpsr`) inline and includes feature annexes:
//! - `arm-m-system.xml`: `msp, psp, msplim, psplim, primask, basepri, faultmask, control`
//! - `arm-vfp.xml`: `s0..s31, fpscr` (when the core has FPU)
//! - `arm-mve.xml`: `q0..q7, vpr` (when `core.profile.v8_1m`, omitted on M33)
const std = @import("std");

const Core = @import("ra8_chip").core.machine.Core;
const packet = @import("packet.zig");
const regs = @import("regs.zig");

pub const Error = packet.Error;
const copy = packet.copy;

const xml_head =
    \\<?xml version="1.0"?>
    \\<!DOCTYPE target SYSTEM "gdb-target.dtd">
    \\<target version="1.0">
    \\
;

const core_feature =
    \\<feature name="org.gnu.gdb.arm.m-profile">
    \\<reg name="r0" bitsize="32"/>
    \\<reg name="r1" bitsize="32"/>
    \\<reg name="r2" bitsize="32"/>
    \\<reg name="r3" bitsize="32"/>
    \\<reg name="r4" bitsize="32"/>
    \\<reg name="r5" bitsize="32"/>
    \\<reg name="r6" bitsize="32"/>
    \\<reg name="r7" bitsize="32"/>
    \\<reg name="r8" bitsize="32"/>
    \\<reg name="r9" bitsize="32"/>
    \\<reg name="r10" bitsize="32"/>
    \\<reg name="r11" bitsize="32"/>
    \\<reg name="r12" bitsize="32"/>
    \\<reg name="sp" bitsize="32" type="data_ptr"/>
    \\<reg name="lr" bitsize="32"/>
    \\<reg name="pc" bitsize="32" type="code_ptr"/>
    \\<reg name="xpsr" bitsize="32"/>
    \\</feature>
    \\<xi:include href="arm-m-system.xml"/>
    \\
;

pub const system_xml =
    \\<?xml version="1.0"?>
    \\<!DOCTYPE feature SYSTEM "gdb-target.dtd">
    \\<feature name="org.gnu.gdb.arm.m-system">
    \\<reg name="msp" bitsize="32" type="data_ptr"/>
    \\<reg name="psp" bitsize="32" type="data_ptr"/>
    \\<reg name="msplim" bitsize="32" type="data_ptr"/>
    \\<reg name="psplim" bitsize="32" type="data_ptr"/>
    \\<reg name="primask" bitsize="32"/>
    \\<reg name="basepri" bitsize="32"/>
    \\<reg name="faultmask" bitsize="32"/>
    \\<reg name="control" bitsize="32"/>
    \\</feature>
    \\
;

pub const vfp_xml: []const u8 = buildVfpXml();
pub const mve_xml: []const u8 = buildMveXml();

fn buildVfpXml() []const u8 {
    comptime {
        var xml: []const u8 = "<?xml version=\"1.0\"?>\n" ++
            "<!DOCTYPE feature SYSTEM \"gdb-target.dtd\">\n" ++
            "<feature name=\"org.gnu.gdb.arm.vfp-single\">\n";
        for (0..32) |i| {
            xml = xml ++ std.fmt.comptimePrint("<reg name=\"s{d}\" bitsize=\"32\" type=\"ieee_single\"/>\n", .{i});
        }
        return xml ++ "<reg name=\"fpscr\" bitsize=\"32\"/>\n</feature>\n";
    }
}

fn buildMveXml() []const u8 {
    comptime {
        var xml: []const u8 = "<?xml version=\"1.0\"?>\n" ++
            "<!DOCTYPE feature SYSTEM \"gdb-target.dtd\">\n" ++
            "<feature name=\"org.gnu.gdb.arm.m-profile-mve\">\n";
        for (0..8) |i| {
            xml = xml ++ std.fmt.comptimePrint("<reg name=\"q{d}\" bitsize=\"128\" type=\"uint128\"/>\n", .{i});
        }
        return xml ++ "<reg name=\"vpr\" bitsize=\"32\"/>\n</feature>\n";
    }
}

const inc_vfp = "<xi:include href=\"arm-vfp.xml\"/>\n";
const inc_mve = "<xi:include href=\"arm-mve.xml\"/>\n";
const xml_tail = "</target>\n";

pub const target_xml = xml_head ++ "<architecture>armv8.1-m.main</architecture>\n" ++
    core_feature ++ inc_vfp ++ inc_mve ++ xml_tail;

const target_xml_v81m_nofpu = xml_head ++ "<architecture>armv8.1-m.main</architecture>\n" ++
    core_feature ++ inc_mve ++ xml_tail;

const target_xml_v8m_fpu = xml_head ++ "<architecture>armv8-m.main</architecture>\n" ++
    core_feature ++ inc_vfp ++ xml_tail;

const target_xml_v8m_nofpu = xml_head ++ "<architecture>armv8-m.main</architecture>\n" ++
    core_feature ++ xml_tail;

pub fn xmlFor(core: ?Core) []const u8 {
    const fpu = regs.hasFpu(core);
    if (regs.hasMve(core)) return if (fpu) target_xml else target_xml_v81m_nofpu;
    return if (fpu) target_xml_v8m_fpu else target_xml_v8m_nofpu;
}

fn annexDoc(core: ?Core, annex: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, annex, "target.xml")) return xmlFor(core);
    if (std.mem.eql(u8, annex, "arm-m-system.xml")) return system_xml;
    if (std.mem.eql(u8, annex, "arm-vfp.xml")) return if (regs.hasFpu(core)) vfp_xml else null;
    if (std.mem.eql(u8, annex, "arm-mve.xml")) return if (regs.hasMve(core)) mve_xml else null;
    return null;
}

/// Answers one `qXfer:features:read:` request for the default v8.1-M target.
pub fn read(args: []const u8, out: []u8) Error![]const u8 {
    return readFor(null, args, out);
}

/// Answers one `qXfer:features:read:` request for `core`. `args` is what
/// follows that prefix: `annex:offset,length`.
pub fn readFor(core: ?Core, args: []const u8, out: []u8) Error![]const u8 {
    const req = parse(args) orelse return copy(out, "E00");
    const doc = annexDoc(core, req.annex) orelse return copy(out, "E00");
    if (out.len == 0) return error.NoSpace;
    const from = @min(req.offset, doc.len);
    const max_chunk = @min(req.length, out.len - 1);
    const to = @min(doc.len, from +| max_chunk);
    const marker: u8 = if (to < doc.len) 'm' else 'l';
    const chunk = doc[from..to];
    out[0] = marker;
    @memcpy(out[1 .. chunk.len + 1], chunk);
    return out[0 .. chunk.len + 1];
}

const Request = struct { annex: []const u8, offset: usize, length: usize };

fn parse(args: []const u8) ?Request {
    const colon = std.mem.indexOfScalar(u8, args, ':') orelse return null;
    const annex = args[0..colon];
    if (annex.len == 0) return null;
    const numbers = args[colon + 1 ..];
    const comma = std.mem.indexOfScalar(u8, numbers, ',') orelse return null;
    const offset = std.fmt.parseInt(usize, numbers[0..comma], 16) catch return null;
    const length = std.fmt.parseInt(usize, numbers[comma + 1 ..], 16) catch return null;
    return .{ .annex = annex, .offset = offset, .length = length };
}

test "qXfer readFor serves system, FPU, and MVE annexes and resists overflow" {
    var small: [17]u8 = undefined;
    const first = try readFor(null, "target.xml:10,ffffffffffffffff", &small);
    try std.testing.expectEqual(@as(u8, 'm'), first[0]);
    try std.testing.expectEqual(@as(usize, 17), first.len);
    try std.testing.expectEqualStrings(target_xml[16..32], first[1..]);

    const past_eof = try readFor(null, "target.xml:ffffffff,ffffffffffffffff", &small);
    try std.testing.expectEqualStrings("l", past_eof);

    var empty: [0]u8 = undefined;
    try std.testing.expectError(error.NoSpace, readFor(null, "target.xml:0,10", &empty));

    var big: [4096]u8 = undefined;
    const sys = try readFor(null, "arm-m-system.xml:0,fff", &big);
    try std.testing.expect(std.mem.indexOf(u8, sys, "name=\"msplim\"") != null);
    const vfp = try readFor(null, "arm-vfp.xml:0,fff", &big);
    try std.testing.expect(std.mem.indexOf(u8, vfp, "name=\"s31\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, vfp, "name=\"fpscr\"") != null);
    const mve = try readFor(null, "arm-mve.xml:0,fff", &big);
    try std.testing.expect(std.mem.indexOf(u8, mve, "name=\"q7\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, mve, "name=\"vpr\"") != null);
}
