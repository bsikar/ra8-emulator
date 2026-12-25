//! Hybrid MCP prompt registry: `@embedFile` compiled defaults with optional
//! pre-opened `--prompts-dir <dir>` live override (RFC 0001 Rev 2 section 5.4).
const assets = @import("mcp_prompts_assets");
const mcp = @import("mcp");
const std = @import("std");

const max_override_bytes: usize = 64 * 1024;

pub const Playbook = struct {
    name: []const u8,
    filename: []const u8,
    description: []const u8,
    embedded: []const u8,
    args: []const mcp.protocol.PromptArgument,
};

const hardfault_args = [_]mcp.protocol.PromptArgument{
    .{ .name = "core", .description = "Target core (cpu0 or cpu1)", .required = false },
};
const deadlock_args = [_]mcp.protocol.PromptArgument{
    .{ .name = "window_ms", .description = "Trace capture window in ms", .required = false },
};
const mpu_args = [_]mcp.protocol.PromptArgument{
    .{ .name = "module_name", .description = "TXM module name", .required = false },
};
const bisect_args = [_]mcp.protocol.PromptArgument{
    .{ .name = "good_elf", .description = "Baseline ELF relative path", .required = true },
    .{ .name = "bad_elf", .description = "Candidate regressing ELF path", .required = true },
};
const ui_args = [_]mcp.protocol.PromptArgument{
    .{ .name = "inputs", .description = "Input script description", .required = false },
};
const fault_args = [_]mcp.protocol.PromptArgument{
    .{ .name = "fault_spec", .description = "Fault spec (MODEL@ENDPOINT=MODE)", .required = true },
};

pub const playbooks = [_]Playbook{
    .{
        .name = "triage_hardfault",
        .filename = "triage_hardfault.md",
        .description = "Inspect CFSR/HFSR/BFAR/MMFAR, backtrace, and reverse-bisect root fault",
        .embedded = assets.triage_hardfault,
        .args = &hardfault_args,
    },
    .{
        .name = "debug_dual_core_deadlock",
        .filename = "debug_dual_core_deadlock.md",
        .description = "Analyze CPU0/CPU1 IPC mailbox deadlock and timeline summary",
        .embedded = assets.debug_dual_core_deadlock,
        .args = &deadlock_args,
    },
    .{
        .name = "investigate_mpu_module_fault",
        .filename = "investigate_mpu_module_fault.md",
        .description = "Inspect TXM bounds/MPU and seek to module_faulted",
        .embedded = assets.investigate_mpu_module_fault,
        .args = &mpu_args,
    },
    .{
        .name = "bisect_firmware_regression",
        .filename = "bisect_firmware_regression.md",
        .description = "Run regression_compare and history_diff at first diverging checkpoint",
        .embedded = assets.bisect_firmware_regression,
        .args = &bisect_args,
    },
    .{
        .name = "verify_display_ui_flow",
        .filename = "verify_display_ui_flow.md",
        .description = "Inject touch/button inputs and inspect ra8://display/frame.png",
        .embedded = assets.verify_display_ui_flow,
        .args = &ui_args,
    },
    .{
        .name = "fault_injection_resilience_test",
        .filename = "fault_injection_resilience_test.md",
        .description = "Run non-destructive peripheral fault probe via speculate_probe",
        .embedded = assets.fault_injection_resilience_test,
        .args = &fault_args,
    },
};

/// Pre-opened prompt directory store safe under Landlock confinement.
pub const PromptStore = struct {
    prompts_dir: ?[]const u8 = null,
    dir: ?std.Io.Dir = null,
    io: ?std.Io = null,

    /// Opens `--prompts-dir` eagerly before OS confinement (`applyOsConfinement`).
    pub fn open(io: std.Io, prompts_dir: ?[]const u8) PromptStore {
        const path = prompts_dir orelse return .{};
        const dir = std.Io.Dir.cwd().openDir(io, path, .{ .follow_symlinks = false }) catch |err| {
            std.log.warn("mcp: cannot open --prompts-dir '{s}': {s}", .{ path, @errorName(err) });
            return .{ .prompts_dir = path };
        };
        return .{ .prompts_dir = path, .dir = dir, .io = io };
    }

    pub fn close(self: *PromptStore) void {
        if (self.dir) |*d| {
            if (self.io) |io| d.close(io);
        }
        self.dir = null;
    }

    pub fn loadTemplate(self: *const PromptStore, arena: std.mem.Allocator, io: std.Io, pb: Playbook) []const u8 {
        const dir = self.dir orelse return pb.embedded;
        var file = dir.openFile(io, pb.filename, .{
            .mode = .read_only,
            .follow_symlinks = false,
        }) catch return pb.embedded;
        defer file.close(io);
        const st = file.stat(io) catch return pb.embedded;
        if (st.kind != .file or st.size == 0 or st.size > max_override_bytes) return pb.embedded;
        const buf = arena.alloc(u8, @intCast(st.size)) catch return pb.embedded;
        var rbuf: [2048]u8 = undefined;
        var r = file.reader(io, &rbuf);
        r.interface.readSliceAll(buf) catch return pb.embedded;
        return buf;
    }
};

fn renderTemplate(
    arena: std.mem.Allocator,
    template: []const u8,
    args_opt: ?std.json.ObjectMap,
    pb: Playbook,
) ![]u8 {
    var current = try arena.dupe(u8, template);
    for (pb.args) |spec| {
        const val = lookupArg(args_opt, spec.name) orelse defaultFor(spec.name);
        if (spec.required == true and lookupArg(args_opt, spec.name) == null) {
            return error.InvalidParams;
        }
        const token = try std.fmt.allocPrint(arena, "{{{{{s}}}}}", .{spec.name});
        current = try std.mem.replaceOwned(u8, arena, current, token, val);
    }
    return current;
}

fn lookupArg(args_opt: ?std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const map = args_opt orelse return null;
    const v = map.get(name) orelse return null;
    return if (v == .string) v.string else null;
}

fn defaultFor(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "core")) return "cpu0";
    if (std.mem.eql(u8, name, "window_ms")) return "100";
    if (std.mem.eql(u8, name, "module_name")) return "default";
    if (std.mem.eql(u8, name, "inputs")) return "none";
    return "";
}

/// Registers each playbook with its own comptime handler so `prompts/get` dispatches exact playbook.
pub fn registerTypedPrompts(store: *PromptStore, router: *mcp.Router) !void {
    inline for (playbooks) |pb| {
        const Handler = struct {
            fn call(
                raw_ud: ?*anyopaque,
                ctx: *mcp.RequestContext,
                args_opt: ?std.json.ObjectMap,
            ) anyerror!mcp.protocol.GetPromptResult {
                const s: *const PromptStore = @ptrCast(@alignCast(raw_ud.?));
                const tmpl = s.loadTemplate(ctx.arena, ctx.io, pb);
                const rendered = try renderTemplate(ctx.arena, tmpl, args_opt, pb);
                const msgs = try ctx.arena.alloc(mcp.protocol.PromptMessage, 1);
                msgs[0] = .{
                    .role = .user,
                    .content = .{ .text = .{ .text = rendered } },
                };
                return .{ .description = pb.description, .messages = msgs };
            }
        };
        try router.addPrompt(.{
            .name = pb.name,
            .description = pb.description,
            .arguments = pb.args,
        }, store, Handler.call);
    }
}

test "embedded playbooks render with defaults and pre-opened --prompts-dir override" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    try std.testing.expectEqual(@as(usize, 6), playbooks.len);
    const store: PromptStore = .{};
    const tmpl = store.loadTemplate(arena.allocator(), io, playbooks[0]);
    const out = try renderTemplate(arena.allocator(), tmpl, null, playbooks[0]);
    try std.testing.expect(std.mem.indexOf(u8, out, "cpu0") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "ra8_inspect_core") != null);
}
