//! Text for MVE floating point rounding operations, per DDI0553 B5.
const Instr = @import("../../../instr.zig").Instr;
const ops = @import("../../../ops/mve/float/rint.zig");
const text = @import("../../text.zig");

const v81m = @import("../../test_v81m.zig");

pub fn print(instr: Instr, out: *text.Text) void {
    printPredicated(instr, out, "");
}

pub fn printPredicated(instr: Instr, out: *text.Text, suffix: []const u8) void {
    const f = ops.fields(instr) orelse return;
    const rounding = switch (f.kind) {
        .n => "n",
        .x => "x",
        .a => "a",
        .z => "z",
        .m => "m",
        .p => "p",
    };
    const width = if (f.size == .half) "f16" else "f32";
    out.put("vrint{s}{s}.{s} q{d}, q{d}", .{ rounding, suffix, width, f.qd, f.qm });
}

test "VRINT prints each supported rounding mode" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xFFBA, .hw2 = 0x0442, .text = "vrintn.f32 q0, q1" },
        .{ .hw1 = 0xFFBA, .hw2 = 0x04C2, .text = "vrintx.f32 q0, q1" },
        .{ .hw1 = 0xFFBA, .hw2 = 0x0542, .text = "vrinta.f32 q0, q1" },
        .{ .hw1 = 0xFFBA, .hw2 = 0x05C2, .text = "vrintz.f32 q0, q1" },
        .{ .hw1 = 0xFFBA, .hw2 = 0x06C2, .text = "vrintm.f32 q0, q1" },
        .{ .hw1 = 0xFFBA, .hw2 = 0x07C2, .text = "vrintp.f32 q0, q1" },
    });
}

test "VRINT receives VPT T suffix" {
    try v81m.expectPredicated(.{ .hw1 = 0xFFBA, .hw2 = 0x0442, .text = "" }, "vrintnt.f32 q0, q1");
}
