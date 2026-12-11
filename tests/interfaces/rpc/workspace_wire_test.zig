const std = @import("std");
const rpc = @import("ra8").rpc;
const wire = rpc.workspace_wire;

test "workspace version tokens preserve identity and reject malformed encodings" {
    var bytes: [wire.version_bytes]u8 = undefined;
    const expected: wire.Version = .{ .kind = .file, .size = 23, .modified_ns = -45, .identity = 67 };
    const token = try wire.encodeVersion(expected, &bytes);
    try std.testing.expectEqual(@as(usize, 25), token.len);
    try std.testing.expect(expected.same(try wire.decodeVersion(token)));
    try std.testing.expectError(error.Truncated, wire.decodeVersion(token[0..24]));
    var encoded: [512]u8 = undefined;
    const request = try rpc.session.rpc.encode(wire.Write, .{ .path = "src/main.zig", .expected = token, .bytes = "edited" }, &encoded);
    const decoded = try rpc.session.rpc.decode(wire.Write, request);
    try std.testing.expectEqualStrings("src/main.zig", decoded.path);
    try std.testing.expectEqualStrings("edited", decoded.bytes);
    try std.testing.expect(expected.same(try wire.decodeVersion(decoded.expected)));
}

test "workspace lifecycle wire requests and replies round-trip cleanly" {
    var encoded: [1024]u8 = undefined;
    const create_req = try rpc.session.rpc.encode(wire.Create, .{
        .id = "ws:demo",
        .name = "Demo Project",
        .root = "~/work/demo",
        .preset = "ra8d2",
        .artifact = "build/demo.elf",
    }, &encoded);
    const decoded_create = try rpc.session.rpc.decode(wire.Create, create_req);
    try std.testing.expectEqualStrings("ws:demo", decoded_create.id);
    try std.testing.expectEqualStrings("Demo Project", decoded_create.name);
    try std.testing.expectEqualStrings("~/work/demo", decoded_create.root);
    try std.testing.expectEqualStrings("ra8d2", decoded_create.preset);
    try std.testing.expectEqualStrings("build/demo.elf", decoded_create.artifact);

    const info_reply = try rpc.session.rpc.encode(wire.Info, .{
        .attached = 1,
        .id = "ws:demo",
        .name = "Demo Project",
        .root = "/tmp/demo",
        .preset = "ra8d2",
        .artifact = "",
        .created_ns = 100,
        .updated_ns = 200,
    }, &encoded);
    const decoded_info = try rpc.session.rpc.decode(wire.Info, info_reply);
    try std.testing.expectEqual(@as(u8, 1), decoded_info.attached);
    try std.testing.expectEqualStrings("/tmp/demo", decoded_info.root);
    try std.testing.expectEqual(@as(i64, 100), decoded_info.created_ns);
    try std.testing.expectEqual(@as(i64, 200), decoded_info.updated_ns);
}
