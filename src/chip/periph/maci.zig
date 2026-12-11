//! The MACI command sequencer: the byte stream that carries one extra-MRAM
//! command, and whether what arrived was a whole command.
//!
//! The command-issuing area at 0x4012_0000 is one port, not a register file.
//! A driver writes an opener byte, a count byte naming how many halfwords
//! follow, the halfwords themselves, and a trailer byte that starts
//! processing. The port never says anything back; the result shows up in
//! MSTATR. So this file holds only the collection: what state the stream is
//! in, what has been collected, and whether the trailer arrived on a stream
//! that was actually complete. Deciding what to do with the payload is the
//! controller's job and lives in mram.zig.
//!
//! Ported from board_periph_mram.c on dev, with two things that model does
//! not do.
//!
//! THE COUNT BYTE IS A COUNT. dev compares it against the literal 0x08 and
//! treats anything else as a stream to abandon, so the count is a magic
//! number rather than a length. Here the byte is kept as the number of
//! halfwords the command declared, and the controller checks the payload
//! that arrived against it.
//!
//! A SHORT COMMAND IS NOT A COMMAND. dev commits whatever halfwords turned
//! up before the trailer, so a driver that writes three of its eight and
//! then the trailer programs six bytes on dev and nothing at all on
//! silicon. Here the stream reports whether it is complete and the
//! controller refuses the rest.
const std = @import("std");

/// The opcodes this stream carries (HUM Ch 59.7.2 Table 59.12 p 3586).
pub const opcode = struct {
    /// Program, for the extra-MRAM OTP area.
    pub const program: u8 = 0xE8;
    /// Configuration Set, for the OFS configuration area.
    pub const config_set: u8 = 0x40;
    /// Status Clear: releases command lock and clears status flags.
    pub const status_clear: u8 = 0x50;
    /// Forced Stop: aborts any in-flight command and clears status flags.
    pub const forced_stop: u8 = 0xB3;
    /// Increment Counter: advances the selected hardware anti-rollback counter.
    pub const increment_counter: u8 = 0x35;
    /// Read Counter: loads the selected anti-rollback counter into MCNTDTR0/1.
    pub const read_counter: u8 = 0x39;
    /// The trailer that starts processing.
    pub const final: u8 = 0xD0;
};

/// One command carries eight halfwords, which is what the driver's unit
/// write issues and the most this model will hold.
pub const max_halfwords: usize = 8;
pub const max_payload: usize = max_halfwords * 2;

/// Which opener started the stream.
pub const Kind = enum {
    program,
    config_set,
    status_clear,
    forced_stop,
    increment_counter,
    read_counter,
};

/// Where in a command the port is.
pub const State = enum {
    /// Nothing started: the next byte is an opener or it is ignored.
    idle,
    /// An opener arrived: the next byte is the halfword count.
    opened,
    /// The count arrived: halfwords are being collected until the trailer.
    collecting,
    /// A two-byte counter command arrived: waiting for the 0xD0 trailer.
    awaiting_final,
};

/// What a byte written to the port did to the stream.
pub const Step = enum {
    /// Nothing the controller has to act on.
    none,
    /// The trailer arrived: the controller should run the command.
    commit,
    /// A byte that is not the trailer arrived mid-stream, so the command
    /// was abandoned before it ran.
    abandoned,
};

pub const Sequencer = struct {
    state: State = .idle,
    kind: Kind = .program,
    /// Halfwords the count byte asked for.
    declared: usize = 0,
    payload: [max_payload]u8 = @splat(0),
    len: usize = 0,
    /// A halfword arrived with no room left for it.
    overflowed: bool = false,

    pub fn reset(self: *Sequencer) void {
        self.* = .{};
    }

    /// The bytes collected so far, in the order they were written.
    pub fn bytes(self: *const Sequencer) []const u8 {
        return self.payload[0..self.len];
    }

    /// Whether what arrived is a whole command: a non-empty declaration with
    /// exactly that many halfwords for data commands, or a complete control/
    /// counter command.
    pub fn complete(self: *const Sequencer) bool {
        return switch (self.kind) {
            .program, .config_set => !self.overflowed and self.declared != 0 and self.len == self.declared * 2,
            .status_clear, .forced_stop, .increment_counter, .read_counter => true,
        };
    }

    /// One byte written to the command port.
    pub fn byteWritten(self: *Sequencer, value: u8) Step {
        if (value == opcode.forced_stop) {
            self.reset();
            self.kind = .forced_stop;
            return .commit;
        }
        return switch (self.state) {
            .idle => self.openByte(value),
            .opened => self.takeCount(value),
            .collecting, .awaiting_final => self.takeTrailer(value),
        };
    }

    fn openByte(self: *Sequencer, value: u8) Step {
        return switch (value) {
            opcode.program => self.open(.program, .opened),
            opcode.config_set => self.open(.config_set, .opened),
            opcode.status_clear => self.immediate(.status_clear),
            opcode.increment_counter => self.open(.increment_counter, .awaiting_final),
            opcode.read_counter => self.open(.read_counter, .awaiting_final),
            else => .none,
        };
    }

    fn takeCount(self: *Sequencer, value: u8) Step {
        self.declared = value;
        self.state = .collecting;
        return .none;
    }

    fn takeTrailer(self: *Sequencer, value: u8) Step {
        if (value == opcode.final) return .commit;
        self.reset();
        return .abandoned;
    }

    fn immediate(self: *Sequencer, kind: Kind) Step {
        self.reset();
        self.kind = kind;
        return .commit;
    }

    /// One halfword written to the command port. Outside a collecting
    /// stream there is nowhere to put it, which is what dev does too.
    pub fn halfwordWritten(self: *Sequencer, value: u16) void {
        if (self.state != .collecting) return;
        if (self.len + 2 > max_payload) {
            self.overflowed = true;
            return;
        }
        std.mem.writeInt(u16, self.payload[self.len..][0..2], value, .little);
        self.len += 2;
    }

    fn open(self: *Sequencer, kind: Kind, next_state: State) Step {
        self.reset();
        self.kind = kind;
        self.state = next_state;
        return .none;
    }
};
