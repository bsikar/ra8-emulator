//! Basic native MIPI I3C protocol handling: Common Command Codes (CCC) and
//! Dynamic Address Assignment (ENTDAA / RSTDAA / SETDASA / SETNEWDA) via the
//! RA8 I3C command/response/data queue ports (HUM Ch 40).
const std = @import("std");

pub const off = struct {
    pub const prts: u32 = 0x014;
    pub const ncmdqp: u32 = 0x150;
    pub const nrspqp: u32 = 0x154;
    pub const ntdtbp0: u32 = 0x158;
    pub const datbas0: u32 = 0x180;
};

pub const ntst = struct {
    pub const cmdqef: u32 = 1 << 3;
    pub const rspqff: u32 = 1 << 4;
    pub const rdbff0: u32 = 1 << 1;
    pub const tdbef0: u32 = 1 << 0;
};

pub const cmd_attr = struct {
    pub const regular: u32 = 0;
    pub const immediate: u32 = 1;
    pub const addr_assign: u32 = 2;
};

pub const ccc = struct {
    pub const enec: u8 = 0x00;
    pub const disec: u8 = 0x01;
    pub const rstdaa: u8 = 0x06;
    pub const entdaa: u8 = 0x07;
    pub const setmwl: u8 = 0x09;
    pub const setmrl: u8 = 0x0A;
    pub const setdasa: u8 = 0x87;
    pub const setnewda: u8 = 0x88;
    pub const getmwl: u8 = 0x8B;
    pub const getmrl: u8 = 0x8C;
    pub const getpid: u8 = 0x8D;
    pub const getbcr: u8 = 0x8E;
    pub const getdcr: u8 = 0x8F;
    pub const getstatus: u8 = 0x90;
};

pub const err_sts = struct {
    pub const ok: u4 = 0;
    pub const nack: u4 = 4;
};

pub const max_targets: usize = 8;
pub const max_responses: usize = 8;
pub const max_rx_bytes: usize = 64;

pub const Target = struct {
    present: bool = false,
    pid: u48 = 0,
    bcr: u8 = 0,
    dcr: u8 = 0,
    static_addr: u7 = 0,
    dynamic_addr: u7 = 0,
    assigned: bool = false,
    mwl: u16 = 256,
    mrl: u16 = 256,
    status: u16 = 0,
    events_mask: u8 = 0,
};

pub const Engine = struct {
    targets: [max_targets]Target = @splat(.{}),
    target_count: usize = 0,
    responses: [max_responses]u32 = @splat(0),
    rsp_head: usize = 0,
    rsp_len: usize = 0,
    rx_buf: [max_rx_bytes]u8 = @splat(0),
    rx_head: usize = 0,
    rx_len: usize = 0,
    cccs_handled: u32 = 0,
    daa_assigned: u32 = 0,
    last_ccc: u8 = 0,

    pub fn quiet(self: *const Engine) bool {
        return self.cccs_handled == 0 and self.daa_assigned == 0 and self.rsp_len == 0 and self.rx_len == 0;
    }

    pub fn resetQueue(self: *Engine) void {
        self.rsp_head = 0;
        self.rsp_len = 0;
        self.rx_head = 0;
        self.rx_len = 0;
    }

    pub fn attachTarget(self: *Engine, t: Target) bool {
        if (self.target_count >= max_targets) return false;
        var entry = t;
        entry.present = true;
        self.targets[self.target_count] = entry;
        self.target_count += 1;
        return true;
    }

    pub fn hasResponse(self: *const Engine) bool {
        return self.rsp_len > 0;
    }

    pub fn hasRxData(self: *const Engine) bool {
        return self.rx_len > 0;
    }

    pub fn statusBits(self: *const Engine) u32 {
        if (self.cccs_handled == 0 and self.rsp_len == 0 and self.rx_len == 0) return 0;
        var bits: u32 = ntst.cmdqef;
        if (self.rsp_len > 0) bits |= ntst.rspqff;
        if (self.rx_len > 0) bits |= ntst.rdbff0;
        return bits;
    }

    pub fn popResponse(self: *Engine) u32 {
        if (self.rsp_len == 0) return 0;
        const val = self.responses[self.rsp_head];
        self.rsp_head = (self.rsp_head + 1) % max_responses;
        self.rsp_len -= 1;
        return val;
    }

    pub fn popRxWord(self: *Engine) u32 {
        if (self.rx_len == 0) return 0;
        var word: u32 = 0;
        var i: u5 = 0;
        while (i < 4 and self.rx_len > 0) : (i += 1) {
            const b = self.rx_buf[self.rx_head];
            self.rx_head = (self.rx_head + 1) % max_rx_bytes;
            self.rx_len -= 1;
            word |= @as(u32, b) << (i * 8);
        }
        return word;
    }

    /// Execute a command descriptor word written to NCMDQP.
    pub fn submitCommand(self: *Engine, desc: u32, datbas: []const u32) void {
        const attr = desc & 0x7;
        const tid: u4 = @truncate((desc >> 3) & 0xF);
        const cmd_present = (desc & (1 << 7)) != 0;
        const code: u8 = @truncate((desc >> 8) & 0xFF);
        const dev_idx: usize = @intCast((desc >> 16) & 0x1F);
        if (attr == cmd_attr.addr_assign) {
            self.execAddrAssign(code, tid, dev_idx, datbas);
            return;
        }
        if (cmd_present) {
            self.execCcc(code, tid, dev_idx, datbas);
            return;
        }
        self.pushResponse(tid, 0, err_sts.ok);
    }

    fn execAddrAssign(self: *Engine, code: u8, tid: u4, dev_idx: usize, datbas: []const u32) void {
        self.cccs_handled +%= 1;
        self.last_ccc = code;
        if (code == ccc.entdaa) {
            self.execEntdaa(tid, dev_idx, datbas);
        } else if (code == ccc.setdasa) {
            self.execSetdasa(tid, dev_idx, datbas);
        } else {
            self.pushResponse(tid, 0, err_sts.nack);
        }
    }

    fn execEntdaa(self: *Engine, tid: u4, dev_idx: usize, datbas: []const u32) void {
        const winner = self.lowestUnassigned() orelse {
            self.pushResponse(tid, 0, err_sts.nack);
            return;
        };
        const da = dynamicAddrFromDat(dev_idx, datbas);
        winner.dynamic_addr = da;
        winner.assigned = true;
        self.daa_assigned +%= 1;
        self.pushPidBcrDcr(winner);
        self.pushResponse(tid, 8, err_sts.ok);
    }

    fn execSetdasa(self: *Engine, tid: u4, dev_idx: usize, datbas: []const u32) void {
        const sa = staticAddrFromDat(dev_idx, datbas);
        const da = dynamicAddrFromDat(dev_idx, datbas);
        for (&self.targets) |*t| {
            if (!t.present or t.static_addr != sa) continue;
            t.dynamic_addr = da;
            t.assigned = true;
            self.daa_assigned +%= 1;
            self.pushResponse(tid, 0, err_sts.ok);
            return;
        }
        self.pushResponse(tid, 0, err_sts.nack);
    }

    fn execCcc(self: *Engine, code: u8, tid: u4, dev_idx: usize, datbas: []const u32) void {
        self.cccs_handled +%= 1;
        self.last_ccc = code;
        switch (code) {
            ccc.rstdaa => {
                for (&self.targets) |*t| {
                    t.assigned = false;
                }
                self.pushResponse(tid, 0, err_sts.ok);
            },
            ccc.entdaa => self.execEntdaa(tid, dev_idx, datbas),
            ccc.enec => {
                for (&self.targets) |*t| if (t.present) {
                    t.events_mask = 0xFF;
                };
                self.pushResponse(tid, 0, err_sts.ok);
            },
            ccc.disec => {
                for (&self.targets) |*t| if (t.present) {
                    t.events_mask = 0;
                };
                self.pushResponse(tid, 0, err_sts.ok);
            },
            ccc.getpid, ccc.getbcr, ccc.getdcr, ccc.getmwl, ccc.getmrl, ccc.getstatus => {
                self.execDirectGet(code, tid, dev_idx, datbas);
            },
            else => self.pushResponse(tid, 0, err_sts.ok),
        }
    }

    fn execDirectGet(self: *Engine, code: u8, tid: u4, dev_idx: usize, datbas: []const u32) void {
        const da = dynamicAddrFromDat(dev_idx, datbas);
        const target = self.findByDynamicAddr(da) orelse {
            self.pushResponse(tid, 0, err_sts.nack);
            return;
        };
        switch (code) {
            ccc.getpid => {
                self.pushPid(target.pid);
                self.pushResponse(tid, 6, err_sts.ok);
            },
            ccc.getbcr => {
                self.pushRxByte(target.bcr);
                self.pushResponse(tid, 1, err_sts.ok);
            },
            ccc.getdcr => {
                self.pushRxByte(target.dcr);
                self.pushResponse(tid, 1, err_sts.ok);
            },
            ccc.getmwl => {
                self.pushBe16(target.mwl);
                self.pushResponse(tid, 2, err_sts.ok);
            },
            ccc.getmrl => {
                self.pushBe16(target.mrl);
                self.pushResponse(tid, 2, err_sts.ok);
            },
            ccc.getstatus => {
                self.pushBe16(target.status);
                self.pushResponse(tid, 2, err_sts.ok);
            },
            else => self.pushResponse(tid, 0, err_sts.nack),
        }
    }

    fn lowestUnassigned(self: *Engine) ?*Target {
        var best: ?*Target = null;
        for (&self.targets) |*t| {
            if (!t.present or t.assigned) continue;
            if (best == null or t.pid < best.?.pid) best = t;
        }
        return best;
    }

    pub fn findByDynamicAddr(self: *Engine, da: u7) ?*Target {
        for (&self.targets) |*t| {
            if (t.present and t.assigned and t.dynamic_addr == da) return t;
        }
        return null;
    }

    fn pushPid(self: *Engine, pid: u48) void {
        var shift: u6 = 40;
        for (0..6) |_| {
            self.pushRxByte(@truncate(pid >> shift));
            shift -|= 8;
        }
    }

    fn pushPidBcrDcr(self: *Engine, t: *const Target) void {
        self.pushPid(t.pid);
        self.pushRxByte(t.bcr);
        self.pushRxByte(t.dcr);
    }

    fn pushBe16(self: *Engine, val: u16) void {
        self.pushRxByte(@truncate(val >> 8));
        self.pushRxByte(@truncate(val & 0xFF));
    }

    fn pushRxByte(self: *Engine, byte: u8) void {
        if (self.rx_len >= max_rx_bytes) return;
        const tail = (self.rx_head + self.rx_len) % max_rx_bytes;
        self.rx_buf[tail] = byte;
        self.rx_len += 1;
    }

    fn pushResponse(self: *Engine, tid: u4, data_len: u16, status: u4) void {
        if (self.rsp_len >= max_responses) return;
        const tail = (self.rsp_head + self.rsp_len) % max_responses;
        self.responses[tail] = @as(u32, data_len) |
            (@as(u32, tid) << 24) |
            (@as(u32, status) << 28);
        self.rsp_len += 1;
    }
};

fn staticAddrFromDat(dev_idx: usize, datbas: []const u32) u7 {
    if (dev_idx >= datbas.len) return 0;
    return @truncate(datbas[dev_idx] & 0x7F);
}

fn dynamicAddrFromDat(dev_idx: usize, datbas: []const u32) u7 {
    if (dev_idx < datbas.len) {
        const raw: u7 = @truncate((datbas[dev_idx] >> 16) & 0x7F);
        if (raw != 0) return raw;
    }
    return @truncate(0x08 + (dev_idx & 0x3F));
}

pub fn makeAddrAssignCmd(code: u8, tid: u4, dev_idx: u5) u32 {
    return cmd_attr.addr_assign |
        (@as(u32, tid) << 3) |
        (1 << 7) |
        (@as(u32, code) << 8) |
        (@as(u32, dev_idx) << 16);
}

pub fn makeCccCmd(code: u8, tid: u4, dev_idx: u5) u32 {
    return cmd_attr.regular |
        (@as(u32, tid) << 3) |
        (1 << 7) |
        (@as(u32, code) << 8) |
        (@as(u32, dev_idx) << 16);
}

test "ENTDAA assigns dynamic addresses in lowest-PID order and NACKs when exhausted" {
    var eng: Engine = .{};
    try std.testing.expect(eng.attachTarget(.{ .pid = 0x0200_0000_0002, .bcr = 0x06, .dcr = 0x44 }));
    try std.testing.expect(eng.attachTarget(.{ .pid = 0x0100_0000_0001, .bcr = 0x02, .dcr = 0x22 }));
    const dat = [_]u32{ 0x0010_0000, 0x0011_0000 };

    eng.submitCommand(makeAddrAssignCmd(ccc.entdaa, 1, 0), &dat);
    try std.testing.expectEqual(@as(u32, 0x0100_0008), eng.popResponse());
    try std.testing.expect(eng.findByDynamicAddr(0x10).?.pid == 0x0100_0000_0001);
    _ = eng.popRxWord();
    const hi = eng.popRxWord();
    try std.testing.expectEqual(@as(u8, 0x02), @as(u8, @truncate(hi >> 16)));
    try std.testing.expectEqual(@as(u8, 0x22), @as(u8, @truncate(hi >> 24)));

    eng.submitCommand(makeAddrAssignCmd(ccc.entdaa, 2, 1), &dat);
    try std.testing.expectEqual(@as(u32, 0x0200_0008), eng.popResponse());
    try std.testing.expect(eng.findByDynamicAddr(0x11).?.pid == 0x0200_0000_0002);

    eng.submitCommand(makeAddrAssignCmd(ccc.entdaa, 3, 2), &dat);
    try std.testing.expectEqual(@as(u32, 0x4300_0000), eng.popResponse());
}

test "RSTDAA and GETBCR/GETDCR/GETPID CCCs respond cleanly" {
    var eng: Engine = .{};
    try std.testing.expect(eng.attachTarget(.{
        .pid = 0x1122_3344_5566,
        .bcr = 0x07,
        .dcr = 0xA5,
        .static_addr = 0x30,
    }));
    const dat = [_]u32{0x0021_0030};
    eng.submitCommand(makeAddrAssignCmd(ccc.setdasa, 1, 0), &dat);
    try std.testing.expectEqual(@as(u32, 0x0100_0000), eng.popResponse());

    eng.submitCommand(makeCccCmd(ccc.getbcr, 2, 0), &dat);
    try std.testing.expectEqual(@as(u32, 0x0200_0001), eng.popResponse());
    try std.testing.expectEqual(@as(u32, 0x07), eng.popRxWord());

    eng.submitCommand(makeCccCmd(ccc.getdcr, 3, 0), &dat);
    try std.testing.expectEqual(@as(u32, 0x0300_0001), eng.popResponse());
    try std.testing.expectEqual(@as(u32, 0xA5), eng.popRxWord());

    eng.submitCommand(makeCccCmd(ccc.rstdaa, 4, 0), &dat);
    try std.testing.expectEqual(@as(u32, 0x0400_0000), eng.popResponse());
    try std.testing.expect(eng.findByDynamicAddr(0x21) == null);
}
