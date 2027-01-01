//! Extensible custom-part plugin API (`ra8.board.CustomPart`, RA8EMU-1512/1517).
//!
//! External product repositories define custom PCB wiring and virtual IC models
//! against this interface without hardcoding board-specific logic inside
//! `ra8-emulator`. A custom part layers on top of a built-in base MCU (for
//! example `ra8p1`), mounts I2C/SPI/UART/GPIO/PWM/ADC/display/audio hooks onto
//! a live `Board`, ticks at every execution boundary, and emits structured
//! telemetry and unsafe-state fault reports surfaced in `session_info` and
//! `fault_report`.
const std = @import("std");

const catalog = @import("ra8_chip").core.machine.catalog;
pub const hooks = @import("custom_part_hooks.zig");
const Machine = @import("ra8_chip").core.machine.Machine;
const memory = @import("external/memory.zig");
const reset_mod = @import("ra8_chip").periph.reset;
pub const ui = @import("custom_part_ui.zig");

pub const ControlDescriptor = ui.ControlDescriptor;
pub const ControlKind = ui.ControlKind;
pub const StorageOps = ui.StorageOps;
pub const StorageSnapshot = ui.StorageSnapshot;

pub const AudioTapMeter = hooks.AudioTapMeter;
pub const CeuSample = hooks.CeuSample;
pub const HookError = hooks.HookError;
pub const I2cLine = hooks.I2cLine;
pub const MountHost = hooks.MountHost;
pub const PwmSample = hooks.PwmSample;
pub const SdhiSample = hooks.SdhiSample;
pub const SpiCsTracker = hooks.SpiCsTracker;
pub const SsieSample = hooks.SsieSample;
pub const TickHost = hooks.TickHost;
pub const UartLineBridge = hooks.UartLineBridge;

pub const max_telemetry_entries: usize = 64;
pub const max_fault_entries: usize = 32;

pub const PanelKind = enum {
    epd_gray4,
    rgb565,
    rgba8888,
    mono1,
    custom,
};

pub const PanelDims = struct {
    width: u16,
    height: u16,
    ppi: u16 = 0,
    gray_levels: u16 = 0,
    kind: PanelKind = .epd_gray4,
    name: []const u8 = "",
};

pub const TouchAction = enum {
    down,
    move,
    up,
    cancel,
};

pub const TouchPoint = struct {
    id: u8 = 0,
    action: TouchAction = .down,
    x: u16 = 0,
    y: u16 = 0,
    pressure: u8 = 255,
};

pub const DirtyRect = struct {
    x: u16 = 0,
    y: u16 = 0,
    width: u16 = 0,
    height: u16 = 0,
};

pub const FrontlightState = struct {
    cool_level: u16 = 0,
    warm_level: u16 = 0,
    max_level: u16 = 255,
    enabled: bool = false,
};

pub const DisplaySnapshot = struct {
    width: u16 = 0,
    height: u16 = 0,
    gray_levels: u16 = 0,
    format: PanelKind = .epd_gray4,
    refreshes: u32 = 0,
    refresh_gen: u64 = 0,
    dirty: DirtyRect = .{},
    frontlight: FrontlightState = .{},
};

pub const DisplayOps = struct {
    snapshotFn: ?*const fn (instance: *anyopaque) DisplaySnapshot = null,
    copyFrameFn: ?*const fn (instance: *anyopaque, dst: []u8) usize = null,
    injectTouchFn: ?*const fn (instance: *anyopaque, point: TouchPoint) bool = null,
    touchPendingFn: ?*const fn (instance: *anyopaque) bool = null,
};

pub const AudioSnapshot = struct {
    sample_rate_hz: u32 = 0,
    bit_depth: u8 = 0,
    volume_half_db: i16 = 0,
    muted: bool = true,
    route: []const u8 = "",
    amp_mode: []const u8 = "",
    filter: []const u8 = "",
    relays_safe: bool = true,
};

pub const AudioOps = struct {
    snapshotFn: ?*const fn (instance: *anyopaque) AudioSnapshot = null,
};

pub const TelemetryValue = union(enum) {
    int: i64,
    uint: u64,
    milli: i64,
    boolean: bool,
    text: []const u8,
};

pub const TelemetryEntry = struct {
    subsystem: []const u8,
    key: []const u8,
    value: TelemetryValue,
    unit: []const u8 = "",
};

pub const TelemetrySink = struct {
    entries: [max_telemetry_entries]TelemetryEntry = undefined,
    count: usize = 0,
    dropped: u32 = 0,

    pub fn emit(self: *TelemetrySink, entry: TelemetryEntry) void {
        if (self.count >= self.entries.len) {
            self.dropped +|= 1;
            return;
        }
        self.entries[self.count] = entry;
        self.count += 1;
    }

    pub fn items(self: *const TelemetrySink) []const TelemetryEntry {
        return self.entries[0..self.count];
    }

    pub fn find(self: *const TelemetrySink, subsystem: []const u8, key: []const u8) ?TelemetryEntry {
        for (self.items()) |entry| {
            if (std.mem.eql(u8, entry.subsystem, subsystem) and std.mem.eql(u8, entry.key, key)) {
                return entry;
            }
        }
        return null;
    }
};

pub const FaultSeverity = enum {
    warning,
    critical,
    fatal,
};

pub const CustomFault = struct {
    code: []const u8,
    subsystem: []const u8,
    severity: FaultSeverity = .critical,
    message: []const u8,
    timestamp_ns: u64 = 0,
    latched: bool = true,
};

pub const FaultSink = struct {
    entries: [max_fault_entries]CustomFault = undefined,
    count: usize = 0,
    dropped: u32 = 0,

    pub fn report(self: *FaultSink, fault: CustomFault) void {
        if (self.count >= self.entries.len) {
            self.dropped +|= 1;
            return;
        }
        self.entries[self.count] = fault;
        self.count += 1;
    }

    pub fn items(self: *const FaultSink) []const CustomFault {
        return self.entries[0..self.count];
    }

    pub fn hasAny(self: *const FaultSink) bool {
        return self.count > 0;
    }

    pub fn hasCritical(self: *const FaultSink) bool {
        for (self.items()) |entry| {
            if (entry.severity == .critical or entry.severity == .fatal) return true;
        }
        return false;
    }
};

pub const VTable = struct {
    mountFn: *const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, host: *MountHost) anyerror!*anyopaque,
    unmountFn: ?*const fn (instance: *anyopaque, allocator: std.mem.Allocator) void = null,
    tickFn: ?*const fn (instance: *anyopaque, host: *TickHost) void = null,
    display: DisplayOps = .{},
    audio: AudioOps = .{},
    storage: StorageOps = .{},
    telemetryFn: ?*const fn (instance: *anyopaque, sink: *TelemetrySink) void = null,
    faultReportFn: ?*const fn (instance: *anyopaque, sink: *FaultSink) void = null,
    controlFn: ?*const fn (
        instance: *anyopaque,
        command: []const u8,
        arg: []const u8,
        out_buf: []u8,
    ) anyerror![]const u8 = null,
    /// Optional next virtual deadline (ns) when `tickFn` must be called.
    /// Returning `null` marks the plugin idle until bus activity; omitting this
    /// hook keeps `quietUntilDue` conservative (`false`) so `WFI` never skips ticks.
    nextDueNsFn: ?*const fn (instance: *const anyopaque, now_ns: u64) ?u64 = null,
    resetFn: ?*const fn (instance: *anyopaque, source: reset_mod.Source) void = null,
    saveSnapshotFn: ?*const fn (instance: *anyopaque, writer: *std.Io.Writer) anyerror!void = null,
    loadSnapshotFn: ?*const fn (instance: *anyopaque, bytes: []const u8) anyerror!void = null,
};

pub const CustomPart = struct {
    name: []const u8,
    aliases: []const []const u8 = &.{},
    label: []const u8,
    description: []const u8 = "",
    base_mcu: []const u8 = "ra8p1",
    panel_dims: ?PanelDims = null,
    external_memory: ?memory.Config = null,
    controls: []const ControlDescriptor = &.{},
    /// Opt-in marker for stateless plugins that intentionally omit snapshot hooks.
    stateless_snapshot: bool = false,
    context: ?*anyopaque = null,
    vtable: *const VTable,

    pub fn resolveBaseMachine(self: *const CustomPart) ?*const Machine {
        return catalog.find(self.base_mcu);
    }

    pub fn matchesName(self: *const CustomPart, query: []const u8) bool {
        if (std.mem.eql(u8, self.name, query)) return true;
        for (self.aliases) |alias| {
            if (std.mem.eql(u8, alias, query)) return true;
        }
        return false;
    }
};

pub const Mounted = struct {
    spec: *const CustomPart,
    allocator: std.mem.Allocator,
    instance: ?*anyopaque = null,

    pub fn init(allocator: std.mem.Allocator, spec: *const CustomPart) Mounted {
        return .{ .spec = spec, .allocator = allocator };
    }

    pub fn isMounted(self: *const Mounted) bool {
        return self.instance != null;
    }

    pub fn mount(self: *Mounted, host: *MountHost) !void {
        if (self.instance != null) return;
        self.instance = try self.spec.vtable.mountFn(self.spec.context, self.allocator, host);
    }

    pub fn unmount(self: *Mounted) void {
        const inst = self.instance orelse return;
        self.instance = null;
        if (self.spec.vtable.unmountFn) |f| f(inst, self.allocator);
    }

    pub fn tick(self: *Mounted, host: *TickHost) void {
        const inst = self.instance orelse return;
        if (self.spec.vtable.tickFn) |f| f(inst, host);
    }

    pub fn displaySnapshot(self: *const Mounted) ?DisplaySnapshot {
        const inst = self.instance orelse return null;
        const f = self.spec.vtable.display.snapshotFn orelse return null;
        return f(inst);
    }

    pub fn copyDisplayFrame(self: *const Mounted, dst: []u8) usize {
        const inst = self.instance orelse return 0;
        const f = self.spec.vtable.display.copyFrameFn orelse return 0;
        return f(inst, dst);
    }

    pub fn injectTouch(self: *const Mounted, point: TouchPoint) bool {
        const inst = self.instance orelse return false;
        const f = self.spec.vtable.display.injectTouchFn orelse return false;
        return f(inst, point);
    }

    pub fn touchPending(self: *const Mounted) bool {
        const inst = self.instance orelse return false;
        const f = self.spec.vtable.display.touchPendingFn orelse return false;
        return f(inst);
    }

    pub fn storageSnapshot(self: *const Mounted) ?StorageSnapshot {
        const inst = self.instance orelse return null;
        const f = self.spec.vtable.storage.snapshotFn orelse return null;
        return f(inst);
    }

    pub fn audioSnapshot(self: *const Mounted) ?AudioSnapshot {
        const inst = self.instance orelse return null;
        const f = self.spec.vtable.audio.snapshotFn orelse return null;
        return f(inst);
    }

    pub fn collectTelemetry(self: *const Mounted) TelemetrySink {
        var sink: TelemetrySink = .{};
        const inst = self.instance orelse return sink;
        if (self.spec.vtable.telemetryFn) |f| f(inst, &sink);
        return sink;
    }

    pub fn collectFaults(self: *const Mounted) FaultSink {
        var sink: FaultSink = .{};
        const inst = self.instance orelse return sink;
        if (self.spec.vtable.faultReportFn) |f| f(inst, &sink);
        return sink;
    }

    pub fn control(
        self: *const Mounted,
        command: []const u8,
        arg: []const u8,
        out_buf: []u8,
    ) anyerror![]const u8 {
        const inst = self.instance orelse return error.NotMounted;
        const f = self.spec.vtable.controlFn orelse return error.UnsupportedControl;
        return f(inst, command, arg, out_buf);
    }

    pub fn nextDueNs(self: *const Mounted, now_ns: u64) ?u64 {
        const inst = self.instance orelse return null;
        const f = self.spec.vtable.nextDueNsFn orelse return null;
        return f(inst, now_ns);
    }

    pub fn reset(self: *Mounted, source: reset_mod.Source) void {
        const inst = self.instance orelse return;
        if (self.spec.vtable.resetFn) |f| f(inst, source);
    }

    pub fn hasSnapshotHooks(self: *const Mounted) bool {
        return self.spec.vtable.saveSnapshotFn != null and self.spec.vtable.loadSnapshotFn != null;
    }

    pub fn hasPartialSnapshotHooks(self: *const Mounted) bool {
        return (self.spec.vtable.saveSnapshotFn != null) != (self.spec.vtable.loadSnapshotFn != null);
    }

    pub fn saveSnapshot(self: *const Mounted, writer: *std.Io.Writer) anyerror!void {
        const inst = self.instance orelse return error.NotMounted;
        const f = self.spec.vtable.saveSnapshotFn orelse return error.UnsupportedSnapshot;
        return f(inst, writer);
    }

    pub fn loadSnapshot(self: *Mounted, bytes: []const u8) anyerror!void {
        const inst = self.instance orelse return error.NotMounted;
        const f = self.spec.vtable.loadSnapshotFn orelse return error.UnsupportedSnapshot;
        return f(inst, bytes);
    }
};

test "CustomPart resolves base MCU and matches canonical name or alias" {
    const Dummy = struct {
        fn mount(_: ?*anyopaque, _: std.mem.Allocator, _: *MountHost) anyerror!*anyopaque {
            return @ptrFromInt(0x1000);
        }
    };
    const vtable: VTable = .{ .mountFn = Dummy.mount };
    const spec: CustomPart = .{
        .name = "custom-board",
        .aliases = &.{"cb-v1"},
        .label = "Custom Board",
        .base_mcu = "ra8p1",
        .panel_dims = .{ .width = 1072, .height = 1448, .ppi = 300, .gray_levels = 16 },
        .vtable = &vtable,
    };
    try std.testing.expectEqual(&catalog.ra8p1, spec.resolveBaseMachine().?);
    try std.testing.expect(spec.matchesName("custom-board"));
    try std.testing.expect(spec.matchesName("cb-v1"));
    try std.testing.expect(!spec.matchesName("ra8p1"));
}

test "TelemetrySink and FaultSink enforce bounds and surface critical faults" {
    var telemetry: TelemetrySink = .{};
    for (0..max_telemetry_entries + 3) |i| {
        telemetry.emit(.{ .subsystem = "power", .key = "k", .value = .{ .uint = i } });
    }
    try std.testing.expectEqual(max_telemetry_entries, telemetry.items().len);
    try std.testing.expectEqual(@as(u32, 3), telemetry.dropped);

    var faults: FaultSink = .{};
    try std.testing.expect(!faults.hasAny());
    try std.testing.expect(!faults.hasCritical());
    faults.report(.{
        .code = "RELAY_HOT_SWITCH",
        .subsystem = "audio",
        .severity = .critical,
        .message = "relay switched while unmuted",
    });
    try std.testing.expect(faults.hasAny());
    try std.testing.expect(faults.hasCritical());
}
