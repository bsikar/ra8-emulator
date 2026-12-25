//! What a debugger sees of the NPU (RA8EMU-948): every word a read answers
//! is computed from state and changes nothing, so a peek of one is the read
//! without the traffic count a guest read earns.
const lanes = @import("../lanes.zig");
const npu = @import("npu.zig");

/// The registry's peek for the NPU block.
pub fn thunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *const npu.Npu = @ptrCast(@alignCast(context));
    return peek(self, address, width);
}

pub fn peek(self: *const npu.Npu, address: u32, width: u3) u32 {
    const offset = address -% self.base;
    if (offset >= npu.win_span) return 0;
    const aligned = offset & ~@as(u32, 3);
    const value = switch (aligned) {
        npu.off.id => npu.identity,
        npu.off.status => self.state,
        npu.off.config => self.config,
        else => self.reg[offset / 4],
    };
    return lanes.part(value, offset % 4, width);
}

test "npu peek and thunk read id, status, config, reg lanes, and zero OOB without side effects" {
    var unit = npu.Npu.init();
    unit.state = 0x1122_3344;
    unit.reg[npu.off.qbase / 4] = 0x2200_8000;
    const before_reads = unit.reads;
    try std.testing.expectEqual(npu.identity, peek(&unit, unit.base + npu.off.id, 4));
    try std.testing.expectEqual(@as(u32, 0x1122_3344), thunk(&unit, unit.base + npu.off.status, 4));
    try std.testing.expectEqual(@as(u32, 0x33), peek(&unit, unit.base + npu.off.status + 1, 1));
    try std.testing.expectEqual(@as(u32, 0x1122), peek(&unit, unit.base + npu.off.status + 2, 2));
    try std.testing.expectEqual(unit.config, peek(&unit, unit.base + npu.off.config, 4));
    try std.testing.expectEqual(@as(u32, 0x2200_8000), peek(&unit, unit.base + npu.off.qbase, 4));
    try std.testing.expectEqual(@as(u32, 0), peek(&unit, unit.base + npu.win_span, 4));
    try std.testing.expectEqual(before_reads, unit.reads);
}

const std = @import("std");
