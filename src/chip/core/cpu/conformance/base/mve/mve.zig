//! mve: the files of src/chip/core/cpu/conformance/base/mve/.

pub const bitwise_vectors = @import("bitwise_vectors.zig");
pub const float = @import("float/float.zig");
pub const gather = @import("gather/gather.zig");
pub const gather64_vectors = @import("gather64_vectors.zig");
pub const int = @import("int/int.zig");
pub const lane = @import("lane/lane.zig");
pub const lob_tp_vectors = @import("lob_tp_vectors.zig");
pub const modimm_vectors = @import("modimm_vectors.zig");
pub const reduce_vectors = @import("reduce_vectors.zig");
pub const shift_imm_vectors = @import("shift_imm_vectors.zig");
pub const vcmp = @import("vcmp/vcmp.zig");
pub const vctp_vectors = @import("vctp_vectors.zig");
pub const vdup_vectors = @import("vdup_vectors.zig");
pub const vld_il_vectors = @import("vld_il_vectors.zig");
pub const vldr = @import("vldr/vldr.zig");
pub const vmaxv_vectors = @import("vmaxv_vectors.zig");
pub const vpred_vectors = @import("vpred_vectors.zig");
pub const vpst_vectors = @import("vpst_vectors.zig");
pub const widen_vectors = @import("widen_vectors.zig");

test {
    _ = bitwise_vectors;
    _ = float;
    _ = gather;
    _ = gather64_vectors;
    _ = int;
    _ = lane;
    _ = lob_tp_vectors;
    _ = modimm_vectors;
    _ = reduce_vectors;
    _ = shift_imm_vectors;
    _ = vcmp;
    _ = vctp_vectors;
    _ = vdup_vectors;
    _ = vld_il_vectors;
    _ = vldr;
    _ = vmaxv_vectors;
    _ = vpred_vectors;
    _ = vpst_vectors;
    _ = widen_vectors;
}
