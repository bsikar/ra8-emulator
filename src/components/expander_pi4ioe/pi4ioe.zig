//! The PI4IOE5V6408 I/O port expander (U15) on the EK-RA8D2's system I2C bus,
//! 7-bit address 0x43.
//!
//! The part is a register file behind an auto-incrementing pointer: a write
//! puts the pointer down first and then payload bytes, a read serves from
//! wherever the pointer stands, and a STOP ends the transfer so the next one
//! names its own register.
const std = @import("std");

const bus = @import("ra8_chip").periph.riic.bus;

pub const address: u7 = 0x43;

/// The register file this model carries (PI4IOE5V6408 datasheet Table 2:
/// 0x01 device id and control through 0x13 interrupt status).
pub const file = struct {
    pub const count: usize = 0x14;
    pub const device_id: usize = 0x01;
    pub const io_dir: usize = 0x03;
    pub const out_state: usize = 0x05;
    pub const out_hi_z: usize = 0x07;
    pub const in_default: usize = 0x09;
    pub const pull_en: usize = 0x0B;
    pub const pull_sel: usize = 0x0D;
    pub const in_status: usize = 0x0F;
    pub const irq_mask: usize = 0x11;
    pub const irq_status: usize = 0x13;
    /// Device-ID reset default, the value a probe reads back to know the part
    /// is there.
    pub const device_id_value: u8 = 0xA0;
    /// Bit 0 of Device ID and Control triggers a self-clearing software reset.
    pub const sw_rst: u8 = 0x01;
};

fn defaultRegisters() [file.count]u8 {
    var reset = @as([file.count]u8, @splat(0));
    reset[file.device_id] = file.device_id_value;
    return reset;
}

pub const Expander = struct {
    registers: [file.count]u8 = defaultRegisters(),
    /// External levels applied to pins configured as inputs, and which pins
    /// are actively driven externally rather than floating to pull resistors.
    external_inputs: u8 = 0,
    external_driven: u8 = 0,
    /// Where the pointer stands, and whether this transfer has set it yet.
    pointer: u8 = 0,
    pointed: bool = false,
    rejected: bool = false,
    /// Register writes the controller landed.
    writes: u32 = 0,
    /// Writes aimed at read-only registers (0x01 ID bits, 0x0F, 0x13).
    read_only: u32 = 0,
    /// Software resets triggered through Device ID and Control bit 0.
    resets: u32 = 0,
    /// Pointer bytes naming a register the part does not have.
    bad_pointer: u32 = 0,
    /// Payload bytes dropped because the pointer was never accepted.
    dropped: u32 = 0,

    pub fn quiet(self: *const Expander) bool {
        return self.writes == 0 and self.read_only == 0 and self.resets == 0 and
            self.bad_pointer == 0 and self.dropped == 0;
    }

    /// Drive all 8 external input lines and update Input Status / IRQ Status.
    pub fn setInputs(self: *Expander, bits: u8) void {
        self.external_inputs = bits;
        self.external_driven = 0xFF;
        self.syncPins();
    }

    /// Drive one external input pin high or low and update Input / IRQ Status.
    pub fn setPinInput(self: *Expander, pin: u3, high: bool) void {
        const mask = @as(u8, 1) << pin;
        self.external_driven |= mask;
        if (high) {
            self.external_inputs |= mask;
        } else {
            self.external_inputs &= ~mask;
        }
        self.syncPins();
    }

    /// Effective logic levels on the 8 I/O pins from direction, Hi-Z, output
    /// state, pull resistors, and externally driven input lines.
    pub fn pinLevels(self: *const Expander) u8 {
        const driven_out = self.registers[file.io_dir] & ~self.registers[file.out_hi_z];
        const input_mask = ~driven_out;
        const ext_mask = input_mask & self.external_driven;
        const pull_mask = input_mask & ~self.external_driven & self.registers[file.pull_en];
        return (driven_out & self.registers[file.out_state]) |
            (ext_mask & self.external_inputs) |
            (pull_mask & self.registers[file.pull_sel]);
    }

    fn syncPins(self: *Expander) void {
        const prev = self.registers[file.in_status];
        const levels = self.pinLevels();
        self.registers[file.in_status] = levels;
        const unmasked = ~self.registers[file.io_dir] & ~self.registers[file.irq_mask];
        const changed = levels ^ prev;
        const active = levels ^ self.registers[file.in_default];
        self.registers[file.irq_status] |= changed & active & unmasked;
    }

    pub fn write(self: *Expander, byte: u8) void {
        if (self.rejected) {
            self.dropped +|= 1;
            return;
        }
        if (!self.pointed) {
            if (byte >= file.count) {
                self.bad_pointer +|= 1;
                self.rejected = true;
                return;
            }
            self.pointer = byte;
            self.pointed = true;
            return;
        }
        self.writeRegister(byte);
        self.pointer = @intCast((@as(usize, self.pointer) + 1) % file.count);
    }

    fn writeRegister(self: *Expander, byte: u8) void {
        if (self.pointer == file.device_id) {
            if (byte & file.sw_rst != 0) {
                self.registers = defaultRegisters();
                self.resets +|= 1;
                self.syncPins();
                return;
            }
            self.read_only +|= 1;
            return;
        }
        if (self.pointer == file.in_status or self.pointer == file.irq_status) {
            self.read_only +|= 1;
            return;
        }
        self.registers[self.pointer] = byte;
        self.writes +|= 1;
        self.syncPins();
    }

    /// Serve from the pointer on, wrapping inside the file the way the part's
    /// auto-increment does. A read with no pointer set starts at 0x00, which
    /// is what the part does after a bare address byte. Reading 0x13 clears
    /// latched interrupt status bits.
    pub fn read(self: *Expander, into: []u8) usize {
        self.registers[file.in_status] = self.pinLevels();
        const served = @min(into.len, file.count);
        for (into[0..served], 0..) |*slot, i| {
            const at = (@as(usize, self.pointer) + i) % file.count;
            slot.* = self.registers[at];
            if (at == file.irq_status) self.registers[file.irq_status] = 0;
        }
        return served;
    }

    pub fn stop(self: *Expander) void {
        self.pointed = false;
        self.rejected = false;
    }

    pub fn device(self: *Expander) bus.Device {
        return .{
            .address = address,
            .context = self,
            .writeFn = writeThunk,
            .readFn = readThunk,
            .stopFn = stopThunk,
        };
    }
};

fn writeThunk(context: *anyopaque, byte: u8) void {
    const self: *Expander = @ptrCast(@alignCast(context));
    self.write(byte);
}

fn readThunk(context: *anyopaque, into: []u8) usize {
    const self: *Expander = @ptrCast(@alignCast(context));
    return self.read(into);
}

fn stopThunk(context: *anyopaque) void {
    const self: *Expander = @ptrCast(@alignCast(context));
    self.stop();
}

test "the device id reads its reset default" {
    var expander = Expander{};
    expander.write(file.device_id);
    var buffer: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), expander.read(buffer[0..]));
    try std.testing.expectEqual(file.device_id_value, buffer[0]);
    try std.testing.expect(expander.quiet());
}

test "a write puts the pointer down first, then payload" {
    var expander = Expander{};
    expander.write(0x05);
    expander.write(0xC3);
    try std.testing.expectEqual(@as(u8, 0xC3), expander.registers[0x05]);
    try std.testing.expectEqual(@as(u32, 1), expander.writes);
}

test "the pointer auto-increments through the payload" {
    var expander = Expander{};
    expander.write(0x03);
    expander.write(0x11);
    expander.write(0x22);
    try std.testing.expectEqual(@as(u8, 0x11), expander.registers[0x03]);
    try std.testing.expectEqual(@as(u8, 0x22), expander.registers[0x04]);
    try std.testing.expectEqual(@as(u32, 2), expander.writes);
}

test "a register the part does not have is refused, not folded back in" {
    var expander = Expander{};
    expander.write(0x25);
    try std.testing.expectEqual(@as(u32, 1), expander.bad_pointer);
    try std.testing.expect(!expander.pointed);
    expander.write(0xFF);
    try std.testing.expectEqual(@as(u8, 0), expander.registers[0x05]);
}

test "a payload byte with no pointer accepted lands nowhere" {
    var expander = Expander{};
    expander.write(0x80);
    expander.write(0xAA);
    try std.testing.expectEqual(@as(u32, 0), expander.writes);
    for (expander.registers, 0..) |value, index| {
        if (index == file.device_id) continue;
        try std.testing.expectEqual(@as(u8, 0), value);
    }
}

test "a read serves from the pointer and wraps inside the file" {
    var expander = Expander{};
    expander.registers[0x12] = 0xAA;
    expander.registers[0x13] = 0xBB;
    expander.registers[0x00] = 0xCC;
    expander.write(0x12);
    var buffer: [3]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 3), expander.read(buffer[0..]));
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0xAA, 0xBB, 0xCC }, buffer[0..]);
}

test "a read never serves more than the file holds" {
    var expander = Expander{};
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqual(file.count, expander.read(buffer[0..]));
}

test "a stop ends the transfer so the next one names its own register" {
    var expander = Expander{};
    expander.write(0x02);
    expander.write(0x77);
    expander.stop();
    expander.write(0x08);
    expander.write(0x99);
    try std.testing.expectEqual(@as(u8, 0x77), expander.registers[0x02]);
    try std.testing.expectEqual(@as(u8, 0x99), expander.registers[0x08]);
}

test "in-range payload bytes after a refused pointer are dropped until stop" {
    var expander = Expander{};
    expander.write(0x25);
    expander.write(0x03);
    expander.write(0xAA);
    try std.testing.expectEqual(@as(u32, 1), expander.bad_pointer);
    try std.testing.expectEqual(@as(u32, 2), expander.dropped);
    try std.testing.expectEqual(@as(u32, 0), expander.writes);
    try std.testing.expectEqual(@as(u8, 0), expander.registers[0x03]);
    expander.stop();
    expander.write(0x03);
    expander.write(0x55);
    try std.testing.expectEqual(@as(u8, 0x55), expander.registers[0x03]);
    try std.testing.expectEqual(@as(u32, 1), expander.writes);
}

test "0x11 interrupt mask and 0x13 interrupt status are addressable and cleared on read" {
    var expander = Expander{};
    expander.write(file.irq_mask);
    expander.write(0xF0);
    expander.stop();
    try std.testing.expectEqual(@as(u8, 0xF0), expander.registers[file.irq_mask]);
    try std.testing.expectEqual(@as(u32, 0), expander.bad_pointer);

    // Pins 0..3 unmasked, pins 4..7 masked; raising pins 1 and 5 latches only bit 1.
    expander.setInputs(0x22);
    var buf: [1]u8 = undefined;
    expander.write(file.irq_status);
    try std.testing.expectEqual(@as(usize, 1), expander.read(&buf));
    try std.testing.expectEqual(@as(u8, 0x02), buf[0]);
    expander.stop();
    // Second read sees cleared status.
    expander.write(file.irq_status);
    _ = expander.read(&buf);
    try std.testing.expectEqual(@as(u8, 0x00), buf[0]);
}

test "read-only 0x01 device id and 0x0F input status cannot be overwritten and SW_RST self-clears" {
    var expander = Expander{};
    expander.write(file.io_dir);
    expander.write(0x0F);
    expander.stop();
    expander.write(file.out_state);
    expander.write(0x05);
    expander.stop();

    // Writing without SW_RST to 0x01 is refused.
    expander.write(file.device_id);
    expander.write(0x50);
    expander.stop();
    try std.testing.expectEqual(file.device_id_value, expander.registers[file.device_id]);
    try std.testing.expectEqual(@as(u32, 1), expander.read_only);

    // Writing to 0x0F or 0x13 is refused.
    expander.write(file.in_status);
    expander.write(0xFF);
    expander.stop();
    expander.write(file.irq_status);
    expander.write(0xFF);
    expander.stop();
    try std.testing.expectEqual(@as(u32, 3), expander.read_only);

    // Output pins reflect in 0x0F when not Hi-Z, and pull-ups apply on inputs.
    expander.write(file.pull_en);
    expander.write(0x80);
    expander.stop();
    expander.write(file.pull_sel);
    expander.write(0x80);
    expander.stop();
    var buf: [1]u8 = undefined;
    expander.write(file.in_status);
    _ = expander.read(&buf);
    try std.testing.expectEqual(@as(u8, 0x85), buf[0]);
    expander.stop();

    // SW_RST resets registers and self-clears bit 0.
    expander.write(file.device_id);
    expander.write(file.sw_rst);
    expander.stop();
    try std.testing.expectEqual(@as(u32, 1), expander.resets);
    try std.testing.expectEqual(file.device_id_value, expander.registers[file.device_id]);
    try std.testing.expectEqual(@as(u8, 0), expander.registers[file.io_dir]);
    try std.testing.expectEqual(@as(u8, 0), expander.registers[file.out_state]);
}
