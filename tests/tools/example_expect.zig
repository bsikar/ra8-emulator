//! Covers tools/example/expect.zig: README verdicts for conf-less examples.
const std = @import("std");
const table = @import("example_table");

const expect = table.expect;

test "an image with no entry has no README verdict" {
    try std.testing.expect(expect.find("blink_hal.elf") == null);
}

test "a match is on the whole file name" {
    try std.testing.expect(expect.find("lin_commander_hil") == null);
    try std.testing.expect(expect.find("xlin_commander_hil.elf") == null);
}

test "lin_commander_hil passes on a sent frame" {
    const found = expect.find("lin_commander_hil.elf") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(.pass, (expect.judge(found, "lin_commander_hil: frame sent") orelse return error.TestUnexpectedResult));
}

test "lin_commander_hil fails on a refused frame" {
    const found = expect.find("lin_commander_hil.elf") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(.fail, (expect.judge(found, "lin_commander_hil: LIN TX error") orelse return error.TestUnexpectedResult));
}

test "no console or an unrelated line leaves the row undecided" {
    const found = expect.find("lin_commander_hil.elf") orelse return error.TestUnexpectedResult;
    try std.testing.expect(expect.judge(found, null) == null);
    try std.testing.expect(expect.judge(found, "lin_commander_hil: boot") == null);
}

test "a README verdict decides a row the console alone leaves unknown" {
    const found = expect.find("lin_commander_hil.elf") orelse return error.TestUnexpectedResult;
    var row = table.Row{ .console = "lin_commander_hil: frame sent" };
    try std.testing.expectEqual(table.Verdict.unknown, row.verdict());
    row.hil = expect.judge(found, row.console);
    try std.testing.expectEqual(table.Verdict.pass, row.verdict());
}

test "usb_host_file_ops passes on the ninth step and fails on a refused one" {
    const found = expect.find("usb_host_file_ops.elf") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(.pass, (expect.judge(found, "ra8d2 fileops: ALL FILE OPS PASSED") orelse return error.TestUnexpectedResult));
    try std.testing.expectEqual(.fail, (expect.judge(found, "ra8d2 fileops: FAIL write") orelse return error.TestUnexpectedResult));
    try std.testing.expect(expect.judge(found, "ra8d2 fileops: [9/9] unlink USBDONE.TXT") == null);
}

test "devcfg_record_demo passes on the expected unprovisioned unit line" {
    const found = expect.find("devcfg_record_demo.elf") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(.pass, (expect.judge(found, "devcfg_record_demo: unit UNPROVISIONED (read-only probe)") orelse return error.TestUnexpectedResult));
}

test "devcfg_record_demo fails on a provisioned unit line" {
    const found = expect.find("devcfg_record_demo.elf") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(.fail, (expect.judge(found, "devcfg_record_demo: unit provisioned, vcom 3300 mV") orelse return error.TestUnexpectedResult));
    try std.testing.expectEqual(.fail, (expect.judge(found, "devcfg_record_demo: unit provisioned, vcom not valid") orelse return error.TestUnexpectedResult));
}

test "devcfg_record_demo's round-trip lines never decide the row" {
    const found = expect.find("devcfg_record_demo.elf") orelse return error.TestUnexpectedResult;
    try std.testing.expect(expect.judge(found, "devcfg_record_demo: record round trip PASS") == null);
    try std.testing.expect(expect.judge(found, "devcfg_record_demo: record round trip FAIL") == null);
    try std.testing.expect(expect.judge(found, "devcfg_record_demo: boot") == null);
}
