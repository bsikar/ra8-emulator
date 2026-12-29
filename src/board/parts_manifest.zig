//! Declarative `parts/` directory manifest parser (`parts.toml` / `manifest.toml`).
//!
//! Lets external hardware repositories pass `--parts-dir <dir>` to `ra8_emulator`
//! CLI or MCP so declarative board metadata, default SDHI images, board profiles,
//! and catalog parts load cleanly alongside compiled Zig `CustomPart` plugins.
const std = @import("std");

const request = @import("ra8_components").request;

pub const max_parts: usize = 32;
pub const max_attaches: usize = 16;

pub const Error = error{
    BadSyntax,
    BadBool,
    TooManyParts,
    TooManyAttaches,
    IncompleteCatalogPart,
} || request.Error;

pub const PartKind = enum {
    catalog,
    custom,
};

pub const PartDecl = struct {
    name: []const u8 = "",
    kind: PartKind = .custom,
    model: []const u8 = "",
    endpoint: []const u8 = "",
    source: []const u8 = "",
    bus: []const u8 = "",
};

pub const Manifest = struct {
    board_name: []const u8 = "",
    base_mcu: []const u8 = "",
    profile: ?[]const u8 = null,
    sd_image: ?[]const u8 = null,
    sd_writable: bool = false,
    camera_image: ?[]const u8 = null,
    parts: [max_parts]PartDecl = undefined,
    part_count: usize = 0,
    attaches: [max_attaches]request.Request = undefined,
    attach_count: usize = 0,

    pub fn partItems(self: *const Manifest) []const PartDecl {
        return self.parts[0..self.part_count];
    }

    pub fn attachItems(self: *const Manifest) []const request.Request {
        return self.attaches[0..self.attach_count];
    }
};

const Section = enum {
    root,
    board,
    part,
    other,
};

pub fn parse(text: []const u8) Error!Manifest {
    var out: Manifest = .{};
    var section: Section = .root;
    var current_part: ?*PartDecl = null;

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = stripCommentAndSpace(raw);
        if (line.len == 0) continue;
        try parseLine(&out, &section, &current_part, line);
    }
    try finalizePart(&out, &current_part);
    return out;
}

fn parseLine(out: *Manifest, section: *Section, current_part: *?*PartDecl, line: []const u8) Error!void {
    if (std.mem.startsWith(u8, line, "[[") and std.mem.endsWith(u8, line, "]]")) {
        return enterArrayTable(out, section, current_part, line[2 .. line.len - 2]);
    }
    if (line[0] == '[' and line[line.len - 1] == ']') {
        try finalizePart(out, current_part);
        const name = std.mem.trim(u8, line[1 .. line.len - 1], " \t");
        section.* = if (std.mem.eql(u8, name, "board")) .board else .other;
        return;
    }
    const eq = std.mem.indexOfScalar(u8, line, '=') orelse return Error.BadSyntax;
    const key = std.mem.trim(u8, line[0..eq], " \t");
    const val = unquote(std.mem.trim(u8, line[eq + 1 ..], " \t"));
    if (key.len == 0) return Error.BadSyntax;
    switch (section.*) {
        .root, .board => try applyBoardField(out, key, val),
        .part => if (current_part.*) |p| applyPartField(p, key, val),
        .other => {},
    }
}

fn enterArrayTable(out: *Manifest, section: *Section, current_part: *?*PartDecl, raw_name: []const u8) Error!void {
    try finalizePart(out, current_part);
    const name = std.mem.trim(u8, raw_name, " \t");
    if (!std.mem.eql(u8, name, "part")) {
        section.* = .other;
        return;
    }
    if (out.part_count >= max_parts) return Error.TooManyParts;
    out.parts[out.part_count] = .{};
    current_part.* = &out.parts[out.part_count];
    out.part_count += 1;
    section.* = .part;
}

fn applyBoardField(out: *Manifest, key: []const u8, val: []const u8) Error!void {
    if (std.mem.eql(u8, key, "name")) {
        out.board_name = val;
    } else if (std.mem.eql(u8, key, "base_mcu") or std.mem.eql(u8, key, "mcu")) {
        out.base_mcu = val;
    } else if (std.mem.eql(u8, key, "profile") or std.mem.eql(u8, key, "board_profile")) {
        out.profile = if (val.len > 0) val else null;
    } else if (std.mem.eql(u8, key, "sd_image")) {
        out.sd_image = if (val.len > 0) val else null;
    } else if (std.mem.eql(u8, key, "sd_writable")) {
        out.sd_writable = try parseBool(val);
    } else if (std.mem.eql(u8, key, "camera_image")) {
        out.camera_image = if (val.len > 0) val else null;
    } else if (std.mem.eql(u8, key, "attach")) {
        try pushAttachSpec(out, val);
    }
}

fn applyPartField(part: *PartDecl, key: []const u8, val: []const u8) void {
    if (std.mem.eql(u8, key, "name")) {
        part.name = val;
    } else if (std.mem.eql(u8, key, "kind")) {
        part.kind = if (std.mem.eql(u8, val, "catalog")) .catalog else .custom;
    } else if (std.mem.eql(u8, key, "model")) {
        part.model = val;
        if (part.endpoint.len > 0) part.kind = .catalog;
    } else if (std.mem.eql(u8, key, "endpoint")) {
        part.endpoint = val;
        if (part.model.len > 0) part.kind = .catalog;
    } else if (std.mem.eql(u8, key, "source")) {
        part.source = val;
    } else if (std.mem.eql(u8, key, "bus")) {
        part.bus = val;
    }
}

fn finalizePart(out: *Manifest, slot: *?*PartDecl) Error!void {
    const part = slot.* orelse return;
    slot.* = null;
    if (part.model.len > 0 and part.endpoint.len > 0) {
        part.kind = .catalog;
        var spec_buf: [128]u8 = undefined;
        const spec = std.fmt.bufPrint(&spec_buf, "{s}@{s}", .{ part.model, part.endpoint }) catch {
            return Error.IncompleteCatalogPart;
        };
        if (out.attach_count >= max_attaches) return Error.TooManyAttaches;
        var req = try request.parse(spec);
        // Rebind `name` into caller-owned `part.model` instead of stack `spec_buf`.
        req.name = part.model[0..req.name.len];
        out.attaches[out.attach_count] = req;
        out.attach_count += 1;
    } else if (part.kind == .catalog) {
        return Error.IncompleteCatalogPart;
    }
}

fn pushAttachSpec(out: *Manifest, spec: []const u8) Error!void {
    if (out.attach_count >= max_attaches) return Error.TooManyAttaches;
    out.attaches[out.attach_count] = try request.parse(spec);
    out.attach_count += 1;
}

fn parseBool(text: []const u8) Error!bool {
    if (std.mem.eql(u8, text, "true")) return true;
    if (std.mem.eql(u8, text, "false")) return false;
    return Error.BadBool;
}

fn stripCommentAndSpace(raw: []const u8) []const u8 {
    var in_double = false;
    var in_single = false;
    var end: usize = raw.len;
    for (raw, 0..) |c, i| {
        if (c == '"' and !in_single) in_double = !in_double else if (c == '\'' and !in_double) in_single = !in_single;
        if (c == '#' and !in_double and !in_single) {
            end = i;
            break;
        }
    }
    return std.mem.trim(u8, raw[0..end], " \t\r");
}

fn unquote(val: []const u8) []const u8 {
    if (val.len >= 2) {
        if ((val[0] == '"' and val[val.len - 1] == '"') or (val[0] == '\'' and val[val.len - 1] == '\'')) {
            return val[1 .. val.len - 1];
        }
    }
    return val;
}

test "parse reads [board] metadata, catalog [[part]] attaches, and custom Zig [[part]] entries" {
    const sample =
        \\# Hardware parts manifest
        \\[board]
        \\name = "ra8-dap-ereader"
        \\base_mcu = "ra8p1"
        \\profile = "board.profile"
        \\sd_image = "sdcard.img"
        \\sd_writable = true
        \\attach = "lsm6dso@i2c:riic@0x6A"
        \\
        \\[[part]]
        \\model = "max17048"
        \\endpoint = "i2c:riic@0x36"
        \\
        \\[[part]]
        \\name = "es9039q2m"
        \\kind = "custom"
        \\source = "es9039q2m.zig"
        \\bus = "i2c:riic0@0x48"
        \\notes = "DAC + SSIE1 tap"
    ;
    const parsed = try parse(sample);
    try std.testing.expectEqualStrings("ra8-dap-ereader", parsed.board_name);
    try std.testing.expectEqualStrings("ra8p1", parsed.base_mcu);
    try std.testing.expectEqualStrings("board.profile", parsed.profile.?);
    try std.testing.expectEqualStrings("sdcard.img", parsed.sd_image.?);
    try std.testing.expect(parsed.sd_writable);
    try std.testing.expectEqual(@as(usize, 2), parsed.partItems().len);
    try std.testing.expectEqual(PartKind.catalog, parsed.partItems()[0].kind);
    try std.testing.expectEqual(PartKind.custom, parsed.partItems()[1].kind);
    try std.testing.expectEqualStrings("es9039q2m.zig", parsed.partItems()[1].source);
    try std.testing.expectEqual(@as(usize, 2), parsed.attachItems().len);
    try std.testing.expectEqualStrings("lsm6dso", parsed.attachItems()[0].name);
    try std.testing.expectEqualStrings("max17048", parsed.attachItems()[1].name);
}

test "parse rejects malformed syntax, bad booleans, and incomplete catalog parts" {
    try std.testing.expectError(Error.BadSyntax, parse("[board]\nnot_a_pair\n"));
    try std.testing.expectError(Error.BadBool, parse("[board]\nsd_writable = maybe\n"));
    try std.testing.expectError(Error.IncompleteCatalogPart, parse("[[part]]\nkind = \"catalog\"\nmodel = \"led\"\n"));
}
