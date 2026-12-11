//! Feeds the navigation index from the run as it happens: a round boundary
//! is an iteration, thread switches and exception entry/return on CPU0 and
//! CPU1 are stamped with their positions, and semantic landmarks (`main_entered`,
//! `boot_done`, `tz_jump_ns`, `fault`) are auto-tagged without history replay.
//!
//! The position is read off the scheduler state: the round, the active core's
//! phase, and the offset in architectural slots, which counts the trips a
//! counted loop skipped (the core charges them as retired slots), so a skipped
//! `k * n` is in the index's slot count without a separate record. A replay
//! passes the same boundaries again: each entry is added once, whatever order
//! the run reaches it in, so a seek back over a stretch first skipped by a
//! restore fills it in and never lists a boundary twice.
const std = @import("std");

const api = @import("../api.zig");
const cpu_mod = @import("ra8_chip").core.cpu.cpu;
const line = @import("../line.zig");
const nav_index = @import("nav_index.zig");
const position_mod = @import("position.zig");
const rtos_trace = @import("../rtos/trace.zig");
const scheduler = @import("ra8_chip").core.scheduler;
const symbols = @import("../symbols.zig");

pub const Position = position_mod.Position;

pub const NavFeed = struct {
    nav: *nav_index.NavIndex,
    session: *const api.Session,
    /// The run's saved scheduler state and CPU0's slot counter.
    saved: *const scheduler.State,
    slots: *const u64,
    /// Optional CPU1 slot counter for dual-core exception/switch stamping.
    slots1: ?*const u64 = null,
    /// Optional CPU0 reference for zero-replay semantic auto-tagging.
    cpu0: ?*const cpu_mod.Cpu = null,
    main_extent: ?symbols.Extent = null,
    boot_done_extent: ?symbols.Extent = null,
    tagged_main: bool = false,
    tagged_boot_done: bool = false,
    tagged_tz_jump_ns: bool = false,
    tagged_fault: bool = false,
    was_secure: bool = true,
    /// CPU0's slot counter when the feed started, and the last thread per core.
    base_slots: u64 = 0,
    thread: [2]u32 = .{ 0, 0 },
    /// The entries already indexed, so a replay adds nothing twice.
    seen: std.AutoHashMapUnmanaged(Seen, void) = .empty,

    /// What tells two index entries apart: the kind, core, its detail (the
    /// threads switched, or the exception and its direction) and where.
    const Seen = struct {
        kind: enum(u8) { iteration, switch_, isr },
        core: u1 = 0,
        a: u32 = 0,
        b: u32 = 0,
        at: Position,
    };

    pub fn deinit(self: *NavFeed) void {
        self.seen.deinit(self.nav.allocator);
    }

    pub fn observer(self: *NavFeed) rtos_trace.Observer {
        return .{ .context = self, .eventFn = &onEvent };
    }

    /// Binds primary image symbol extents and CPU0 state for zero-replay auto-tagging.
    pub fn bindImage(self: *NavFeed, image: symbols.Image, cpu0: *const cpu_mod.Cpu) void {
        self.cpu0 = cpu0;
        self.was_secure = cpu0.banked.current == .secure;
        self.main_extent = resolveExtent(image, "main");
        self.boot_done_extent = resolveExtent(image, "hal_entry") orelse
            resolveExtent(image, "tx_application_define") orelse
            resolveExtent(image, "app_main");
    }

    /// The position CPU0 stands at right now, after the last retired slot.
    pub fn here(self: *const NavFeed) Position {
        return self.hereFor(0);
    }

    /// The position `core` stands at right now, after its last retired slot.
    pub fn hereFor(self: *const NavFeed, core: u1) Position {
        const slot_counter = if (core == 1) (self.slots1 orelse self.slots) else self.slots;
        const base = self.saved.base[core];
        const offset: u32 = @intCast(@min(slot_counter.* -| base, std.math.maxInt(u32)));
        return .{
            .branch = line.currentPosition(self.session).branch,
            .r = self.saved.at.r,
            .phase = if (core == 1) .cpu1 else .cpu0,
            .o = offset,
            .gap = .retired,
        };
    }

    /// A round closed: the next one starts here. Its slot count is the
    /// slots run since the feed started, skipped trips included, read off
    /// CPU0's counter, which a restore puts back with the rest of the state.
    pub fn onRound(context: *anyopaque, at: Position) void {
        const self: *NavFeed = @ptrCast(@alignCast(context));
        var stamped = at;
        stamped.branch = line.currentPosition(self.session).branch;
        if (self.first(.{ .kind = .iteration, .at = stamped })) {
            _ = self.nav.addIterationAt(stamped, self.slots.* -| self.base_slots) catch {};
        }
        self.checkSemanticTags(stamped);
    }

    /// Checks live CPU0 state for zero-replay semantic auto-tags.
    pub fn checkSemanticTags(self: *NavFeed, at: Position) void {
        const cpu = self.cpu0 orelse return;
        const pc = cpu.regs.pc & ~@as(u32, 1);
        if (!self.tagged_main) {
            if (inExtent(self.main_extent, pc)) {
                self.tagged_main = true;
                self.recordTag("main_entered", pc, at);
                if (!self.tagged_boot_done and self.boot_done_extent == null) {
                    self.tagged_boot_done = true;
                    self.recordTag("boot_done", pc, at);
                }
            }
        }
        if (!self.tagged_boot_done and inExtent(self.boot_done_extent, pc)) {
            self.tagged_boot_done = true;
            self.recordTag("boot_done", pc, at);
        }
        const is_ns = cpu.banked.current == .non_secure;
        if (!self.tagged_tz_jump_ns and self.was_secure and is_ns) {
            self.tagged_tz_jump_ns = true;
            self.recordTag("tz_jump_ns", pc, at);
        }
        self.was_secure = !is_ns;
    }

    fn onEvent(context: *anyopaque, event: rtos_trace.Event) void {
        const self: *NavFeed = @ptrCast(@alignCast(context));
        const at = self.hereFor(event.core);
        switch (event.kind) {
            .switch_to, .idle => self.handleSwitch(event, at),
            .enter, .leave => self.handleIsr(event, at),
        }
        if (event.core == 0) self.checkSemanticTags(at);
    }

    fn handleSwitch(self: *NavFeed, event: rtos_trace.Event, at: Position) void {
        const to: u32 = if (event.kind == .idle) 0 else event.thread;
        const from = self.thread[event.core];
        self.thread[event.core] = to;
        if (event.kind == .switch_to and !self.tagged_boot_done) {
            self.tagged_boot_done = true;
            self.recordTag("boot_done", null, at);
        }
        if (!self.first(.{ .kind = .switch_, .core = event.core, .a = from, .b = to, .at = at })) return;
        self.nav.addRtosSwitch(from, to, at, event.core) catch return;
    }

    fn handleIsr(self: *NavFeed, event: rtos_trace.Event, at: Position) void {
        const is_entry = event.kind == .enter;
        if (is_entry and event.exception >= 3 and event.exception <= 7 and !self.tagged_fault) {
            self.tagged_fault = true;
            const pc: ?u32 = if (self.cpu0) |cpu| (cpu.regs.pc & ~@as(u32, 1)) else null;
            self.recordTag("fault", pc, at);
        }
        const entry_bit = @intFromBool(is_entry);
        if (!self.first(.{
            .kind = .isr,
            .core = event.core,
            .a = event.exception,
            .b = entry_bit,
            .at = at,
        })) return;
        self.nav.addIsr(event.exception, is_entry, at, event.core) catch return;
    }

    fn recordTag(self: *NavFeed, name: []const u8, addr: ?u32, at: Position) void {
        self.nav.setBookmark(name, at) catch return;
        if (self.nav.markerArrivalCount(name) == 0) {
            _ = self.nav.addMarkerArrival(name, addr, at) catch return;
        }
    }

    /// Whether `entry` is new to the index; it is remembered either way.
    /// Out of memory, it is skipped, so the index only misses an entry.
    fn first(self: *NavFeed, entry: Seen) bool {
        const got = self.seen.getOrPut(self.nav.allocator, entry) catch return false;
        return !got.found_existing;
    }
};

fn resolveExtent(image: symbols.Image, name: []const u8) ?symbols.Extent {
    if (symbols.extentOf(image, name)) |ext| return ext;
    const addr = symbols.addressOf(image, name) orelse return null;
    return .{ .address = addr & ~@as(u32, 1), .size = 4 };
}

fn inExtent(extent: ?symbols.Extent, pc: u32) bool {
    const ext = extent orelse return false;
    const span = @max(ext.size, 4);
    return pc >= ext.address and pc < ext.address +% span;
}
