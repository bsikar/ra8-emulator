//! Comptime-driven RPC-to-MCP engine wiring `zig-mcp` onto `RpcLink`.
const completion = @import("completion.zig");
const mcp = @import("mcp");
const ra8_board = @import("ra8_board");
const ra8_rpc = @import("ra8_rpc");
const policy = @import("policy.zig");
const prompts = @import("prompts.zig");
const resources = @import("resources.zig");
const rpc_link = @import("rpc_link.zig");
const sandbox = @import("sandbox.zig");
const state_mod = @import("state.zig");
const std = @import("std");
const subscriptions = @import("subscriptions.zig");
const tools_analysis = @import("tools_analysis.zig");
const tools_exec = @import("tools_exec.zig");
const tools_inspect = @import("tools_inspect.zig");
const tools_lab = @import("tools_lab.zig");
const tools_session = @import("tools_session.zig");

pub const BridgeConfig = struct {
    mode: rpc_link.Mode = .loopback,
    attach_target: ?[]const u8 = null,
    bearer_token: ?[]const u8 = null,
    elf_root: ?[]const u8 = null,
    prompts_dir: ?[]const u8 = null,
    ram_budget: u64 = rpc_link.default_ram_budget,
    read_only: bool = false,
    apply_sandbox: bool = false,
    initial_caps: ?policy.Cap = null,
    /// Optional external board/custom-part registration hook (e.g. `BoardRegistry`).
    prepare_ctx: ?*anyopaque = null,
    prepare_fn: ?rpc_link.PrepareFn = null,
    board_registry: ?*const ra8_board.registry.BoardRegistry = null,
    initial_part: ?[]const u8 = null,
    sdhi: ra8_rpc.served_card.Options = .{},
};

pub const Bridge = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    subs: *subscriptions.SubscriptionManager,
    link: *rpc_link.RpcLink,
    state: *state_mod.BridgeState,
    completion_provider: completion.CompletionProvider = .{},
    router: mcp.Router,
    server: mcp.Server,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, config: BridgeConfig) !*Bridge {
        const self = try gpa.create(Bridge);
        errdefer gpa.destroy(self);

        const subs = try gpa.create(subscriptions.SubscriptionManager);
        errdefer gpa.destroy(subs);
        subs.* = subscriptions.SubscriptionManager.init(gpa, io);
        errdefer subs.deinit();

        const link = try openLink(gpa, io, config, subs);
        errdefer link.deinit();

        var jail: ?sandbox.ElfJail = null;
        if (config.elf_root) |root_path| {
            jail = try sandbox.ElfJail.open(io, root_path);
        }
        errdefer if (jail) |*j| j.close();

        var prompt_store = prompts.PromptStore.open(io, config.prompts_dir);
        errdefer prompt_store.close();

        const sb_report = if (config.mode == .loopback and config.apply_sandbox)
            sandbox.applyOsConfinement(
                if (jail) |*j| j else null,
                if (prompt_store.dir) |*d| d else null,
                config.ram_budget,
            )
        else
            sandbox.SandboxReport{ .os = "disabled" };

        const default_caps = config.initial_caps orelse
            (if (config.mode == .loopback) policy.presets.mcp_sandbox else policy.presets.mcp_analyst);

        const st = try gpa.create(state_mod.BridgeState);
        errdefer gpa.destroy(st);
        st.* = .{
            .gpa = gpa,
            .io = io,
            .link = link,
            .subs = subs,
            .guard = policy.GuardState.init(default_caps, config.read_only),
            .elf_jail = jail,
            .prompt_store = prompt_store,
            .sandbox_report = sb_report,
        };

        self.* = .{
            .gpa = gpa,
            .io = io,
            .subs = subs,
            .link = link,
            .state = st,
            .router = mcp.Router.init(gpa),
            .server = undefined,
        };
        errdefer self.router.deinit();

        try self.wireRouter();
        self.server = mcp.Server.init(gpa, io, &self.router, .{
            .info = .{ .name = "ra8-emulator-mcp", .version = "0.1.0" },
            .instructions = "Single-binary RA8 emulator MCP server (all calls traverse ra8_rpc_wire).",
            .page_size = 50,
            .parse_limits = .{
                .max_depth = 16,
                .max_keys = 128,
                .max_array_items = 4096,
                .max_bytes = 24 * 1024 * 1024, // allows base64 16 MiB ELF upload
            },
        });
        return self;
    }

    pub fn deinit(self: *Bridge) void {
        self.server.deinit();
        self.router.deinit();
        self.state.prompt_store.close();
        if (self.state.elf_jail) |*j| j.close();
        self.gpa.destroy(self.state);
        self.link.deinit();
        self.subs.deinit();
        self.gpa.destroy(self.subs);
        self.gpa.destroy(self);
    }

    fn wireRouter(self: *Bridge) !void {
        self.router.setBeforeToolCall(self.state.guard.hook());
        try tools_session.register(&self.router, self.state);
        try tools_exec.register(&self.router, self.state);
        try tools_inspect.register(&self.router, self.state);
        try tools_analysis.register(&self.router, self.state);
        try tools_lab.register(&self.router, self.state);
        try resources.register(&self.router, self.state);
        try prompts.registerTypedPrompts(&self.state.prompt_store, &self.router);
        self.completion_provider.register(&self.router);
    }

    /// Loads an initial ELF into Mode 1 sandbox at startup before serving requests.
    pub fn loadInitialElf(self: *Bridge, bytes: []const u8) !void {
        try sandbox.validateArm32Elf(bytes);
        try self.link.loadElfBytes(.cpu0, bytes);
    }

    /// Serves MCP over cross-platform NDJSON stdio (`std.Io.Queue` reader thread).
    pub fn serveStdio(self: *Bridge) !void {
        var transport = mcp.StdioTransport.init(self.gpa, self.io, .{
            .max_line_bytes = 24 * 1024 * 1024,
        });
        try transport.serve(&self.server);
    }
};

fn openLink(
    gpa: std.mem.Allocator,
    io: std.Io,
    config: BridgeConfig,
    subs: *subscriptions.SubscriptionManager,
) !*rpc_link.RpcLink {
    return switch (config.mode) {
        .loopback => try rpc_link.RpcLink.openLoopback(gpa, io, .{
            .ram_budget = config.ram_budget,
            .prepare_ctx = config.prepare_ctx,
            .prepare_fn = config.prepare_fn,
            .board_registry = config.board_registry,
            .initial_part = config.initial_part,
            .sdhi = config.sdhi,
        }, subs),
        .attach => try rpc_link.RpcLink.openAttach(
            gpa,
            io,
            config.attach_target orelse return error.MissingAttachTarget,
            config.bearer_token,
            config.read_only,
            subs,
        ),
    };
}
