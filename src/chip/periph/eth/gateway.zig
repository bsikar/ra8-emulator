//! The cluster's two shared agents: GWCA, the CPU-side gateway, and COMA, the
//! common block that owns the frame buffer pool.
//!
//! Both are mostly one handshake each. The firmware asks for an
//! initialisation and polls for the answer, so the answer has to come: GWCA's
//! AXI init through GWARIRM, COMA's buffer-pool init through CABPIRM. dev
//! answered both as soon as the request bit was seen, which is faithful, and
//! that part is kept. What dev did not do is hold the gateway to its mode
//! machine, so that is where this file differs.
//!
//! Both windows are 32-bit registers, so an access narrower than a word takes
//! the `lanes.zig` rule: a read is cut to the lanes it names, a store keeps
//! the lanes it does not.

const std = @import("std");

const eth_forward = @import("forward.zig");
const eth_mode = @import("mode.zig");
const lanes = @import("../lanes.zig");
const periph = @import("../registry.zig");
const regs = @import("regs.zig");

const chip_root = @import("../../root.zig");

/// GWCA: the mode pair and the AXI-init handshake, two windows apart.
pub const Gateway = struct {
    base: u32 = regs.cluster.gwca0,
    mode: eth_mode.Machine = .{},
    /// AXI initialisations asked for through GWARIRM.ARIOG.
    inits: u32 = 0,
    arirm: u32 = 0,
    fwpc: ?*const [3]u32 = null,

    fn modeRead(self: *Gateway, address: u32, width: u3) u32 {
        const offset = address -% self.base;
        const whole: u32 = switch (lanes.word(offset)) {
            regs.gwca.gwmc, regs.gwca.gwms => self.mode.status(),
            else => 0,
        };
        return lanes.part(whole, lanes.lane(offset), width);
    }

    fn modeWrite(self: *Gateway, address: u32, width: u3, value: u32) void {
        const offset = address -% self.base;
        if (lanes.word(offset) != regs.gwca.gwmc) return;
        const at = lanes.lane(offset);
        // OPC is the bottom of the word: a store reaching none of its lanes
        // is not a mode command.
        if (lanes.named(at, width) & regs.gwca.opc_mask == 0) return;
        const asked = lanes.merge(self.mode.status(), at, width, value);
        self.mode.command(asked & regs.gwca.opc_mask);
    }

    /// ARR follows ARIOG: the init the firmware asked for has finished by the
    /// time it reads back.
    fn arirmRead(self: *Gateway, address: u32, width: u3) u32 {
        const offset = address -% self.arirmBase();
        if (offset >= regs.gwca.arirm_span) return 0;
        const whole = if (self.arirm & regs.gwca.ariog == 0)
            self.arirm
        else if (self.extendedDescriptors())
            self.arirm | regs.gwca.arr
        else
            self.arirm;
        return lanes.part(whole, lanes.lane(offset), width);
    }

    fn arirmWrite(self: *Gateway, address: u32, width: u3, value: u32) void {
        const offset = address -% self.arirmBase();
        if (offset >= regs.gwca.arirm_span) return;
        const at = lanes.lane(offset);
        const asked = lanes.merge(self.arirm, at, width, value);
        if (asked & regs.gwca.ariog != 0 and self.arirm & regs.gwca.ariog == 0) self.inits +|= 1;
        self.arirm = asked;
    }

    fn extendedDescriptors(self: *const Gateway) bool {
        const fwpc = self.fwpc orelse return false;
        for (fwpc) |word| if (word & eth_forward.off.dde == 0) return false;
        return true;
    }

    fn arirmBase(self: *const Gateway) u32 {
        return self.base + regs.gwca.gwarirm;
    }

    pub fn quiet(self: *const Gateway) bool {
        return self.mode.quiet() and self.inits == 0;
    }

    pub fn modeBlock(self: *Gateway) periph.Block {
        return .{
            .name = "GWCA",
            .base = self.base,
            .size = regs.gwca.mode_span,
            .context = self,
            .readFn = modeReadThunk,
            .writeFn = modeWriteThunk,
        };
    }

    pub fn arirmBlock(self: *Gateway) periph.Block {
        return .{
            .name = "GWARIRM",
            .base = self.base + regs.gwca.gwarirm,
            .size = regs.gwca.arirm_span,
            .context = self,
            .readFn = arirmReadThunk,
            .writeFn = arirmWriteThunk,
        };
    }
};

/// COMA: the buffer-pool init handshake, and nothing else yet.
pub const Pool = struct {
    base: u32 = regs.cluster.coma,
    /// Pool initialisations asked for through CABPIRM.BPIOG.
    inits: u32 = 0,
    cabpirm: u32 = 0,

    pub fn read(self: *Pool, address: u32, width: u3) u32 {
        const offset = address -% self.registerBase();
        if (offset >= regs.coma.cabpirm_span) return 0;
        const whole = if (self.cabpirm & regs.coma.bpiog == 0)
            self.cabpirm
        else
            self.cabpirm | regs.coma.bpr;
        return lanes.part(whole, lanes.lane(offset), width);
    }

    pub fn write(self: *Pool, address: u32, width: u3, value: u32) void {
        const offset = address -% self.registerBase();
        if (offset >= regs.coma.cabpirm_span) return;
        const at = lanes.lane(offset);
        const asked = lanes.merge(self.cabpirm, at, width, value);
        if (asked & regs.coma.bpiog != 0 and self.cabpirm & regs.coma.bpiog == 0) self.inits +|= 1;
        self.cabpirm = asked;
    }

    fn registerBase(self: *const Pool) u32 {
        return self.base + regs.coma.cabpirm;
    }

    pub fn quiet(self: *const Pool) bool {
        return self.inits == 0;
    }

    pub fn block(self: *Pool) periph.Block {
        return .{
            .name = "COMA",
            .base = self.base + regs.coma.cabpirm,
            .size = regs.coma.cabpirm_span,
            .context = self,
            .readFn = poolReadThunk,
            .writeFn = poolWriteThunk,
        };
    }
};

fn modeReadThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Gateway = @ptrCast(@alignCast(context));
    return self.modeRead(address, width);
}

fn modeWriteThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Gateway = @ptrCast(@alignCast(context));
    self.modeWrite(address, width, value);
}

fn arirmReadThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Gateway = @ptrCast(@alignCast(context));
    return self.arirmRead(address, width);
}

fn arirmWriteThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Gateway = @ptrCast(@alignCast(context));
    self.arirmWrite(address, width, value);
}

fn poolReadThunk(context: *anyopaque, address: u32, width: u3) u32 {
    const self: *Pool = @ptrCast(@alignCast(context));
    return self.read(address, width);
}

fn poolWriteThunk(context: *anyopaque, address: u32, width: u3, value: u32) void {
    const self: *Pool = @ptrCast(@alignCast(context));
    self.write(address, width, value);
}

const test_regs = chip_root.periph.eth.regs;

const gateway = @This();

test "GWMS reports the gateway's mode" {
    var agent = gateway.Gateway{};
    for ([_]u32{ 2, 1, 3 }) |code| {
        agent.modeWrite(test_regs.cluster.gwca0 + test_regs.gwca.gwmc, 4, code);
    }
    try std.testing.expectEqual(@as(u32, 3), agent.modeRead(test_regs.cluster.gwca0 + test_regs.gwca.gwms, 4));
    try std.testing.expect(agent.mode.operational());
}

test "a gateway in reset refuses a direct operation request" {
    var agent = gateway.Gateway{};
    agent.mode.mode = .reset;
    agent.modeWrite(test_regs.cluster.gwca0 + test_regs.gwca.gwmc, 4, 3);
    try std.testing.expectEqual(@as(u32, 0), agent.modeRead(test_regs.cluster.gwca0 + test_regs.gwca.gwms, 4));
    try std.testing.expectEqual(@as(u32, 1), agent.mode.refused);
}

test "GWMS is the machine's to report" {
    var agent = gateway.Gateway{};
    agent.modeWrite(test_regs.cluster.gwca0 + test_regs.gwca.gwms, 4, 3);
    try std.testing.expectEqual(@as(u32, 0), agent.mode.commands);
}

test "the AXI init answers the request it was given" {
    var agent = gateway.Gateway{};
    const at = test_regs.cluster.gwca0 + test_regs.gwca.gwarirm;
    try std.testing.expectEqual(@as(u32, 0), agent.arirmRead(at, 4) & test_regs.gwca.arr);
    var fwpc = [_]u32{ 1, 1, 1 };
    agent.fwpc = &fwpc;
    agent.arirmWrite(at, 4, test_regs.gwca.ariog);
    try std.testing.expect(agent.arirmRead(at, 4) & test_regs.gwca.arr != 0);
    try std.testing.expectEqual(@as(u32, 1), agent.inits);
}

test "the AXI init waits until each agent enables extended descriptors" {
    var agent = gateway.Gateway{};
    var fwpc = [_]u32{ 1, 0, 1 };
    agent.fwpc = &fwpc;
    const at = test_regs.cluster.gwca0 + test_regs.gwca.gwarirm;
    agent.arirmWrite(at, 4, test_regs.gwca.ariog);
    try std.testing.expectEqual(@as(u32, 0), agent.arirmRead(at, 4) & test_regs.gwca.arr);
    fwpc[1] = 1;
    try std.testing.expect(agent.arirmRead(at, 4) & test_regs.gwca.arr != 0);
}

test "holding ARIOG does not count a second init" {
    var agent = gateway.Gateway{};
    var fwpc = [_]u32{ 1, 1, 1 };
    agent.fwpc = &fwpc;
    const at = test_regs.cluster.gwca0 + test_regs.gwca.gwarirm;
    agent.arirmWrite(at, 4, test_regs.gwca.ariog);
    agent.arirmWrite(at, 4, test_regs.gwca.ariog);
    try std.testing.expectEqual(@as(u32, 1), agent.inits);
}

test "the buffer pool answers its own request" {
    var pool = gateway.Pool{};
    const at = test_regs.cluster.coma + test_regs.coma.cabpirm;
    try std.testing.expectEqual(@as(u32, 0), pool.read(at, 4));
    pool.write(at, 4, test_regs.coma.bpiog);
    try std.testing.expect(pool.read(at, 4) & test_regs.coma.bpr != 0);
    try std.testing.expectEqual(@as(u32, 1), pool.inits);
}

test "a pool that was never asked reports no init done" {
    var pool = gateway.Pool{};
    const at = test_regs.cluster.coma + test_regs.coma.cabpirm;
    pool.write(at, 4, 0);
    try std.testing.expectEqual(@as(u32, 0), pool.read(at, 4) & test_regs.coma.bpr);
    try std.testing.expect(pool.quiet());
}

test "an agent nothing touched is quiet" {
    const agent = gateway.Gateway{};
    try std.testing.expect(agent.quiet());
}

test "a store above OPC is not a gateway mode command" {
    var agent = gateway.Gateway{};
    agent.modeWrite(test_regs.cluster.gwca0 + test_regs.gwca.gwmc + 2, 2, 0xFFFF);
    try std.testing.expectEqual(@as(u32, 0), agent.mode.commands);
}

test "a byte store at GWMC commands the gateway" {
    var agent = gateway.Gateway{};
    agent.modeWrite(test_regs.cluster.gwca0 + test_regs.gwca.gwmc, 1, 1);
    try std.testing.expectEqual(@as(u32, 1), agent.modeRead(test_regs.cluster.gwca0 + test_regs.gwca.gwms, 1));
}

test "a byte store at GWARIRM still asks for the AXI init" {
    var agent = gateway.Gateway{};
    const at = test_regs.cluster.gwca0 + test_regs.gwca.gwarirm;
    agent.arirmWrite(at, 1, test_regs.gwca.ariog);
    try std.testing.expectEqual(@as(u32, 1), agent.inits);
    var fwpc = [_]u32{ 1, 1, 1 };
    agent.fwpc = &fwpc;
    try std.testing.expect(agent.arirmRead(at, 1) & test_regs.gwca.arr != 0);
}

test "a store above ARIOG keeps the request bit where it was" {
    var agent = gateway.Gateway{};
    const at = test_regs.cluster.gwca0 + test_regs.gwca.gwarirm;
    agent.arirmWrite(at, 4, test_regs.gwca.ariog);
    agent.arirmWrite(at + 2, 2, 0x1234);
    try std.testing.expectEqual(@as(u32, 1), agent.inits);
    try std.testing.expect(agent.arirm & test_regs.gwca.ariog != 0);
}

test "a byte store at CABPIRM still asks for the pool init" {
    var pool = gateway.Pool{};
    const at = test_regs.cluster.coma + test_regs.coma.cabpirm;
    pool.write(at, 1, test_regs.coma.bpiog);
    try std.testing.expectEqual(@as(u32, 1), pool.inits);
    try std.testing.expect(pool.read(at, 1) & test_regs.coma.bpr != 0);
}

test "out-of-window accesses on Pool and Gateway ARIRM do not alias the handshake" {
    var pool = gateway.Pool{};
    pool.write(test_regs.cluster.coma, 4, test_regs.coma.bpiog);
    pool.write(test_regs.cluster.coma + test_regs.coma.cabpirm + 4, 4, test_regs.coma.bpiog);
    try std.testing.expect(pool.quiet());
    try std.testing.expectEqual(@as(u32, 0), pool.read(test_regs.cluster.coma, 4));

    var agent = gateway.Gateway{};
    agent.arirmWrite(test_regs.cluster.gwca0, 4, test_regs.gwca.ariog);
    agent.arirmWrite(test_regs.cluster.gwca0 + test_regs.gwca.gwarirm + 4, 4, test_regs.gwca.ariog);
    try std.testing.expect(agent.quiet());
    try std.testing.expectEqual(@as(u32, 0), agent.arirmRead(test_regs.cluster.gwca0, 4));
}
