//! Text for VCTP, per DDI0553 B5.5 and C2.4.444.
const Instr = @import("../../instr.zig").Instr;
const ops = @import("../../ops/mve/vctp.zig");
const text = @import("../text.zig");

const v81m = @import("../test_v81m.zig");

const sizes = [4][]const u8{ "8", "16", "32", "64" };

pub fn print(instr: Instr, out: *text.Text) void {
    const f = ops.fields(instr) orelse return;
    out.put("vctp.{s} {s}", .{ sizes[f.size], text.names[f.rn] });
}

test "VCTP prints each lane width and its source register" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xF000, .hw2 = 0xE801, .text = "vctp.8 r0" },
        .{ .hw1 = 0xF013, .hw2 = 0xE801, .text = "vctp.16 r3" },
        .{ .hw1 = 0xF02C, .hw2 = 0xE801, .text = "vctp.32 ip" },
        .{ .hw1 = 0xF031, .hw2 = 0xE801, .text = "vctp.64 r1" },
    });
}
