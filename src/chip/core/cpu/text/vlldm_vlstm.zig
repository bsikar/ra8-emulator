//! UAL text for lazy floating-point context transfers, per DDI0553 C2.4.367-368.
const Instr = @import("../instr.zig").Instr;
const text = @import("text.zig");

const v81m = @import("test_v81m.zig");

pub fn print(instr: Instr, out: *text.Text) void {
    const load = instr.hw1 & 0x10 != 0;
    const t2 = instr.hw2 & 0x80 != 0;
    out.put("{s} {s}", .{ if (load) "vlldm" else "vlstm", text.names[instr.hw1 & 0xF] });
    if (t2) out.put(", {{d0-d31}}", .{}) else out.put(", {{d0-d15}}", .{});
}

test "VLLDM and VLSTM T1 print the optional low register list" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xEC20, .hw2 = 0x0A00, .text = "vlstm r0, {d0-d15}" },
        .{ .hw1 = 0xEC31, .hw2 = 0x0A00, .text = "vlldm r1, {d0-d15}" },
    });
}

test "VLLDM and VLSTM T2 print the full register list" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xEC23, .hw2 = 0x0A80, .text = "vlstm r3, {d0-d31}" },
        .{ .hw1 = 0xEC33, .hw2 = 0x0A80, .text = "vlldm r3, {d0-d31}" },
    });
}
