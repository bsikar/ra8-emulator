//! Quota-bounded CoW `ShadowPool` for isolated AI speculative debugging and
//! multi-fault verification (RFC 0001 section 6.4, RA8EMU-1505).
//!
//! Forks pure-in-memory `ra8_session` shadow clones at a live `served_worker`
//! slice boundary (`< 2 ms` pause), attaches zero host hooks, tracks mutations
//! via 4 KiB CoW `Store.observer` dirty pages, enforces strict principal/global
//! slot limits + `BudgetAllocator` RAM cap + idle/max TTLs, and yields to the
//! live `served_worker` so speculative runs never starve human debugging.
const std = @import("std");

const budget_mod = @import("budget_allocator.zig");
const chip = @import("ra8_chip");
const served_setup = @import("served_setup.zig");
const served_worker = @import("served_worker.zig");
const session = @import("ra8_session");
const shadow_cow = @import("shadow_cow.zig");
const shadow_session = @import("shadow_session.zig");

pub const BudgetAllocator = budget_mod.BudgetAllocator;
pub const Shadow = shadow_session.Shadow;
pub const Harness = shadow_session.Harness;
pub const Cpu1 = shadow_session.Cpu1;
pub const GuestSnapshot = shadow_session.GuestSnapshot;
pub const hasZeroHostHooks = shadow_session.hasZeroHostHooks;
pub const lowerCurrentThreadPriority = shadow_session.lowerCurrentThreadPriority;

pub const default_max_shadows_per_principal: usize = 2;
pub const default_max_shadows_global: usize = 4;
pub const default_max_shadow_ram: usize = 64 * 1024 * 1024;
pub const default_idle_ttl_ns: u64 = 5 * 60 * std.time.ns_per_s;
pub const default_max_ttl_ns: u64 = 30 * 60 * std.time.ns_per_s;
pub const default_store_reserve_bytes: usize = 2 * 1024 * 1024;

pub const Error = error{
    GlobalShadowQuotaExceeded,
    PrincipalShadowQuotaExceeded,
    ShadowNotFound,
    EmptyPrincipal,
    PrincipalTooLong,
    OutOfMemory,
};

pub const Config = struct {
    max_shadows_per_principal: usize = default_max_shadows_per_principal,
    max_shadows_global: usize = default_max_shadows_global,
    max_shadow_ram: usize = default_max_shadow_ram,
    idle_ttl_ns: u64 = default_idle_ttl_ns,
    max_ttl_ns: u64 = default_max_ttl_ns,
    store_reserve_bytes: usize = default_store_reserve_bytes,
    scratch_bytes: usize = 64 * 1024,
};

pub const PoolStats = struct {
    active_shadows: usize = 0,
    total_created: u64 = 0,
    total_destroyed: u64 = 0,
    total_reaped: u64 = 0,
    budget_used: usize = 0,
    budget_peak: usize = 0,
    budget_max: usize = 0,
    oom_rejections: u64 = 0,
    last_fork_pause_ns: u64 = 0,
};

/// Quota-bounded pool managing isolated CoW speculative shadow sessions.
pub const ShadowPool = struct {
    io: std.Io,
    config: Config,
    budget: BudgetAllocator,
    mutex: std.Io.Mutex = .init,
    slots: std.ArrayListUnmanaged(*Shadow) = .empty,
    backing: std.mem.Allocator,
    next_id: u64 = 1,
    total_created: u64 = 0,
    total_destroyed: u64 = 0,
    total_reaped: u64 = 0,
    last_fork_pause_ns: u64 = 0,

    pub fn init(backing: std.mem.Allocator, io: std.Io, config: Config) ShadowPool {
        return .{
            .io = io,
            .config = config,
            .budget = BudgetAllocator.init(backing, config.max_shadow_ram),
            .backing = backing,
        };
    }

    pub fn deinit(self: *ShadowPool) void {
        self.mutex.lockUncancelable(self.io);
        for (self.slots.items) |shadow| {
            shadow.destroy();
        }
        self.slots.deinit(self.backing);
        self.mutex.unlock(self.io);
    }

    /// Fork an isolated shadow clone from a live `Served` instance, pausing
    /// `served.worker` only across the snapshot capture at its slice boundary.
    pub fn forkFromServed(
        self: *ShadowPool,
        principal: []const u8,
        served: *served_setup.Served,
        now_ns: u64,
    ) !u64 {
        const second_bytes: ?[]const u8 = if (served.second) |cpu1| cpu1.bytes else null;
        return self.forkFromHarness(principal, &served.owner, served.worker, second_bytes, now_ns);
    }

    /// Fork an isolated shadow clone from a live `Harness` + optional `Worker`.
    pub fn forkFromHarness(
        self: *ShadowPool,
        principal: []const u8,
        live_harness: *Harness,
        live_worker: ?*served_worker.Worker,
        second_bytes: ?[]const u8,
        now_ns: u64,
    ) !u64 {
        if (principal.len == 0) return Error.EmptyPrincipal;
        if (principal.len > shadow_session.max_principal_len) return Error.PrincipalTooLong;

        self.mutex.lockUncancelable(self.io);
        _ = self.reapLocked(now_ns);
        const quota_err = self.checkQuotaLocked(principal);
        self.mutex.unlock(self.io);
        if (quota_err) |err| return err;

        const captured = try self.captureLiveState(live_harness, live_worker, second_bytes);
        defer self.budget.allocator().free(captured.snapshot);

        const shadow = try self.buildShadow(principal, captured, now_ns);
        errdefer shadow.destroy();

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        _ = self.reapLocked(now_ns);
        if (self.checkQuotaLocked(principal)) |err| return err;
        try self.slots.append(self.backing, shadow);
        shadow.id = self.next_id;
        self.next_id += 1;
        self.total_created += 1;
        self.last_fork_pause_ns = captured.pause_ns;
        return shadow.id;
    }

    /// Look up an active shadow by ID and refresh its `last_active_ns`.
    pub fn get(self: *ShadowPool, shadow_id: u64, now_ns: u64) ?*Shadow {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        _ = self.reapLocked(now_ns);
        for (self.slots.items) |shadow| {
            if (shadow.id == shadow_id) {
                shadow.last_active_ns = now_ns;
                return shadow;
            }
        }
        return null;
    }

    /// Immediately destroy one shadow (e.g. on `DELETE /mcp` or explicit close).
    pub fn destroy(self: *ShadowPool, shadow_id: u64) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.slots.items, 0..) |shadow, idx| {
            if (shadow.id == shadow_id) {
                _ = self.slots.swapRemove(idx);
                shadow.destroy();
                self.total_destroyed += 1;
                return true;
            }
        }
        return false;
    }

    /// Immediately destroy every shadow owned by `principal` (client disconnect).
    pub fn destroyForPrincipal(self: *ShadowPool, principal: []const u8) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        var removed: usize = 0;
        var i: usize = 0;
        while (i < self.slots.items.len) {
            if (std.mem.eql(u8, self.slots.items[i].principal(), principal)) {
                const shadow = self.slots.swapRemove(i);
                shadow.destroy();
                self.total_destroyed += 1;
                removed += 1;
            } else {
                i += 1;
            }
        }
        return removed;
    }

    /// Reap all shadows exceeding `idle_ttl_ns` or `max_ttl_ns`.
    pub fn reapExpired(self: *ShadowPool, now_ns: u64) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.reapLocked(now_ns);
    }

    pub fn stats(self: *ShadowPool) PoolStats {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return .{
            .active_shadows = self.slots.items.len,
            .total_created = self.total_created,
            .total_destroyed = self.total_destroyed,
            .total_reaped = self.total_reaped,
            .budget_used = self.budget.used(),
            .budget_peak = self.budget.peak(),
            .budget_max = self.budget.max_bytes,
            .oom_rejections = self.budget.oomCount(),
            .last_fork_pause_ns = self.last_fork_pause_ns,
        };
    }

    const CapturedLive = struct {
        snapshot: []u8,
        elf_bytes: []const u8,
        cpu1_bytes: ?[]const u8,
        machine: *const chip.core.machine.Machine,
        bus_errors: bool,
        attribution: bool,
        pause_ns: u64,
    };

    fn captureLiveState(
        self: *ShadowPool,
        live_harness: *Harness,
        live_worker: ?*served_worker.Worker,
        second_bytes: ?[]const u8,
    ) !CapturedLive {
        const alloc = self.budget.allocator();
        var writer = std.Io.Writer.Allocating.init(alloc);
        defer writer.deinit();

        const t0 = std.Io.Clock.awake.now(self.io).nanoseconds;
        if (live_worker) |worker| worker.acquire();
        defer if (live_worker) |worker| worker.release();

        const st = live_harness.state;
        st.files.writeTo(&writer.writer) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            else => return err,
        };
        const snap_copy = try alloc.dupe(u8, writer.written());
        const t1 = std.Io.Clock.awake.now(self.io).nanoseconds;

        return .{
            .snapshot = snap_copy,
            .elf_bytes = st.bytes,
            .cpu1_bytes = second_bytes orelse st.loading.loaded[1],
            .machine = st.board.desc(),
            .bus_errors = st.cpu.bus.tally != null,
            .attribution = st.cpu.attribution != null,
            .pause_ns = @intCast(@max(t1 - t0, 0)),
        };
    }

    fn buildShadow(self: *ShadowPool, principal: []const u8, cap: CapturedLive, now_ns: u64) !*Shadow {
        const alloc = self.budget.allocator();
        try self.budget.reserve(self.config.store_reserve_bytes);
        errdefer self.budget.release(self.config.store_reserve_bytes);

        const shadow = try alloc.create(Shadow);
        errdefer alloc.destroy(shadow);

        const scratch = try alloc.alloc(u8, self.config.scratch_bytes);
        errdefer alloc.free(scratch);

        var h = try session.harness.open(alloc, self.io, .{
            .elf_bytes = cap.elf_bytes,
            .machine = cap.machine,
            .bus_errors = cap.bus_errors,
            .attribution = cap.attribution,
            .history_frames = 0,
            .checkpoint_every = 0,
            .files = null,
        });
        errdefer h.deinit();

        var second: ?*Cpu1 = null;
        errdefer if (second) |c1| {
            c1.close(alloc);
            alloc.destroy(c1);
        };
        if (cap.cpu1_bytes) |c1_bytes| {
            const c1 = try alloc.create(Cpu1);
            errdefer alloc.destroy(c1);
            c1.* = .{};
            try c1.openBytes(alloc, &h, c1_bytes);
            second = c1;
        }

        try h.state.files.readFrom(cap.snapshot);

        const cow = try alloc.create(shadow_cow.CowBridge);
        errdefer alloc.destroy(cow);
        cow.* = shadow_cow.CowBridge.init(alloc);
        errdefer cow.deinit();

        const snap = try alloc.create(GuestSnapshot);
        errdefer alloc.destroy(snap);

        shadow.* = .{
            .id = 0,
            .principal_len = principal.len,
            .created_ns = now_ns,
            .last_active_ns = now_ns,
            .reserved_bytes = self.config.store_reserve_bytes,
            .budget = &self.budget,
            .harness = h,
            .second = second,
            .cow = cow,
            .snapshot = snap,
            .scratch = scratch,
            .rpc_context = .{ .scratch = scratch, .gpa = alloc },
        };
        @memcpy(shadow.principal_buf[0..principal.len], principal);

        snap.* = GuestSnapshot.init(alloc, &shadow.harness, cow.backend(), true);
        errdefer snap.deinit();
        try snap.capture();

        shadow.rpc_context.session = shadow.harness.session();
        shadow.rpc_context.board_profile = shadow.harness.boardProfile();
        shadow.rpc_context.clock = session.board.rtc.clock(shadow.harness.board());
        std.debug.assert(hasZeroHostHooks(&shadow.rpc_context));
        return shadow;
    }

    fn checkQuotaLocked(self: *const ShadowPool, principal: []const u8) ?Error {
        if (self.slots.items.len >= self.config.max_shadows_global) {
            return Error.GlobalShadowQuotaExceeded;
        }
        var per_principal: usize = 0;
        for (self.slots.items) |shadow| {
            if (std.mem.eql(u8, shadow.principal(), principal)) per_principal += 1;
        }
        if (per_principal >= self.config.max_shadows_per_principal) {
            return Error.PrincipalShadowQuotaExceeded;
        }
        return null;
    }

    fn reapLocked(self: *ShadowPool, now_ns: u64) usize {
        const ttl: shadow_session.TtlConfig = .{
            .idle_ttl_ns = self.config.idle_ttl_ns,
            .max_ttl_ns = self.config.max_ttl_ns,
        };
        var reaped: usize = 0;
        var i: usize = 0;
        while (i < self.slots.items.len) {
            if (self.slots.items[i].isExpired(ttl, now_ns)) {
                const shadow = self.slots.swapRemove(i);
                shadow.destroy();
                self.total_destroyed += 1;
                self.total_reaped += 1;
                reaped += 1;
            } else {
                i += 1;
            }
        }
        return reaped;
    }
};

test "ShadowPool enforces 2/principal, 4/global, 64 MiB BudgetAllocator OOM, TTL reaping, and zero host hooks" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const elf_bytes = try session.fuzz.smoke.buildElf(gpa);
    defer gpa.free(elf_bytes);

    var live = try session.harness.open(gpa, io, .{
        .elf_bytes = elf_bytes,
        .machine = &chip.core.machine.catalog.ra8d2,
        .history_frames = 0,
        .checkpoint_every = 0,
        .files = null,
    });
    defer live.deinit();

    var before_live = std.Io.Writer.Allocating.init(gpa);
    defer before_live.deinit();
    try live.state.files.writeTo(&before_live.writer);

    var pool = ShadowPool.init(gpa, io, .{});
    defer pool.deinit();

    const t0: u64 = 1_000_000_000;
    const s1 = try pool.forkFromHarness("agent-a", &live, null, null, t0);
    const s2 = try pool.forkFromHarness("agent-a", &live, null, null, t0);
    try std.testing.expectError(Error.PrincipalShadowQuotaExceeded, pool.forkFromHarness("agent-a", &live, null, null, t0));

    const s3 = try pool.forkFromHarness("agent-b", &live, null, null, t0);
    const s4 = try pool.forkFromHarness("agent-b", &live, null, null, t0);
    try std.testing.expectError(Error.GlobalShadowQuotaExceeded, pool.forkFromHarness("agent-c", &live, null, null, t0));

    const shadow1 = pool.get(s1, t0 + 10).?;
    try std.testing.expect(hasZeroHostHooks(shadow1.context()));
    try shadow1.harness.guest().store.write(.cpu0, session.fuzz.smoke.target_buf_addr, "MUTATED!");
    _ = try shadow1.resetToBase();
    var after_live = std.Io.Writer.Allocating.init(gpa);
    defer after_live.deinit();
    try live.state.files.writeTo(&after_live.writer);
    try std.testing.expectEqualSlices(
        u8,
        &(try session.history_state_digest.digest(before_live.written(), .{ .a = null, .b = null })),
        &(try session.history_state_digest.digest(after_live.written(), .{ .a = null, .b = null })),
    );

    try std.testing.expectEqual(@as(usize, 3), pool.reapExpired(t0 + default_idle_ttl_ns));
    try std.testing.expectEqual(@as(usize, 1), pool.stats().active_shadows);
    try std.testing.expectEqual(@as(usize, 1), pool.reapExpired(t0 + default_max_ttl_ns));
    try std.testing.expectEqual(@as(usize, 0), pool.stats().active_shadows);
    _ = .{ s2, s3, s4 };

    _ = try pool.forkFromHarness("agent-x", &live, null, null, t0);
    _ = try pool.forkFromHarness("agent-x", &live, null, null, t0);
    try std.testing.expectEqual(@as(usize, 2), pool.destroyForPrincipal("agent-x"));
    try std.testing.expectEqual(@as(usize, 0), pool.stats().active_shadows);

    try pool.budget.reserve(pool.budget.remaining() - 1024);
    try std.testing.expectError(error.OutOfMemory, pool.forkFromHarness("agent-oom", &live, null, null, t0));
    try std.testing.expect(pool.stats().oom_rejections >= 1);
    pool.budget.release(pool.budget.used());
}
