//! Isolated pure-in-memory speculative shadow clone owned by `ShadowPool`
//! (RFC 0001 section 6.4, RA8EMU-1505).
const builtin = @import("builtin");
const std = @import("std");

const budget_mod = @import("budget_allocator.zig");
const handlers = @import("session/handlers.zig");
const served_worker = @import("served_worker.zig");
const session = @import("ra8_session");
const shadow_cow = @import("shadow_cow.zig");

pub const BudgetAllocator = budget_mod.BudgetAllocator;
pub const Harness = session.harness.Harness;
pub const Cpu1 = session.cpu1.bringup.Cpu1;
pub const GuestSnapshot = session.fuzz.snapshot.GuestSnapshot;

pub const max_principal_len: usize = 128;

pub const TtlConfig = struct {
    idle_ttl_ns: u64,
    max_ttl_ns: u64,
};

/// One isolated pure-in-memory speculative shadow clone.
pub const Shadow = struct {
    id: u64,
    principal_buf: [max_principal_len]u8 = undefined,
    principal_len: usize = 0,
    created_ns: u64,
    last_active_ns: u64,
    reserved_bytes: usize,
    budget: *BudgetAllocator,
    harness: Harness,
    second: ?*Cpu1 = null,
    cow: *shadow_cow.CowBridge,
    snapshot: *GuestSnapshot,
    scratch: []u8,
    rpc_context: handlers.Context,

    pub fn principal(self: *const Shadow) []const u8 {
        return self.principal_buf[0..self.principal_len];
    }

    pub fn sessionApi(self: *Shadow) *session.api.Session {
        return self.harness.session();
    }

    pub fn context(self: *Shadow) *handlers.Context {
        return &self.rpc_context;
    }

    /// Reset this shadow back to its forked checkpoint via 4 KiB CoW dirty pages.
    pub fn resetToBase(self: *Shadow) !usize {
        return self.snapshot.restore();
    }

    /// Execute one bounded step/run on this shadow while yielding whenever the
    /// live `served_worker` is actively pumping so human sessions are never starved.
    pub fn runCooperative(
        self: *Shadow,
        core: session.api.Core,
        cmd: session.api.Run,
        budget_steps: u64,
        live_worker: ?*const served_worker.Worker,
    ) !session.api.Ended {
        if (live_worker) |worker| {
            if (worker.isActive()) {
                std.Thread.yield() catch |err| {
                    std.log.warn("shadow cooperative yield failed: {s}", .{@errorName(err)});
                };
            }
        }
        const sess = self.harness.session();
        const prev = sess.live.budget;
        sess.live.budget = @max(budget_steps, 1);
        defer sess.live.budget = prev;
        return sess.run(core, cmd);
    }

    pub fn isExpired(self: *const Shadow, ttl: TtlConfig, now_ns: u64) bool {
        if (now_ns -| self.last_active_ns >= ttl.idle_ttl_ns) return true;
        if (now_ns -| self.created_ns >= ttl.max_ttl_ns) return true;
        return false;
    }

    pub fn destroy(self: *Shadow) void {
        const alloc = self.budget.allocator();
        self.snapshot.deinit();
        alloc.destroy(self.snapshot);
        self.cow.deinit();
        alloc.destroy(self.cow);
        if (self.second) |cpu1| {
            cpu1.close(alloc);
            alloc.destroy(cpu1);
        }
        self.harness.deinit();
        alloc.free(self.scratch);
        const reserved = self.reserved_bytes;
        const budget = self.budget;
        alloc.destroy(self);
        budget.release(reserved);
    }
};

/// Verify that a shadow RPC context has zero host hooks attached.
pub fn hasZeroHostHooks(ctx: *const handlers.Context) bool {
    return ctx.workspace == null and
        ctx.workspace_registry == null and
        ctx.workspace_sync == null and
        ctx.build_runner == null and
        ctx.project == null and
        ctx.project_base_workspace == null and
        ctx.project_base_runner == null and
        ctx.shell_manager == null and
        ctx.targets == null and
        ctx.custodian == null and
        ctx.artifacts == null and
        ctx.state == null and
        ctx.camera == null and
        ctx.lifecycle == null;
}

/// Hint the OS scheduler to run a dedicated shadow worker thread below normal priority.
pub fn lowerCurrentThreadPriority() void {
    switch (builtin.os.tag) {
        .linux => {
            const rc = std.os.linux.syscall3(.setpriority, 0, 0, @bitCast(@as(isize, 10)));
            _ = rc;
        },
        else => {},
    }
}
