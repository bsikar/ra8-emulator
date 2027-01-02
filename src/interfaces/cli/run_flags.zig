//! Run-control, stop, and dump flag parsing helpers for `cli.zig`.
const std = @import("std");

const mem_dump = @import("ra8_session").mem_dump;

fn nextValue(argv: []const []const u8, index: *usize) ![]const u8 {
    index.* += 1;
    if (index.* >= argv.len) return error.MissingValue;
    return argv[index.*];
}

fn takeOptionalPositiveU32(argv: []const []const u8, index: *usize) !?u32 {
    if (index.* + 1 >= argv.len) return null;
    const value = std.fmt.parseInt(u32, argv[index.* + 1], 0) catch return null;
    if (value == 0) return error.BadValue;
    index.* += 1;
    return value;
}

pub fn parseLimits(options: anytype, argv: []const []const u8, index: *usize) !bool {
    const arg = argv[index.*];
    if (std.mem.eql(u8, arg, "--instructions")) {
        options.instructions = try std.fmt.parseInt(usize, try nextValue(argv, index), 10);
        return true;
    }
    if (std.mem.eql(u8, arg, "--ms")) {
        options.ms = try std.fmt.parseInt(u64, try nextValue(argv, index), 10);
        return true;
    }
    if (std.mem.eql(u8, arg, "--until")) {
        options.until = try nextValue(argv, index);
        return true;
    }
    if (std.mem.eql(u8, arg, "--part") or std.mem.eql(u8, arg, "--device")) {
        options.part_name = try nextValue(argv, index);
        return true;
    }
    if (std.mem.eql(u8, arg, "--rsip-strict")) {
        options.rsip_strict = true;
        return true;
    }
    return false;
}

pub fn parseStops(options: anytype, argv: []const []const u8, index: *usize) !bool {
    const arg = argv[index.*];
    if (std.mem.eql(u8, arg, "--stop-sym")) {
        if (index.* + 2 >= argv.len) return error.MissingValue;
        options.stop_symbol = argv[index.* + 1];
        options.stop_at = try std.fmt.parseInt(u32, argv[index.* + 2], 10);
        index.* += 2;
        return true;
    }
    if (std.mem.eql(u8, arg, "--break-sym") or std.mem.eql(u8, arg, "--break-at")) {
        options.break_place = try nextValue(argv, index);
        if (try takeOptionalPositiveU32(argv, index)) |nth| options.break_arrival = nth;
        return true;
    }
    return false;
}

pub fn parseDumps(options: anytype, argv: []const []const u8, index: *usize) !bool {
    const arg = argv[index.*];
    if (std.mem.eql(u8, arg, "--dump-sym")) {
        const sym = try nextValue(argv, index);
        if (options.dump_count >= options.dump.len) return error.TooManyDumps;
        options.dump[options.dump_count] = sym;
        options.dump_count += 1;
        return true;
    }
    if (std.mem.eql(u8, arg, "--dump-mem")) {
        const spec = try nextValue(argv, index);
        if (options.dump_mem_count >= options.dump_mem.len) return error.TooManyDumps;
        var ask: mem_dump.Ask = .{ .spec = spec };
        if (try takeOptionalPositiveU32(argv, index)) |count| ask.words = count;
        options.dump_mem[options.dump_mem_count] = ask;
        options.dump_mem_count += 1;
        return true;
    }
    return false;
}
