//! Text for the two-lane VMOV forms, per DDI0553 B5.4 and C2.4.528.
const Instr = @import("../../../instr.zig").Instr;
const ops = @import("../../../ops/mve/lane/pair.zig");
const text = @import("../../text.zig");

const v81m = @import("../../test_v81m.zig");

pub fn print(instr: Instr, out: *text.Text) void {
    const f = ops.fields(instr);
    if (f.to_vector) {
        out.put(
            "vmov q{d}[{d}], q{d}[{d}], {s}, {s}",
            .{ f.qd, f.high, f.qd, f.low, text.names[f.rt], text.names[f.rt2] },
        );
    } else {
        out.put(
            "vmov {s}, {s}, q{d}[{d}], q{d}[{d}]",
            .{ text.names[f.rt], text.names[f.rt2], f.qd, f.high, f.qd, f.low },
        );
    }
}

test "two-lane VMOV prints vector lane pairs and core registers" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xEC12, .hw2 = 0x0F01, .text = "vmov q0[2], q0[0], r1, r2" },
        .{ .hw1 = 0xEC1B, .hw2 = 0xEF1C, .text = "vmov q7[3], q7[1], ip, fp" },
        .{ .hw1 = 0xEC0B, .hw2 = 0xAF01, .text = "vmov r1, fp, q5[2], q5[0]" },
        .{ .hw1 = 0xEC02, .hw2 = 0x0F1C, .text = "vmov ip, r2, q0[3], q0[1]" },
    });
}
