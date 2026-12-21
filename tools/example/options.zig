//! Per-image emulator CLI flags for the example table (Click module, FAT card
//! format/size, USB loop cable, target device, `--ms` dwell, and `--sd-dir`).
//!
//! Notable overrides:
//! - `--click`: LSM6DSO/MAX17048 examples (`battery_monitor_demo`, `smbus_demo`, `imu_lsm6dso_demo`).
//! - `import_reader`: reads baked image path from `RA8_EMU_IMPORT_READER_IMG`.
//! - FAT16 32 MB: `epub_open`, `epub_toc`, `tz_secure_only_sd`, `sd_font_render`.
//! - FAT32 blank: `ra8_io_sd_demo` (4096 MB), `pagecache` (64 MB).
//! - `tz_nsc_cgc_usb`: USB loop cable, 2 s target time (`--instructions` overrides `--ms`).
//! - `cpu1_pingpong_ra8p1`: `--device ra8p1`.
//! - Display/M33/USB dwell: 200 ms-2 s so deferred bring-up/frames finish.
//! - `txm_sd_hello_m85`: `--sd-dir` pointing at signed module directory.
const std = @import("std");

pub const Extra = struct {
    image: []const u8,
    flags: []const []const u8,
};

pub const CardDir = struct {
    image: []const u8,
    dir: []const u8,
};

pub const AppFiles = struct {
    image: []const u8,
    apps: []const []const u8,
};

pub const CardImage = struct {
    image: []const u8,
    environment: []const u8,
};

const click = [_][]const u8{"--click"};
const formatted = [_][]const u8{ "--sd-new", "fat16" };
const large_card = [_][]const u8{ "--sd-size", "4096" };
const fat32_card = [_][]const u8{ "--sd-size", "64", "--sd-new", "fat32" };
const usb_loop = [_][]const u8{ "--usb-loop", "--ms", "2000" };
const ra8p1 = [_][]const u8{ "--device", "ra8p1" };
const one_second = [_][]const u8{ "--ms", "1000" };
const fifth_second = [_][]const u8{ "--ms", "200" };
const two_seconds = [_][]const u8{ "--ms", "2000" };
const usb_stick = [_][]const u8{ "--usb-disk", "blank", "--ms", "2000" };

pub const card_images = [_]CardImage{
    .{ .image = "import_reader.elf", .environment = "RA8_EMU_IMPORT_READER_IMG" },
};

/// Images whose ThreadX module apps are staged beside them with --app
///: each file sits in the run directory beside the image,
/// the way `zig build txm-hello-m33` leaves them in zig-out/arm.
pub const app_files = [_]AppFiles{
    .{ .image = "txm_sd_hello_m85.elf", .apps = &.{ "txm_hello_m33.ra8app", "txm_fault_m33.ra8app" } },
};

/// Images whose SDHI card is built from a directory next to the image.
pub const card_dirs = [_]CardDir{
    .{ .image = "txm_sd_hello_m85.elf", .dir = "txm_sd_hello_m85.sd" },
};

/// Images that need hardware the default board does not fit, and the flags
/// that fit it.
pub const extras = [_]Extra{
    .{ .image = "battery_monitor_demo.elf", .flags = &click },
    .{ .image = "blink_m33_hal.elf", .flags = &one_second },
    .{ .image = "cpu1_pingpong_ra8p1.elf", .flags = &ra8p1 },
    .{ .image = "npu_vela_conv.elf", .flags = &ra8p1 },
    .{ .image = "epub_open.elf", .flags = &formatted },
    .{ .image = "display_pal_animation.elf", .flags = &one_second },
    .{ .image = "epub_toc.elf", .flags = &formatted },
    .{ .image = "ereader_m33.elf", .flags = &fifth_second },
    .{ .image = "gpt_edge_capture_count.elf", .flags = &fifth_second },
    .{ .image = "imu_lsm6dso_demo.elf", .flags = &click },
    .{ .image = "lcd_draw_x.elf", .flags = &one_second },
    .{ .image = "lcd_color_cycle.elf", .flags = &two_seconds },
    .{ .image = "lowpower_holdpage.elf", .flags = &one_second },
    .{ .image = "pagecache.elf", .flags = &fat32_card },
    .{ .image = "ra8_io_sd_demo.elf", .flags = &large_card },
    .{ .image = "sd_font_render.elf", .flags = &formatted },
    .{ .image = "smbus_demo.elf", .flags = &click },
    .{ .image = "tz_nsc_cgc_usb.elf", .flags = &usb_loop },
    .{ .image = "tz_secure_only_sd.elf", .flags = &formatted },
    .{ .image = "usb_host_file_ops.elf", .flags = &usb_stick },
    .{ .image = "widget_keyboard_demo.elf", .flags = &one_second },
};

/// A required input card path for image, when its harness supplied one.
pub fn cardImage(image: []const u8, env: *const std.process.Environ.Map) ?[]const u8 {
    for (card_images) |entry| {
        if (std.mem.eql(u8, entry.image, image)) return env.get(entry.environment);
    }
    return null;
}

/// The extra flags to run image with; empty for an image not listed.
pub fn flags(image: []const u8) []const []const u8 {
    for (extras) |entry| {
        if (std.mem.eql(u8, entry.image, image)) return entry.flags;
    }
    return &.{};
}

/// The card directory name beside image, when it has one.
pub fn cardDir(image: []const u8) ?[]const u8 {
    for (card_dirs) |entry| {
        if (std.mem.eql(u8, entry.image, image)) return entry.dir;
    }
    return null;
}

/// The app files staged beside image with --app; empty when none are listed.
pub fn appsFor(image: []const u8) []const []const u8 {
    for (app_files) |entry| {
        if (std.mem.eql(u8, entry.image, image)) return entry.apps;
    }
    return &.{};
}
