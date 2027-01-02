//! CLI run-time coverage capture listener and Thumb conditional-branch classifier.
const std = @import("std");

const Board = @import("ra8_board").board.Board;
const boot = @import("ra8_chip").core.cpu.boot;
const clocks = @import("ra8_chip").periph.clocks;
const cpu_coverage = @import("ra8_chip").core.cpu.coverage;
const cpu_mod = @import("ra8_chip").core.cpu.cpu;
const elf = @import("ra8_board").image.elf;
const fault_file = @import("ra8_session").fault_file;
const Guest = @import("ra8_chip").core.cpu.memory.guest.Guest;
const run_loop = @import("ra8_session").run.loop;
const second_core = @import("ra8_chip").core.second.core;
const systick_cut = @import("ra8_chip").core.cpu.cpu.systick_cut;
const Until = @import("ra8_chip").core.until.Until;
const zig_snapshot = @import("ra8_session").zig.snapshot;

/// Classification of one Thumb instruction for branch-edge coverage.
pub const BranchInfo = struct {
    width: u8,
    is_cond_branch: bool,
};

/// Classify a Thumb-16 or Thumb-32 encoding (`hw1`, optional `hw2`) for
/// conditional branch edge tracking (`B<cond>` T1, `CBZ`/`CBNZ`, `B<cond>.W` T3).
pub fn classifyThumb(hw1: u16, hw2: u16) BranchInfo {
    if (isWideThumb(hw1)) {
        const is_b_cond_t3 = (hw1 & 0xF800) == 0xF000 and
            (hw2 & 0xD000) == 0x8000 and
            ((hw1 >> 6) & 0xF) < 0xE;
        return .{ .width = 4, .is_cond_branch = is_b_cond_t3 };
    }
    const is_b_cond_t1 = (hw1 & 0xF000) == 0xD000 and (hw1 & 0x0F00) < 0x0E00;
    const is_cbz_cbnz = (hw1 & 0xF500) == 0xB100;
    return .{ .width = 2, .is_cond_branch = is_b_cond_t1 or is_cbz_cbnz };
}

fn isWideThumb(hw1: u16) bool {
    return (hw1 >> 11) >= 0b11101;
}

/// Captures basic-block PC hits and conditional branch taken/not-taken edges
/// from retired instructions during a coverage-enabled CLI run.
pub const Capture = struct {
    recorder: cpu_coverage.Recorder = .{},
    mcdc: cpu_coverage.McdcTracker = .{},
    memory: ?Guest = null,
    prev_pc: ?u32 = null,
    prev_width: u8 = 0,
    prev_cond_branch: bool = false,

    pub fn arm(self: *Capture, memory: Guest) void {
        self.recorder.enable();
        self.mcdc.enable();
        self.memory = memory;
        self.prev_pc = null;
        self.prev_width = 0;
        self.prev_cond_branch = false;
    }

    pub fn listener(self: *Capture) cpu_mod.RetireListener {
        return .{ .context = self, .instructionFn = onRetiredThunk };
    }

    pub fn onRetired(self: *Capture, pc: u32) void {
        self.recorder.recordRetiredPc(pc, self.prev_pc, self.prev_width, self.prev_cond_branch);
        const info = self.decodeAt(pc);
        self.prev_pc = pc & ~@as(u32, 1);
        self.prev_width = info.width;
        self.prev_cond_branch = info.is_cond_branch;
    }

    fn decodeAt(self: *const Capture, raw_pc: u32) BranchInfo {
        const mem = self.memory orelse return .{ .width = 2, .is_cond_branch = false };
        const pc = raw_pc & ~@as(u32, 1);
        var bytes: [4]u8 = .{ 0, 0, 0, 0 };
        mem.read(pc, bytes[0..2]) catch return .{ .width = 2, .is_cond_branch = false };
        const hw1 = std.mem.readInt(u16, bytes[0..2], .little);
        if (!isWideThumb(hw1)) return classifyThumb(hw1, 0);
        mem.read(pc +% 2, bytes[2..4]) catch return .{ .width = 4, .is_cond_branch = false };
        const hw2 = std.mem.readInt(u16, bytes[2..4], .little);
        return classifyThumb(hw1, hw2);
    }
};

fn onRetiredThunk(context: *anyopaque, address: u32) void {
    const self: *Capture = @ptrCast(@alignCast(context));
    self.onRetired(address);
}

/// Run the primary Zig core with `capture` attached as `retire_listener`,
/// populating `loop` so `run_report.afterRun` prints the standard CLI report.
pub fn runInstrumented(
    capture: *Capture,
    loop: *run_loop.Loop,
    said: anytype,
    io: std.Io,
    memory: Guest,
    board: *Board,
    timebase: *clocks.Clocks,
    image: elf.Image,
    options: run_loop.Options,
    vector_base: u32,
    until: ?*Until,
    cpu1: ?*second_core.zig.run.Driver,
    cpu1_identity: ?[16]u8,
    ends: run_loop.Ends,
) !void {
    loop.clock = .{
        .io = io,
        .memory = memory,
        .board = board,
        .timebase = timebase,
        .policy = ends.policy,
        .stop = ends.stop,
        .point = ends.point,
        .timed = ends.timed,
        .undefined_sites = ends.undefined_sites,
        .idle_skip = options.idle_skip,
        .state = options.state,
        .cpu1 = cpu1,
        .image_identity = zig_snapshot.imageIdentity(image.bytes),
        .cpu1_image_identity = cpu1_identity,
    };
    const clock = &loop.clock;
    if (options.state.wanted()) _ = clock.snapshotBinding();
    const primary = board.desc().primary();
    timebase.words.present = primary.systicks >= 1;
    clock.ns_timebase.words.present = primary.systicks >= 2;
    var cut: systick_cut.Cut = .{ .clocks = .{
        if (primary.systicks >= 1) timebase else null,
        if (primary.systicks >= 2) &clock.ns_timebase else null,
    } };
    var edge = try fault_file.boundary(ends.schedule, clock.boundary());
    edge.saved = &clock.saved;
    const initiator = clock.memory.asInitiator(.cpu0);
    capture.arm(initiator);
    const second_cpu = if (cpu1) |second| &second.core.cpu else null;
    loop.status = try boot.start(
        said,
        options.cpu,
        initiator,
        &board.bus,
        vector_base,
        options.budget,
        &loop.ran,
        .{
            .boundary = edge,
            .partitions = if (primary.security) &board.partitions else null,
            .idau = &board.idau,
            .regions = &board.regions,
            .regions_ns = if (primary.security) &board.regions_ns else null,
            .clears = &board.clears,
            .caches = if (board.desc().memory.resolvedPeripherals() != .ra4t1) &board.caches else null,
            .tcm = if (board.desc().memory.resolvedPeripherals() == .ra8_dual or board.desc().memory.resolvedPeripherals() == .ra8e1) &board.tcm else null,
            .cut = &cut,
            .fast_memory = options.watch_place == null,
            .blocks = false,
            .retire_listener = capture.listener(),
            .until = if (options.cpu == .zig) until else null,
            .final = &loop.final,
            .bus_errors = if (options.bus_errors) &clock.bus_tally else null,
            .snapshot = zig_snapshot.hook(clock),
            .peer = second_cpu,
            .profile = primary.profile,
            .security = primary.security,
            .systicks = primary.systicks,
            .scs = primary.scs,
            .dwt_numcomp = primary.dwtComparators(),
            .fpb_wired = true,
        },
    );
}

test "classifyThumb recognizes B<cond> T1, CBZ/CBNZ, and B<cond>.W T3" {
    // BEQ +4 (T1): 0xD002
    const beq = classifyThumb(0xD002, 0);
    try std.testing.expectEqual(@as(u8, 2), beq.width);
    try std.testing.expect(beq.is_cond_branch);

    // SVC #0 (0xDF00) is NOT a conditional branch
    const svc = classifyThumb(0xDF00, 0);
    try std.testing.expectEqual(@as(u8, 2), svc.width);
    try std.testing.expect(!svc.is_cond_branch);

    // CBZ r0, +8: 0xB110
    const cbz = classifyThumb(0xB110, 0);
    try std.testing.expectEqual(@as(u8, 2), cbz.width);
    try std.testing.expect(cbz.is_cond_branch);

    // BNE.W (T3): hw1 = 0xF040 (cond=1 NE), hw2 = 0x8004
    const bne_w = classifyThumb(0xF040, 0x8004);
    try std.testing.expectEqual(@as(u8, 4), bne_w.width);
    try std.testing.expect(bne_w.is_cond_branch);

    // Unconditional B.W (T4): hw1 = 0xF000, hw2 = 0x9004 -> bit 12 set -> not T3
    const b_w = classifyThumb(0xF000, 0x9004);
    try std.testing.expectEqual(@as(u8, 4), b_w.width);
    try std.testing.expect(!b_w.is_cond_branch);
}

test "Capture records block hits and branch taken/not-taken edges from retired PCs" {
    var cap: Capture = .{};
    cap.recorder.enable();
    cap.prev_pc = 0x0200_0100;
    cap.prev_width = 2;
    cap.prev_cond_branch = true;
    cap.onRetired(0x0200_0102); // not taken (fallthrough)

    cap.prev_pc = 0x0200_0100;
    cap.prev_width = 2;
    cap.prev_cond_branch = true;
    cap.onRetired(0x0200_0120); // taken

    const br = cap.recorder.branchCounts(0x0200_0100) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 1), br.not_taken);
    try std.testing.expectEqual(@as(u64, 1), br.taken);
    try std.testing.expectEqual(@as(u64, 1), cap.recorder.blockCount(0x0200_0102));
    try std.testing.expectEqual(@as(u64, 1), cap.recorder.blockCount(0x0200_0120));
}
