//! Conformance vectors for the base instruction groups of the decode table,
//! one file per group, named after the group (RA8EMU-278, 279, 280).
pub const acq_rel_vectors = @import("acq_rel_vectors.zig");
pub const add = @import("add/add.zig");
pub const barrier_vectors = @import("barrier_vectors.zig");
pub const bitfield_vectors = @import("bitfield_vectors.zig");
pub const bkpt_vectors = @import("bkpt_vectors.zig");
pub const blxns_vectors = @import("blxns_vectors.zig");
pub const branch = @import("branch/branch.zig");
pub const bxns_vectors = @import("bxns_vectors.zig");
pub const cbz_vectors = @import("cbz_vectors.zig");
pub const clrm_vectors = @import("clrm_vectors.zig");
pub const cps_vectors = @import("cps_vectors.zig");
pub const csel_vectors = @import("csel_vectors.zig");
pub const divide_vectors = @import("divide_vectors.zig");
pub const dp = @import("dp/dp.zig");
pub const dsp = @import("dsp/dsp.zig");
pub const exclusive_vectors = @import("exclusive_vectors.zig");
pub const extend = @import("extend/extend.zig");
pub const fp = @import("fp/fp.zig");
pub const hint_vectors = @import("hint_vectors.zig");
pub const imm = @import("imm/imm.zig");
pub const it_vectors = @import("it_vectors.zig");
pub const ldm = @import("ldm/ldm.zig");
pub const ldr = @import("ldr/ldr.zig");
pub const ldrd_strd_vectors = @import("ldrd_strd_vectors.zig");
pub const ldst = @import("ldst/ldst.zig");
pub const lob_vectors = @import("lob_vectors.zig");
pub const long = @import("long/long.zig");
pub const misc_wide_vectors = @import("misc_wide_vectors.zig");
pub const mov_wide_vectors = @import("mov_wide_vectors.zig");
pub const mrs_msr_vectors = @import("mrs_msr_vectors.zig");
pub const mul_acc_vectors = @import("mul_acc_vectors.zig");
pub const mve = @import("mve/mve.zig");
pub const pac_vectors = @import("pac_vectors.zig");
pub const parallel_vectors = @import("parallel_vectors.zig");
pub const pkh_vectors = @import("pkh_vectors.zig");
pub const preload_vectors = @import("preload_vectors.zig");
pub const push_pop_vectors = @import("push_pop_vectors.zig");
pub const reverse_vectors = @import("reverse_vectors.zig");
pub const sat16_vectors = @import("sat16_vectors.zig");
pub const sat_arith_vectors = @import("sat_arith_vectors.zig");
pub const saturate_vectors = @import("saturate_vectors.zig");
pub const sel_vectors = @import("sel_vectors.zig");
pub const sg_vectors = @import("sg_vectors.zig");
pub const shift = @import("shift/shift.zig");
pub const sp_arith_vectors = @import("sp_arith_vectors.zig");
pub const special_data_vectors = @import("special_data_vectors.zig");
pub const svc_vectors = @import("svc_vectors.zig");
pub const table_branch_vectors = @import("branch/table_vectors.zig");
pub const tt_vectors = @import("tt_vectors.zig");
pub const udf_vectors = @import("udf_vectors.zig");
pub const umaal_vectors = @import("umaal_vectors.zig");
pub const usad8_vectors = @import("usad8_vectors.zig");
pub const vlldm = @import("vlldm/vlldm.zig");
pub const vscclrm_vectors = @import("vscclrm_vectors.zig");

/// The group named by every base vector, for the coverage table.
pub const covered: []const []const u8 = &(acq_rel_vectors.covered ++
    add.sub.vectors.covered ++
    add.sub.wide_vectors.covered ++
    barrier_vectors.covered ++
    bitfield_vectors.covered ++
    bkpt_vectors.covered ++
    blxns_vectors.covered ++
    branch.future_vectors.covered ++
    branch.vectors.covered ++
    branch.wide_vectors.covered ++
    bxns_vectors.covered ++
    cbz_vectors.covered ++
    clrm_vectors.covered ++
    cps_vectors.covered ++
    csel_vectors.covered ++
    divide_vectors.covered ++
    dp.reg_vectors.covered ++
    dp.shifted_vectors.covered ++
    dsp.dual_vectors.covered ++
    dsp.long_mul_vectors.covered ++
    dsp.mul16_vectors.covered ++
    dsp.mulhi_vectors.covered ++
    exclusive_vectors.covered ++
    extend.b16_vectors.covered ++
    extend.vectors.covered ++
    extend.wide_vectors.covered ++
    fp.arith_vectors.covered ++
    fp.convert_vectors.covered ++
    fp.directed_vectors.covered ++
    fp.mem_vectors.covered ++
    fp.move_vectors.covered ++
    fp.system_vectors.covered ++
    fp.unary_vectors.covered ++
    hint_vectors.covered ++
    imm.arith_vectors.covered ++
    imm.logic_vectors.covered ++
    it_vectors.covered ++
    ldm.stm.vectors.covered ++
    ldm.stm.wide_vectors.covered ++
    ldr.literal.vectors.covered ++
    ldr.literal.wide_vectors.covered ++
    ldrd_strd_vectors.covered ++
    ldst.imm_vectors.covered ++
    ldst.reg.vectors.covered ++
    ldst.reg.wide_vectors.covered ++
    ldst.wide_vectors.covered ++
    lob_vectors.covered ++
    long.mul_vectors.covered ++
    long.shift.reg_vectors.covered ++
    long.shift.sat64_vectors.covered ++
    long.shift.sat_vectors.covered ++
    long.shift.vectors.covered ++
    misc_wide_vectors.covered ++
    mov_wide_vectors.covered ++
    mrs_msr_vectors.covered ++
    mul_acc_vectors.covered ++
    mve.float.cvt.fixed_vectors.covered ++
    mve.float.cvt.half_vectors.covered ++
    mve.float.cvt.int_vectors.covered ++
    mve.float.fma_vectors.covered ++
    mve.float.maxnm_vectors.covered ++
    mve.float.maxnma_vectors.covered ++
    mve.float.maxnmv_vectors.covered ++
    mve.float.rint_vectors.covered ++
    mve.float.scalar_vectors.covered ++
    mve.float.unary_vectors.covered ++
    mve.float.vcadd_vectors.covered ++
    mve.float.vcmla_vectors.covered ++
    mve.float.vcmul_vectors.covered ++
    mve.float.vectors.covered ++
    mve.gather64_vectors.covered ++
    mve.gather.imm_vectors.covered ++
    mve.gather.vectors.covered ++
    mve.bitwise_vectors.covered ++
    mve.modimm_vectors.covered ++
    mve.widen_vectors.covered ++
    mve.shift_imm_vectors.covered ++
    mve.int.mulh_vectors.covered ++
    mve.int.pair_vectors.covered ++
    mve.int.scalar_vectors.covered ++
    mve.int.shift_vectors.covered ++
    mve.int.vectors.covered ++
    mve.int.vmla_vectors.covered ++
    mve.int.vqdmlah_vectors.covered ++
    mve.lane.move_vectors.covered ++
    mve.lane.pair_vectors.covered ++
    mve.lob_tp_vectors.covered ++
    mve.vcmp.fp_vectors.covered ++
    mve.vcmp.vectors.covered ++
    mve.vctp_vectors.covered ++
    mve.vdup_vectors.covered ++
    mve.vld_il_vectors.covered ++
    mve.vldr.vectors.covered ++
    mve.vldr.wide_vectors.covered ++
    mve.vmaxv_vectors.covered ++
    mve.reduce_vectors.covered ++
    mve.vpred_vectors.covered ++
    mve.vpst_vectors.covered ++
    pac_vectors.covered ++
    parallel_vectors.covered ++
    pkh_vectors.covered ++
    preload_vectors.covered ++
    push_pop_vectors.covered ++
    reverse_vectors.covered ++
    sat16_vectors.covered ++
    sat_arith_vectors.covered ++
    saturate_vectors.covered ++
    sel_vectors.covered ++
    sg_vectors.covered ++
    shift.imm_vectors.covered ++
    shift.reg_vectors.covered ++
    sp_arith_vectors.covered ++
    special_data_vectors.covered ++
    svc_vectors.covered ++
    table_branch_vectors.covered ++
    tt_vectors.covered ++
    udf_vectors.covered ++
    umaal_vectors.covered ++
    usad8_vectors.covered ++
    vlldm.vlstm.t2_vectors.covered ++
    vlldm.vlstm.vectors.covered ++
    vscclrm_vectors.covered);

test {
    _ = acq_rel_vectors;
    _ = add;
    _ = barrier_vectors;
    _ = bitfield_vectors;
    _ = bkpt_vectors;
    _ = blxns_vectors;
    _ = branch;
    _ = bxns_vectors;
    _ = cbz_vectors;
    _ = clrm_vectors;
    _ = cps_vectors;
    _ = csel_vectors;
    _ = divide_vectors;
    _ = dp;
    _ = dsp;
    _ = exclusive_vectors;
    _ = extend;
    _ = fp;
    _ = hint_vectors;
    _ = imm;
    _ = it_vectors;
    _ = ldm;
    _ = ldr;
    _ = ldrd_strd_vectors;
    _ = ldst;
    _ = lob_vectors;
    _ = long;
    _ = misc_wide_vectors;
    _ = mov_wide_vectors;
    _ = mrs_msr_vectors;
    _ = mul_acc_vectors;
    _ = mve;
    _ = pac_vectors;
    _ = parallel_vectors;
    _ = pkh_vectors;
    _ = preload_vectors;
    _ = push_pop_vectors;
    _ = reverse_vectors;
    _ = sat16_vectors;
    _ = sat_arith_vectors;
    _ = saturate_vectors;
    _ = sel_vectors;
    _ = sg_vectors;
    _ = shift;
    _ = sp_arith_vectors;
    _ = special_data_vectors;
    _ = svc_vectors;
    _ = table_branch_vectors;
    _ = tt_vectors;
    _ = udf_vectors;
    _ = umaal_vectors;
    _ = usad8_vectors;
    _ = vlldm;
    _ = vscclrm_vectors;
}
