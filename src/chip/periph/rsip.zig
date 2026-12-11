//! Bounded RSIP-E50D peripheral aperture (0x403B_0000..0x403B_0FFF).
//!
//! On RA8D2 and RA8P1 silicon (HUM Ch 52, pp. 3302-3307), the RSIP-E50D
//! hardware register interface is sealed behind vendor procedure blobs rather
//! than a public register map. Unverified register accesses to this window on
//! physical EK-RA8D2 hardware read as zero and do not retain writes.
//!
//! Registering this reserved aperture prevents accesses in
//! 0x403B_0000..0x403B_0FFF (and its Non-secure alias 0x503B_0000..0x503B_0FFF)
//! from falling through to the peripheral bus's sparse shadow cells, which
//! would otherwise alternate 0 / 0xFFFF_FFFF on repeated reads and retain
//! written values. No synthetic registers, canned digests, or fixed entropy are
//! exposed here, and software cryptographic execution on the CPU remains
//! completely decoupled from this peripheral window.
const periph = @import("registry.zig");

/// RSIP-E50D aperture geometry. The peripheral bus folds the Non-secure alias
/// (0x503B_0000..0x503B_0FFF) onto this canonical Secure base.
pub const win_base: u32 = 0x403B_0000;
pub const win_span: u32 = 0x1000;

var sentinel: u8 = 0;

/// Every read across the reserved RSIP window returns zero.
pub fn read(address: u32, width: u3) u32 {
    _ = .{ address, width };
    return 0;
}

/// Every write across the reserved RSIP window is ignored and does not stick.
pub fn write(address: u32, width: u3, value: u32) void {
    _ = .{ address, width, value };
}

/// Non-invasive debugger/bus peek matches readback: always zero.
pub fn peek(address: u32, width: u3) u32 {
    _ = .{ address, width };
    return 0;
}

/// Stateless reserved bus block covering 0x403B_0000..0x403B_0FFF.
pub fn block() periph.Block {
    return .{
        .name = "RSIP",
        .base = win_base,
        .size = win_span,
        .context = &sentinel,
        .readFn = readThunk,
        .writeFn = writeThunk,
        .peekFn = peekThunk,
    };
}

fn readThunk(_: *anyopaque, address: u32, width: u3) u32 {
    return read(address, width);
}

fn writeThunk(_: *anyopaque, address: u32, width: u3, value: u32) void {
    write(address, width, value);
}

fn peekThunk(_: *anyopaque, address: u32, width: u3) u32 {
    return peek(address, width);
}
