//! Host touches fed to the GT911 while the firmware runs (RA8EMU-343).
//!
//! `--touch @PATH` has the application open PATH (a file or a FIFO) without
//! blocking and hand it over as a byte source; each board boundary moves the
//! complete lines waiting on it onto the panel's
//! queue, the way host stdin reaches SCI8 under `--console`. A line is
//! "X,Y", optionally led by "down " or "move "; a drag is a run of lines,
//! one contact per frame. "up" and blank lines are accepted and add
//! nothing: this panel model reports single contacts, so a release is
//! simply the next frame with nothing armed.
//!
//! The same stream carries the board's user switches (RA8EMU-344): "NAME
//! down" and "NAME up" for each switch the board hands over in `switches`
//! (sw1 and sw2 on the EK-RA8D2, src/board/switches.zig), driven active-low
//! so the firmware's PIDR reads see the press for as long as it is held.
//! Each real level change is also queued as an edge on the switch's IRQ
//! channel, and the boundary raises it when PFS ISEL and IRQCR say the part
//! would (RA8EMU-375).
const std = @import("std");

const ByteSource = @import("ra8_chip").periph.byte_source.ByteSource;
const gpio = @import("ra8_chip").periph.gpio;
const gt911 = @import("gt911.zig");
const pin_irq = @import("ra8_chip").periph.icu.pin_irq;
const user_switch = @import("../user_switch/user_switch.zig");

/// Longest line kept. A longer one is dropped whole and counted.
pub const line_bytes: usize = 32;
pub const max_switches: usize = 8;
pub const max_switch_name: usize = 16;

pub const Input = struct {
    /// The host touch stream, filled by the application. Null reads nothing.
    source: ?ByteSource = null,
    /// The user switches the stream may name, from the board.
    switches: []const user_switch.Switch = &.{},
    owned_switches: [max_switches]user_switch.Switch = undefined,
    owned_switch_count: usize = 0,
    owned_names: [max_switches][max_switch_name]u8 = @splat(@splat(0)),
    owned_name_lens: [max_switches]u8 = @splat(0),

    line: [line_bytes]u8 = undefined,
    len: usize = 0,
    /// The current line ran past line_bytes and is being skipped.
    overlong: bool = false,
    /// Something has been read, so end of file now means the writer is done.
    seen: bool = false,
    /// Contacts put on the panel's queue.
    taken: u32 = 0,
    /// Switch presses and releases driven onto their pins.
    switched: u32 = 0,
    /// Level changes waiting for the boundary to offer them to the ICU.
    edges: pin_irq.Queue = .{},
    /// Lines that were not a contact, or a contact the full queue refused.
    refused: u32 = 0,

    /// Replace the active switch list with a profile-driven set stored inline.
    pub fn setSwitches(self: *Input, items: []const user_switch.Switch) void {
        const count = @min(items.len, max_switches);
        self.owned_switch_count = count;
        for (items[0..count], 0..) |item, i| {
            const name_len = @min(item.name.len, max_switch_name);
            @memcpy(self.owned_names[i][0..name_len], item.name[0..name_len]);
            self.owned_name_lens[i] = @intCast(name_len);
            self.owned_switches[i] = .{ .name = &.{}, .port = item.port, .pin = item.pin, .irq = item.irq };
        }
    }

    fn switchCount(self: *const Input) usize {
        return if (self.owned_switch_count > 0) self.owned_switch_count else self.switches.len;
    }

    fn switchAt(self: *const Input, index: usize) user_switch.Switch {
        if (self.owned_switch_count > 0) {
            var sw = self.owned_switches[index];
            sw.name = self.owned_names[index][0..self.owned_name_lens[index]];
            return sw;
        }
        return self.switches[index];
    }

    /// Move every complete line waiting on the handle onto the panel.
    /// A partial line waits for its newline. End of file stops the polling
    /// once anything has arrived; before that it is a FIFO whose writer has
    /// not opened yet, so it is asked again next boundary.
    pub fn poll(self: *Input, panel: *gt911.Panel, pins: *gpio.Gpio) void {
        const source = self.source orelse return;
        var bytes: [256]u8 = undefined;
        while (true) {
            const count = source.read(&bytes) orelse return;
            if (count == 0) {
                if (self.seen) self.source = null;
                return;
            }
            self.seen = true;
            for (bytes[0..count]) |byte| {
                self.take(panel, pins, byte);
            }
        }
    }

    fn take(self: *Input, panel: *gt911.Panel, pins: *gpio.Gpio, byte: u8) void {
        if (byte != '\n') {
            if (self.len == line_bytes) self.overlong = true;
            if (!self.overlong) {
                self.line[self.len] = byte;
                self.len += 1;
            }
            return;
        }
        if (self.overlong) {
            self.refused += 1;
        } else self.feedLine(panel, pins, self.line[0..self.len]);
        self.len = 0;
        self.overlong = false;
    }

    /// One host line: a switch moved, a contact queued, or nothing for "up"
    /// and blanks.
    pub fn feedLine(self: *Input, panel: *gt911.Panel, pins: *gpio.Gpio, raw: []const u8) void {
        var text = std.mem.trim(u8, raw, " \t\r");
        if (text.len == 0 or std.mem.eql(u8, text, "up")) return;
        if (self.feedSwitch(pins, text)) return;
        for ([_][]const u8{ "down ", "move " }) |verb| {
            if (std.mem.startsWith(u8, text, verb)) text = std.mem.trimStart(u8, text[verb.len..], " ");
        }
        const contact = parse(text) orelse {
            self.refused += 1;
            return;
        };
        panel.queue(contact) catch {
            self.refused += 1;
            return;
        };
        self.taken += 1;
    }

    /// "swN down" or "swN up": true when the line named a switch at all.
    fn feedSwitch(self: *Input, pins: *gpio.Gpio, text: []const u8) bool {
        for (0..self.switchCount()) |idx| {
            const one = self.switchAt(idx);
            if (text.len < one.name.len) continue;
            if (!std.ascii.eqlIgnoreCase(text[0..one.name.len], one.name)) continue;
            if (text.len > one.name.len and text[one.name.len] != ' ') continue;
            const verb = std.mem.trim(u8, text[one.name.len..], " ");
            const pressed = std.mem.eql(u8, verb, "down");
            if (!pressed and !std.mem.eql(u8, verb, "up")) {
                self.refused += 1;
                return true;
            }
            self.switched += 1;
            if (user_switch.set(pins, one, pressed)) |edge| self.edges.push(edge);
            return true;
        }
        return false;
    }
};

/// "X,Y" in the panel's own coordinates, or null.
pub fn parse(text: []const u8) ?gt911.Contact {
    const split = std.mem.indexOfScalar(u8, text, ',') orelse return null;
    return .{
        .x = std.fmt.parseInt(u16, std.mem.trim(u8, text[0..split], " "), 10) catch return null,
        .y = std.fmt.parseInt(u16, std.mem.trim(u8, text[split + 1 ..], " "), 10) catch return null,
    };
}

test "touch_input parse accepts coordinates and rejects malformed inputs" {
    const c = parse(" 120 , 340 ").?;
    try std.testing.expectEqual(@as(u16, 120), c.x);
    try std.testing.expectEqual(@as(u16, 340), c.y);
    try std.testing.expectEqual(@as(?gt911.Contact, null), parse("120"));
    try std.testing.expectEqual(@as(?gt911.Contact, null), parse("-1,10"));
    try std.testing.expectEqual(@as(?gt911.Contact, null), parse("10,abc"));
    try std.testing.expectEqual(@as(?gt911.Contact, null), parse("70000,10"));
}

test "touch_input feedLine handles verbs, switches without prefix collision, and overlong poll lines" {
    const switches = [_]user_switch.Switch{
        .{ .name = "sw1", .port = 0, .pin = 8, .irq = 12 },
        .{ .name = "sw10", .port = 0, .pin = 9, .irq = 13 },
    };
    var panel = gt911.Panel{};
    var pins = gpio.Gpio.init();
    var input = Input{ .switches = &switches };

    input.feedLine(&panel, &pins, "   ");
    input.feedLine(&panel, &pins, "up");
    try std.testing.expectEqual(@as(u32, 0), input.taken + input.refused + input.switched);

    input.feedLine(&panel, &pins, "down 10,20");
    input.feedLine(&panel, &pins, "move 30,40");
    try std.testing.expectEqual(@as(u32, 2), input.taken);

    // Prefix collision regression: "sw10 down" must match sw10, not fail on sw1.
    input.feedLine(&panel, &pins, "sw10 down");
    try std.testing.expectEqual(@as(u32, 1), input.switched);
    try std.testing.expectEqual(@as(u32, 0), input.refused);

    // Unknown switch verb counts as refused.
    input.feedLine(&panel, &pins, "sw1 hold");
    try std.testing.expectEqual(@as(u32, 1), input.refused);

    // Overlong line (> line_bytes) through poll is dropped and counted once.
    const Stream = struct {
        data: []const u8,
        pos: usize = 0,
        fn readFn(ctx: usize, out: []u8) ?usize {
            const self: *@This() = @ptrFromInt(ctx);
            if (self.pos >= self.data.len) return 0;
            const n = @min(out.len, self.data.len - self.pos);
            @memcpy(out[0..n], self.data[self.pos..][0..n]);
            self.pos += n;
            return n;
        }
    };
    var stream = Stream{ .data = "012345678901234567890123456789012345\n50,60\n" };
    input.source = .{ .context = @intFromPtr(&stream), .readFn = Stream.readFn };
    input.poll(&panel, &pins);
    try std.testing.expectEqual(@as(u32, 2), input.refused);
    try std.testing.expectEqual(@as(u32, 3), input.taken);
    try std.testing.expect(input.source == null);
}
