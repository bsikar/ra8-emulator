const callbacks = @import("served_callbacks.zig");
const served_card = @import("served_card.zig");
const served_startup = @import("served_startup.zig");
const session = @import("ra8_session");

const std = @import("std");

const board_c6 = @import("ra8_session").board.recorded_c6;
const board_rtc = @import("ra8_session").board.rtc;
const catalog = @import("ra8_chip").core.machine.catalog;
const cpu1_bringup = @import("ra8_session").cpu1.bringup;
const harness = @import("ra8_session").harness;
const proto = @import("session/rpc.zig");
const served = @import("session/server.zig");
const served_camera = @import("served_camera.zig");
const served_initial = @import("served_initial.zig");
const served_owner = @import("served_owner.zig");
const served_usbip = @import("served_usbip.zig");
const served_worker = @import("served_worker.zig");
const symbols = @import("ra8_session").symbols;
const target_model = @import("ra8_target_model");

const camera = @import("session/camera.zig");
const frame_cache = @import("ra8_session").history_frame_cache;
const frame_pipeline = @import("frame_pipeline.zig");
const history = @import("ra8_host").history;
const history_bind = @import("history_bind.zig");
const history_bridge = @import("history_bridge.zig");
const history_marker_store = @import("history_marker_store.zig");
const history_ram = @import("history_ram.zig");
const history_resources = @import("ra8_host").history.resources;
const history_root = @import("ra8_session").history_root;
const ra8_host = @import("ra8_host");
const served_frames = @import("served_frames.zig");
const served_history = @import("served_history.zig");
const served_prefetch = @import("served_prefetch.zig");
const served_second = @import("served_second.zig");
const session_branch = @import("ra8_session").history_branch;
const session_fork = @import("ra8_session").history_fork_router;

/// How a served session's persistent or RAM-only history is rooted (RA8EMU-1196).
pub const HistoryOpts = struct {
    /// Consumed even on open failure; an admitted import keeps its existing lease.
    imported: ?*history_bind.Bind = null,
    root: ?[]const u8 = null,
    checkpoint_every: u32 = 64,
    /// An explicit cap on the served session's disk history share, in
    /// bytes; only with a root.
    budget: ?u64 = null,
    /// An explicit cap on the RAM-only history's share, in bytes; only
    /// without a root. Null sizes the share from the host's RAM.
    ram_budget: ?u64 = null,
    kept: bool = false,
    /// The kept session to take over instead of making a new one.
    reopen: ?[]const u8 = null,
    /// Frame tap captures per host second; zero captures every change.
    frame_hz: ?u32 = null,
    /// The image's bytes, when the caller read them already.
    elf_bytes: ?[]const u8 = null,
};

pub const Startup = served_startup.Startup;

pub const SecondImage = served_second.Image;

pub const Served = struct {
    owner: harness.Harness,
    cleanup: ?struct {
        context: *anyopaque,
        closeFn: *const fn (*anyopaque, *Served) void,
    } = null,
    context: served.Context,
    /// Incoming frames (two frames long) and one outgoing frame.
    rx: []u8,
    tx: []u8,
    gpa: std.mem.Allocator,
    /// What camera sources are opened with.
    io: std.Io,
    /// CPU0's sampled call stacks, once sampleStacks asked (RA8EMU-833).
    stacks: ?*harness.stacks.Stacks = null,
    /// CPU1, once openSecond brought it up (RA8EMU-1147).
    second: ?*cpu1_bringup.Cpu1 = null,
    /// The persistent history's host side, once history asked for a root
    /// (RA8EMU-1196). The harness's armed checkpoints write through it.
    history: ?*history_bind.Bind = null,
    /// The RAM-only history's host side, once history asked to stay off
    /// disk (RA8EMU-1196). The harness's armed checkpoints write through it.
    ram_history: ?*history_ram.RamHistory = null,
    ram_graph: ?*session_branch.BranchGraph = null,
    ram_router: ?*session_fork.ForkRouter = null,
    root: history_root.Root = undefined,
    media: ?[16]u8 = null,
    card_arena: ?*std.heap.ArenaAllocator = null,
    /// The transport's history bridge (RA8EMU-1196, slice 17), once
    /// history records: a seek plans from the committed log and restores
    /// through the checkpoint objects. Points into `self`.
    bridge: ?history_bridge.Bridge = null,
    /// Passive frame pipeline (milestone M7): tap, worker and cache.
    frames: ?*frame_pipeline.FramePipeline = null,
    markers: ?*history_marker_store.MarkerStore = null,
    feed: ?*session.history_nav_feed.NavFeed = null,
    nav: ?*session.history_nav_index.NavIndex = null,
    rewind: ?*session.smooth_rewind.SmoothRewindEngine = null,
    /// The prefetch pool and its transport hook, once a disk history opened one.
    prefetch: ?*served_prefetch.Wired = null,
    /// Dedicated single-producer execution worker thread (`RA8EMU-1238`).
    worker: ?*served_worker.Worker = null,

    /// Open `elf_path` and fill the context. The context points into
    /// `self`, so `self` stays put until `deinit`.
    pub fn open(
        self: *Served,
        allocator: std.mem.Allocator,
        io: std.Io,
        elf_path: []const u8,
        board_profile: ?[]const u8,
        history_opts: ?HistoryOpts,
    ) !void {
        return self.openInitial(allocator, io, elf_path, board_profile, history_opts, null);
    }

    /// Both images are installed before the root and first checkpoint.
    pub fn openInitial(
        self: *Served,
        allocator: std.mem.Allocator,
        io: std.Io,
        elf_path: []const u8,
        board_profile: ?[]const u8,
        history_opts: ?HistoryOpts,
        second_image: ?SecondImage,
    ) !void {
        return self.openInputs(allocator, io, elf_path, board_profile, history_opts, second_image, .{});
    }

    /// Install admitted startup media before the root, reverse window and checkpoint.
    pub fn openInputs(
        self: *Served,
        allocator: std.mem.Allocator,
        io: std.Io,
        elf_path: []const u8,
        board_profile: ?[]const u8,
        history_opts: ?HistoryOpts,
        second_image: ?SecondImage,
        startup: Startup,
    ) !void {
        var initial = served_initial.Images.init(
            allocator,
            io,
            elf_path,
            if (history_opts) |opts| opts.elf_bytes orelse startup.elf_bytes else startup.elf_bytes,
            second_image,
        );
        defer initial.deinit();
        // The history outlives the harness: the armed checkpoints write
        // through its shapes until the harness's teardown disarms, so on
        // an error the harness goes first and the history closes second.
        var bind: ?*history_bind.Bind = if (history_opts) |opts| opts.imported else null;
        errdefer if (bind) |b| if (b.close()) |_| {} else |_| {};
        var ram: ?*history_ram.RamHistory = null;
        errdefer if (ram) |r| r.deinit();
        if (history_opts) |opts| if (bind == null) {
            if (opts.root) |root| {
                const expected_part = (startup.machine orelse &catalog.ra8p1).name;
                bind = try served_owner.openHistory(allocator, io, root, board_profile, opts, &initial, expected_part);
            } else {
                ram = try history_ram.RamHistory.open(allocator, try history_resources.ramBudget(opts.ram_budget));
            }
        };
        const profile = if (bind) |b| if (b.reopened) b.root.?.board_profile else board_profile else board_profile;
        var owner = try served_owner.open(allocator, io, elf_path, &initial, profile, startup, bind, ram, history_opts);
        errdefer owner.deinit();
        _ = owner.watchModules();
        try self.initContext(allocator, io, owner, bind, ram);
        errdefer allocator.free(self.rx);
        errdefer allocator.free(self.tx);
        errdefer allocator.free(self.context.scratch);
        try self.finishOpen(allocator, io, &initial, profile, history_opts, startup);
    }

    fn finishOpen(
        self: *Served,
        allocator: std.mem.Allocator,
        io: std.Io,
        initial: *served_initial.Images,
        profile: ?[]const u8,
        history_opts: ?HistoryOpts,
        startup: Startup,
    ) !void {
        if (initial.second) |image| try served_second.open(self, image);
        errdefer served_second.close(self);
        errdefer served_card.release(self);
        try served_initial.media(self, startup);
        // Seed the reverse window only after both images and startup media exist.
        if (history_opts) |opts| try self.owner.openWindow(try served_owner.windowBytes(opts));
        if (self.second) |cpu1| if (self.owner.state.window) |window| window.attachSecond(&cpu1.cpu().slots);
        // The transport rides the context so run-control methods route through it (slice 14).
        self.context.transport = self.owner.transport();
        try self.attachHistory(allocator, io, history_opts);
        errdefer if (self.bridge) |*b| {
            b.deinit();
            self.bridge = null;
        };
        errdefer if (self.frames) |p| {
            p.deinit();
            self.frames = null;
        };
        errdefer served_prefetch.detach(self);
        try served_prefetch.attach(self, if (history_opts) |o| o.ram_budget else null);
        // Freeze the clean startup after both images and media, before a
        // reopened history restores a historical checkpoint in attachContext.
        self.owner.session().history.?.edits.loaded();
        try self.attachContext(allocator, profile);
        if (self.history) |b| if (history_opts.?.kept) try b.session.keep();
    }

    fn initContext(
        self: *Served,
        allocator: std.mem.Allocator,
        io: std.Io,
        owner: harness.Harness,
        bind: ?*history_bind.Bind,
        ram: ?*history_ram.RamHistory,
    ) !void {
        const Env = served.Server.Env;
        const rx = try allocator.alloc(u8, 2 * Env.max_frame);
        errdefer allocator.free(rx);
        const tx = try allocator.alloc(u8, Env.max_frame);
        errdefer allocator.free(tx);
        const scratch = try allocator.alloc(u8, proto.max_payload);
        errdefer allocator.free(scratch);
        self.* = .{
            .owner = owner,
            .context = undefined,
            .rx = rx,
            .tx = tx,
            .gpa = allocator,
            .io = io,
            .history = bind,
            .ram_history = ram,
        };
        self.context = .{
            .session = self.owner.session(),
            .scratch = scratch,
            .state = self.owner.stateFiles(),
            .gpa = allocator,
        };
    }

    fn attachHistory(self: *Served, allocator: std.mem.Allocator, io: std.Io, history_opts: ?HistoryOpts) !void {
        // The history bridge (RA8EMU-1196, slice 17): a session that
        // records history binds it, so a seek plans from the committed
        // log and puts the machine back through the checkpoint objects.
        // The bridge points into `self`, which stays put until deinit.
        if (self.history != null or self.ram_history != null) {
            self.bridge = .{
                .gpa = allocator,
                .session = self.owner.session(),
                .disk = self.history,
                .ram = self.ram_history,
            };
            try self.bridge.?.attachDirtyObserver();
            errdefer {
                self.bridge.?.deinit();
                self.bridge = null;
            }
            self.context.transport.?.history = .{
                .context = &self.bridge.?,
                .facts = &history_bridge.Bridge.facts,
                .restore = &history_bridge.Bridge.restore,
                .logBytes = &history_bridge.Bridge.logBytes,
                .readObject = &history_bridge.Bridge.readObject,
            };
            try served_frames.init(self, allocator, io, self.history, history_opts);
        }
    }

    fn attachContext(self: *Served, allocator: std.mem.Allocator, board_profile: ?[]const u8) !void {
        self.context.wall = .{ .context = self, .nowFn = callbacks.hostClock };
        if (self.owner.session().persistent_recorder) |rec| {
            rec.bindClock(.{ .context = self, .nowFn = callbacks.hostClock });
        }
        self.context.listing = .{ .context = self.owner.plugs(), .listFn = callbacks.listParts };
        self.context.board_profile = self.owner.boardProfile();
        self.context.mapping = .{
            .context = &self.owner,
            .mapFn = callbacks.mapImage,
            .stackFn = callbacks.stackOf,
            .imageFn = callbacks.imageOf,
        };
        self.context.clock = board_rtc.clock(self.owner.board());
        self.context.peripherals = .{ .context = &self.owner, .listFn = callbacks.listPeriph };
        self.context.camera = .{ .context = self, .setFn = served_camera.set };
        self.owner.session().attachCamera(.{ .context = self, .changeFn = served_camera.setDirect });
        try served_camera.attach(self);
        try served_history.attach(self, allocator, board_profile);
        self.owner.session().attachNet(.{ .context = self, .closeFlowsFn = callbacks.closeC6 });
        self.owner.session().attachConsole(.{ .context = self, .feedFn = callbacks.feedConsoleDirect });
        self.context.trace_on = .{ .context = self, .onFn = callbacks.traceOn };
        self.context.thread_names = .{ .context = self, .nameFn = callbacks.threadName };
        self.context.host_clock = .{ .context = self, .nowFn = callbacks.hostClock };
        self.context.profile_toggle = .{ .context = self, .setFn = callbacks.setSampleStacks };
    }

    /// Records the USB/IP bridge the application has put on the board's USB
    /// tick, when the session keeps a history.
    pub fn attachUsbip(self: *Served) !void {
        try served_usbip.attach(self);
    }

    /// Sample CPU0's call stacks every `every` instructions and answer `folded`
    /// from them (RA8EMU-833), tagged with the ThreadX thread when the image has one.
    /// Name loaded ThreadX modules from their paired ELFs (RA8EMU-1141);
    /// `pairs` outlives the server.
    pub fn pairModules(self: *Served, pairs: []const session.txm.debug.Pair) void {
        self.context.modules = self.owner.pairModules(pairs);
    }

    /// Fill the board's SDHI card with the apps in `app_paths` and pair each
    /// app's module ELF with the loaded-module table (RA8EMU-1142), the way
    /// the CLI's serve does for `--app`. Call once, after open.
    pub fn stageApps(self: *Served, io: std.Io, allocator: std.mem.Allocator, app_paths: []const []const u8) !void {
        _ = io;
        _ = allocator;
        if (app_paths.len == 0) return;
        if (self.history != null or self.ram_history != null) return error.HistoryAlreadyRooted;
        var card: served_card.Options = .{};
        for (app_paths) |path| {
            try card.addApp(path);
        }
        try served_card.stage(self, card);
        self.owner.session().history.?.edits.loaded();
    }

    pub fn sampleStacks(self: *Served, every: u32) !void {
        const stacks = try self.gpa.create(harness.stacks.Stacks);
        stacks.* = .{ .every = @max(every, 1) };
        self.stacks = stacks;
        // A ThreadX image tags each sample with its thread (RA8EMU-1149).
        if (symbols.addressOf(self.owner.image(), target_model.seam_symbols.tx_thread_current_ptr) != null) {
            _ = self.owner.traceRtos();
        }
        self.owner.sampleStacks(stacks);
        if (self.second) |cpu1| stacks.watch(1, cpu1.cpu(), &cpu1.image.?, &self.owner.board().time.base, null);
        self.context.folding = .{ .context = self, .foldFn = callbacks.foldStacks };
    }

    /// Bring CPU1 up from the ELF at `path`, parked until a request runs
    /// it (RA8EMU-1147). Call once, after open and before sampleStacks.
    pub fn openSecond(self: *Served, path: []const u8) !void {
        try served_second.open(self, .{ .path = path });
        self.owner.session().history.?.edits.loaded();
    }

    pub const startWorker = served_worker.attach;
    pub fn frameCache(self: *Served) ?*frame_cache.FrameCache {
        return if (self.frames) |f| &f.cache else null;
    }
    pub const flushHistory = served_history.flush;
    pub fn deinit(self: *Served) void {
        served_worker.detach(self);
        served_prefetch.detach(self);
        served_history.deinitNav(self);
        if (self.frames) |p| {
            p.deinit();
            self.frames = null;
        }
        served_usbip.release(self);
        if (self.cleanup) |cleanup| cleanup.closeFn(cleanup.context, self);
        board_c6.release(&self.owner.board().c6.wire.bridge);
        if (self.bridge) |*b| b.deinit();
        if (self.stacks) |stacks| {
            self.owner.unsampleStacks(stacks);
            if (self.second) |cpu1| stacks.unwatch(1, cpu1.cpu());
            self.gpa.destroy(stacks);
        }
        served_second.close(self);
        self.context.chunks.drop();
        self.context.artifact_transfer.drop();
        self.gpa.free(self.context.scratch);
        self.gpa.free(self.tx);
        self.gpa.free(self.rx);
        // A session that stopped recording into its history (a different
        // image loaded) leaves that history's branches.bin as it was.
        if (self.history) |b| b.detached = self.owner.session().graph_sink == null;
        if (self.owner.session().async_traffic.queue) |*q| q.deinit();
        self.owner.deinit();
        served_card.release(self);
        if (self.ram_router) |r| {
            r.deinit();
            self.gpa.destroy(r);
        }
        if (self.ram_graph) |g| {
            g.deinit();
            self.gpa.destroy(g);
        }
        if (self.history) |bind| if (bind.close()) |_| {} else |_| {};
        if (self.ram_history) |ram| ram.deinit();
    }
};
// --- tests ---
const diff = @import("session/diff.zig");
const diff_wire = @import("session/diff_wire.zig");
const object_read = @import("object_read.zig");
const ra8_board = @import("ra8_board");

const served_mod = @This();
const rpc = served.rpc_lib;

const test_image = "tests/fixtures/fpu/fp_basic.elf";

const alias_profile =
    \\version=1
    \\ospi=size:1048576,width:8,clock_hz:166666667,latency_cycles:8,burst:incrementing16
    \\sdram=size:1048576,width:32,clock_hz:133000000,latency_cycles:3,burst:incrementing16
    \\memory_window_cycles=1000000
    \\led=P600,0x001F,LED1 BLUE
    \\led=P303,0x07E0,LED2 GREEN
    \\led=PA07,0xF800,LED3 RED
    \\switch=P009,SW1
    \\switch=P008,SW2
    \\panel=ek_ra8d2
    \\companion=c6@uart:sci2
;

test "an opened test_image greets a client over a loopback" {
    const gpa = std.testing.allocator;
    var opened: served_mod.Served = undefined;
    try opened.open(gpa, std.testing.io, test_image, null, null);
    defer opened.deinit();
    const Env = proto.Client.Env;
    const pipes = [2][]u8{ try gpa.alloc(u8, 2 * Env.max_frame), try gpa.alloc(u8, 2 * Env.max_frame) };
    defer {
        for (pipes) |pipe| {
            gpa.free(pipe);
        }
    }
    const client_rx = try gpa.alloc(u8, 2 * Env.max_frame);
    defer gpa.free(client_rx);
    var loop = rpc.Loopback.init(pipes[0], pipes[1]);
    var client = proto.Client.init(loop.a(), client_rx, proto.capabilities);
    var host = served.Host.init(loop.b(), opened.rx, &opened.context);
    try client.greet(opened.tx);
    try std.testing.expectEqual(rpc.Step.greeted, try host.poll(opened.tx));
    const ready = (try client.poll(opened.tx)).?;
    try std.testing.expectEqual(proto.capabilities, ready.ready);
}

test "the map, stack, rtc, parts and camera hooks are set" {
    var opened: served_mod.Served = undefined;
    try opened.open(std.testing.allocator, std.testing.io, test_image, null, null);
    defer opened.deinit();
    const context = &opened.context;
    try std.testing.expect(context.listing != null);
    try std.testing.expect(context.clock != null);
    try std.testing.expect(context.camera != null);
    const mapping = context.mapping.?;
    var out: [8192]u8 = undefined;
    const text = try mapping.mapFn(mapping.context, 0, false, &out);
    try std.testing.expect(std.mem.indexOf(u8, text, "MRAM     0x") != null);
    const json = try mapping.mapFn(mapping.context, 0, true, &out);
    try std.testing.expect(std.mem.startsWith(u8, json, "{\"regions\":"));
    try std.testing.expectError(error.NoImage, mapping.mapFn(mapping.context, 1, false, &out));
}

/// A two-pixel picture on disk for the camera to open.
fn picture(dir: std.Io.Dir, name: []const u8) !void {
    try dir.writeFile(std.testing.io, .{ .sub_path = name, .data = "P6\n2 1\n255\n" ++ "\x10\x20\x30\x40\x50\x60" });
}

test "set_camera_source opens the source from the host and installs it on the board" {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try picture(temp.dir, "still.ppm");
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    const path = try std.fmt.allocPrint(gpa, "test_image:{s}/still.ppm", .{root});
    defer gpa.free(path);

    var opened: served_mod.Served = undefined;
    try opened.open(gpa, std.testing.io, test_image, null, null);
    defer opened.deinit();
    const source = &opened.owner.board().capture.source;
    const before = source.label;
    const taken = camera.setCameraSource(&opened.context, .{ .text = path });
    try std.testing.expectEqual(@as(u8, 1), taken.ok.accepted);
    try std.testing.expectEqualStrings("still test_image", source.label);
    try std.testing.expect(!std.mem.eql(u8, before, source.label));

    const back = camera.setCameraSource(&opened.context, .{ .text = "gradient" });
    try std.testing.expectEqual(@as(u8, 1), back.ok.accepted);
    try std.testing.expectEqualStrings(before, source.label);
}

test "a source that will not open is refused and the old one stays" {
    var opened: served_mod.Served = undefined;
    try opened.open(std.testing.allocator, std.testing.io, test_image, null, null);
    defer opened.deinit();
    const source = &opened.owner.board().capture.source;
    const before = source.label;
    const refused = camera.setCameraSource(&opened.context, .{ .text = "test_image:/nonexistent/ra8/still.ppm" });
    try std.testing.expect(refused == .err);
    try std.testing.expectEqualStrings(before, source.label);
}

test "Served.open cleans up scratch buffer when frame pipeline initialization fails" {
    const gpa = std.testing.allocator;
    const test_io = std.testing.io;

    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(test_io, ".", gpa);
    defer gpa.free(root);

    var opened: served_mod.Served = undefined;
    const result = opened.open(gpa, test_io, test_image, null, .{
        .root = root,
        .ram_budget = 1,
    });
    try std.testing.expectError(error.BudgetTooSmall, result);
}

const FailOnEngineAlloc = struct {
    parent: std.mem.Allocator,
    target_size: usize,
    has_failed: bool = false,

    fn allocator(self: *FailOnEngineAlloc) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *FailOnEngineAlloc = @ptrCast(@alignCast(ctx));
        if (len == self.target_size and !self.has_failed) {
            self.has_failed = true;
            return null;
        }
        return self.parent.vtable.alloc(self.parent.ptr, len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *FailOnEngineAlloc = @ptrCast(@alignCast(ctx));
        return self.parent.vtable.resize(self.parent.ptr, memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *FailOnEngineAlloc = @ptrCast(@alignCast(ctx));
        return self.parent.vtable.remap(self.parent.ptr, memory, alignment, new_len, ret_addr);
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *FailOnEngineAlloc = @ptrCast(@alignCast(ctx));
        self.parent.vtable.free(self.parent.ptr, memory, alignment, ret_addr);
    }
};

test "Served.open error path stops compositor worker on attachNav failure" {
    const gpa = std.testing.allocator;
    const test_io = std.testing.io;

    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(test_io, ".", gpa);
    defer gpa.free(root);

    var fail_alloc = FailOnEngineAlloc{
        .parent = gpa,
        .target_size = @sizeOf(session.smooth_rewind.SmoothRewindEngine),
    };

    var opened: served_mod.Served = undefined;
    const result = opened.open(fail_alloc.allocator(), test_io, test_image, null, .{
        .root = root,
    });
    try std.testing.expectError(error.OutOfMemory, result);
    try std.testing.expect(fail_alloc.has_failed);
    try std.testing.expect(opened.frames == null);
}

test "attachNav error path leaves no dangling pointer on allocation failure" {
    const gpa = std.testing.allocator;
    const test_io = std.testing.io;

    var opened: served_mod.Served = undefined;
    try opened.open(gpa, test_io, test_image, null, null);
    defer opened.deinit();

    const live_session = opened.owner.session();
    served_history.deinitNav(&opened);
    try std.testing.expect(live_session.nav_index == null);

    var fail_alloc = FailOnEngineAlloc{
        .parent = gpa,
        .target_size = @sizeOf(session.smooth_rewind.SmoothRewindEngine),
    };

    const res = served_history.attachNav(&opened, fail_alloc.allocator());
    try std.testing.expectError(error.OutOfMemory, res);
    try std.testing.expect(fail_alloc.has_failed);
    try std.testing.expect(opened.nav == null);
    try std.testing.expect(opened.rewind == null);
    try std.testing.expect(live_session.nav_index == null);
    try std.testing.expect(live_session.smooth_rewind == null);
}

test "unchanged boot checkpoints reuse valid metadata under one snapshot name" {
    try checkpointAlias(false);
}

test "unchanged mid-run checkpoint aliases retain conservative touched intervals" {
    try checkpointAlias(true);
}

fn checkpointAlias(mid_run: bool) !void {
    const gpa = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    var opened: served_mod.Served = undefined;
    try opened.openInputs(gpa, std.testing.io, "tests/fixtures/gpio/blink.elf", alias_profile, .{
        .root = root,
        .checkpoint_every = 1,
        .kept = true,
        .ram_budget = 256 * 1024 * 1024,
    }, null, .{});
    defer opened.deinit();
    const live_session = opened.owner.session();
    const checkpoints = live_session.live.checkpoints.?;
    if (mid_run) {
        try live_session.setRunBudget(.cpu0, 50_000);
        _ = try live_session.run(.cpu0, .run);
    } else {
        try checkpoints.checkpointNow();
    }
    try std.testing.expectEqual(@as(u32, 2), checkpoints.next_id);
    try checkpoints.checkpointNow();
    try std.testing.expectEqual(@as(u32, 3), checkpoints.next_id);
    try live_session.persistent_recorder.?.force();
    const bridge = opened.owner.transport().history.?;
    const facts = try bridge.facts(bridge.context);
    try std.testing.expectEqual(@as(usize, 3), facts.checkpoints.len);
    const first = facts.checkpoints[1];
    const second = facts.checkpoints[2];
    try std.testing.expect(std.meta.eql(first.position, second.position));
    try std.testing.expectEqualSlices(u8, &first.object, &second.object);
    if (!mid_run) try std.testing.expectEqualSlices(u8, &facts.checkpoints[0].object, &second.object);
    try std.testing.expect(first.touched != null);
    try std.testing.expect(second.touched != null);
    try std.testing.expectEqual(@as(u32, 0), first.touched.?.since);
    try std.testing.expectEqual(@as(u32, 0), second.touched.?.since);
    const key: session.history_value_bisect.PageKey = .{ .space = .cpu0_sram, .page_index = 0 };
    try std.testing.expect(!session.history_value_bisect.untouched(second.touched, first.id, &.{key}));
    const name = session.history_manifest.objectName(second.object);
    const store = ra8_host.history.storage.Store.from(&opened.history.?.session);
    const bytes = try object_read.read(store, gpa, &name);
    defer gpa.free(bytes);
    var retained = try session.history_manifest.decode(gpa, bytes);
    defer retained.deinit(gpa);
    try std.testing.expectEqual(@as(u32, if (mid_run) 1 else 0), retained.checkpoint_id);
    const got_diff = diff.diff(&opened.context, .{ .a = "chk:1", .b = "chk:2" });
    try std.testing.expect(got_diff == .ok);
    var decoded = try diff_wire.decode(gpa, got_diff.ok.bytes);
    defer decoded.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), decoded.regs.len);
    try std.testing.expectEqual(@as(usize, 0), decoded.pages.len);
}

const ra8app = ra8_board.image.ra8app;

const code_len = 16;
const data_len = 8;
const image_len = ra8app.header_len + code_len + data_len;

fn sample() [image_len]u8 {
    var bytes = @as([image_len]u8, @splat(0));
    const words = [_]u32{ ra8app.magic, ra8app.version, 4, code_len, data_len, 0x800, 1, ra8app.Capability.display };
    for (words, 0..) |value, index| {
        std.mem.writeInt(u32, bytes[index * 4 ..][0..4], value, .little);
    }
    @memcpy(bytes[32..][0..9], "com.hello");
    @memcpy(bytes[64..][0..5], "Hello");
    return bytes;
}

fn staged(tmp: std.testing.TmpDir, name: []const u8, bytes: []const u8) ![]u8 {
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = bytes });
    return std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/{s}", .{ tmp.sub_path, name });
}

test "a served session stages an admitted app before boot" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const bytes = sample();
    const path = try staged(tmp, "hello.ra8app", &bytes);
    defer std.testing.allocator.free(path);
    var srv: served_mod.Served = undefined;
    try srv.open(std.testing.allocator, std.testing.io, test_image, null, null);
    defer srv.deinit();
    try srv.stageApps(std.testing.io, std.testing.allocator, &.{path});
}

test "a served session refuses a malformed app before boot" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var bytes = sample();
    bytes[0] ^= 0xff;
    const path = try staged(tmp, "bad.ra8app", &bytes);
    defer std.testing.allocator.free(path);
    var srv: served_mod.Served = undefined;
    try srv.open(std.testing.allocator, std.testing.io, test_image, null, null);
    defer srv.deinit();
    try std.testing.expectError(error.Validation, srv.stageApps(std.testing.io, std.testing.allocator, &.{path}));
}

test "an apps-only stage with no app paths changes nothing" {
    var srv: served_mod.Served = undefined;
    try srv.open(std.testing.allocator, std.testing.io, test_image, null, null);
    defer srv.deinit();
    try srv.stageApps(std.testing.io, std.testing.allocator, &.{});
}
