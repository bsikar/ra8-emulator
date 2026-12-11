//! Bench custodian lease & takeover RPC contract (`CAP_CUSTODIAN`).
pub const capability: u32 = 1 << 25;
pub const event_topic: u16 = 0x0186;

pub const Method = enum(u16) {
    overview = 0x01C0,
    take = 0x01C1,
    extend = 0x01C2,
    release = 0x01C3,
    cancel_wait = 0x01C4,
};

pub const OverviewArgs = struct {
    board_id: []const u8,
    pub const max_len = .{ .board_id = 128 };
};

pub const TakeArgs = struct {
    board_id: []const u8,
    duration_seconds: i32,
    why: []const u8,
    halt_preserved_human: u8,
    pub const max_len = .{ .board_id = 128, .why = 256 };
};

pub const ExtendArgs = struct {
    board_id: []const u8,
    duration_seconds: i32,
    pub const max_len = .{ .board_id = 128 };
};

pub const ReleaseArgs = struct {
    board_id: []const u8,
    pub const max_len = .{ .board_id = 128 };
};

pub const CancelWaitArgs = struct {
    board_id: []const u8,
    waiter_id: []const u8,
    expected_version: u64,
    pub const max_len = .{ .board_id = 128, .waiter_id = 64 };
};

pub const JsonText = struct {
    json: []const u8,
    pub const max_len = .{ .json = 65_536 };
};

pub const Event = struct {
    kind: u8,
    board_id: []const u8,
    json: []const u8,
    pub const max_len = .{ .board_id = 128, .json = 16_384 };
};

pub const codes = struct {
    pub const unavailable: u16 = 0x01C0;
    pub const busy: u16 = 0x01C1;
    pub const stale: u16 = 0x01C2;
};
