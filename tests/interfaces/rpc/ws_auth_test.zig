const std = @import("std");

const ws_handshake = @import("ra8").rpc.ws_handshake;

test "ws_handshake parses bearer header, query token, and observer role" {
    const raw_hdr =
        "GET /rpc HTTP/1.1\r\n" ++
        "Host: 127.0.0.1:4567\r\n" ++
        "Upgrade: websocket\r\n" ++
        "Connection: Upgrade\r\n" ++
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "Authorization: Bearer secret-xyz\r\n\r\n";
    const req_hdr = try ws_handshake.parseRequest(raw_hdr);
    try std.testing.expectEqualStrings("/rpc", req_hdr.path);
    try std.testing.expectEqualStrings("secret-xyz", req_hdr.bearer_token.?);
    try std.testing.expect(!req_hdr.wants_observer);
    try std.testing.expect(ws_handshake.verifyBearer(req_hdr, "secret-xyz"));
    try std.testing.expect(!ws_handshake.verifyBearer(req_hdr, "wrong"));
    try std.testing.expect(ws_handshake.verifyBearer(req_hdr, null));

    const raw_q =
        "GET /rpc?token=qtok-99&role=observer HTTP/1.1\r\n" ++
        "Host: localhost:4567\r\n" ++
        "Upgrade: websocket\r\n" ++
        "Connection: Upgrade\r\n" ++
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n";
    const req_q = try ws_handshake.parseRequest(raw_q);
    try std.testing.expectEqualStrings("/rpc", req_q.path);
    try std.testing.expectEqualStrings("qtok-99", req_q.bearer_token.?);
    try std.testing.expect(req_q.wants_observer);
    try std.testing.expect(ws_handshake.verifyBearer(req_q, "qtok-99"));
    try std.testing.expect(!ws_handshake.verifyBearer(.{
        .path = "/",
        .key = "k",
        .origin = null,
        .is_websocket = true,
        .connection_upgrade = true,
        .version_13 = true,
    }, "required"));
}
