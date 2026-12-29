//! The cellular AT modem on the MikroBUS UART, and the difference between a
//! command the modem heard and a line the model answered anyway.
//!
//! SCI7 (RXD7/TXD7) is the MikroBUS UART on the EK-RA8D2, and `ra8_modem_at`
//! clocks a command out of it one TDR store at a time. This is a line state
//! machine on that channel, not a bus block: it hangs off the SCI device seam
//! the same way the SD card and the e-paper panel hang off the SPI one, so
//! the firmware's genuine polled `ra8_sci_getc_polling` path drains the reply
//! out of RDR exactly as it would on the bench.
//!
//! AN OVER-LONG LINE IS NOT A COMMAND. dev buffers 63 bytes and silently
//! throws the rest away, then answers whatever prefix it kept as though that
//! were the command the driver sent. Here the overflow marks the line, the
//! answer is the CME error, and the run is told a line was too long: a
//! command that never fit is a driver bug the bench would show.
//!
//! THE MATCH IS V.250's, NOT A BYTE COMPARE: see script.zig.
//!
//! The seam also carries a rule this model gets for free and dev did not
//! have: a byte only reaches the line when CCR0.TE is set, and a reply only
//! reaches the firmware when CCR0.RE is (src/chip/periph/sci/sci.zig).
//!
//! NOT MODELLED, AND NOT GUESSED: command echo (a real part powers up with
//! ATE1 and the script's own ATE0 turns it off, but nothing in this tree says
//! how the driver treats an echoed line, so dev's echo-free wire is kept),
//! the DTR and RI pins, and any timing between the command and its answer.
const std = @import("std");

const sci = @import("ra8_chip").periph.sci;
pub const script = @import("script.zig");
pub const snapshot = @import("snapshot.zig");

/// RXD7/TXD7: SCI7 is the MikroBUS UART.
pub const line_channel: usize = 7;

/// Model sizing. The longest scripted command is nine bytes, so the line
/// buffer is dev's own capacity rather than anything the script needs.
pub const limits = struct {
    pub const command: usize = 64;
    pub const response: usize = 64;
    pub const custom_entries: usize = 8;
};

pub const ScriptError = error{ TooManyEntries, EntryTooLong };

pub const CustomEntry = struct {
    command: [limits.command]u8 = @splat(0),
    command_len: u8 = 0,
    response: [limits.response]u8 = @splat(0),
    response_len: u8 = 0,
};

/// The modelled modem: the line being accumulated, and what the run should
/// be told about the commands it was given.
pub const Modem = struct {
    line: [limits.command]u8 = @splat(0),
    len: usize = 0,
    overrun: bool = false,
    /// Command echo state (off at power-on for legacy callers; ATE1 enables, ATE0 disables).
    echo: bool = false,
    echo_buf: [1]u8 = .{0},
    reply_buf: [limits.response + 1]u8 = @splat(0),
    custom_entries: [limits.custom_entries]CustomEntry = @splat(.{}),
    custom_count: u8 = 0,
    use_custom_only: bool = false,
    answered: u32 = 0,
    errors: u32 = 0,
    overlong: u32 = 0,

    /// Install a pluggable AT script table (copied into inline storage so snapshots stay plain values).
    pub fn setScript(self: *Modem, entries: []const script.Reply) ScriptError!void {
        if (entries.len > limits.custom_entries) return error.TooManyEntries;
        for (entries) |entry| {
            if (entry.command.len > limits.command or entry.response.len > limits.response) {
                return error.EntryTooLong;
            }
        }
        self.custom_entries = @splat(.{});
        for (entries, 0..) |entry, i| {
            @memcpy(self.custom_entries[i].command[0..entry.command.len], entry.command);
            self.custom_entries[i].command_len = @intCast(entry.command.len);
            @memcpy(self.custom_entries[i].response[0..entry.response.len], entry.response);
            self.custom_entries[i].response_len = @intCast(entry.response.len);
        }
        self.custom_count = @intCast(entries.len);
        self.use_custom_only = true;
    }

    pub fn clearScript(self: *Modem) void {
        self.custom_entries = @splat(.{});
        self.custom_count = 0;
        self.use_custom_only = false;
    }

    /// Take one transmitted byte and return what the modem drives back.
    pub fn feed(self: *Modem, byte: u8) []const u8 {
        if (byte == script.control.lf) return &.{};
        if (byte == script.control.cr) return self.answer();
        if (self.len == limits.command) {
            self.overrun = true;
            return &.{};
        }
        self.line[self.len] = byte;
        self.len += 1;
        if (self.echo) {
            self.echo_buf[0] = byte;
            return &self.echo_buf;
        }
        return &.{};
    }

    fn lookupCustom(self: *const Modem, line: []const u8) ?[]const u8 {
        const count = @min(@as(usize, self.custom_count), self.custom_entries.len);
        for (self.custom_entries[0..count]) |*entry| {
            const cmd = entry.command[0..@min(@as(usize, entry.command_len), limits.command)];
            if (std.ascii.eqlIgnoreCase(cmd, line)) {
                return entry.response[0..@min(@as(usize, entry.response_len), limits.response)];
            }
        }
        return null;
    }

    fn answer(self: *Modem) []const u8 {
        const line = self.line[0..self.len];
        const over = self.overrun;
        const echo_before = self.echo;
        self.len = 0;
        self.overrun = false;
        if (over) {
            self.overlong += 1;
            return self.formatReply(echo_before, script.cme_error);
        }
        const matched = if (self.use_custom_only) self.lookupCustom(line) else script.answerFor(line);
        if (matched) |response| {
            if (std.ascii.eqlIgnoreCase(line, "ATE1")) self.echo = true;
            if (std.ascii.eqlIgnoreCase(line, "ATE0")) self.echo = false;
            self.answered += 1;
            return self.formatReply(echo_before, response);
        }
        self.errors += 1;
        return self.formatReply(echo_before, script.cme_error);
    }

    fn formatReply(self: *Modem, echo_cr: bool, response: []const u8) []const u8 {
        if (!echo_cr) return response;
        const take = @min(response.len, limits.response);
        self.reply_buf[0] = script.control.cr;
        @memcpy(self.reply_buf[1 .. 1 + take], response[0..take]);
        return self.reply_buf[0 .. 1 + take];
    }

    /// The bytes clocked out since the last terminator. A run that ends with
    /// something here sent a command the modem never got to answer.
    pub fn pending(self: *const Modem) []const u8 {
        return self.line[0..self.len];
    }

    pub fn quiet(self: *const Modem) bool {
        return self.answered == 0 and self.errors == 0 and
            self.overlong == 0 and self.len == 0;
    }

    /// The modem as something the SCI channel can put on its line.
    pub fn device(self: *Modem) sci.Device {
        return .{ .context = self, .feedFn = feedThunk };
    }
};

fn feedThunk(context: *anyopaque, byte: u8) []const u8 {
    const self: *Modem = @ptrCast(@alignCast(context));
    return self.feed(byte);
}

/// Clock a whole line out, terminator included, and return what came back.
fn feedLine(unit: *Modem, text: []const u8) []const u8 {
    for (text) |byte| {
        const reply = unit.feed(byte);
        if (reply.len != 0) return reply;
    }
    return unit.feed('\r');
}

test "a command is answered only once its line terminates" {
    var unit = Modem{};
    for ("AT+CSQ") |byte| {
        try std.testing.expectEqual(@as(usize, 0), unit.feed(byte).len);
    }
    try std.testing.expectEqualStrings("\r\n+CSQ: 17,99\r\n\r\nOK\r\n", unit.feed('\r'));
    try std.testing.expectEqual(@as(u32, 1), unit.answered);
}

test "a line feed is not a terminator and is not part of the line" {
    var unit = Modem{};
    try std.testing.expectEqual(@as(usize, 0), unit.feed('\n').len);
    try std.testing.expectEqualStrings("\r\nOK\r\n", feedLine(&unit, "A\nT"));
    try std.testing.expectEqual(@as(u32, 1), unit.answered);
}

test "a command the script does not carry is refused, not invented" {
    var unit = Modem{};
    try std.testing.expectEqualStrings("\r\n+CME ERROR: 4\r\n", feedLine(&unit, "AT+NOSUCH"));
    try std.testing.expectEqual(@as(u32, 1), unit.errors);
    try std.testing.expectEqual(@as(u32, 0), unit.answered);
}

test "the demo's whole script is answered in order" {
    var unit = Modem{};
    const cmds = [_][]const u8{
        "AT",     "ATE0",      "AT+CMEE=1", "AT+CPIN?",
        "AT+CSQ", "AT+CREG=1", "AT+CREG?",  "AT+CGATT?",
    };
    for (cmds) |command| {
        try std.testing.expect(feedLine(&unit, command).len != 0);
    }
    try std.testing.expectEqual(@as(u32, 8), unit.answered);
    try std.testing.expectEqual(@as(u32, 0), unit.errors);
}

test "an over-long line is refused rather than answered as its prefix" {
    var unit = Modem{};
    var long: [limits.command + 8]u8 = undefined;
    @memcpy(long[0..2], "AT");
    @memset(long[2..], 'X');
    try std.testing.expectEqualStrings("\r\n+CME ERROR: 4\r\n", feedLine(&unit, &long));
    try std.testing.expectEqual(@as(u32, 1), unit.overlong);
    try std.testing.expectEqual(@as(u32, 0), unit.errors);
}

test "a line that only just fits is still a command" {
    var unit = Modem{};
    var full: [limits.command]u8 = undefined;
    @memcpy(full[0..2], "AT");
    @memset(full[2..], 'X');
    try std.testing.expectEqualStrings("\r\n+CME ERROR: 4\r\n", feedLine(&unit, &full));
    try std.testing.expectEqual(@as(u32, 0), unit.overlong);
    try std.testing.expectEqual(@as(u32, 1), unit.errors);
}

test "the overflow does not carry into the next command" {
    var unit = Modem{};
    var long: [limits.command + 4]u8 = undefined;
    @memset(&long, 'X');
    _ = feedLine(&unit, &long);
    try std.testing.expectEqualStrings("\r\nOK\r\n", feedLine(&unit, "AT"));
    try std.testing.expectEqual(@as(u32, 1), unit.overlong);
    try std.testing.expectEqual(@as(u32, 1), unit.answered);
}

test "a bare terminator is a command the script has nothing for" {
    var unit = Modem{};
    try std.testing.expectEqualStrings("\r\n+CME ERROR: 4\r\n", unit.feed('\r'));
    try std.testing.expectEqual(@as(u32, 1), unit.errors);
}

test "an unterminated line is left pending and the run can say so" {
    var unit = Modem{};
    try std.testing.expect(unit.quiet());
    for ("AT+CSQ") |byte| {
        _ = unit.feed(byte);
    }
    try std.testing.expectEqualStrings("AT+CSQ", unit.pending());
    try std.testing.expect(!unit.quiet());
    _ = unit.feed('\r');
    try std.testing.expectEqual(@as(usize, 0), unit.pending().len);
}

test "the modem on the line is the same modem the counters belong to" {
    var unit = Modem{};
    const on_line = unit.device();
    for ("AT") |byte| {
        _ = on_line.feed(byte);
    }
    try std.testing.expectEqualStrings("\r\nOK\r\n", on_line.feed('\r'));
    try std.testing.expectEqual(@as(u32, 1), unit.answered);
}

test "the modelled line is the MikroBUS UART" {
    try std.testing.expectEqual(@as(usize, 7), line_channel);
}

test {
    _ = script;
    _ = snapshot;
}

test "ATE1 enables command echo and ATE0 turns it back off" {
    var unit = Modem{};
    try std.testing.expectEqualStrings("\r\nOK\r\n", feedLine(&unit, "ATE1"));
    try std.testing.expect(unit.echo);
    try std.testing.expectEqualStrings("A", unit.feed('A'));
    try std.testing.expectEqualStrings("T", unit.feed('T'));
    try std.testing.expectEqualStrings("\r\r\nOK\r\n", unit.feed('\r'));
    _ = unit.feed('A');
    _ = unit.feed('T');
    _ = unit.feed('E');
    _ = unit.feed('0');
    try std.testing.expectEqualStrings("\r\r\nOK\r\n", unit.feed('\r'));
    try std.testing.expect(!unit.echo);
    try std.testing.expectEqualStrings("", unit.feed('A'));
}

test "pluggable AT script replaces responses deterministically" {
    var unit = Modem{};
    try unit.setScript(&.{
        .{ .command = "AT+CGMI", .response = "\r\nRA8MODEM\r\n\r\nOK\r\n" },
    });
    try std.testing.expectEqualStrings("\r\nRA8MODEM\r\n\r\nOK\r\n", feedLine(&unit, "at+cgmi"));
    try std.testing.expectEqualStrings(script.cme_error, feedLine(&unit, "AT+CSQ"));
    unit.clearScript();
    try std.testing.expectEqualStrings("\r\n+CSQ: 17,99\r\n\r\nOK\r\n", feedLine(&unit, "AT+CSQ"));
}
