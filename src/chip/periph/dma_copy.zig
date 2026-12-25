//! Chunked bulk copy helper for contiguous incrementing DMAC/DTC block
//! transfers (RA8EMU-1516). Falls back cleanly to unit-by-unit copying on
//! forward overlap, 32-bit address wrap, or mid-chunk bus fault so faulting
//! addresses and overlap pattern repeats remain bit-exact.
const std = @import("std");

/// Copy `units` items of `width` bytes from `src_ptr.*` to `dst_ptr.*` with
/// both addresses incrementing, advancing both pointers by every moved unit
/// and returning the exact number of units moved before completion or fault.
pub fn copyIncrementing(memory: anytype, src_ptr: *u32, dst_ptr: *u32, width: u32, units: u32) u32 {
    var buf: [256]u8 = undefined;
    const chunk_cap: u32 = @intCast(buf.len / width);
    var src = src_ptr.*;
    var dst = dst_ptr.*;
    var moved: u32 = 0;

    while (moved < units) {
        const batch = @min(units - moved, chunk_cap);
        const bytes = batch * width;
        if (!canChunkForward(src, dst, bytes)) break;
        memory.read(src, buf[0..bytes]) catch break;
        memory.write(dst, buf[0..bytes]) catch break;
        src +%= bytes;
        dst +%= bytes;
        moved += batch;
    }

    if (moved < units) {
        moved += copyTailUnits(memory, &src, &dst, width, units - moved);
    }
    src_ptr.* = src;
    dst_ptr.* = dst;
    return moved;
}

fn copyTailUnits(memory: anytype, src_ptr: *u32, dst_ptr: *u32, width: u32, remaining: u32) u32 {
    var cell: [4]u8 = undefined;
    var src = src_ptr.*;
    var dst = dst_ptr.*;
    var done: u32 = 0;
    while (done < remaining) : (done += 1) {
        const slice = cell[0..width];
        memory.read(src, slice) catch break;
        memory.write(dst, slice) catch break;
        src +%= width;
        dst +%= width;
    }
    src_ptr.* = src;
    dst_ptr.* = dst;
    return done;
}

fn canChunkForward(src: u32, dst: u32, bytes: u32) bool {
    if (bytes == 0) return false;
    const span = bytes - 1;
    if (src > std.math.maxInt(u32) - span or dst > std.math.maxInt(u32) - span) return false;
    return !(dst > src and dst < src + bytes);
}
