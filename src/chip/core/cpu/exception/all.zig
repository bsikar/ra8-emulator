//! The Zig core's exception model (RA8EMU-18).
pub const active = @import("active.zig");
pub const bus_fault = @import("bus_fault.zig");
pub const callee = @import("callee.zig");
pub const debug_event = @import("debug_event.zig");
pub const dispatch = @import("dispatch.zig");
pub const entry = @import("entry.zig");
pub const exc_return = @import("exc_return.zig");
pub const fault = @import("fault.zig");
pub const fnc_return = @import("fnc_return.zig");
pub const fp = @import("fp/fp.zig");
pub const frame = @import("frame.zig");
pub const latency = @import("latency.zig");
pub const lazy_fault = @import("lazy_fault.zig");
pub const mem_manage = @import("mem_manage.zig");
pub const nvic_source = @import("nvic_source.zig");
pub const quiet_source = @import("quiet_source.zig");
pub const ret = @import("ret.zig");
pub const secure = @import("secure.zig");
pub const sleep = @import("sleep.zig");
pub const source = @import("source.zig");
pub const stack_fault = @import("stack_fault.zig");
pub const target = @import("target.zig");

test {
    _ = active;
    _ = bus_fault;
    _ = callee;
    _ = debug_event;
    _ = dispatch;
    _ = entry;
    _ = exc_return;
    _ = fault;
    _ = fnc_return;
    _ = frame;
    _ = latency;
    _ = lazy_fault;
    _ = mem_manage;
    _ = nvic_source;
    _ = quiet_source;
    _ = ret;
    _ = secure;
    _ = sleep;
    _ = source;
    _ = stack_fault;
    _ = target;
}
