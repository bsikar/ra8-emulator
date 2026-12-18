//! A debugger's store into the debug units, handed on to the models.
//!
//! gdb writes memory with `M` and `X`, which land in the engine's memory
//! without passing the step hook, so the DWT and DEMCR models never see
//! them. A firmware store reaches them through step_hook.zig's `stored`;
//! this is the same hand-on for the debugger. Without it a comparator or
//! TRCENA set from gdb is in memory but not in the model, and the next
//! unit sync writes the model's stale view back over it.
//!
//! The units are read back through the core the debugger has selected
//! (src/session/core_view.zig), so a Zig session hands its stores on
//! the same way (RA8EMU-483).
const std = @import("std");

const core_view = @import("ra8_session").core_view;
const dcb = @import("ra8_chip").periph.dcb;
const dwt = @import("ra8_chip").periph.dwt;
const ra8_chip = @import("ra8_chip");
const ra8_session = @import("ra8_session");
const rsp_dispatch = @import("dispatch.zig");
const stop_machine = @import("ra8_session").stop_machine;
const test_ram = @import("test_ram.zig");

/// Hand a debugger store of `length` bytes at `address` to the models.
pub fn forward(core: core_view.View, machine: *stop_machine.Machine, address: u32, length: usize) void {
    const end = @as(u64, address) + length;
    // A debugger store to DWT_CYCCNT is not a count: look again afresh.
    if (overlaps(address, end, dwt.base + dwt.offsets.cyccnt, 4)) machine.dwt.cycles_primed = false;
    if (overlaps(address, end, dcb.demcr_address, 4)) {
        machine.dwt.trcena = read(core, dcb.demcr_address) & dcb.demcr_bits.trcena != 0;
    }
    var offset: u32 = dwt.offsets.comp0;
    while (offset < dwt.limits.end) : (offset += 4) {
        if (overlaps(address, end, dwt.base + offset, 4)) _ = machine.dwt.write(offset, read(core, dwt.base + offset));
    }
    keepNumcomp(core, machine, address, end);
}

/// DWT_CTRL.NUMCOMP is read-only to a debugger too, so a store over
/// DWT_CTRL is put back with this core's comparator count.
fn keepNumcomp(core: core_view.View, machine: *stop_machine.Machine, address: u32, end: u64) void {
    if (!overlaps(address, end, dwt.base, 4)) return;
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, machine.dwt.ctrlWord(read(core, dwt.base)), .little);
    core.write(dwt.base, &bytes) catch return;
}

fn overlaps(address: u32, end: u64, from: u32, span: u32) bool {
    return address < @as(u64, from) + span and end > from;
}

fn read(core: core_view.View, address: u32) u32 {
    var bytes: [4]u8 = .{ 0, 0, 0, 0 };
    core.read(address, &bytes) catch return 0;
    return std.mem.readInt(u32, &bytes, .little);
}

const demcr: u32 = 0xE000_EDFC;
const dwt_ctrl: u32 = 0xE000_1000;
const comp0: u32 = 0xE000_1020;
const function0: u32 = 0xE000_1028;

fn store(stub: rsp_dispatch.Dispatch, address: u32, value: u32) !void {
    var request: [32]u8 = undefined;
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, value, .little);
    const text = try std.fmt.bufPrint(&request, "M{x},4:{s}", .{ address, std.fmt.bytesToHex(bytes, .lower) });
    var out: [16]u8 = undefined;
    try std.testing.expectEqualStrings("OK", try stub.answer(text, &out));
}

test "a debugger store to DEMCR sets and clears TRCENA in the model" {
    var rig: test_ram.Rig = .{};
    rig.wire();
    var machine = ra8_session.stop_machine.Machine{};
    const stub = rsp_dispatch.Dispatch{ .machine = &machine, .view = rig.view() };
    try store(stub, demcr, 1 << 24);
    try std.testing.expect(machine.dwt.trcena);
    try store(stub, demcr, 0);
    try std.testing.expect(!machine.dwt.trcena);
}

test "a debugger store to a comparator reaches the model" {
    var rig: test_ram.Rig = .{};
    rig.wire();
    var machine = ra8_session.stop_machine.Machine{};
    const stub = rsp_dispatch.Dispatch{ .machine = &machine, .view = rig.view() };
    try store(stub, demcr, 1 << 24);
    try store(stub, comp0, 40);
    try store(stub, function0, 0x11);
    try std.testing.expectEqual(@as(u32, 40), machine.dwt.comps[0]);
    try std.testing.expect(machine.dwt.watchesCycles());
}

test "a debugger store over DWT_CTRL keeps NUMCOMP" {
    var rig: test_ram.Rig = .{};
    rig.wire();
    var machine = ra8_session.stop_machine.Machine{};
    machine.dwt.numcomp = 4;
    const stub = rsp_dispatch.Dispatch{ .machine = &machine, .view = rig.view() };
    try store(stub, dwt_ctrl, 1);
    var bytes: [4]u8 = undefined;
    try rig.view().read(dwt_ctrl, &bytes);
    try std.testing.expectEqual(@as(u32, 0x4000_0001), std.mem.readInt(u32, &bytes, .little));
}

test "a store outside the units leaves the model alone" {
    var rig: test_ram.Rig = .{};
    rig.wire();
    var machine = ra8_session.stop_machine.Machine{};
    const stub = rsp_dispatch.Dispatch{ .machine = &machine, .view = rig.view() };
    try store(stub, ra8_chip.core.memmap.sram_base, 0xffff_ffff);
    try std.testing.expect(!machine.dwt.trcena);
    try std.testing.expectEqual(@as(u32, 0), machine.dwt.comps[0]);
}
