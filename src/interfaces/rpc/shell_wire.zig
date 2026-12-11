//! Opt-in backend pseudoterminal (PTY) RPC contract.
pub const capability: u32 = 1 << 24;
pub const data_topic: u16 = 0x0184;
pub const exit_topic: u16 = 0x0185;

pub const Method = enum(u16) {
    open = 0x01B0,
    write = 0x01B1,
    resize = 0x01B2,
    close = 0x01B3,
};

pub const Open = struct {
    cols: u16,
    rows: u16,
    cwd: []const u8,
    pub const max_len = .{ .cwd = 512 };
};

pub const Id = struct { id: u32 };

pub const Write = struct {
    id: u32,
    bytes: []const u8,
    pub const max_len = .{ .bytes = 16_384 };
};

pub const Resize = struct {
    id: u32,
    cols: u16,
    rows: u16,
};

pub const Data = struct {
    id: u32,
    bytes: []const u8,
    pub const max_len = .{ .bytes = 4096 };
};

pub const Exit = struct {
    id: u32,
    exit_code: i32,
};

pub const codes = struct {
    pub const unavailable: u16 = 0x01B0;
    pub const limit: u16 = 0x01B1;
    pub const unknown: u16 = 0x01B2;
    pub const io: u16 = 0x01B3;
    pub const unsupported: u16 = 0x01B4;
};
