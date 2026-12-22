//! Byte-bounded reverse trail using trail.zig's existing write observer (section 2.5).
//! Undo swaps byte/register pre/post state; redo swaps back. Restored ranges
//! invalidate code caches. Accounting includes headers and payloads;
//! oldest slots are evicted first when the budget is exceeded.
const std = @import("std");

const payload_mod = @import("window_payload.zig");
const test_ra8_chip = @import("ra8_chip");
const test_trail = @import("trail.zig");
const test_window_slot = @import("window_slot.zig");

const Allocator = std.mem.Allocator;
const cpu_mod = @import("ra8_chip").core.cpu.cpu;
const digest_mod = @import("window_digest.zig");
const Initiator = @import("ra8_chip").core.cpu.memory.initiator.Initiator;
const micro_mod = @import("micro_checkpoint.zig");
const slot_mod = @import("window_slot.zig");
const store_mod = @import("ra8_chip").core.cpu.memory.store;
const trail_mod = @import("trail.zig");

pub const Position = slot_mod.Position;
pub const Core = slot_mod.Core;
pub const SlotKind = slot_mod.SlotKind;
pub const WindowSlot = slot_mod.WindowSlot;
pub const RegDiff = slot_mod.RegDiff;
pub const ArchState = slot_mod.ArchState;

pub const ByteSwapRecord = payload_mod.ByteSwapRecord;
const SlotPayload = payload_mod.SlotPayload;

pub const WindowTrail = struct {
    allocator: Allocator,
    recording: *trail_mod.Recording,
    store: *store_mod.Store,
    peer_store: ?*store_mod.Store = null,
    capacity_bytes: usize,
    used_honest_bytes: usize = 0,
    slots: []SlotPayload = &.{},
    head: usize = 0,
    count: usize = 0,
    cursor: usize = 0,
    recording_mark: usize = 0,
    pre_state: ArchState = .{},
    active_slot: bool = false,
    active_pos: Position = undefined,
    active_core: Core = .cpu0,

    pub fn init(
        allocator: Allocator,
        recording: *trail_mod.Recording,
        store: *store_mod.Store,
        capacity_bytes: usize,
    ) WindowTrail {
        return .{
            .allocator = allocator,
            .recording = recording,
            .store = store,
            .capacity_bytes = capacity_bytes,
        };
    }

    pub fn deinit(self: *WindowTrail) void {
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            const idx = (self.head + i) % self.slots.len;
            self.freePayload(self.slots[idx]);
        }
        if (self.slots.len > 0) self.allocator.free(self.slots);
        self.* = undefined;
    }

    pub fn startSlot(self: *WindowTrail, core: Core, pos: Position, pre: *const ArchState) void {
        self.recording_mark = self.recording.record_count;
        self.pre_state = pre.*;
        self.active_pos = pos;
        self.active_core = core;
        self.active_slot = true;
    }

    const Collected = struct {
        records: []ByteSwapRecord,
        payload_bytes: usize,
        kind: SlotKind,
    };

    fn collectByteRecords(self: *WindowTrail, base_kind: SlotKind) !Collected {
        const new_records = self.recording.records[self.recording_mark..self.recording.record_count];
        var byte_count: usize = 0;
        var has_part: bool = false;
        var has_barrier: bool = false;

        for (new_records) |r| {
            switch (r) {
                .bytes => |b| {
                    byte_count += 1;
                    if (b.part != null) has_part = true;
                },
                .barrier => has_barrier = true,
            }
        }

        const resolved_kind: SlotKind = if (has_barrier)
            .barrier
        else if (has_part or base_kind == .complex)
            .complex
        else
            base_kind;

        const byte_records = try self.allocator.alloc(ByteSwapRecord, byte_count);
        errdefer self.allocator.free(byte_records);

        var total_payload_bytes: usize = 0;
        var b_idx: usize = 0;
        for (new_records) |r| {
            switch (r) {
                .bytes => |b| {
                    byte_records[b_idx] = .{
                        .base = b.base,
                        .offset = b.offset,
                        .part = b.part,
                        .initiator = b.initiator,
                        .data = b.pre,
                    };
                    total_payload_bytes += b.pre.len;
                    b_idx += 1;
                },
                .barrier => {},
            }
        }
        return .{
            .records = byte_records,
            .payload_bytes = total_payload_bytes,
            .kind = resolved_kind,
        };
    }

    fn endSlot(self: *WindowTrail, post: *const ArchState, kind: SlotKind) !void {
        return self.endSlotWithMicro(post, kind, &.{});
    }

    pub fn endSlotWithMicro(
        self: *WindowTrail,
        post: *const ArchState,
        kind: SlotKind,
        micro_bytes: []const u8,
    ) !void {
        if (!self.active_slot) return;
        self.active_slot = false;

        if (!self.recording.healthy()) return error.TrailPoisoned;

        self.truncateFuture();

        const base_kind = if (micro_bytes.len > 0) .complex else kind;
        const collected = try self.collectByteRecords(base_kind);
        const byte_records = collected.records;
        errdefer self.allocator.free(byte_records);

        var diff_buf: [slot_mod.reg_tag_count]RegDiff = undefined;
        const diff_count = slot_mod.diffArch(&self.pre_state, post, &diff_buf);
        const diffs = try self.allocator.alloc(RegDiff, diff_count);
        errdefer self.allocator.free(diffs);
        @memcpy(diffs, diff_buf[0..diff_count]);

        const micro_copy: []u8 = if (micro_bytes.len > 0)
            try self.allocator.dupe(u8, micro_bytes)
        else
            @constCast(&.{});
        errdefer if (micro_copy.len > 0) self.allocator.free(micro_copy);

        const post_digest = if (collected.kind == .complex or micro_bytes.len > 0)
            digest_mod.computeDigest(post, micro_bytes)
        else
            @as([16]u8, @splat(0));

        const honest_bytes = @sizeOf(SlotPayload) +
            diffs.len * @sizeOf(RegDiff) +
            byte_records.len * @sizeOf(ByteSwapRecord) +
            collected.payload_bytes +
            micro_copy.len;

        while (self.count > 0 and self.used_honest_bytes + honest_bytes > self.capacity_bytes) {
            self.evictOldest();
        }

        try self.ensureCapacity();

        // All allocations succeeded: safely transfer ownership of b.pre from recording
        self.recording.record_count = self.recording_mark;

        const insert_idx = (self.head + self.count) % self.slots.len;
        self.slots[insert_idx] = .{
            .slot = .{
                .position = self.active_pos,
                .kind = collected.kind,
                .core = self.active_core,
                .diff_count = @intCast(diffs.len),
                .byte_count = @intCast(byte_records.len),
                .honest_bytes = honest_bytes,
                .post_digest = post_digest,
            },
            .diffs = diffs,
            .byte_records = byte_records,
            .micro_bytes = micro_copy,
        };
        self.count += 1;
        self.cursor = self.count;
        self.used_honest_bytes += honest_bytes;
    }

    pub fn undoOne(self: *WindowTrail, cpu: *cpu_mod.Cpu, peer: ?*cpu_mod.Cpu) !bool {
        return self.undoOneWithBoard(cpu, peer, null);
    }

    pub fn undoOneWithBoard(self: *WindowTrail, cpu: *cpu_mod.Cpu, peer: ?*cpu_mod.Cpu, board: anytype) !bool {
        if (self.cursor == 0) return false;
        const target_idx = self.cursor - 1;
        const payload = self.slotAt(target_idx);

        if (payload.slot.kind == .barrier) {
            return error.BarrierReached;
        }

        self.cursor = target_idx;
        var i = payload.byte_records.len;
        while (i > 0) {
            i -= 1;
            try self.undoMemoryRecord(&payload.byte_records[i]);
        }

        if (payload.micro_bytes.len > 0 and @TypeOf(board) != @TypeOf(null)) {
            const b = if (@typeInfo(@TypeOf(board)) == .optional) (board orelse return error.RequiresBoard) else board;
            try micro_mod.restoreBytes(payload.micro_bytes, b);
        }

        const target = if (peer) |p| (if (payload.slot.core == .cpu0) cpu else p) else cpu;
        var arch = ArchState.capture(target);
        slot_mod.swapDiffInState(payload.diffs, &arch);
        arch.restore(target);
        return true;
    }

    pub fn redoOne(self: *WindowTrail, cpu: *cpu_mod.Cpu, peer: ?*cpu_mod.Cpu) !bool {
        return self.redoOneWithBoard(cpu, peer, null, null);
    }

    pub fn redoOneWithBoard(
        self: *WindowTrail,
        cpu: *cpu_mod.Cpu,
        peer: ?*cpu_mod.Cpu,
        board: anytype,
        re_exec_fn: ?*const fn () anyerror!void,
    ) !bool {
        if (self.cursor >= self.count) return false;
        const payload = self.slotAt(self.cursor);

        if (payload.slot.kind == .complex) {
            try self.redoComplexSlot(payload, cpu, peer, board, re_exec_fn);
            return true;
        }

        if (payload.slot.kind == .barrier) {
            return error.RequiresReExecution;
        }

        for (payload.byte_records) |*rec| {
            try self.redoMemoryRecord(rec);
        }

        const target = if (peer) |p| (if (payload.slot.core == .cpu0) cpu else p) else cpu;
        var arch = ArchState.capture(target);
        slot_mod.swapDiffInState(payload.diffs, &arch);
        arch.restore(target);
        self.cursor += 1;
        return true;
    }

    fn redoComplexSlot(
        self: *WindowTrail,
        payload: anytype,
        cpu: *cpu_mod.Cpu,
        peer: ?*cpu_mod.Cpu,
        board: anytype,
        re_exec_fn: ?*const fn () anyerror!void,
    ) !void {
        const re_exec = re_exec_fn orelse return error.RequiresReExecution;
        if (@TypeOf(board) == @TypeOf(null)) return error.RequiresReExecution;
        if (@typeInfo(@TypeOf(board)) == .optional and board == null) return error.RequiresReExecution;
        try re_exec();
        const target = if (peer) |p| (if (payload.slot.core == .cpu0) cpu else p) else cpu;
        const post_arch = ArchState.capture(target);
        try digest_mod.verifyRedoDigest(
            payload.slot.post_digest,
            &post_arch,
            payload.micro_bytes,
            payload.slot.position,
            payload.slot.core,
            null,
        );
        self.cursor += 1;
    }

    pub fn slotAt(self: *WindowTrail, idx: usize) *SlotPayload {
        return &self.slots[(self.head + idx) % self.slots.len];
    }

    fn undoMemoryRecord(self: *WindowTrail, rec: *ByteSwapRecord) !void {
        if (rec.part) |part_idx| {
            if (part_idx < self.recording.part_count) {
                const part = self.recording.parts[part_idx];
                part.raw(part.ctx, @truncate(rec.offset), rec.data);
            }
            return;
        }
        try self.swapMemoryChunks(rec);
    }

    fn redoMemoryRecord(self: *WindowTrail, rec: *ByteSwapRecord) !void {
        if (rec.part != null) return error.RequiresReExecution;
        try self.swapMemoryChunks(rec);
    }

    pub fn storeFor(self: *const WindowTrail, initiator: Initiator) *store_mod.Store {
        return if (initiator == .cpu1) (self.peer_store orelse self.store) else self.store;
    }

    fn swapMemoryChunks(self: *WindowTrail, rec: *ByteSwapRecord) !void {
        const s = self.storeFor(rec.initiator);
        const addr: u32 = @intCast(rec.base + rec.offset);
        var chunk_offset: usize = 0;
        var temp_buf: [256]u8 = undefined;

        while (chunk_offset < rec.data.len) {
            const chunk_len = @min(rec.data.len - chunk_offset, temp_buf.len);
            const chunk_addr = addr + @as(u32, @intCast(chunk_offset));
            const chunk_slice = rec.data[chunk_offset..][0..chunk_len];
            const temp = temp_buf[0..chunk_len];

            try pureReadFrom(s, chunk_addr, temp);
            try s.rawWrite(chunk_addr, chunk_slice);
            @memcpy(chunk_slice, temp);
            s.fan().notify(chunk_addr, chunk_len);

            chunk_offset += chunk_len;
        }
    }

    pub fn pureRead(self: *WindowTrail, address: u32, into: []u8) !void {
        return pureReadFrom(self.store, address, into);
    }

    pub fn pureReadFrom(store: *store_mod.Store, address: u32, into: []u8) !void {
        if (into.len == 0) return;
        if (store.port) |*port| {
            if (try pureReadPort(port, address, into)) return;
        }
        const loc = store.locate(address, into.len) orelse return error.Unmapped;
        @memcpy(into, loc.bytes);
    }

    fn pureReadPort(port: anytype, address: u32, into: []u8) !bool {
        const hit = port.geometry.locate(address, into.len) orelse return false;
        switch (hit.kind) {
            .ospi => if (!port.flash.read(hit.offset, into)) return error.Unmapped,
            .sdram => @memcpy(into, port.sdram[hit.offset..][0..into.len]),
        }
        return true;
    }

    pub fn truncateFuture(self: *WindowTrail) void {
        while (self.count > self.cursor) {
            const last_idx = (self.head + self.count - 1) % self.slots.len;
            const last = &self.slots[last_idx];
            self.used_honest_bytes -= last.slot.honest_bytes;
            self.freePayload(last.*);
            self.count -= 1;
        }
    }

    pub fn evictOldest(self: *WindowTrail) void {
        if (self.count == 0) return;
        const oldest = &self.slots[self.head];
        self.used_honest_bytes -= oldest.slot.honest_bytes;
        self.freePayload(oldest.*);
        self.head = (self.head + 1) % self.slots.len;
        self.count -= 1;
        if (self.cursor > 0) self.cursor -= 1;
    }

    fn freePayload(self: *WindowTrail, p: SlotPayload) void {
        for (p.byte_records) |r| {
            self.recording.allocator.free(r.data);
        }
        if (p.byte_records.len > 0) self.allocator.free(p.byte_records);
        if (p.diffs.len > 0) self.allocator.free(p.diffs);
        if (p.micro_bytes.len > 0) self.allocator.free(p.micro_bytes);
    }

    fn ensureCapacity(self: *WindowTrail) !void {
        if (self.count < self.slots.len) return;
        const new_cap = if (self.slots.len == 0) 16 else self.slots.len * 2;
        const new_slots = try self.allocator.alloc(SlotPayload, new_cap);
        var i: usize = 0;
        while (i < self.count) : (i += 1) {
            new_slots[i] = self.slots[(self.head + i) % self.slots.len];
        }
        if (self.slots.len > 0) self.allocator.free(self.slots);
        self.slots = new_slots;
        self.head = 0;
    }
};

test "window trail: eviction at the byte bound" {
    var store = try test_Store.init(null);
    defer store.deinit();

    var slots: [2]u64 = .{ 0, 0 };
    var rec = test_Recording.init(testing.allocator, .{ &slots[0], &slots[1] }, &store);
    defer rec.deinit();
    rec.arm();

    const budget: usize = 600;
    var wtrail = test_WindowTrail.init(testing.allocator, &rec, &store, budget);
    defer wtrail.deinit();

    var cpu = makeCpu();
    var arch = test_ArchState.capture(&cpu);

    var s: u32 = 0;
    while (s < 10) : (s += 1) {
        const pos: test_Position = .{ .branch = 0, .r = s, .phase = .cpu0, .o = 0, .gap = .polled };
        wtrail.startSlot(.cpu0, pos, &arch);

        cpu.regs.pc += 4;
        const write_bytes = [_]u8{ @intCast(s), @intCast(s + 1), @intCast(s + 2), @intCast(s + 3) };
        try store.write(.cpu0, memmap.sram_base + s * 16, &write_bytes);

        const post_arch = test_ArchState.capture(&cpu);
        try wtrail.endSlot(&post_arch, .ram_cpu);
        arch = post_arch;

        try testing.expect(wtrail.used_honest_bytes <= budget);
    }

    try testing.expect(wtrail.count > 0);
    try testing.expect(wtrail.count < 10);
    try testing.expect(wtrail.used_honest_bytes <= budget);
}

test "window trail: undo and redo round trip byte-exact over random RAM writes" {
    var store = try test_Store.init(null);
    defer store.deinit();

    var slots: [2]u64 = .{ 0, 0 };
    var rec = test_Recording.init(testing.allocator, .{ &slots[0], &slots[1] }, &store);
    defer rec.deinit();
    rec.arm();

    var wtrail = test_WindowTrail.init(testing.allocator, &rec, &store, 64 * 1024);
    defer wtrail.deinit();

    var cpu = makeCpu();
    var arch = test_ArchState.capture(&cpu);

    var initial_ram: [64]u8 = undefined;
    @memcpy(&initial_ram, store.span(memmap.sram_base, 64).?);

    var prng = std.Random.DefaultPrng.init(0x12345678);
    const rng = prng.random();

    var s: u32 = 0;
    while (s < 5) : (s += 1) {
        const pos: test_Position = .{ .branch = 0, .r = s, .phase = .cpu0, .o = 0, .gap = .polled };
        wtrail.startSlot(.cpu0, pos, &arch);

        var val: [8]u8 = undefined;
        rng.bytes(&val);
        const offset = (s * 8) % 48;
        try store.write(.cpu0, memmap.sram_base + offset, &val);

        cpu.regs.pc += 4;
        cpu.regs.low[0] += s;

        const post_arch = test_ArchState.capture(&cpu);
        try wtrail.endSlot(&post_arch, .ram_cpu);
        arch = post_arch;
    }

    var final_ram: [64]u8 = undefined;
    @memcpy(&final_ram, store.span(memmap.sram_base, 64).?);
    try testing.expect(!std.mem.eql(u8, &initial_ram, &final_ram));

    while (try wtrail.undoOne(&cpu, null)) {}
    try testing.expectEqualSlices(u8, &initial_ram, store.span(memmap.sram_base, 64).?);

    while (try wtrail.redoOne(&cpu, null)) {}
    try testing.expectEqualSlices(u8, &final_ram, store.span(memmap.sram_base, 64).?);
}

test "window trail: full register state round trip across slots" {
    var store = try test_Store.init(null);
    defer store.deinit();

    var slots: [2]u64 = .{ 0, 0 };
    var rec = test_Recording.init(testing.allocator, .{ &slots[0], &slots[1] }, &store);
    defer rec.deinit();
    rec.arm();

    var wtrail = test_WindowTrail.init(testing.allocator, &rec, &store, 64 * 1024);
    defer wtrail.deinit();

    var cpu = makeCpu();
    cpu.regs.pc = 0x0800_1000;
    cpu.regs.low[1] = 0x1111;
    cpu.regs.low[2] = 0x5555;
    cpu.fp.bank.s[0] = 0x3F80_0000;
    cpu.regs.control = 2;
    cpu.regs.primask = 1;
    cpu.slots = 100;
    cpu.retired = 90;

    const initial_arch = test_ArchState.capture(&cpu);
    var arch = initial_arch;

    wtrail.startSlot(.cpu0, .{ .branch = 0, .r = 0, .phase = .cpu0, .o = 0, .gap = .polled }, &arch);
    cpu.regs.pc = 0x0800_1004;
    cpu.regs.low[1] = 0x2222;
    cpu.fp.bank.s[0] = 0x4000_0000;
    cpu.slots = 101;
    cpu.retired = 91;
    var post1 = test_ArchState.capture(&cpu);
    try wtrail.endSlot(&post1, .ram_cpu);
    arch = post1;

    wtrail.startSlot(.cpu0, .{ .branch = 0, .r = 1, .phase = .cpu0, .o = 0, .gap = .polled }, &arch);
    cpu.regs.pc = 0x0800_1008;
    cpu.regs.low[2] = 0x3333;
    cpu.fp.bank.s[15] = 0x4100_0000;
    cpu.regs.basepri = 0x80;
    cpu.slots = 102;
    cpu.retired = 92;
    var post2 = test_ArchState.capture(&cpu);
    try wtrail.endSlot(&post2, .ram_cpu);

    const final_arch = test_ArchState.capture(&cpu);

    try testing.expect(try wtrail.undoOne(&cpu, null));
    try testing.expect(try wtrail.undoOne(&cpu, null));
    try testing.expect(!(try wtrail.undoOne(&cpu, null)));

    const undone_arch = test_ArchState.capture(&cpu);
    try testing.expectEqual(initial_arch.regs.pc, undone_arch.regs.pc);
    try testing.expectEqual(initial_arch.regs.low[1], undone_arch.regs.low[1]);
    try testing.expectEqual(initial_arch.regs.low[2], undone_arch.regs.low[2]);
    try testing.expectEqual(initial_arch.fp.bank.s[0], undone_arch.fp.bank.s[0]);
    try testing.expectEqual(initial_arch.regs.basepri, undone_arch.regs.basepri);
    try testing.expectEqual(@as(u64, 100), cpu.slots);
    try testing.expectEqual(@as(u64, 90), cpu.retired);

    try testing.expect(try wtrail.redoOne(&cpu, null));
    try testing.expect(try wtrail.redoOne(&cpu, null));
    try testing.expect(!(try wtrail.redoOne(&cpu, null)));

    const redone_arch = test_ArchState.capture(&cpu);
    try testing.expectEqual(final_arch.regs.pc, redone_arch.regs.pc);
    try testing.expectEqual(final_arch.regs.low[1], redone_arch.regs.low[1]);
    try testing.expectEqual(final_arch.regs.low[2], redone_arch.regs.low[2]);
    try testing.expectEqual(final_arch.fp.bank.s[0], redone_arch.fp.bank.s[0]);
    try testing.expectEqual(final_arch.fp.bank.s[15], redone_arch.fp.bank.s[15]);
    try testing.expectEqual(final_arch.regs.basepri, redone_arch.regs.basepri);
    try testing.expectEqual(@as(u64, 102), cpu.slots);
    try testing.expectEqual(@as(u64, 92), cpu.retired);
}

test "window trail: code-cache invalidation observed on undo and redo" {
    var store = try test_Store.init(null);
    defer store.deinit();

    var lines: code_lines.CodeLines = undefined;
    lines.init();
    try store.fanMut().attach(&lines);
    defer store.fanMut().detach(&lines);

    var slots: [2]u64 = .{ 0, 0 };
    var rec = test_Recording.init(testing.allocator, .{ &slots[0], &slots[1] }, &store);
    defer rec.deinit();
    rec.arm();

    var wtrail = test_WindowTrail.init(testing.allocator, &rec, &store, 64 * 1024);
    defer wtrail.deinit();

    var cpu = makeCpu();
    const arch = test_ArchState.capture(&cpu);

    const test_addr = memmap.sram_base + 0x100;
    wtrail.startSlot(.cpu0, .{ .branch = 0, .r = 0, .phase = .cpu0, .o = 0, .gap = .polled }, &arch);
    try store.write(.cpu0, test_addr, &.{ 0x11, 0x22, 0x33, 0x44 });
    const post_arch = test_ArchState.capture(&cpu);
    try wtrail.endSlot(&post_arch, .ram_cpu);

    lines.clear();
    lines.mark(test_addr, test_addr + 4);
    try testing.expect(lines.marked(test_addr));
    try testing.expect(!lines.dirty);

    try testing.expect(try wtrail.undoOne(&cpu, null));
    try testing.expect(lines.dirty);
    try testing.expect(!lines.marked(test_addr));

    lines.clear();
    lines.mark(test_addr, test_addr + 4);
    try testing.expect(lines.marked(test_addr));
    try testing.expect(!lines.dirty);

    try testing.expect(try wtrail.redoOne(&cpu, null));
    try testing.expect(lines.dirty);
    try testing.expect(!lines.marked(test_addr));
}

const MockPart = struct {
    last_addr: u32 = 0,
    written: [4]u8 = @splat(0),
    fn raw(ctx: *anyopaque, address: u32, bytes: []const u8) void {
        const self: *MockPart = @ptrCast(@alignCast(ctx));
        self.last_addr = address;
        @memcpy(self.written[0..bytes.len], bytes);
    }
};

test "window trail: part write classified complex, undo restores, redo requires re-execution" {
    var store = try test_Store.init(null);
    defer store.deinit();

    var slots: [2]u64 = .{ 0, 0 };
    var rec = test_Recording.init(testing.allocator, .{ &slots[0], &slots[1] }, &store);
    defer rec.deinit();

    var mock: MockPart = .{};
    const part_idx = try rec.addPart(.{ .ctx = &mock, .raw = MockPart.raw });
    const part_obs = try rec.partObserver(part_idx);

    var wtrail = test_WindowTrail.init(testing.allocator, &rec, &store, 64 * 1024);
    defer wtrail.deinit();

    var cpu = makeCpu();
    const arch = test_ArchState.capture(&cpu);

    wtrail.startSlot(.cpu0, .{ .branch = 0, .r = 0, .phase = .cpu0, .o = 0, .gap = .polled }, &arch);

    // Write to part with 64-bit offset >= 4 GiB
    const large_offset: u64 = 0x1_0000_2000;
    part_obs.bytes(.{ .base = 0, .offset = large_offset, .initiator = .cpu0, .pre = &.{ 0xDE, 0xAD } });
    mock.written[0..2].* = .{ 0xBE, 0xEF };

    const post_arch = test_ArchState.capture(&cpu);
    try wtrail.endSlot(&post_arch, .ram_cpu);

    // Slot with part write must be classified as complex
    try testing.expectEqual(test_slot_mod.SlotKind.complex, wtrail.slotAt(0).slot.kind);

    // Undo: part raw write called with pre-bytes and 64-bit offset without panic
    try testing.expect(try wtrail.undoOne(&cpu, null));
    try testing.expectEqual(@as(u32, 0x0000_2000), mock.last_addr);
    try testing.expectEqual(@as(u8, 0xDE), mock.written[0]);
    try testing.expectEqual(@as(u8, 0xAD), mock.written[1]);

    // Redo: must refuse fake byte-swap and require re-execution!
    try testing.expectError(error.RequiresReExecution, wtrail.redoOne(&cpu, null));
}

test "window trail: structural barrier stops undo" {
    var store = try test_Store.init(null);
    defer store.deinit();

    var slots: [2]u64 = .{ 0, 0 };
    var rec = test_Recording.init(testing.allocator, .{ &slots[0], &slots[1] }, &store);
    defer rec.deinit();
    rec.arm();

    var wtrail = test_WindowTrail.init(testing.allocator, &rec, &store, 64 * 1024);
    defer wtrail.deinit();

    var cpu = makeCpu();
    const arch = test_ArchState.capture(&cpu);

    wtrail.startSlot(.cpu0, .{ .branch = 0, .r = 0, .phase = .cpu0, .o = 0, .gap = .polled }, &arch);
    store.wipe(); // emits .wipe barrier
    const post_arch = test_ArchState.capture(&cpu);
    try wtrail.endSlot(&post_arch, .ram_cpu);

    try testing.expectEqual(test_slot_mod.SlotKind.barrier, wtrail.slotAt(0).slot.kind);
    try testing.expectError(error.BarrierReached, wtrail.undoOne(&cpu, null));
}

test "window trail: large memory write (>256 bytes) chunked without heap alloc" {
    var store = try test_Store.init(null);
    defer store.deinit();

    var slots: [2]u64 = .{ 0, 0 };
    var rec = test_Recording.init(testing.allocator, .{ &slots[0], &slots[1] }, &store);
    defer rec.deinit();
    rec.arm();

    var wtrail = test_WindowTrail.init(testing.allocator, &rec, &store, 64 * 1024);
    defer wtrail.deinit();

    var cpu = makeCpu();
    const arch = test_ArchState.capture(&cpu);

    var big_write: [512]u8 = undefined;
    @memset(&big_write, 0x77);

    wtrail.startSlot(.cpu0, .{ .branch = 0, .r = 0, .phase = .cpu0, .o = 0, .gap = .polled }, &arch);
    try store.write(.cpu0, memmap.sram_base, &big_write);
    const post_arch = test_ArchState.capture(&cpu);
    try wtrail.endSlot(&post_arch, .ram_cpu);

    try testing.expect(try wtrail.undoOne(&cpu, null));
    try testing.expectEqual(@as(u8, 0), store.span(memmap.sram_base, 1).?[0]);
    try testing.expect(try wtrail.redoOne(&cpu, null));
    try testing.expectEqual(@as(u8, 0x77), store.span(memmap.sram_base, 1).?[0]);
}

const test_self = @This();

const testing = std.testing;
const memmap = test_ra8_chip.core.memmap;
const test_memory = test_ra8_chip.core.cpu.memory;
const test_Store = test_memory.store.Store;
const code_lines = test_ra8_chip.core.cpu.decode.code_lines;
const bus = test_ra8_chip.core.cpu.bus;
const test_Cpu = test_ra8_chip.core.cpu.cpu.Cpu;
const test_trail_2 = test_trail;
const test_Recording = test_trail_2.Recording;
const window_trail_mod = test_self;
const test_WindowTrail = window_trail_mod.WindowTrail;
const test_slot_mod = test_window_slot;
const test_ArchState = test_slot_mod.ArchState;
const test_Position = test_slot_mod.Position;

const DummyBus = struct {
    fn view() bus.Bus {
        return .{ .ctx = undefined, .vtable = &.{ .read = read, .write = write } };
    }
    fn read(_: *anyopaque, _: u32, _: []u8) bus.Error!void {
        return bus.Error.Unmapped;
    }
    fn write(_: *anyopaque, _: u32, _: []const u8) bus.Error!void {
        return bus.Error.Unmapped;
    }
};

fn makeCpu() test_Cpu {
    return test_Cpu{ .bus = DummyBus.view() };
}
