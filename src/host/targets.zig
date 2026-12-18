//! Trusted host registrations, stable identity selection and connection-owned reservations.
//! The host serializes calls and retains descriptor/provider storage until removal.
const std = @import("std");

pub const Action = enum(u8) { registers, halt, step, @"resume", flash, reset, uart };
pub const Capabilities = struct {
    build: bool = false,
    flash: bool = false,
    hardware_debug: bool = false,
    emulation: bool = false,
    npu: bool = false,
    uart: bool = false,
};
pub const Descriptor = struct {
    host_id: []const u8,
    probe_id: []const u8,
    board_id: []const u8,
    probe_serial: []const u8 = "",
    board_serial: []const u8 = "",
    vendor: []const u8 = "",
    model: []const u8 = "",
    cores: []const u8 = "",
    transport: []const u8,
    connection: enum { configured, connected, disconnected } = .configured,
    /// Host name of the probe's serial console, resolved from the probe serial at scan time.
    uart: []const u8 = "",
    /// Missing physical identity requires an operator-assigned, physically verified binding.
    disambiguation: []const u8 = "",
    identity_verified: bool = false,
    managed: bool,
    operations: []const Action = &.{},
    capabilities: Capabilities = .{},
};
pub const Selection = struct {
    host_id: []const u8,
    probe_id: []const u8,
    board_id: []const u8,
    generation: u64,
    disambiguation: []const u8 = "",
};
pub const Provider = struct {
    context: *anyopaque,
    performFn: *const fn (*anyopaque, Action, []u8) anyerror![]const u8,
    /// Programs and verifies an admitted firmware ELF on the reserved target.
    flashFn: ?*const fn (*anyopaque, []const u8, []u8) anyerror![]const u8 = null,
    /// Takes ownership beyond this process (a host-wide lease) when a reservation starts.
    claimFn: ?*const fn (*anyopaque) anyerror!void = null,
    /// Gives that ownership back; called exactly once per successful claim.
    releaseFn: ?*const fn (*anyopaque) void = null,
};
/// Rescans physical or probe-host presence before a listing or a reservation.
pub const Scanner = struct {
    context: *anyopaque,
    scanFn: *const fn (*anyopaque, *Registry) void,
};
/// Managed-bench custodian hook; without one, managed targets fail closed.
pub const Custodian = struct {
    context: *anyopaque,
    authorizeFn: *const fn (*anyopaque, Descriptor, u64) anyerror!u64,
    verifyFn: ?*const fn (*anyopaque, Descriptor, u64) anyerror!void = null,
    releaseFn: *const fn (*anyopaque, Descriptor, u64) void,
};
pub const Entry = struct {
    target: Descriptor,
    generation: u64,
    provider: Provider,
    owner: ?*anyopaque = null,
    custodian_token: u64 = 0,
};
pub const Registry = struct {
    entries: [32]?Entry = @splat(null),
    generation: u64 = 0,
    scanner: ?Scanner = null,
    custodian: ?Custodian = null,

    pub fn add(self: *Registry, target: Descriptor, provider: Provider) !u64 {
        try validate(target);
        for (self.entries) |slot| if (slot) |entry| {
            if (std.mem.eql(u8, entry.target.board_id, target.board_id) or
                (std.mem.eql(u8, entry.target.host_id, target.host_id) and
                    std.mem.eql(u8, entry.target.probe_id, target.probe_id))) return error.DuplicateIdentity;
        };
        for (&self.entries) |*slot| if (slot.* == null) {
            slot.* = .{ .target = target, .generation = try self.next(), .provider = provider };
            return self.generation;
        };
        return error.InventoryFull;
    }

    /// Agent loss removes every binding and its lease. Reconnect gets fresh generations.
    pub fn disconnect(self: *Registry, host_id: []const u8) void {
        for (&self.entries) |*slot| if (slot.*) |*entry| {
            if (!std.mem.eql(u8, entry.target.host_id, host_id)) continue;
            self.drop(entry);
            slot.* = null;
        };
    }

    pub fn refresh(self: *Registry) void {
        if (self.scanner) |scanner| scanner.scanFn(scanner.context, self);
    }

    /// Records what a physical scan saw. Any change is a new generation, so a
    /// selection made before a hotplug is stale; absence also ends the lease.
    pub fn present(self: *Registry, entry: *Entry, connected: bool, uart: []const u8) !void {
        const now: @TypeOf(entry.target.connection) = if (connected) .connected else .disconnected;
        const port = if (connected) uart else "";
        if (entry.target.connection == now and std.mem.eql(u8, entry.target.uart, port)) return;
        entry.generation = try self.next();
        entry.target.connection = now;
        entry.target.uart = port;
        entry.target.identity_verified = connected;
        if (!connected) self.drop(entry);
    }

    pub fn find(self: *Registry, selection: Selection) !*Entry {
        for (&self.entries) |*slot| if (slot.*) |*entry| {
            const t = entry.target;
            if (!matches(t, selection)) continue;
            try checkSelection(entry, selection);
            return entry;
        };
        return error.StaleSelection;
    }

    pub fn reserve(self: *Registry, owner: *anyopaque, selection: Selection) !void {
        self.refresh();
        const entry = try self.find(selection);
        if (entry.target.managed and self.custodian == null) return error.CustodianUnavailable;
        if (entry.owner) |held| if (held != owner) return error.TargetBusy;
        for (self.entries) |slot| if (slot) |held| {
            if (held.owner == owner and held.generation != entry.generation) return error.AlreadyReserved;
        };
        if (entry.owner == null) try self.acquire(entry);
        entry.owner = owner;
    }

    pub fn release(self: *Registry, owner: *anyopaque) void {
        for (&self.entries) |*slot| if (slot.*) |*entry| {
            if (entry.owner == owner) self.drop(entry);
        };
    }

    pub fn perform(self: *Registry, owner: *anyopaque, selection: Selection, action: Action, out: []u8) ![]const u8 {
        const entry = try self.find(selection);
        try self.checkManaged(entry);
        if (entry.owner != owner) return error.NotReserved;
        if (std.mem.indexOfScalar(Action, entry.target.operations, action) == null) return error.Unsupported;
        const caps = entry.target.capabilities;
        const supported = switch (action) {
            .flash => caps.flash,
            .reset => caps.hardware_debug or caps.flash,
            .uart => caps.uart,
            else => caps.hardware_debug or caps.emulation,
        };
        if (!supported) return error.Unsupported;
        try self.verifyManaged(entry);
        return entry.provider.performFn(entry.provider.context, action, out) catch |err| {
            if (err != error.Unsupported) {
                entry.target.connection = .disconnected;
                self.drop(entry);
            }
            return err;
        };
    }

    pub fn flash(self: *Registry, owner: *anyopaque, selection: Selection, elf: []const u8, out: []u8) ![]const u8 {
        const entry = try self.find(selection);
        try self.checkManaged(entry);
        if (entry.owner != owner) return error.NotReserved;
        const has_flash_op = std.mem.indexOfScalar(Action, entry.target.operations, .flash) != null;
        if (!entry.target.capabilities.flash or !has_flash_op) return error.Unsupported;
        const flashFn = entry.provider.flashFn orelse return error.Unsupported;
        try self.verifyManaged(entry);
        return flashFn(entry.provider.context, elf, out) catch |err| {
            if (!isInputRejection(err)) {
                entry.target.connection = .disconnected;
                self.drop(entry);
            }
            return err;
        };
    }

    fn checkManaged(self: *const Registry, entry: *const Entry) !void {
        if (entry.target.managed and (self.custodian == null or entry.custodian_token == 0)) {
            return error.CustodianUnavailable;
        }
    }

    fn verifyManaged(self: *Registry, entry: *Entry) !void {
        if (!entry.target.managed) return;
        const custodian = self.custodian orelse return error.CustodianUnavailable;
        const verifyFn = custodian.verifyFn orelse return;
        verifyFn(custodian.context, entry.target, entry.custodian_token) catch |err| {
            self.drop(entry);
            return err;
        };
    }

    fn acquire(self: *Registry, entry: *Entry) !void {
        var token: u64 = 0;
        if (entry.target.managed) {
            const custodian = self.custodian orelse return error.CustodianUnavailable;
            token = try custodian.authorizeFn(custodian.context, entry.target, entry.generation);
            if (token == 0) return error.CustodianUnavailable;
        }
        errdefer if (token != 0) if (self.custodian) |custodian| {
            custodian.releaseFn(custodian.context, entry.target, token);
        };
        if (entry.provider.claimFn) |claim| try claim(entry.provider.context);
        entry.custodian_token = token;
    }

    fn drop(self: *Registry, entry: *Entry) void {
        if (entry.owner == null) return;
        entry.owner = null;
        if (entry.provider.releaseFn) |releaseFn| releaseFn(entry.provider.context);
        if (entry.custodian_token != 0) {
            if (self.custodian) |custodian| {
                custodian.releaseFn(custodian.context, entry.target, entry.custodian_token);
            }
            entry.custodian_token = 0;
        }
    }

    fn next(self: *Registry) !u64 {
        self.generation = std.math.add(u64, self.generation, 1) catch return error.GenerationExhausted;
        return self.generation;
    }
};

fn validate(target: Descriptor) !void {
    if (target.operations.len > @typeInfo(Action).@"enum".field_names.len) return error.InvalidCapabilities;
    if (hasDuplicateAction(target.operations)) return error.InvalidCapabilities;
    inline for (.{ "host_id", "probe_id", "board_id", "transport" }) |field| {
        const value = @field(target, field);
        if (value.len == 0 or value.len > 128) return error.InvalidIdentity;
        for (value) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and
            byte != '.' and byte != ':') return error.InvalidIdentity;
    }
    inline for (.{ "probe_serial", "board_serial", "vendor", "model", "cores", "disambiguation", "uart" }) |field| {
        if (@field(target, field).len > 128) return error.InvalidIdentity;
    }
}

fn hasDuplicateAction(actions: []const Action) bool {
    for (actions, 0..) |item, index| {
        if (std.mem.indexOfScalar(Action, actions[0..index], item) != null) return true;
    }
    return false;
}

fn matches(target: Descriptor, selection: Selection) bool {
    return std.mem.eql(u8, target.host_id, selection.host_id) and
        std.mem.eql(u8, target.probe_id, selection.probe_id) and
        std.mem.eql(u8, target.board_id, selection.board_id);
}

fn isInputRejection(err: anyerror) bool {
    return switch (err) {
        error.Unsupported,
        error.NotElf,
        error.InvalidElf,
        error.UnsupportedElfTarget,
        error.EmptyLoadImage,
        error.TooManySegments,
        error.InvalidFlashWindow,
        error.AddressOutOfRange,
        => true,
        else => false,
    };
}

fn checkSelection(entry: *const Entry, selection: Selection) !void {
    if (entry.generation != selection.generation) return error.StaleSelection;
    const target = entry.target;
    if (!target.identity_verified and (target.disambiguation.len == 0 or
        !std.mem.eql(u8, target.disambiguation, selection.disambiguation))) return error.AmbiguousIdentity;
    if (target.connection == .disconnected) return error.Disconnected;
}

const TestLog = struct {
    calls: usize = 0,
    fail: bool = false,
    pub fn perform(context: *anyopaque, _: Action, _: []u8) ![]const u8 {
        const self: *TestLog = @ptrCast(@alignCast(context));
        self.calls += 1;
        if (self.fail) return error.AgentDisconnected;
        return "{\"ok\":true}";
    }
    pub fn provider(self: *TestLog) Provider {
        return .{ .context = self, .performFn = perform };
    }
};

fn testDescriptor(board: []const u8, probe: []const u8) Descriptor {
    return .{
        .managed = false,
        .operations = &.{
            .registers,
            .halt,
            .step,
            .@"resume",
        },
        .host_id = "fixture-host",
        .probe_id = probe,
        .board_id = board,
        .transport = "rsp",
        .vendor = "fixture",
        .model = "same-model",
        .identity_verified = true,
        .capabilities = .{ .hardware_debug = true },
    };
}

fn testSelection(board: []const u8, probe: []const u8, generation: u64) Selection {
    return .{ .host_id = "fixture-host", .probe_id = probe, .board_id = board, .generation = generation };
}

test "stable selection routes only selected provider after inventory reorder" {
    var registry: Registry = .{};
    var a: TestLog = .{};
    var b: TestLog = .{};
    var owner: u8 = 0;
    _ = try registry.add(testDescriptor("board-a", "probe-a"), a.provider());
    const gen = try registry.add(testDescriptor("board-b", "probe-b"), b.provider());
    std.mem.swap(?Entry, &registry.entries[0], &registry.entries[1]);
    const selected = testSelection("board-b", "probe-b", gen);
    try registry.reserve(&owner, selected);
    _ = try registry.perform(&owner, selected, .halt, &.{});
    try std.testing.expectEqual(@as(usize, 0), a.calls);
    try std.testing.expectEqual(@as(usize, 1), b.calls);
    try std.testing.expectError(error.Unsupported, registry.perform(&owner, selected, .flash, &.{}));
    try std.testing.expectEqual(@as(usize, 1), b.calls);
}

test "competing clients cannot operate or steal a lease and disconnect releases it" {
    var registry: Registry = .{};
    var log: TestLog = .{};
    var one: u8 = 0;
    var two: u8 = 0;
    const gen = try registry.add(testDescriptor("board", "probe"), log.provider());
    const selected = testSelection("board", "probe", gen);
    try registry.reserve(&one, selected);
    try std.testing.expectError(error.TargetBusy, registry.reserve(&two, selected));
    try std.testing.expectError(error.NotReserved, registry.perform(&two, selected, .halt, &.{}));
    registry.release(&two);
    try std.testing.expectError(error.TargetBusy, registry.reserve(&two, selected));
    registry.release(&one);
    try registry.reserve(&two, selected);
}

test "agent loss and reconnect invalidate selection and clean leases" {
    var registry: Registry = .{};
    var log: TestLog = .{};
    var owner: u8 = 0;
    const gen = try registry.add(testDescriptor("board", "probe"), log.provider());
    const old = testSelection("board", "probe", gen);
    try registry.reserve(&owner, old);
    registry.disconnect("fixture-host");
    const next = try registry.add(testDescriptor("board", "probe"), log.provider());
    try std.testing.expectError(error.StaleSelection, registry.reserve(&owner, old));
    const selected = testSelection("board", "probe", next);
    try registry.reserve(&owner, selected);
    log.fail = true;
    try std.testing.expectError(error.AgentDisconnected, registry.perform(&owner, selected, .halt, &.{}));
    try std.testing.expect(registry.entries[0].?.owner == null);
    try std.testing.expectError(error.Disconnected, registry.reserve(&owner, selected));
}

test "missing identity needs explicit verified disambiguation and managed benches fail closed" {
    var registry: Registry = .{};
    var log: TestLog = .{};
    var owner: u8 = 0;
    var target = testDescriptor("board", "probe");
    target.identity_verified = false;
    target.disambiguation = "operator-binding-a";
    const gen = try registry.add(target, log.provider());
    var selected = testSelection("board", "probe", gen);
    try std.testing.expectError(error.AmbiguousIdentity, registry.reserve(&owner, selected));
    selected.disambiguation = "operator-binding-a";
    try registry.reserve(&owner, selected);
    registry.entries[0].?.target.managed = true;
    try std.testing.expectError(error.CustodianUnavailable, registry.perform(&owner, selected, .halt, &.{}));
    registry.release(&owner);
    try std.testing.expectError(error.CustodianUnavailable, registry.reserve(&owner, selected));
    try std.testing.expectEqual(@as(usize, 0), log.calls);
}

test "duplicate board or probe bindings and multiple reservations are rejected" {
    var registry: Registry = .{};
    var log: TestLog = .{};
    var owner: u8 = 0;
    const gen = try registry.add(testDescriptor("board", "probe"), log.provider());
    try std.testing.expectError(
        error.DuplicateIdentity,
        registry.add(
            testDescriptor("board", "other"),
            log.provider(),
        ),
    );
    try std.testing.expectError(
        error.DuplicateIdentity,
        registry.add(
            testDescriptor("other", "probe"),
            log.provider(),
        ),
    );
    const other = try registry.add(testDescriptor("other", "other"), log.provider());
    try registry.reserve(&owner, testSelection("board", "probe", gen));
    try std.testing.expectError(
        error.AlreadyReserved,
        registry.reserve(
            &owner,
            testSelection("other", "other", other),
        ),
    );
}

test "provider operation metadata is bounded before publication" {
    var registry: Registry = .{};
    var log: TestLog = .{};
    var target = testDescriptor("board", "probe");
    const operations: [7]Action = @splat(.registers);
    target.operations = &operations;
    try std.testing.expectError(error.InvalidCapabilities, registry.add(target, log.provider()));
}

const Hooks = struct {
    claimed: usize = 0,
    released: usize = 0,
    busy: bool = false,
    custodian_token: u64 = 10,
    custodian_released: u64 = 0,
    fn claim(ctx: *anyopaque) !void {
        const self: *Hooks = @ptrCast(@alignCast(ctx));
        if (self.busy) return error.TargetBusy;
        self.claimed += 1;
    }
    fn release(ctx: *anyopaque) void {
        const self: *Hooks = @ptrCast(@alignCast(ctx));
        self.released += 1;
    }
    fn authorize(ctx: *anyopaque, _: Descriptor, _: u64) !u64 {
        const self: *Hooks = @ptrCast(@alignCast(ctx));
        return self.custodian_token;
    }
    fn custodianRelease(ctx: *anyopaque, _: Descriptor, token: u64) void {
        const self: *Hooks = @ptrCast(@alignCast(ctx));
        self.custodian_released = token;
    }
};

test "hotplug presence bumps generation on connect unplug and UART renumbering" {
    var registry: Registry = .{};
    var hooks: Hooks = .{};
    var log: TestLog = .{};
    var owner: u8 = 0;
    var target = testDescriptor("board", "probe");
    target.connection = .disconnected;
    target.identity_verified = false;
    _ = try registry.add(target, .{
        .context = &log,
        .performFn = TestLog.perform,
        .claimFn = @ptrCast(&Hooks.claim),
        .releaseFn = @ptrCast(&Hooks.release),
    });
    registry.entries[0].?.provider = .{
        .context = &hooks,
        .performFn = struct {
            fn f(_: *anyopaque, _: Action, _: []u8) ![]const u8 {
                return "{\"ok\":true}";
            }
        }.f,
        .claimFn = Hooks.claim,
        .releaseFn = Hooks.release,
    };
    try registry.present(&registry.entries[0].?, true, "COM13");
    const first = registry.entries[0].?.generation;
    try registry.reserve(&owner, testSelection("board", "probe", first));
    try std.testing.expectEqual(@as(usize, 1), hooks.claimed);
    try registry.present(&registry.entries[0].?, true, "COM13");
    try std.testing.expectEqual(first, registry.entries[0].?.generation);
    try registry.present(&registry.entries[0].?, false, "");
    try std.testing.expectEqual(@as(usize, 1), hooks.released);
    try std.testing.expect(registry.entries[0].?.owner == null);
    try std.testing.expectError(error.StaleSelection, registry.reserve(&owner, testSelection("board", "probe", first)));
    try registry.present(&registry.entries[0].?, true, "COM14");
    const replugged = registry.entries[0].?.generation;
    try std.testing.expect(replugged > first);
    try std.testing.expectEqualStrings("COM14", registry.entries[0].?.target.uart);
}

test "custodian hook gates managed targets and releases custodian lease when claim fails" {
    var registry: Registry = .{};
    var hooks: Hooks = .{};
    var owner: u8 = 0;
    var target = testDescriptor("board", "probe");
    target.managed = true;
    const gen = try registry.add(target, .{
        .context = &hooks,
        .performFn = struct {
            fn f(_: *anyopaque, _: Action, _: []u8) ![]const u8 {
                return "{\"ok\":true}";
            }
        }.f,
        .claimFn = Hooks.claim,
        .releaseFn = Hooks.release,
    });
    const sel = testSelection("board", "probe", gen);
    try std.testing.expectError(error.CustodianUnavailable, registry.reserve(&owner, sel));
    registry.custodian = .{
        .context = &hooks,
        .authorizeFn = Hooks.authorize,
        .releaseFn = Hooks.custodianRelease,
    };
    hooks.busy = true;
    try std.testing.expectError(error.TargetBusy, registry.reserve(&owner, sel));
    try std.testing.expectEqual(@as(u64, 10), hooks.custodian_released);
    hooks.busy = false;
    hooks.custodian_token = 22;
    try registry.reserve(&owner, sel);
    _ = try registry.perform(&owner, sel, .halt, &.{});
    registry.release(&owner);
    try std.testing.expectEqual(@as(u64, 22), hooks.custodian_released);
}

const FlashMock = struct {
    flashes: usize = 0,
    mode: enum { ok, bad_elf, hw_fail } = .ok,
    fn perform(_: *anyopaque, _: Action, _: []u8) ![]const u8 {
        return "{\"ok\":true}";
    }
    fn flash(ctx: *anyopaque, elf: []const u8, out: []u8) ![]const u8 {
        const self: *FlashMock = @ptrCast(@alignCast(ctx));
        self.flashes += 1;
        return switch (self.mode) {
            .ok => std.fmt.bufPrint(out, "{{\"flashed\":true,\"bytes\":{d}}}", .{elf.len}),
            .bad_elf => error.AddressOutOfRange,
            .hw_fail => error.FlashFailed,
        };
    }
};

test "Registry.flash preserves reservation on artifact rejection and fences on hardware failure" {
    var registry: Registry = .{};
    var mock: FlashMock = .{ .mode = .bad_elf };
    var owner: u8 = 0;
    var target = testDescriptor("board-f", "probe-f");
    target.operations = &.{ .registers, .flash, .reset };
    target.capabilities = .{ .hardware_debug = true, .flash = true };
    const gen = try registry.add(target, .{
        .context = &mock,
        .performFn = FlashMock.perform,
        .flashFn = FlashMock.flash,
    });
    const sel = testSelection("board-f", "probe-f", gen);
    try registry.reserve(&owner, sel);
    var out: [128]u8 = undefined;

    // Input rejection keeps target connected and reserved.
    try std.testing.expectError(error.AddressOutOfRange, registry.flash(&owner, sel, "bad", &out));
    try std.testing.expect(registry.entries[0].?.owner == @as(*anyopaque, &owner));

    mock.mode = .ok;
    const res = try registry.flash(&owner, sel, "elfbytes", &out);
    try std.testing.expectEqualStrings("{\"flashed\":true,\"bytes\":8}", res);

    // Hardware failure fences target disconnected and releases ownership.
    mock.mode = .hw_fail;
    try std.testing.expectError(error.FlashFailed, registry.flash(&owner, sel, "elfbytes", &out));
    try std.testing.expect(registry.entries[0].?.owner == null);
    try std.testing.expectEqual(.disconnected, registry.entries[0].?.target.connection);
}

const FencingStub = struct {
    next_token: u64 = 7,
    verified_calls: usize = 0,
    reject_verify: bool = false,
    released_token: u64 = 0,
    provider_calls: usize = 0,
    flash_calls: usize = 0,

    fn authorize(ctx: *anyopaque, _: Descriptor, _: u64) anyerror!u64 {
        const self: *FencingStub = @ptrCast(@alignCast(ctx));
        return self.next_token;
    }

    fn verify(ctx: *anyopaque, _: Descriptor, token: u64) anyerror!void {
        const self: *FencingStub = @ptrCast(@alignCast(ctx));
        self.verified_calls += 1;
        if (self.reject_verify or token != self.next_token) return error.StaleLease;
    }

    fn release(ctx: *anyopaque, _: Descriptor, token: u64) void {
        const self: *FencingStub = @ptrCast(@alignCast(ctx));
        self.released_token = token;
    }

    fn perform(ctx: *anyopaque, _: Action, _: []u8) anyerror![]const u8 {
        const self: *FencingStub = @ptrCast(@alignCast(ctx));
        self.provider_calls += 1;
        return "{\"ok\":true}";
    }

    fn flash(ctx: *anyopaque, _: []const u8, _: []u8) anyerror![]const u8 {
        const self: *FencingStub = @ptrCast(@alignCast(ctx));
        self.flash_calls += 1;
        return "{\"flashed\":true}";
    }
};

test "Registry enforces custodian verifyFn before managed perform and flash" {
    var registry: Registry = .{};
    var stub: FencingStub = .{};
    var owner: u8 = 0;

    const gen = try registry.add(.{
        .host_id = "bench-star",
        .probe_id = "jlink-0",
        .board_id = "ek-ra8d2",
        .transport = "jlink-usb",
        .connection = .connected,
        .identity_verified = true,
        .managed = true,
        .operations = &.{ .registers, .flash },
        .capabilities = .{ .hardware_debug = true, .flash = true },
    }, .{
        .context = &stub,
        .performFn = FencingStub.perform,
        .flashFn = FencingStub.flash,
    });
    const sel: Selection = .{
        .host_id = "bench-star",
        .probe_id = "jlink-0",
        .board_id = "ek-ra8d2",
        .generation = gen,
    };

    registry.custodian = .{
        .context = &stub,
        .authorizeFn = FencingStub.authorize,
        .verifyFn = FencingStub.verify,
        .releaseFn = FencingStub.release,
    };
    try registry.reserve(&owner, sel);
    _ = try registry.perform(&owner, sel, .registers, &.{});
    _ = try registry.flash(&owner, sel, "elf", &.{});
    try std.testing.expectEqual(@as(usize, 2), stub.verified_calls);
    try std.testing.expectEqual(@as(usize, 1), stub.provider_calls);
    try std.testing.expectEqual(@as(usize, 1), stub.flash_calls);

    stub.reject_verify = true;
    try std.testing.expectError(error.StaleLease, registry.perform(&owner, sel, .registers, &.{}));
    try std.testing.expectEqual(@as(usize, 1), stub.provider_calls);
    try std.testing.expect(registry.entries[0].?.owner == null);
    try std.testing.expectEqual(@as(u64, 7), stub.released_token);
}
