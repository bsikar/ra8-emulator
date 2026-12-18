//! Name literal-loaded model addresses/constants, reading only ordinary memory.
const std = @import("std");

const chip = @import("ra8_chip");
const core_view = @import("core_view.zig");
const names = @import("annotation_names.zig");

const Instr = chip.core.cpu.instr.Instr;
const text = chip.core.cpu.text.text;

pub fn append(core: core_view.View, instruction: Instr, into: *text.Text) void {
    const pool = address(instruction) orelse return;
    if (!ordinary(pool)) return;
    const value = core.readWord(pool) catch return;
    if (names.find(value)) |name| into.put(" ; ={s}", .{name});
}

fn address(instruction: Instr) ?u32 {
    const pc = (instruction.address +% 4) & ~@as(u32, 3);
    if (instruction.size == 2 and instruction.hw1 & 0xF800 == 0x4800) {
        return pc +% (@as(u32, instruction.hw1 & 0xFF) * 4);
    }
    if (instruction.size == 4 and instruction.hw1 & 0xFF7F == 0xF85F) {
        const offset: u32 = instruction.hw2 & 0xFFF;
        return if (instruction.hw1 & 0x80 != 0) pc +% offset else pc -% offset;
    }
    return null;
}

fn ordinary(address_value: u32) bool {
    for (chip.core.memmap.ram) |region| {
        if (region.perms.exec and address_value >= region.base and
            @as(u64, address_value) + 4 <= region.end()) return true;
    }
    return false;
}

const test_self = @This();

const bus = chip.core.cpu.bus;

const Memory = struct {
    reads: usize = 0,
    fn read(context: *anyopaque, _: u32, into: []u8) bus.Error!void {
        const self: *Memory = @ptrCast(@alignCast(context));
        self.reads += 1;
        if (into.len != 4) return error.Unmapped;
        std.mem.writeInt(u32, into[0..4], 0xE000_ED0C, .little);
    }
    fn write(_: *anyopaque, _: u32, _: []const u8) bus.Error!void {}
};

test "literal annotation excludes device windows and reads current ordinary memory once" {
    var memory: Memory = .{};
    var cpu: chip.core.cpu.cpu.Cpu = .{
        .bus = .{ .ctx = &memory, .vtable = &.{ .read = Memory.read, .write = Memory.write } },
    };
    const view: core_view.View = .{ .zig = .{ .cpu = &cpu } };
    var out_text: chip.core.cpu.text.text.Text = .{};
    out_text.put("ldr r0, [pc, #0]", .{});
    test_self.append(view, .{ .address = 0xE000_0000, .hw1 = 0x4800, .size = 2 }, &out_text);
    try std.testing.expectEqual(@as(usize, 0), memory.reads);
    test_self.append(view, .{ .address = 0x0200_0000, .hw1 = 0x4800, .size = 2 }, &out_text);
    try std.testing.expectEqual(@as(usize, 1), memory.reads);
    try std.testing.expectEqualStrings("ldr r0, [pc, #0] ; =SCB.aircr", out_text.slice());
}
