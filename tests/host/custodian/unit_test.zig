//! Unit tests for custodian config validation, UUIDv7 format, and Registry fencing verification.
const std = @import("std");

const ra8 = @import("ra8");

const config = ra8.host.custodian.config;
const model = ra8.host.targets;
const protocol = ra8.host.custodian.protocol;

test "custodian config validates origins TLS pairs class ceilings and token files" {
    try config.validate(.{ .url = "http://127.0.0.1:8080" });
    try config.validate(.{ .url = "https://plane.example.internal:8443/" });
    try config.validate(.{
        .url = "https://plane.example.internal:8443",
        .ca_file = "/etc/ra8/ca.pem",
        .cert_file = "/etc/ra8/client.pem",
        .key_file = "/etc/ra8/client.key",
    });

    try std.testing.expectError(error.InvalidCustodianConfig, config.validate(.{ .url = "" }));
    try std.testing.expectError(error.InvalidCustodianConfig, config.validate(.{ .url = "ftp://127.0.0.1:8080" }));
    try std.testing.expectError(error.InvalidCustodianConfig, config.validate(.{
        .url = "https://plane.example.internal/subpath",
    }));
    try std.testing.expectError(error.InvalidCustodianConfig, config.validate(.{
        .url = "https://user:pass@plane.example.internal",
    }));
    try std.testing.expectError(error.InvalidCustodianConfig, config.validate(.{
        .url = "https://plane.example.internal?q=1",
    }));
    try std.testing.expectError(error.InvalidCustodianConfig, config.validate(.{
        .url = "https://plane.example.internal",
        .cert_file = "/etc/ra8/client.pem",
    }));
    try std.testing.expectError(error.InvalidCustodianConfig, config.validate(.{
        .url = "https://plane.example.internal",
        .cert_file = "/etc/ra8/client.pem",
        .key_file = "/etc/ra8/client.key",
    }));
    try std.testing.expectError(error.InvalidCustodianConfig, config.validate(.{
        .url = "http://127.0.0.1:8080",
        .class = "agent",
        .duration_seconds = 3601,
    }));
    try std.testing.expectError(error.InvalidCustodianConfig, config.validate(.{
        .url = "http://127.0.0.1:8080",
        .token = "bad\ntoken",
    }));
}

test "custodian token file reader trims newlines and rejects empty or control characters" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const alloc = std.testing.allocator;

    try tmp.dir.writeFile(io, .{ .sub_path = "good.tok", .data = "  secret-token-123 \r\n" });
    const good_path = try tmp.dir.realPathFileAlloc(io, "good.tok", alloc);
    defer alloc.free(good_path);
    const tok = try config.readTokenFile(io, alloc, good_path);
    defer alloc.free(tok);
    try std.testing.expectEqualStrings("secret-token-123", tok);

    try tmp.dir.writeFile(io, .{ .sub_path = "empty.tok", .data = "   \n" });
    const empty_path = try tmp.dir.realPathFileAlloc(io, "empty.tok", alloc);
    defer alloc.free(empty_path);
    try std.testing.expectError(error.InvalidCustodianConfig, config.readTokenFile(io, alloc, empty_path));
}

test "custodian UUIDv7 generator matches durable server identifier validation" {
    const a = protocol.generateUuidV7(std.testing.io);
    const b = protocol.generateUuidV7(std.testing.io);
    try std.testing.expect(protocol.validUuidV7(&a));
    try std.testing.expect(protocol.validUuidV7(&b));
    try std.testing.expect(!std.mem.eql(u8, &a, &b));
    try std.testing.expect(!protocol.validUuidV7("not-a-uuid"));
    try std.testing.expect(!protocol.validUuidV7("0193a8b2-0000-4000-8000-000000000001"));
    try std.testing.expect(protocol.validBoardId("ek-ra8d2"));
    try std.testing.expect(!protocol.validBoardId("../ek-ra8d2"));
}

const FencingStub = struct {
    next_token: u64 = 7,
    verified_calls: usize = 0,
    reject_verify: bool = false,
    released_token: u64 = 0,
    provider_calls: usize = 0,
    flash_calls: usize = 0,

    fn authorize(ctx: *anyopaque, _: model.Descriptor, _: u64) anyerror!u64 {
        const self: *FencingStub = @ptrCast(@alignCast(ctx));
        return self.next_token;
    }

    fn verify(ctx: *anyopaque, _: model.Descriptor, token: u64) anyerror!void {
        const self: *FencingStub = @ptrCast(@alignCast(ctx));
        self.verified_calls += 1;
        if (self.reject_verify or token != self.next_token) return error.StaleLease;
    }

    fn release(ctx: *anyopaque, _: model.Descriptor, token: u64) void {
        const self: *FencingStub = @ptrCast(@alignCast(ctx));
        self.released_token = token;
    }

    fn perform(ctx: *anyopaque, _: model.Action, _: []u8) anyerror![]const u8 {
        const self: *FencingStub = @ptrCast(@alignCast(ctx));
        self.provider_calls += 1;
        return "{\"ok\":true}";
    }

    fn flash(ctx: *anyopaque, _: []const u8, _: []u8) anyerror![]const u8 {
        const self: *FencingStub = @ptrCast(@alignCast(ctx));
        self.flash_calls += 1;
        return "{\"flashed\":true}";
    }
};

test "Registry enforces custodian verifyFn before managed perform and flash" {
    var registry: model.Registry = .{};
    var stub: FencingStub = .{};
    var owner: u8 = 0;

    const gen = try registry.add(.{
        .host_id = "bench-star",
        .probe_id = "jlink-0",
        .board_id = "ek-ra8d2",
        .transport = "jlink-usb",
        .connection = .connected,
        .identity_verified = true,
        .managed = true,
        .operations = &.{ .registers, .flash },
        .capabilities = .{ .hardware_debug = true, .flash = true },
    }, .{
        .context = &stub,
        .performFn = FencingStub.perform,
        .flashFn = FencingStub.flash,
    });
    const sel: model.Selection = .{
        .host_id = "bench-star",
        .probe_id = "jlink-0",
        .board_id = "ek-ra8d2",
        .generation = gen,
    };

    registry.custodian = .{
        .context = &stub,
        .authorizeFn = FencingStub.authorize,
        .verifyFn = FencingStub.verify,
        .releaseFn = FencingStub.release,
    };
    try registry.reserve(&owner, sel);
    _ = try registry.perform(&owner, sel, .registers, &.{});
    _ = try registry.flash(&owner, sel, "elf", &.{});
    try std.testing.expectEqual(@as(usize, 2), stub.verified_calls);
    try std.testing.expectEqual(@as(usize, 1), stub.provider_calls);
    try std.testing.expectEqual(@as(usize, 1), stub.flash_calls);

    stub.reject_verify = true;
    try std.testing.expectError(error.StaleLease, registry.perform(&owner, sel, .registers, &.{}));
    try std.testing.expectEqual(@as(usize, 1), stub.provider_calls);
    try std.testing.expect(registry.entries[0].?.owner == null);
    try std.testing.expectEqual(@as(u64, 7), stub.released_token);
}
