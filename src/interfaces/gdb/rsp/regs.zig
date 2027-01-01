//! Arm Cortex-M register map and GDB RSP `g`/`G`/`p`/`P` serialization.
//!
//! Register numbers match `features.zig` (`target.xml` and its annexes):
//! - 0..16: core (`r0..r12, sp, lr, pc, xpsr`)
//! - 17..24: system (`msp, psp, msplim, psplim, primask, basepri, faultmask, control`)
//! - 25..57: FPU (`s0..s31, fpscr`) when `hasFpu(core)`
//! - 58..66: MVE (`q0..q7` as 128-bit aliases of `s[4*i..4*i+4]`, `vpr`) when `hasMve(core)`
const std = @import("std");

const Core = @import("ra8_chip").core.machine.Core;
const core_view = @import("ra8_session").core_view;
const Cortex = @import("ra8_chip").core.cpu.cortex.Cortex;
const packet = @import("packet.zig");
const session_api = @import("ra8_session").api;
const test_ram = @import("test_ram.zig");

pub const Error = packet.Error;
const copy = packet.copy;
const request_error = "E00";

pub const core_regs = [_]Cortex{
    .r0, .r1,  .r2,  .r3,  .r4, .r5, .r6, .r7,   .r8,
    .r9, .r10, .r11, .r12, .sp, .lr, .pc, .xpsr,
};

pub const system_regs = [_]Cortex{
    .msp, .psp, .msplim, .psplim, .primask, .basepri, .faultmask, .control,
};

pub const fpu_regs = [_]Cortex{
    .s0,    .s1,  .s2,  .s3,  .s4,  .s5,  .s6,  .s7,
    .s8,    .s9,  .s10, .s11, .s12, .s13, .s14, .s15,
    .s16,   .s17, .s18, .s19, .s20, .s21, .s22, .s23,
    .s24,   .s25, .s26, .s27, .s28, .s29, .s30, .s31,
    .fpscr,
};

pub const sys_base: usize = core_regs.len;
pub const fpu_base: usize = sys_base + system_regs.len;
pub const mve_q_base: usize = fpu_base + fpu_regs.len;
pub const mve_q_count: usize = 8;
pub const vpr_index: usize = mve_q_base + mve_q_count;
pub const max_regs: usize = vpr_index + 1;

pub fn hasFpu(core: ?Core) bool {
    const info = core orelse return true;
    return info.profile.fpu != .none;
}

pub fn hasMve(core: ?Core) bool {
    const info = core orelse return true;
    return info.profile.v8_1m;
}

/// Number of hex characters `g` produces for `core`.
pub fn gHexLen(core: ?Core) usize {
    var bytes: usize = (core_regs.len + system_regs.len) * 4;
    if (hasFpu(core)) bytes += fpu_regs.len * 4;
    if (hasMve(core)) bytes += mve_q_count * 16 + 4;
    return bytes * 2;
}

pub fn readAll(core: ?Core, view: core_view.View, out: []u8) Error![]const u8 {
    var at: usize = 0;
    for (core_regs) |which| {
        const val = view.register(which) catch return copy(out, request_error);
        try word(out, &at, val);
    }
    try readSoftList(view, &system_regs, out, &at);
    if (hasFpu(core)) try readSoftList(view, &fpu_regs, out, &at);
    if (hasMve(core)) try readMve(view, out, &at);
    return out[0..at];
}

fn readSoftList(view: core_view.View, list: []const Cortex, out: []u8, at: *usize) Error!void {
    for (list) |which| {
        try word(out, at, view.register(which) catch 0);
    }
}

fn readMve(view: core_view.View, out: []u8, at: *usize) Error!void {
    for (0..mve_q_count) |q| {
        try readQ(view, q, out, at);
    }
    try word(out, at, view.register(.vpr) catch 0);
}

pub fn readOne(core: ?Core, view: core_view.View, args: []const u8, out: []u8) Error![]const u8 {
    const index = std.fmt.parseInt(usize, args, 16) catch return copy(out, request_error);
    var at: usize = 0;
    if (singleReg(core, index)) |which| {
        const val = if (index < core_regs.len)
            view.register(which) catch return copy(out, request_error)
        else
            view.register(which) catch 0;
        try word(out, &at, val);
        return out[0..at];
    }
    if (qIndex(core, index)) |q| {
        try readQ(view, q, out, &at);
        return out[0..at];
    }
    return copy(out, request_error);
}

pub fn writeAll(
    core: ?Core,
    session: ?*session_api.Session,
    core_id: session_api.Core,
    view: core_view.View,
    args: []const u8,
    out: []u8,
) Error![]const u8 {
    const core_only = args.len == core_regs.len * 8;
    const full = args.len == gHexLen(core);
    if (!core_only and !full) return copy(out, request_error);
    var pos: usize = 0;
    if (!writeRegList(session, core_id, view, &core_regs, args, &pos)) return copy(out, request_error);
    if (core_only) return copy(out, "OK");
    if (!writeRegList(session, core_id, view, &system_regs, args, &pos)) return copy(out, request_error);
    if (hasFpu(core)) {
        if (!writeRegList(session, core_id, view, &fpu_regs, args, &pos)) return copy(out, request_error);
    }
    if (hasMve(core)) {
        if (!writeMve(session, core_id, view, args, &pos)) return copy(out, request_error);
    }
    return copy(out, "OK");
}

fn writeMve(
    session: ?*session_api.Session,
    core_id: session_api.Core,
    view: core_view.View,
    args: []const u8,
    pos: *usize,
) bool {
    for (0..mve_q_count) |q| {
        if (!writeQ(session, core_id, view, q, args[pos.*..][0..32])) return false;
        pos.* += 32;
    }
    const vpr = parseWord(args[pos.*..][0..8]) orelse return false;
    writeOneReg(session, core_id, view, .vpr, vpr) catch |err| {
        if (err != error.UnsupportedRegister) return false;
    };
    pos.* += 8;
    return true;
}

pub fn writeOne(
    core: ?Core,
    session: ?*session_api.Session,
    core_id: session_api.Core,
    view: core_view.View,
    args: []const u8,
    out: []u8,
) Error![]const u8 {
    const equals = std.mem.indexOfScalar(u8, args, '=') orelse return copy(out, request_error);
    const index = std.fmt.parseInt(usize, args[0..equals], 16) catch return copy(out, request_error);
    const text = args[equals + 1 ..];
    if (singleReg(core, index)) |which| {
        if (text.len != 8) return copy(out, request_error);
        const val = parseWord(text[0..8]) orelse return copy(out, request_error);
        writeOneReg(session, core_id, view, which, val) catch return copy(out, request_error);
        return copy(out, "OK");
    }
    if (qIndex(core, index)) |q| {
        if (text.len != 32) return copy(out, request_error);
        if (!writeQ(session, core_id, view, q, text[0..32])) return copy(out, request_error);
        return copy(out, "OK");
    }
    return copy(out, request_error);
}

fn singleReg(core: ?Core, index: usize) ?Cortex {
    if (index < core_regs.len) return core_regs[index];
    if (index < fpu_base) return system_regs[index - sys_base];
    if (hasFpu(core) and index < mve_q_base) return fpu_regs[index - fpu_base];
    if (hasMve(core) and index == vpr_index) return .vpr;
    return null;
}

fn qIndex(core: ?Core, index: usize) ?usize {
    if (!hasMve(core)) return null;
    if (index >= mve_q_base and index < vpr_index) return index - mve_q_base;
    return null;
}

fn readQ(view: core_view.View, q: usize, out: []u8, at: *usize) Error!void {
    for (0..4) |lane| {
        const reg = fpu_regs[q * 4 + lane];
        const val = view.register(reg) catch 0;
        try word(out, at, val);
    }
}

fn writeQ(
    session: ?*session_api.Session,
    core_id: session_api.Core,
    view: core_view.View,
    q: usize,
    hex: *const [32]u8,
) bool {
    for (0..4) |lane| {
        const val = parseWord(hex[lane * 8 ..][0..8]) orelse return false;
        const reg = fpu_regs[q * 4 + lane];
        writeOneReg(session, core_id, view, reg, val) catch return false;
    }
    return true;
}

fn writeRegList(
    session: ?*session_api.Session,
    core_id: session_api.Core,
    view: core_view.View,
    list: []const Cortex,
    args: []const u8,
    pos: *usize,
) bool {
    for (list) |which| {
        const val = parseWord(args[pos.*..][0..8]) orelse return false;
        writeOneReg(session, core_id, view, which, val) catch return false;
        pos.* += 8;
    }
    return true;
}

fn writeOneReg(
    session: ?*session_api.Session,
    core_id: session_api.Core,
    view: core_view.View,
    which: Cortex,
    value: u32,
) !void {
    if (session) |s| return s.setRegister(core_id, which, value);
    return view.setRegister(which, value);
}

pub fn parseWord(text: *const [8]u8) ?u32 {
    var bytes: [4]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, text) catch return null;
    return std.mem.readInt(u32, &bytes, .little);
}

pub fn word(out: []u8, at: *usize, value: u32) Error!void {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    for (bytes) |byte| {
        try hexByte(out, at, byte);
    }
}

pub fn hexByte(out: []u8, at: *usize, byte: u8) Error!void {
    if (at.* + 2 > out.len) return error.NoSpace;
    const digits = std.fmt.hex(byte);
    out[at.*] = digits[0];
    out[at.* + 1] = digits[1];
    at.* += 2;
}

test "extended Arm registers round-trip system, FPU, MVE q0..q7 and vpr" {
    var rig: test_ram.Rig = .{};
    rig.wire();
    const view = rig.view();
    var out: [1024]u8 = undefined;

    try std.testing.expectEqualStrings("OK", try writeOne(null, null, .cpu0, view, "11=00100022", &out));
    try std.testing.expectEqualStrings("00100022", try readOne(null, view, "11", &out));
    try std.testing.expectEqual(@as(u32, 0x2200_1000), try view.register(.msp));

    try std.testing.expectEqualStrings("OK", try writeOne(null, null, .cpu0, view, "19=0000803f", &out));
    try std.testing.expectEqualStrings("0000803f", try readOne(null, view, "19", &out));
    try std.testing.expectEqualStrings("OK", try writeOne(null, null, .cpu0, view, "39=00000003", &out));
    try std.testing.expectEqualStrings("00000003", try readOne(null, view, "39", &out));

    const q0_hex = "01000000020000000300000004000000";
    try std.testing.expectEqualStrings("OK", try writeOne(null, null, .cpu0, view, "3a=" ++ q0_hex, &out));
    try std.testing.expectEqualStrings(q0_hex, try readOne(null, view, "3a", &out));
    try std.testing.expectEqual(@as(u32, 1), try view.register(.s0));
    try std.testing.expectEqual(@as(u32, 4), try view.register(.s3));
    try std.testing.expectEqualStrings("OK", try writeOne(null, null, .cpu0, view, "42=ff001200", &out));
    try std.testing.expectEqualStrings("ff001200", try readOne(null, view, "42", &out));

    const all = try readAll(null, view, &out);
    try std.testing.expectEqual(gHexLen(null), all.len);
    var g_out: [16]u8 = undefined;
    try std.testing.expectEqualStrings("OK", try writeAll(null, null, .cpu0, view, all, &g_out));
}
