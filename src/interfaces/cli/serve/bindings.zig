//! Rebind host services and debugger hooks onto each admitted session.
const api = @import("ra8_session").api;
const rtos_modules = @import("ra8_session").rtos_modules.debug;
const setup = @import("ra8_rpc").served_setup;

pub const Bindings = struct {
    folded: bool,
    allow_state: bool,
    read_only: bool = false,
    allow_webcam: bool = false,
    allow_host_camera: bool = true,

    pub fn prepare(context: ?*anyopaque, candidate: *setup.Served) anyerror!void {
        const self: *Bindings = @ptrCast(@alignCast(context orelse return error.NoBindings));
        debugger(candidate);
        try candidate.startWorker();
        if (self.folded) try candidate.sampleStacks(1000);
        if (!self.allow_state) candidate.context.state = null;
        candidate.context.read_only = self.read_only;
        candidate.context.camera_policy.allow_webcam = self.allow_webcam;
        candidate.context.camera_policy.allow_host_paths = self.allow_host_camera;
    }
};

pub fn debugger(source: *setup.Served) void {
    if (source.context.modules) |table| {
        table.armer = .{ .ctx = source.context.session.?, .arm = arm, .drop = drop };
    }
}

fn arm(context: *anyopaque, core: rtos_modules.Core, address: u32) anyerror!u32 {
    const session: *api.Session = @ptrCast(@alignCast(context));
    return session.setBreakpoint(core, .{ .address = address });
}

fn drop(context: *anyopaque, core: rtos_modules.Core, id: u32) anyerror!void {
    const session: *api.Session = @ptrCast(@alignCast(context));
    return session.clearBreakpoint(core, id);
}
