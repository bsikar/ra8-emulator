//! Text for the lob group (Armv8.1-M), in Arm ARM syntax: `dls lr, rn`,
//! `wls lr, rn, #target` and `le lr, #target`. The target is absolute, like
//! the other branches: forward from the next instruction for WLS, backward
//! for LE, the same way src/chip/core/lob.zig's `step` moves the PC.
const Instr = @import("../instr.zig").Instr;
const ops = @import("../ops/lob.zig");
const text = @import("text.zig");

const v81m = @import("test_v81m.zig");

pub fn print(instr: Instr, out: *text.Text) void {
    const f = ops.fields(instr) orelse return;
    const distance: i32 = @intCast(f.offset);
    switch (f.kind) {
        .dls => out.put("dls lr, {s}", .{text.names[f.source]}),
        .wls => {
            out.put("wls lr, {s}, ", .{text.names[f.source]});
            out.target(instr.address, distance);
        },
        .le => {
            out.put("le lr, ", .{});
            out.target(instr.address, -distance);
        },
    }
}

test "DLS, WLS and LE, WLS forward and LE backward" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xF040, .hw2 = 0xE001, .text = "dls lr, r0" },
        .{ .hw1 = 0xF041, .hw2 = 0xC011, .text = "wls lr, r1, #0x2000124" },
        .{ .hw1 = 0xF042, .hw2 = 0xC803, .text = "wls lr, r2, #0x200010a" },
        .{ .hw1 = 0xF00F, .hw2 = 0xC009, .text = "le lr, #0x20000f4" },
    });
}

test "DLSTP, WLSTP, LETP and LCTP with the element size" {
    try v81m.expectTexts(&.{
        .{ .hw1 = 0xF020, .hw2 = 0xE001, .text = "dlstp.32 lr, r0" },
        .{ .hw1 = 0xF03C, .hw2 = 0xE001, .text = "dlstp.64 lr, ip" },
        .{ .hw1 = 0xF003, .hw2 = 0xC011, .text = "wlstp.8 lr, r3, #0x2000124" },
        .{ .hw1 = 0xF01F, .hw2 = 0xC009, .text = "letp lr, #0x20000f4" },
        .{ .hw1 = 0xF00F, .hw2 = 0xE001, .text = "lctp" },
    });
}
