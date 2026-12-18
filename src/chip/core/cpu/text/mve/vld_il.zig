//! Text for MVE interleaving loads/stores, per DDI0553 B5.
const Instr = @import("../../instr.zig").Instr;
const text = @import("../text.zig");

const v81m = @import("../test_v81m.zig");

const sizes = [_][]const u8{ "8", "16", "32" };

pub fn print(instr: Instr, out: *text.Text) void {
    const count: u3 = if (instr.hw2 & 1 == 1) 4 else 2;
    const pattern = (instr.hw2 >> 5) & 3;
    const qd: u3 = @intCast(instr.hw2 >> 13);
    const load = instr.hw1 >> 4 & 1 == 1;
    const writeback = instr.hw1 >> 5 & 1 == 1;
    const rn = text.names[instr.hw1 & 15];
    const root = if (load) "vld" else "vst";
    out.put("{s}{d}{d}.{s} {{q{d}", .{ root, count, pattern, sizes[(instr.hw2 >> 7) & 3], qd });
    var i: u3 = 1;
    while (i < count) : (i += 1) {
        out.put(", q{d}", .{qd + i});
    }
    out.put("}}, [{s}]{s}", .{ rn, if (writeback) "!" else "" });
}

test "interleaving forms print register lists and patterns" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xFC91, .hw2 = 0x1E00, .text = "vld20.8 {q0, q1}, [r1]" },
        .{ .hw1 = 0xFC91, .hw2 = 0x1E20, .text = "vld21.8 {q0, q1}, [r1]" },
        .{ .hw1 = 0xFC91, .hw2 = 0x1F61, .text = "vld43.32 {q0, q1, q2, q3}, [r1]" },
        .{ .hw1 = 0xFC81, .hw2 = 0x1E01, .text = "vst40.8 {q0, q1, q2, q3}, [r1]" },
    });
}
