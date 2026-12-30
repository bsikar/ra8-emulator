//! Opening the host input a `--camera-source` spec names (RA8EMU-1011): a
//! still picture, a clip, a raw pipe or a webcam. The application wraps the
//! input as the camera's frame source, so the camera never opens a host file
//! or device itself. The gradient needs no host input.
const std = @import("std");

const decoded = @import("../decoded_image.zig");
const image_file = @import("../image_file.zig");
const opener = @import("../webcam/open.zig");
const pipe_input = @import("../pipe/input.zig");
const source_spec = @import("spec.zig");
const video_file = @import("../video_file.zig");
const webcam_capture = @import("../webcam/input.zig");

/// One opened host input. `picture(when)` returns packed RGB888 for a
/// capture armed at `when` emulated ns.
pub const Input = struct {
    allocator: std.mem.Allocator,
    host: Host,
    /// The spec's argument, which the report prints after the label.
    arg: []const u8,

    pub const Host = union(enum) {
        still: *image_file.Still,
        clip: *video_file.Clip,
        pipe: *pipe_input.Pipe,
        webcam: *webcam_capture.Webcam,
    };

    pub fn picture(self: *Input, when: u64) decoded.Image {
        return switch (self.host) {
            inline else => |input| input.picture(when),
        };
    }

    /// Closes the host input and frees this.
    pub fn close(self: *Input) void {
        closeHost(self.host);
        self.allocator.destroy(self);
    }

    /// What the report calls the source.
    pub fn label(self: *const Input) []const u8 {
        return switch (self.host) {
            .still => "still image",
            .clip => "video",
            .pipe => "pipe",
            .webcam => "webcam",
        };
    }

    /// The device a webcam opened, otherwise the spec's argument.
    pub fn detail(self: *const Input) []const u8 {
        return switch (self.host) {
            .webcam => |input| input.device_path,
            else => self.arg,
        };
    }
};

/// Host policy controlling which camera sources an RPC or CLI caller may open (RA8EMU-1612).
pub const OpenPolicy = struct {
    /// When set, all host-path sources (`image:`, `video:`, `pipe:`) must resolve within this root.
    root_dir: ?[]const u8 = null,
    /// Permits opening host paths (`image:`, `video:`, `pipe:`). False on non-loopback RPC by default.
    allow_host_paths: bool = true,
    /// Permits `pipe:-` (process stdin). False for RPC callers.
    allow_stdin: bool = true,
    /// Server-side webcam consent (`--allow-webcam`). Never overridden by wire args.
    allow_webcam: bool = false,
};

/// The input `spec` names, or null for the gradient. An input that cannot
/// be read or decoded says why on stderr and refuses the run.
pub fn open(allocator: std.mem.Allocator, io: std.Io, spec: source_spec.Spec) !?*Input {
    return openWithPolicy(allocator, io, spec, .{ .allow_webcam = spec.allow_webcam });
}

/// Open `spec` while enforcing server-side `policy` (path confinement, host-path gate, webcam consent).
pub fn openWithPolicy(
    allocator: std.mem.Allocator,
    io: std.Io,
    spec: source_spec.Spec,
    policy: OpenPolicy,
) !?*Input {
    if (spec.kind == .gradient) return null;
    validateSpecPolicy(allocator, io, spec, policy) catch |err| return refuse(spec, err);
    const allow_cam = spec.allow_webcam and policy.allow_webcam;
    const host: Input.Host = switch (spec.kind) {
        .gradient => return null,
        .image => .{ .still = image_file.Still.load(allocator, io, spec.arg) catch |err| return refuse(spec, err) },
        .video => .{ .clip = video_file.Clip.load(allocator, io, spec.arg) catch |err| return refuse(spec, err) },
        .pipe => .{ .pipe = pipe_input.Pipe.load(allocator, io, spec.arg) catch |err| return refuse(spec, err) },
        .webcam => .{ .webcam = opener.open(allocator, io, spec.arg, allow_cam) catch |err| return refuse(spec, err) },
    };
    errdefer closeHost(host);
    const self = try allocator.create(Input);
    self.* = .{ .allocator = allocator, .host = host, .arg = spec.arg };
    return self;
}

pub fn validateSpecPolicy(
    allocator: std.mem.Allocator,
    io: std.Io,
    spec: source_spec.Spec,
    policy: OpenPolicy,
) !void {
    switch (spec.kind) {
        .gradient => return,
        .webcam => {
            if (!policy.allow_webcam) return error.WebcamRefused;
            return;
        },
        .image, .video, .pipe => {},
    }
    if (!policy.allow_host_paths) return error.HostPathDisallowed;
    const raw_path = try extractHostPath(spec, policy.allow_stdin) orelse return;
    if (policy.root_dir) |root| try verifyPathWithinRoot(allocator, io, raw_path, root);
}

fn extractHostPath(spec: source_spec.Spec, allow_stdin: bool) !?[]const u8 {
    return switch (spec.kind) {
        .image => spec.arg,
        .video => video_file.parseArg(spec.arg).path,
        .pipe => blk: {
            const parsed = try pipe_input.raw.parseArg(spec.arg);
            if (std.mem.eql(u8, parsed.path, "-")) {
                if (!allow_stdin) return error.HostPathDisallowed;
                break :blk null;
            }
            break :blk parsed.path;
        },
        else => null,
    };
}

fn verifyPathWithinRoot(allocator: std.mem.Allocator, io: std.Io, candidate: []const u8, root_dir: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const real_root = try cwd.realPathFileAlloc(io, root_dir, allocator);
    defer allocator.free(real_root);
    const real_target = try cwd.realPathFileAlloc(io, candidate, allocator);
    defer allocator.free(real_target);
    if (!isWithinRoot(real_target, real_root)) return error.PathOutsideRoot;
}

fn isWithinRoot(path: []const u8, root: []const u8) bool {
    if (path.len < root.len or !std.mem.startsWith(u8, path, root)) return false;
    if (path.len == root.len) return true;
    const last = root[root.len - 1];
    if (last == '/' or last == '\\') return true;
    return path[root.len] == '/' or path[root.len] == '\\';
}

fn refuse(spec: source_spec.Spec, err: anyerror) anyerror {
    std.debug.print("--camera-source {s}:{s}: {s}\n", .{ @tagName(spec.kind), spec.arg, @errorName(err) });
    return err;
}

fn closeHost(host: Input.Host) void {
    switch (host) {
        inline else => |input| input.close(),
    }
}

test "openWithPolicy enforces root confinement, host-path gate, stdin gate, and server webcam consent" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "jail");
    try tmp.dir.writeFile(io, .{ .sub_path = "jail/ok.ppm", .data = "P6\n1 1\n255\n\x01\x02\x03" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.ppm", .data = "P6\n1 1\n255\n\x04\x05\x06" });

    const jail_root = try tmp.dir.realPathFileAlloc(io, "jail", gpa);
    defer gpa.free(jail_root);
    const ok_path = try tmp.dir.realPathFileAlloc(io, "jail/ok.ppm", gpa);
    defer gpa.free(ok_path);
    const outside_path = try tmp.dir.realPathFileAlloc(io, "outside.ppm", gpa);
    defer gpa.free(outside_path);

    const confined: OpenPolicy = .{ .root_dir = jail_root, .allow_host_paths = true, .allow_stdin = false };
    const opened = (try openWithPolicy(gpa, io, .{ .kind = .image, .arg = ok_path }, confined)).?;
    opened.close();

    try std.testing.expectError(
        error.PathOutsideRoot,
        openWithPolicy(gpa, io, .{ .kind = .image, .arg = outside_path }, confined),
    );
    try std.testing.expectError(
        error.HostPathDisallowed,
        openWithPolicy(gpa, io, .{ .kind = .pipe, .arg = "-,2x1,rgb24" }, confined),
    );
    try std.testing.expectError(
        error.HostPathDisallowed,
        openWithPolicy(gpa, io, .{ .kind = .image, .arg = ok_path }, .{ .allow_host_paths = false }),
    );
    try std.testing.expectError(
        error.WebcamRefused,
        openWithPolicy(gpa, io, .{ .kind = .webcam, .arg = "", .allow_webcam = true }, .{ .allow_webcam = false }),
    );
    try std.testing.expectEqual(
        @as(?*Input, null),
        try openWithPolicy(gpa, io, .{ .kind = .gradient }, .{ .allow_host_paths = false }),
    );
}
