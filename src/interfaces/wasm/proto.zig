//! Freestanding binary RPC wire definitions for `ra8_emulator.wasm` (RA8EMU-1446).
//!
//! Opcodes, topics, register IDs, and payload layouts match
//! `src/interfaces/rpc/session/{method,register,rpc,lifecycle,cores_wire,metrics_wire}.zig`
//! byte-for-byte over the shared `ra8_rpc_wire` framing protocol (`RA8R`, v1).
const std = @import("std");

pub const ext = @import("proto_ext.zig");
pub const rpc = @import("ra8_rpc_wire");

pub const protocol_version: u16 = 1;
/// Advertised capability bits:
/// - bit 0: LCD dirty rectangles, bit 2: advance, bit 8: input
/// - bit 9: backtrace, bit 13: board_parts, bit 14: locals_at, bit 15: transport
/// - bit 19: recovery (reset_image), bit 22: disasm, bit 23: session lifecycle
pub const capabilities: u32 = 0x00C8_E305;

/// Bounded per-frame body cap for WASM linear memory (64 KiB upload chunks).
pub const max_body: usize = 65_536 + 256;
pub const max_chunk_bytes: usize = 65_536;
pub const max_memory_bytes: usize = 65_536;
pub const max_dirty_pixels: usize = 65_536;

pub const Env = rpc.Envelope(max_body);

pub const app_codes = struct {
    pub const refused: u16 = 0x0100;
    pub const no_core: u16 = 0x0101;
    pub const too_long: u16 = 0x0102;
    pub const history: u16 = 0x0103;
    pub const no_session: u16 = 0x0104;
    pub const err_read_only: u16 = 0x0105;
};

pub const Method = enum(u16) {
    load = 0x0100,
    run = 0x0101,
    pause = 0x0102,
    step = 0x0103,
    set_speed = 0x0104,
    read_register = 0x0105,
    write_register = 0x0106,
    read_memory = 0x0107,
    write_memory = 0x0108,
    set_breakpoint = 0x0109,
    clear_breakpoint = 0x010a,
    set_watchpoint = 0x010b,
    clear_watchpoint = 0x010c,
    subscribe = 0x010d,
    unsubscribe = 0x010e,
    now = 0x010f,
    interrupt = 0x0110,
    set_run_budget = 0x0111,
    remove_point = 0x0112,
    advance = 0x0117,
    input = 0x011f,
    backtrace = 0x0120,
    load_begin = 0x0124,
    load_chunk = 0x0125,
    load_end = 0x0126,
    board_parts = 0x0127,
    locals = 0x0129,
    locals_at = 0x012a,
    seek = 0x012c,
    rcont = 0x012d,
    metrics = 0x012e,
    disasm = 0x012f,
    branch_list = 0x0130,
    branch_switch = 0x0131,
    branch_delete = 0x0132,
    branch_confirm_fork = 0x0133,
    branch_cancel_fork = 0x0134,
    branch_status = 0x0135,
    console_input = 0x0136,
    reset_image = 0x013f,
    disassemble = 0x01a0,
    list_cores = 0x01a1,
    step_back = 0x01a2,
    session_status = 0x01a3,
    session_close = 0x01a4,
    session_configure = 0x01a5,
    _,
};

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
pub const RunMode = enum(u8) { run, cont, step, next, finish };
pub const Access = enum(u8) { read, write, access };
pub const InputKind = enum(u8) { tap, swipe, longpress, button };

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

pub const Register = enum(u8) {
    pc,
    sp,
    lr,
    r0,
    r1,
    r2,
    r3,
    r12,
    xpsr,
    primask,
    psp,
    r4,
    r5,
    r6,
    r7,
    r8,
    r9,
    r10,
    r11,
    msp,
    basepri,
    faultmask,
    control,
    fpscr,
    msplim,
    psplim,
    s0,
    s1,
    s2,
    s3,
    s4,
    s5,
    s6,
    s7,
    s8,
    s9,
    s10,
    s11,
    s12,
    s13,
    s14,
    s15,
    s16,
    s17,
    s18,
    s19,
    s20,
    s21,
    s22,
    s23,
    s24,
    s25,
    s26,
    s27,
    s28,
    s29,
    s30,
    s31,
    vpr,
};

pub const Empty = struct {};
pub const Ack = struct { accepted: u8 };
pub const U32 = struct { value: u32 };
pub const U64 = struct { value: u64 };
pub const CoreOnly = struct { core: Core };
pub const Now = struct { core: Core };
pub const Run = struct { core: Core, mode: RunMode, budget: u64 };
pub const SetSpeed = struct { core: Core, milli: u64 };
pub const RunBudget = struct { core: Core, instructions: u64 };
pub const ReadRegister = struct { core: Core, register: Register };
pub const WriteRegister = struct { core: Core, register: Register, value: u32 };
pub const ReadMemory = struct { core: Core, address: u32, length: u32 };
pub const Point = struct { core: Core, address: u32 };
pub const PointId = struct { core: Core, id: u32 };
pub const Watch = struct { core: Core, first: u32, last: u32, access: Access };
pub const Subscription = struct { core: Core, topic: Topic, rate: u16 = 0 };
pub const Advance = struct { core: Core, ns: u64 };
pub const Advanced = struct { core: Core, from_ns: u64, to_ns: u64, reason: StopReason, address: u32 };
pub const Stopped = struct { core: Core, reason: StopReason, address: u32, detail: u32 };
pub const SessionEvent = struct { core: Core, kind: EventKind, address: u32 };

pub const Load = struct {
    core: Core,
    image: []const u8,
    pub const max_len = .{ .image = max_chunk_bytes };
};

pub const LoadBegin = struct { core: Core, total_len: u64, checksum: u32 };

pub const LoadChunk = struct {
    core: Core,
    offset: u64,
    bytes: []const u8,
    pub const max_len = .{ .bytes = max_chunk_bytes };
};

pub const Memory = struct {
    bytes: []const u8,
    pub const max_len = .{ .bytes = max_memory_bytes };
};

pub const WriteMemory = struct {
    core: Core,
    address: u32,
    bytes: []const u8,
    pub const max_len = .{ .bytes = max_memory_bytes };
};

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

pub const ConsoleInput = struct {
    core: Core,
    bytes: []const u8,
    pub const max_len = .{ .bytes = 4096 };
};

pub const Configure = struct {
    machine: []const u8,
    profile: []const u8,
    pub const max_len = .{ .machine = 64, .profile = 65_536 };
};

pub const Status = struct {
    loaded: u8,
    machine: []const u8,
    pub const max_len = .{ .machine = 64 };
};

pub const core_item_bytes: usize = 26;
pub const core_max_items: usize = 2;
pub const core_name_cap: usize = 16;

pub const CoreList = struct {
    machine: []const u8,
    count: u8,
    bytes: []const u8,
    pub const max_len = .{ .machine = 64, .bytes = core_max_items * core_item_bytes };
};

pub const BoardParts = struct {
    panel: []const u8,
    panel_width: u32,
    panel_height: u32,
    led_names: []const u8,
    led_colors: []const u8,
    switch_names: []const u8,
    pub const max_len = .{ .panel = 64, .led_names = 256, .led_colors = 32, .switch_names = 256 };
};

pub const Uart = struct {
    core: Core,
    channel: u8,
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
    pub const max_len = .{ .pixels = max_dirty_pixels };
};

pub const MetricsReport = struct {
    host_cpu_percent: u32 = 0,
    host_rss_mb: u32 = 0,
    host_threads: u32 = 0,
    cpu0_load_percent: u8 = 0,
    cpu0_pinned: u8 = 0,
    cpu0_ram_used_bytes: u32 = 0,
    cpu0_ram_total_bytes: u32 = 0,
    cpu1_load_percent: u8 = 0,
    cpu1_pinned: u8 = 0,
    cpu1_ram_used_bytes: u32 = 0,
    cpu1_ram_total_bytes: u32 = 0,
    dma_transfers: u64 = 0,
    dma_stall_cycles: u64 = 0,
    bus_contention_cycles: u64 = 0,
    irq_count: u64 = 0,
    irq_max_latency_cycles: u64 = 0,
    irq_latency_bucket_0: u64 = 0,
    irq_latency_bucket_1: u64 = 0,
    irq_latency_bucket_2: u64 = 0,
    irq_latency_bucket_3: u64 = 0,
    irq_latency_bucket_4: u64 = 0,
    irq_latency_bucket_5: u64 = 0,
    irq_latency_bucket_6: u64 = 0,
    irq_latency_bucket_7: u64 = 0,
    npu_active_cycles: u64 = 0,
    npu_stall_cycles: u64 = 0,
    cpu0_msp_lowest_sp: u32 = 0,
    cpu0_msp_max_used_bytes: u32 = 0,
    cpu0_psp_lowest_sp: u32 = 0,
    cpu0_psp_max_used_bytes: u32 = 0,
    cpu1_msp_lowest_sp: u32 = 0,
    cpu1_msp_max_used_bytes: u32 = 0,
    cpu1_psp_lowest_sp: u32 = 0,
    cpu1_psp_max_used_bytes: u32 = 0,
};

pub fn appCode(raw: u16) rpc.Code {
    return @fromBackingInt(raw);
}

test "proto wire sizes match desktop RPC and GUI TypeScript codecs" {
    try std.testing.expectEqual(@as(usize, 10), rpc.codec.maxSize(rpc.Hello));
    try std.testing.expectEqual(@as(usize, 1), rpc.codec.maxSize(Ack));
    try std.testing.expectEqual(@as(usize, 10), rpc.codec.maxSize(Stopped));
    try std.testing.expectEqual(@as(usize, 22), rpc.codec.maxSize(Advanced));
    try std.testing.expectEqual(@as(usize, 27), rpc.codec.maxSize(ScheduleInput));
    try std.testing.expectEqual(@as(usize, 184), rpc.codec.maxSize(MetricsReport));
}
