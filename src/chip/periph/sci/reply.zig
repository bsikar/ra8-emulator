//! A console line typed back when the firmware prints a prompt.
//!
//! `--console-reply PROMPT=LINE` stands in for the person at the bench
//! terminal: the first finished console line that carries PROMPT makes LINE
//! (and a newline) due, and the next board boundary queues it on the console
//! SCI's RX. Typing it only after the prompt matters: a firmware that drains
//! its RX before it asks (ra8_net_provision's "READY v1") would otherwise
//! throw an early answer away (RA8EMU-626).
const std = @import("std");

const sci = @import("sci.zig");

const chip_root = @import("../../root.zig");

pub const Error = error{BadReply};

pub const Reply = struct {
    prompt: []const u8 = "",
    text: []const u8 = "",
    due: bool = false,
    sent: bool = false,

    /// PROMPT=LINE, split on the first '='. An empty prompt is refused.
    pub fn parse(spec: []const u8) Error!Reply {
        const eq = std.mem.indexOfScalar(u8, spec, '=') orelse return error.BadReply;
        if (eq == 0) return error.BadReply;
        return .{ .prompt = spec[0..eq], .text = spec[eq + 1 ..] };
    }

    /// Whether a reply was asked for at all.
    pub fn armed(self: Reply) bool {
        return self.prompt.len != 0;
    }

    /// Notes one finished console line; the first carrying the prompt makes
    /// the reply due. The reply is typed once.
    pub fn line(self: *Reply, text: []const u8) void {
        if (!self.armed() or self.sent or self.due) return;
        if (std.mem.indexOf(u8, text, self.prompt) != null) self.due = true;
    }

    /// Queues the due reply and its newline on the console SCI's RX.
    pub fn poll(self: *Reply, unit: *sci.Sci) void {
        if (!self.due) return;
        unit.feedConsole(self.text);
        unit.feedConsole("\n");
        self.due = false;
        self.sent = true;
    }
};

const test_sci = chip_root.periph.sci;

const sci_reply = @This();

fn console() test_sci.Sci {
    var unit = test_sci.Sci.init();
    unit.write(
        test_sci.regAddress(test_sci.console_channel, test_sci.off_ccr0),
        4,
        test_sci.ccr0.te | test_sci.ccr0.re,
    );
    return unit;
}

fn drained(unit: *test_sci.Sci, into: []u8) []const u8 {
    const rdr = test_sci.regAddress(test_sci.console_channel, test_sci.off_rdr);
    var count: usize = 0;
    while (count < into.len) : (count += 1) {
        const byte: u8 = @truncate(unit.read(rdr, 4));
        if (byte == 0) break;
        into[count] = byte;
    }
    return into[0..count];
}

test "a reply splits on the first equals sign and refuses an empty prompt" {
    const reply = try sci_reply.Reply.parse("READY v1=RA8NET1:61:62:");
    try std.testing.expectEqualStrings("READY v1", reply.prompt);
    try std.testing.expectEqualStrings("RA8NET1:61:62:", reply.text);
    try std.testing.expectError(error.BadReply, sci_reply.Reply.parse("=line"));
    try std.testing.expectError(error.BadReply, sci_reply.Reply.parse("no separator"));
}

test "nothing is typed before the prompt line" {
    var unit = console();
    var reply = try sci_reply.Reply.parse("READY v1=hello");
    reply.line("booting");
    reply.poll(&unit);
    var bytes: [8]u8 = undefined;
    try std.testing.expectEqualStrings("", drained(&unit, &bytes));
}

test "the prompt line queues the reply and a newline once" {
    var unit = console();
    var reply = try sci_reply.Reply.parse("READY v1=hello");
    reply.line("ra8_net_provision: READY v1");
    reply.poll(&unit);
    reply.line("READY v1");
    reply.poll(&unit);
    var bytes: [16]u8 = undefined;
    try std.testing.expectEqualStrings("hello\n", drained(&unit, &bytes));
    try std.testing.expect(reply.sent);
}

test "an unarmed reply ignores every line" {
    var unit = console();
    var reply: sci_reply.Reply = .{};
    reply.line("READY v1");
    reply.poll(&unit);
    try std.testing.expect(!reply.armed());
    var bytes: [8]u8 = undefined;
    try std.testing.expectEqualStrings("", drained(&unit, &bytes));
}
