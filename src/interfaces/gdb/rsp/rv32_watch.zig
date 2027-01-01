//! RV32IMC watchpoint table entries and `riscv.bus.Bus` interceptor for `Z2..Z4`.
const riscv = @import("ra8_chip").core.riscv;

pub const max_points: usize = 16;

pub const WatchKind = enum { write, read, access };

pub const Watch = struct {
    addr: u32,
    len: u32,
    kind: WatchKind,

    pub fn tag(self: Watch) []const u8 {
        return switch (self.kind) {
            .write => "watch",
            .read => "rwatch",
            .access => "awatch",
        };
    }

    pub fn matches(self: Watch, access: WatchKind, addr: u32, width: u32) bool {
        const kind_ok = self.kind == .access or self.kind == access;
        if (!kind_ok) return false;
        const w_end = @as(u64, self.addr) + self.len;
        const a_end = @as(u64, addr) + width;
        return addr < w_end and a_end > self.addr;
    }
};

pub const WatchHit = struct {
    addr: u32,
    kind: WatchKind,

    pub fn tag(self: WatchHit) []const u8 {
        return (Watch{ .addr = self.addr, .len = 1, .kind = self.kind }).tag();
    }
};

pub const WatchBus = struct {
    inner: riscv.bus.Bus,
    watches: *const [max_points]?Watch,
    hit: ?WatchHit = null,

    pub fn bus(self: *WatchBus) riscv.bus.Bus {
        return .{
            .context = self,
            .read8Fn = read8,
            .read16Fn = read16,
            .read32Fn = read32,
            .write8Fn = write8,
            .write16Fn = write16,
            .write32Fn = write32,
        };
    }

    fn check(self: *WatchBus, kind: WatchKind, addr: u32, width: u32) void {
        if (self.hit != null) return;
        for (self.watches.*) |entry| {
            const w = entry orelse continue;
            if (w.matches(kind, addr, width)) {
                self.hit = .{ .addr = addr, .kind = w.kind };
                return;
            }
        }
    }

    fn read8(ctx: *anyopaque, addr: u32) riscv.bus.BusError!u8 {
        const self: *WatchBus = @ptrCast(@alignCast(ctx));
        const val = try self.inner.read8(addr);
        self.check(.read, addr, 1);
        return val;
    }

    fn read16(ctx: *anyopaque, addr: u32) riscv.bus.BusError!u16 {
        const self: *WatchBus = @ptrCast(@alignCast(ctx));
        const val = try self.inner.read16(addr);
        self.check(.read, addr, 2);
        return val;
    }

    fn read32(ctx: *anyopaque, addr: u32) riscv.bus.BusError!u32 {
        const self: *WatchBus = @ptrCast(@alignCast(ctx));
        const val = try self.inner.read32(addr);
        self.check(.read, addr, 4);
        return val;
    }

    fn write8(ctx: *anyopaque, addr: u32, val: u8) riscv.bus.BusError!void {
        const self: *WatchBus = @ptrCast(@alignCast(ctx));
        try self.inner.write8(addr, val);
        self.check(.write, addr, 1);
    }

    fn write16(ctx: *anyopaque, addr: u32, val: u16) riscv.bus.BusError!void {
        const self: *WatchBus = @ptrCast(@alignCast(ctx));
        try self.inner.write16(addr, val);
        self.check(.write, addr, 2);
    }

    fn write32(ctx: *anyopaque, addr: u32, val: u32) riscv.bus.BusError!void {
        const self: *WatchBus = @ptrCast(@alignCast(ctx));
        try self.inner.write32(addr, val);
        self.check(.write, addr, 4);
    }
};

pub fn kindOf(kind: u8) WatchKind {
    return switch (kind) {
        '2' => .write,
        '3' => .read,
        else => .access,
    };
}
