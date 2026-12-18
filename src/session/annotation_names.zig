//! Exact names from the same register/constant namespaces the chip models use.
const std = @import("std");

const chip = @import("ra8_chip");

const map = chip.core.memmap;

pub fn find(value: u32) ?[]const u8 {
    if (namespace(map.scb, "SCB", value)) |name| return name;
    if (namespace(map.syst, "SysTick", value)) |name| return name;
    if (namespace(map.nvic, "NVIC", value)) |name| return name;
    if (model(chip.periph.rtc, "RTC", value)) |name| return name;
    if (model(chip.periph.iwdt, "IWDT", value)) |name| return name;
    if (value == chip.periph.scb.key.write) return "SCB.VECTKEY";
    if (value == chip.periph.scb.key.status) return "SCB.VECTKEYSTAT";
    return null;
}

fn namespace(comptime T: type, comptime prefix: []const u8, value: u32) ?[]const u8 {
    inline for (@typeInfo(T).@"struct".decl_names) |name| {
        if (@TypeOf(@field(T, name)) == u32 and @field(T, name) == value) return prefix ++ "." ++ name;
    }
    return null;
}

fn model(comptime T: type, comptime prefix: []const u8, value: u32) ?[]const u8 {
    inline for (@typeInfo(T.off).@"struct".decl_names) |name| {
        if (@TypeOf(@field(T.off, name)) == u32 and T.win_base + @field(T.off, name) == value) {
            return prefix ++ "." ++ name;
        }
    }
    return null;
}

const test_self = @This();

const test_names = test_self;

test "architectural registers and reset key have exact names" {
    try std.testing.expectEqualStrings("SCB.aircr", test_names.find(0xE000_ED0C).?);
    try std.testing.expectEqualStrings("SysTick.rvr", test_names.find(0xE000_E014).?);
    try std.testing.expectEqualStrings("SCB.VECTKEY", test_names.find(0x5FA).?);
    try std.testing.expect(test_names.find(0xE000_ED0D) == null);
    try std.testing.expect(test_names.find(0x1234) == null);
}
