//! Session RPC messages carried by the shared RA8 wire protocol (RA8EMU-194).
const std = @import("std");

const rpc = @import("ra8_rpc_wire");
const set_var_wire = @import("set_var_wire.zig");

pub const protocol_version: u16 = 1;
/// Bit 0: LCD dirty rectangles. Bit 1: plug, unplug and fault methods.
/// Bit 2: advance. Bit 3: snapshot and restore. Bit 6: stack. Bit 7: rtc.
/// Bit 8: input. Bit 9: backtrace. Bit 10: periph. Bit 11: folded.
/// Bit 12: break by name. Bit 13: board parts.
/// Bit 14: the locals_at op (RA8EMU-1187), locals at a chosen frame.
/// Bit 15: the transport topic and advance_async (RA8EMU-1196, slice 14):
/// host answers advance_async by queueing and reports on transport topic.
/// Bit 19: debugger write undo and clean image reset.
/// Bit 22: bounded annotated disassembly, shared with CLI/embedding views.
pub const capabilities: u32 = 0x0048_7FFF;
pub const recovery_cap: u32 = 1 << 19;
/// Capability bit 15, the transport topic (ORed in when frame loop pumps).
pub const lifecycle_cap: u32 = 1 << 23;
pub const observer_cap: u32 = 1 << 26;
pub const transport_cap: u32 = 0x0000_8000;
pub const max_payload = 1_048_576;

pub const app_codes = struct {
    pub const refused: u16 = 0x0100;
    pub const no_core: u16 = 0x0101;
    pub const too_long: u16 = 0x0102;
    pub const history: u16 = 0x0103;
    pub const no_session: u16 = 0x0104;
    pub const err_read_only: u16 = 0x0105;
};

pub const Method = @import("method.zig").Method;

pub const Topic = enum(u16) {
    stop = 0x0100,
    uart = 0x0101,
    speed = 0x0102,
    lcd_dirty = 0x0103,
    trace = 0x0104,
    session = 0x0105,
    transport = 0x0106,
};
pub const Core = enum(u8) { cpu0, cpu1 };
pub const Register = @import("register.zig").Register;

pub const RunMode = enum(u8) { run, cont, step, next, finish };
pub const StopReason = enum(u8) {
    stepped,
    breakpoint,
    watchpoint,
    halt_requested,
    unit_break,
    unit_watch,
    count,
    core_fault,
    replay_failed,
};
pub const Access = enum(u8) { read, write, access };
pub const EventKind = enum(u8) {
    loaded,
    paused,
    stopped,
    register_written,
    memory_written,
    breakpoint_set,
    breakpoint_cleared,
    watchpoint_set,
    watchpoint_cleared,
    speed_changed,
    input_scheduled,
    fault_set,
    fault_cleared,
    plugged,
    unplugged,
    led_changed,
    module_loaded,
    module_unloaded,
    module_faulted,
    rtos_switch,
    rtos_idle,
    isr_enter,
    isr_leave,
    rewound,
};

pub const Load = struct {
    core: Core,
    image: []const u8,
    pub const max_len = .{ .image = max_payload };
};

/// The chunked load protocol (RA8EMU-1174): an image larger than one
/// payload streams in ordered chunks and commits with load_end; small
/// images keep the single Load wire format above.
pub const LoadBegin = struct { core: Core, total_len: u64, checksum: u32 };
pub const LoadChunk = struct {
    core: Core,
    offset: u64,
    bytes: []const u8,
    pub const max_len = .{ .bytes = max_payload };
};
pub const Run = struct { core: Core, mode: RunMode, budget: u64 };
pub const CoreOnly = struct { core: Core };
pub const CoreFrame = struct { core: Core, frame: u32 };
pub const SetSpeed = struct { core: Core, milli: u64 };
pub const ReadRegister = struct { core: Core, register: Register };
pub const WriteRegister = struct { core: Core, register: Register, value: u32 };
pub const ReadMemory = struct { core: Core, address: u32, length: u32 };
pub const Memory = struct {
    bytes: []const u8,
    pub const max_len = .{ .bytes = max_payload };
};
pub const WriteMemory = struct {
    core: Core,
    address: u32,
    bytes: []const u8,
    pub const max_len = .{ .bytes = max_payload };
};
pub const Point = struct { core: Core, address: u32 };
pub const PointId = struct { core: Core, id: u32 };
/// `break NAME`, resolved against the module table and then the image
/// (RA8EMU-1141); unknown names wait for their module to load.
pub const NamedBreak = struct {
    core: Core,
    name: []const u8,
    pub const max_len = .{ .name = 256 };
};
/// Where a named break landed: placed at `address`, or waiting with an id
/// from the table's pending numbering.
pub const NamedPoint = struct { id: u32, address: u32, deferred: u8 };
pub const Watch = struct { core: Core, first: u32, last: u32, access: Access };
/// Subscribing one core to one topic. For lcd_dirty, `rate` is the frames
/// per second the client wants (RA8EMU-822); zero is every frame.
pub const Subscription = struct { core: Core, topic: Topic, rate: u16 = 0 };
pub const Now = struct { core: Core };
pub const RunBudget = struct { core: Core, instructions: u64 };
pub const U64 = struct { value: u64 };
pub const U32 = struct { value: u32 };
pub const Bool = struct { value: u8 };
pub const Ack = struct { accepted: u8 };
/// `advance_async` accepted a long advance: the job is queued on the
/// transport and the completion arrives on the transport topic (slice 14).
pub const AdvanceQueued = struct { core: Core, from_ns: u64, target_ns: u64 };
/// A `seek` request (slice 17): the target as text in the design's own
/// language (section 2), validated by the queue door on the server.
pub const Seek = struct {
    target: []const u8,
    pub const max_len = .{ .target = 256 };
};
/// One transport report on the transport topic: the plane's state, and
/// when `finished` is 1 the advance the client asked `advance_async` for,
/// stopped where it got to. `phase` matches the transport's Phase order.
pub const TransportEvent = struct {
    epoch: u64,
    phase: u8,
    target_ns: u64,
    reached_ns: u64,
    slices: u64,
    finished: u8,
    core: Core,
    from_ns: u64,
    to_ns: u64,
    reason: StopReason,
    address: u32,
};
/// Run `core` until board time has moved `ns` virtual nanoseconds.
pub const Advance = struct { core: Core, ns: u64 };
/// Where an advance began and ended in virtual time, and how it stopped.
pub const Advanced = struct { core: Core, from_ns: u64, to_ns: u64, reason: StopReason, address: u32 };
/// A run file on the serving host, for snapshot and restore (RA8EMU-768).
pub const StatePath = struct {
    path: []const u8,
    pub const max_len = .{ .path = 4096 };
};
pub const Stopped = struct { core: Core, reason: StopReason, address: u32, detail: u32 };
pub const Uart = struct {
    core: Core,
    channel: u8,
    /// Board time when the run's last byte was written.
    virtual_ns: u64,
    bytes: []const u8,
    pub const max_len = .{ .bytes = 4096 };
};
pub const DirtyRect = struct {
    core: Core,
    x: u16,
    y: u16,
    width: u16,
    height: u16,
    virtual_ns: u64,
    pixels: []const u8,
    pub const max_len = .{ .pixels = 262144 };
};
/// A part spec in the CLI's own syntax: `MODEL@ENDPOINT` for plug,
/// `ENDPOINT` for unplug and clear_fault, `MODEL@ENDPOINT=MODE` for set_fault.
pub const PartSpec = struct {
    core: Core,
    text: []const u8,
    pub const max_len = .{ .text = 256 };
};
/// The fitted parts, one `MODEL@ENDPOINT` line each (RA8EMU-791).
pub const PartList = struct {
    text: []const u8,
    pub const max_len = .{ .text = 4096 };
};
/// The served board's front-panel parts (RA8EMU-1151): LED labels one per
/// line in the chip's led_changed order with one lamp colour per LED as 2
/// little-endian RGB565 bytes, switch labels one per line in the board's
/// switch order, and the panel profile the pre-frame slot fits (or no
/// panel). The GUI reads the board only through this, so the pane and the
/// CLI see the same parts.
pub const BoardParts = struct {
    /// The panel profile's stem; empty for no panel.
    panel: []const u8,
    panel_width: u32,
    panel_height: u32,
    led_names: []const u8,
    led_colors: []const u8,
    switch_names: []const u8,
    pub const max_len = .{ .panel = 64, .led_names = 256, .led_colors = 32, .switch_names = 256 };
};
pub const CameraSource = struct {
    text: []const u8,
    allow_webcam: u8 = 0,
    pub const max_len = .{ .text = 512 };
};
pub const MapAsk = struct { core: Core, json: u8 = 0 };
pub const MapText = struct {
    text: []const u8,
    pub const max_len = .{ .text = 65536 };
};
pub const PeriphAsk = struct {
    core: Core,
    json: u8 = 0,
    block: []const u8,
    pub const max_len = .{ .block = 32 };
};
/// The block list or one block's registers.
pub const PeriphText = struct {
    text: []const u8,
    pub const max_len = .{ .text = 65536 };
};
/// `thread` in a FoldedAsk that takes every thread.
pub const all_threads: u32 = 0xFFFF_FFFF;
/// A core's sampled call stacks folded over the virtual-time window
/// [from_ns, to_ns), for one thread or all of them (RA8EMU-833).
pub const FoldedAsk = struct {
    core: Core,
    thread: u32 = all_threads,
    from_ns: u64 = 0,
    to_ns: u64 = 0xFFFF_FFFF_FFFF_FFFF,
};
/// One `frames;... count` row per distinct stack, as --profile-folded.
pub const FoldedText = struct {
    text: []const u8,
    pub const max_len = .{ .text = 65536 };
};
pub const ProfileToggleAsk = struct { enabled: u8, every: u32 = 1000 };
/// A core's stack pointers, the lowest MSP and PSP since reset, and the
/// main stack reservation its image names (RA8EMU-816). With `has_stack`
/// 0 the image names none, and `base`, `size` and `overflow` are 0.
pub const StackReport = struct {
    core: Core,
    msp: u32,
    psp: u32,
    low_msp: u32,
    low_psp: u32,
    has_stack: u8,
    base: u32,
    size: u32,
    overflow: u32,
};
pub const Backtrace = @import("backtrace_wire.zig").Backtrace;
pub const backtrace_bytes = @import("backtrace_wire.zig").backtrace_bytes;
pub const backtrace_frames = @import("backtrace_wire.zig").backtrace_frames;
pub const frame_bytes = @import("backtrace_wire.zig").frame_bytes;
pub const frame_file_cap = @import("backtrace_wire.zig").frame_file_cap;
pub const frame_name_cap = @import("backtrace_wire.zig").frame_name_cap;
pub const StackFrame = @import("backtrace_wire.zig").StackFrame;

/// The source place of a core's pc (RA8EMU-1125): the file and line the pc
/// belongs to, looked up in the image's .debug_line. `found` is 0 and the
/// path empty when there is no image or the line table does not cover the
/// pc; the leaf reads the file's rows itself.
pub const SourceLine = struct {
    found: u8,
    /// The pc the answer is for, 0 when `found` is 0.
    pc: u32,
    line: u32,
    path: []const u8,
    pub const max_len = .{ .path = source_path_cap };
};
/// Characters of the answered source path.
pub const source_path_cap = 256;
pub const locals_wire_types = @import("locals_wire.zig");

pub const Locals = locals_wire_types.Locals;
pub const LocalRow = locals_wire_types.LocalRow;
pub const where_kinds = locals_wire_types.where_kinds;
pub const locals_rows = locals_wire_types.locals_rows;
pub const local_name_cap = locals_wire_types.local_name_cap;
pub const local_type_cap = locals_wire_types.local_type_cap;
pub const local_row_bytes = locals_wire_types.local_row_bytes;
pub const locals_bytes = locals_wire_types.locals_bytes;
/// The board's RTC calendar (RA8EMU-809). With `valid` 0 the counters hold
/// no date and every date field is 0; `running` is RCR2.START.
pub const RtcReport = struct {
    running: u8,
    valid: u8,
    year: u16,
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,
};
/// One host input event for the board's input script (RA8EMU-810). A tap
/// uses x and y; a swipe goes from x, y to to_x, to_y over duration_ns; a
/// long press holds x, y for duration_ns; a button presses `button` (0 is
/// SW1, 1 is SW2) and the script releases it.
pub const InputKind = enum(u8) { tap, swipe, longpress, button };
pub const ScheduleInput = struct {
    core: Core,
    at_ns: u64,
    kind: InputKind,
    x: u16 = 0,
    y: u16 = 0,
    to_x: u16 = 0,
    to_y: u16 = 0,
    duration_ns: u64 = 0,
    button: u8 = 0,
};
pub const SessionEvent = struct { core: Core, kind: EventKind, address: u32 };
pub const Trace = @import("trace_wire.zig").Trace;
pub const TraceEvent = @import("trace_wire.zig").TraceEvent;

pub const branch_wire = @import("branch_wire.zig");

pub const BranchItem = branch_wire.BranchItem;
pub const BranchList = branch_wire.BranchList;
pub const BranchSwitch = branch_wire.BranchSwitch;
pub const BranchDelete = branch_wire.BranchDelete;
pub const BranchConfirmFork = branch_wire.BranchConfirmFork;
pub const BranchCancelFork = branch_wire.BranchCancelFork;
pub const ForkStatus = branch_wire.ForkStatus;
pub const nav_wire = @import("nav_wire.zig");

pub const Direction = nav_wire.Direction;
pub const PlayArgs = nav_wire.PlayArgs;
pub const NavQueryKind = nav_wire.NavQueryKind;
pub const NavQueryArgs = nav_wire.NavQueryArgs;
pub const NavQueryResult = nav_wire.NavQueryResult;
pub const MarkerSetArgs = nav_wire.MarkerSetArgs;
pub const BookmarkSetArgs = nav_wire.BookmarkSetArgs;
pub const FrameStatusResult = nav_wire.FrameStatusResult;
pub const cores_wire = @import("cores_wire.zig");
pub const diff_wire = @import("diff_wire.zig");
pub const metrics_wire = @import("metrics_wire.zig");
pub const rewind_viewport_wire = @import("rewind_viewport_wire.zig");

pub const RewindViewportQueryArgs = rewind_viewport_wire.RewindViewportQueryArgs;
pub const RewindViewportWire = rewind_viewport_wire.RewindViewportWire;

pub const DiffWire = diff_wire.DiffWire;
pub const DiffArgs = diff_wire.DiffArgs;
pub const MetricsReport = metrics_wire.MetricsReport;
pub const CoreList = cores_wire.CoreList;
pub const disasm_wire = @import("disasm_wire.zig");

pub const DisasmAsk = disasm_wire.DisasmAsk;
pub const DisasmReply = disasm_wire.DisasmReply;
pub const DisasmRow = disasm_wire.DisasmRow;
pub const disasm_max_rows = disasm_wire.disasm_max_rows;
pub const disasm_row_bytes = disasm_wire.disasm_row_bytes;
pub const disasm_bytes = disasm_wire.disasm_bytes;
/// Calls a client can hold unanswered at once before freeing slots.
pub const pending_slots = 32;
pub const Client = rpc.Client(pending_slots, max_payload);
pub const Error = rpc.Error;
pub const encode = rpc.codec.encode;
pub const decode = rpc.codec.decode;

pub const Disassemble = @import("disasm_wire.zig").Request;
pub const Disassembly = @import("disasm_wire.zig").Reply;

// --- tests ---

const protocol = @This();

fn roundTrip(comptime T: type, value: T) !void {
    var bytes: [protocol.max_payload]u8 = undefined;
    const encoded = try protocol.encode(T, value, &bytes);
    const decoded = try protocol.decode(T, encoded);
    try std.testing.expectEqualDeep(value, decoded);
}

test "every request, result, and event message round-trips" {
    try roundTrip(protocol.Load, .{ .core = .cpu0, .image = "elf" });
    try roundTrip(protocol.Run, .{ .core = .cpu0, .mode = .next, .budget = 123 });
    try roundTrip(protocol.CoreOnly, .{ .core = .cpu1 });
    try roundTrip(protocol.SetSpeed, .{ .core = .cpu0, .milli = 2500 });
    try roundTrip(protocol.ReadRegister, .{ .core = .cpu0, .register = .pc });
    try roundTrip(protocol.WriteRegister, .{ .core = .cpu1, .register = .r3, .value = 77 });
    try roundTrip(protocol.ReadMemory, .{ .core = .cpu0, .address = 0x1000, .length = 16 });
    try roundTrip(protocol.Memory, .{ .bytes = "memory" });
    try roundTrip(protocol.WriteMemory, .{ .core = .cpu0, .address = 0x1000, .bytes = "data" });
    try roundTrip(protocol.Point, .{ .core = .cpu0, .address = 0x2000 });
    try roundTrip(protocol.Watch, .{ .core = .cpu1, .first = 1, .last = 8, .access = .write });
    try roundTrip(protocol.Subscription, .{ .core = .cpu1, .topic = .lcd_dirty });
    try roundTrip(protocol.Now, .{ .core = .cpu0 });
    try roundTrip(protocol.RunBudget, .{ .core = .cpu1, .instructions = 100 });
    try roundTrip(protocol.PointId, .{ .core = .cpu0, .id = 12 });
    try roundTrip(protocol.U64, .{ .value = 123456 });
    try roundTrip(protocol.U32, .{ .value = 456 });
    try roundTrip(protocol.Bool, .{ .value = 1 });
    try roundTrip(protocol.Ack, .{ .accepted = 1 });
    try roundTrip(protocol.Stopped, .{ .core = .cpu0, .reason = .breakpoint, .address = 0x1234, .detail = 7 });
    try roundTrip(protocol.Uart, .{ .core = .cpu1, .channel = 2, .virtual_ns = 5, .bytes = "uart" });
    try roundTrip(protocol.DirtyRect, .{
        .core = .cpu0,
        .x = 1,
        .y = 2,
        .width = 2,
        .height = 2,
        .virtual_ns = 9,
        .pixels = "gray",
    });
    try roundTrip(protocol.SessionEvent, .{ .core = .cpu1, .kind = .loaded, .address = 0x1000 });
    try roundTrip(protocol.Trace, .{ .core = .cpu1, .bytes = "trace" });
    try roundTrip(protocol.DisasmAsk, .{ .core = .cpu0, .address = 0x0200_0008, .count = 16, .use_pc = 1 });
    try roundTrip(protocol.DisasmReply, .{ .core = .cpu0, .pc = 0x0200_0008, .count = 2, .rows = "rows" });
    try roundTrip(set_var_wire.SetVarArgs, .{ .core = .cpu0, .frame = 1, .name = "g_count", .value = "-42" });
    try roundTrip(set_var_wire.SetVarReply, .{
        .status = .read_only,
        .scope = .local,
        .address = 0,
        .in_register = 0xff,
        .size = 4,
        .message = "optimized out",
    });
}

const fuzzed = .{
    protocol.Load,         protocol.Run,           protocol.CoreOnly,       protocol.SetSpeed,
    protocol.ReadRegister, protocol.WriteRegister, protocol.ReadMemory,     protocol.Memory,
    protocol.WriteMemory,  protocol.Point,         protocol.Watch,          protocol.Subscription,
    protocol.Now,          protocol.RunBudget,     protocol.PointId,        protocol.U64,
    protocol.U32,          protocol.Bool,          protocol.Ack,            protocol.Stopped,
    protocol.Uart,         protocol.DirtyRect,     protocol.SessionEvent,   protocol.Trace,
    protocol.DisasmAsk,    protocol.DisasmReply,   set_var_wire.SetVarArgs, set_var_wire.SetVarReply,
};

test "random bytes decode to an error or a value for every message, never a crash" {
    var prng = std.Random.DefaultPrng.init(0x194);
    const random = prng.random();
    var bytes: [48]u8 = undefined;
    for (0..4000) |_| {
        const len = random.uintLessThan(usize, bytes.len + 1);
        random.bytes(bytes[0..len]);
        inline for (fuzzed) |T| {
            if (protocol.decode(T, bytes[0..len])) |_| {} else |_| {}
        }
    }
}

test "every strict prefix of a valid frame body is rejected" {
    var bytes: [protocol.max_payload]u8 = undefined;
    const value: protocol.DirtyRect = .{
        .core = .cpu1,
        .x = 3,
        .y = 4,
        .width = 2,
        .height = 1,
        .virtual_ns = 77,
        .pixels = "ab",
    };
    const encoded = try protocol.encode(protocol.DirtyRect, value, &bytes);
    for (0..encoded.len) |cut| {
        try std.testing.expect(std.meta.isError(protocol.decode(protocol.DirtyRect, encoded[0..cut])));
    }
}
