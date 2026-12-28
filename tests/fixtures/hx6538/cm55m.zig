//! Source-built bare-metal CM55M fixture for the Himax HX6538 (`hx6538`)
//! dual-Cortex-M55 machine profile.

const scb_cpuid: *const volatile u32 = @ptrFromInt(0xE000_ED00);
const scb_shcsr: *volatile u32 = @ptrFromInt(0xE000_ED24);
const scb_cfsr: *volatile u32 = @ptrFromInt(0xE000_ED28);
const scb_bfar: *const volatile u32 = @ptrFromInt(0xE000_ED38);
const scb_cpacr: *volatile u32 = @ptrFromInt(0xE000_ED88);
const sau_ctrl: *volatile u32 = @ptrFromInt(0xE000_EDD0);
const dwt_ctrl: *const volatile u32 = @ptrFromInt(0xE000_1000);
const fp_ctrl: *const volatile u32 = @ptrFromInt(0xE000_2000);
const nvic_iser0: *volatile u32 = @ptrFromInt(0xE000_E100);
const nvic_iser1: *volatile u32 = @ptrFromInt(0xE000_E104);

const scu_cm55s_state: *volatile u32 = @ptrFromInt(0x5610_0210);
const scu_cm55s_initsvtor: *volatile u32 = @ptrFromInt(0x5610_0D00);
const scu_cm55s_cpuwait: *volatile u32 = @ptrFromInt(0x5610_0D08);

const mbox_m_status: *const volatile u32 = @ptrFromInt(0x5400_A000);
const mbox_m_clr: *volatile u32 = @ptrFromInt(0x5400_A008);
const mbox_s_trig: *volatile u32 = @ptrFromInt(0x5400_A014);

const uart0_rbr_thr: *volatile u32 = @ptrFromInt(0x5400_3000);
const uart0_ier_dlh: *volatile u32 = @ptrFromInt(0x5400_3004);
const uart0_fcr: *volatile u32 = @ptrFromInt(0x5400_3008);
const uart0_lcr: *volatile u32 = @ptrFromInt(0x5400_300C);
const uart0_lsr: *const volatile u32 = @ptrFromInt(0x5400_3014);
const uart0_cpr: *const volatile u32 = @ptrFromInt(0x5400_30F4);

const timer0_ctrl: *volatile u32 = @ptrFromInt(0x5500_A000);
const timer0_value: *volatile u32 = @ptrFromInt(0x5500_A004);
const timer0_reload: *volatile u32 = @ptrFromInt(0x5500_A008);
const timer0_intclear: *volatile u32 = @ptrFromInt(0x5500_A00C);

const shared_base: u32 = 0x3408_0000;
const shared_ns_base: u32 = 0x2408_0000;
const u55_base_addr: u32 = 0x5302_0000;
const u55_config_addr: u32 = u55_base_addr + 0x28;
const unmapped_mmio: u32 = 0x5303_0000;

const HxSharedState = extern struct {
    magic: u32,
    cm55m_cpuid: u32,
    cm55s_cpuid: u32,
    cm55m_dwt_fpb: u32,
    cm55s_boot_seq: u32,
    timer0_irqs: u32,
    cm55m_mbox_irqs: u32,
    cm55s_mbox_irqs: u32,
    u55_bus_faults: u32,
    u55_bfar: u32,
    pac_usage_faults: u32,
    mve_lob_sum: u32,
    tt_flags: u32,
    excl_counter: u32,
    cm55s_loop_ticks: u32,
    status: u32,
};

const shared: *volatile HxSharedState = @ptrFromInt(shared_base);
const shared_ns: *volatile HxSharedState = @ptrFromInt(shared_ns_base);

extern var _sidata: u32;
extern var _sdata: u32;
extern var _edata: u32;
extern var _sbss: u32;
extern var _ebss: u32;
extern const _estack: u32;

const Entry = ?*const anyopaque;

export const vector_table: [56]Entry linksection(".isr_vector") = blk: {
    var v: [56]Entry = @splat(null);
    v[0] = &_estack;
    v[1] = &Reset_Handler;
    v[2] = &Default_Handler;
    v[3] = &Default_Handler;
    v[4] = &Default_Handler;
    v[5] = &BusFault_Handler;
    v[6] = &UsageFault_Handler;
    v[7] = &Default_Handler;
    v[11] = &Default_Handler;
    v[12] = &Default_Handler;
    v[14] = &Default_Handler;
    v[15] = &Default_Handler;
    v[16 + 7] = &Mailbox_Handler;
    v[16 + 34] = &Timer0_Handler;
    break :blk v;
};

fn mboxShare(n: u32) *volatile u32 {
    return @ptrFromInt(0x5400_A100 + n * 4);
}

fn mboxMutex(n: u32) *volatile u32 {
    return @ptrFromInt(0x5400_A200 + n * 4);
}

fn uart0Init() void {
    uart0_lcr.* = 0x83;
    uart0_rbr_thr.* = 13;
    uart0_ier_dlh.* = 0;
    uart0_lcr.* = 0x03;
    uart0_fcr.* = 0x07;
}

fn uart0Puts(text: []const u8) void {
    for (text) |ch| {
        while ((uart0_lsr.* & 0x20) == 0) {}
        uart0_rbr_thr.* = ch;
    }
}

fn probeBusFaultRead(addr: u32) void {
    // 16-bit ldr r0, [r0, #0]; BusFault_Handler_C advances PC by 2.
    asm volatile (".hword 0x6800"
        :
        : [addr] "{r0}" (addr),
        : .{ .r0 = true, .memory = true });
}

fn probePacbtiMrs() void {
    // 32-bit mrs r0, pac_key_p_0; UsageFault_Handler_C advances PC by 4.
    asm volatile (".hword 0xF3EF, 0x8020" ::: .{ .r0 = true, .memory = true });
}

fn ttQuery(addr: u32) u32 {
    return asm volatile ("tt %[res], %[addr]"
        : [res] "=r" (-> u32),
        : [addr] "r" (addr),
    );
}

fn mveLobKernel() u32 {
    var vec_a: [4]u32 align(16) = .{ 10, 20, 30, 40 };
    var vec_b: [4]u32 align(16) = .{ 1, 2, 3, 4 };
    asm volatile (
        \\vldrw.u32 q0, [%[a]]
        \\vldrw.u32 q1, [%[b]]
        \\vadd.i32 q2, q0, q1
        \\vstrw.32 q2, [%[a]]
        :
        : [a] "r" (&vec_a),
          [b] "r" (&vec_b),
        : .{ .q0 = true, .q1 = true, .q2 = true, .memory = true });

    var acc: u32 = 0;
    var ptr: [*]const u32 = &vec_a;
    const count: u32 = 4;
    var elem: u32 = 0;
    asm volatile (
        \\dls lr, %[cnt]
        \\1:
        \\ldr %[e], [%[p]], #4
        \\add %[acc], %[acc], %[e]
        \\le lr, 1b
        : [acc] "+r" (acc),
          [p] "+r" (ptr),
          [e] "=&r" (elem),
        : [cnt] "r" (count),
        : .{ .lr = true, .cpsr = true, .memory = true });
    return acc;
}

fn atomicInc(ptr: *volatile u32) void {
    var val: u32 = undefined;
    var fail: u32 = undefined;
    while (true) {
        asm volatile (
            \\ldrex %[val], [%[ptr]]
            \\add %[val], %[val], #1
            \\strex %[fail], %[val], [%[ptr]]
            : [val] "=&r" (val),
              [fail] "=&r" (fail),
            : [ptr] "r" (ptr),
            : .{ .memory = true });
        if (fail == 0) break;
    }
}

export fn BusFault_Handler_C(frame: [*]volatile u32) callconv(.c) void {
    const cfsr = scb_cfsr.*;
    if ((cfsr & (1 << 15)) != 0) {
        shared.u55_bfar = scb_bfar.*;
    }
    shared.u55_bus_faults += 1;
    scb_cfsr.* = cfsr;
    frame[6] += 2;
}

export fn UsageFault_Handler_C(frame: [*]volatile u32) callconv(.c) void {
    const cfsr = scb_cfsr.*;
    if ((cfsr & (1 << 16)) != 0) {
        shared.pac_usage_faults += 1;
    }
    scb_cfsr.* = cfsr;
    frame[6] += 4;
}

export fn BusFault_Handler() callconv(.naked) noreturn {
    asm volatile (
        \\tst lr, #4
        \\ite eq
        \\mrseq r0, msp
        \\mrsne r0, psp
        \\b BusFault_Handler_C
    );
}

export fn UsageFault_Handler() callconv(.naked) noreturn {
    asm volatile (
        \\tst lr, #4
        \\ite eq
        \\mrseq r0, msp
        \\mrsne r0, psp
        \\b UsageFault_Handler_C
    );
}

export fn Timer0_Handler() callconv(.c) void {
    timer0_intclear.* = 1;
    shared.timer0_irqs += 1;
}

export fn Mailbox_Handler() callconv(.c) void {
    const status = mbox_m_status.*;
    mbox_m_clr.* = status;
    shared.cm55m_mbox_irqs += 1;
}

export fn hx_done_park() callconv(.c) noreturn {
    while (true) {
        asm volatile ("wfi" ::: .{ .memory = true });
    }
}

export fn Default_Handler() callconv(.c) noreturn {
    shared.status = 0xE000;
    @call(.never_inline, hx_done_park, .{});
}

fn initMemory() void {
    const sdata: [*]u32 = @ptrCast(&_sdata);
    const edata: [*]u32 = @ptrCast(&_edata);
    const sidata: [*]const u32 = @ptrCast(&_sidata);
    const data_len = @intFromPtr(edata) - @intFromPtr(sdata);
    for (0..data_len / 4) |i| sdata[i] = sidata[i];

    const sbss: [*]u32 = @ptrCast(&_sbss);
    const ebss: [*]u32 = @ptrCast(&_ebss);
    const bss_len = @intFromPtr(ebss) - @intFromPtr(sbss);
    for (0..bss_len / 4) |i| sbss[i] = 0;

    const words: [*]volatile u32 = @ptrFromInt(shared_base);
    for (0..16) |i| words[i] = 0;
}

fn probeCoreAndIdau() void {
    scb_cpacr.* |= 0xF << 20;
    scb_shcsr.* |= 7 << 16;
    asm volatile ("dsb\nisb" ::: .{ .memory = true });

    shared.cm55m_cpuid = scb_cpuid.*;
    const dwt_comp = (dwt_ctrl.* >> 28) & 0xF;
    const fpb_code = ((fp_ctrl.* >> 4) & 0x7) | ((fp_ctrl.* >> 9) & 0x38);
    shared.cm55m_dwt_fpb = (dwt_comp << 16) | fpb_code;

    sau_ctrl.* = 2;
    asm volatile ("dsb\nisb" ::: .{ .memory = true });
    const s_itcm = (ttQuery(0x1000_0000) >> 22) & 1;
    const ns_itcm = (ttQuery(0x0000_0000) >> 22) & 1;
    const s_mmio = (ttQuery(0x5400_A000) >> 22) & 1;
    const ns_mmio = (ttQuery(0x4400_A000) >> 22) & 1;
    sau_ctrl.* = 0;
    asm volatile ("dsb\nisb" ::: .{ .memory = true });
    shared.tt_flags = (s_itcm << 0) | (ns_itcm << 1) | (s_mmio << 2) | (ns_mmio << 3);
}

fn probeU55AndTimer() void {
    const u55_id = @as(*const volatile u32, @ptrFromInt(u55_base_addr)).*;
    const u55_cfg = @as(*const volatile u32, @ptrFromInt(u55_config_addr)).*;
    if (u55_id != 0x1006_0000 or u55_cfg != 0x0000_1006) Default_Handler();

    probeBusFaultRead(unmapped_mmio);
    probePacbtiMrs();
    shared.mve_lob_sum = mveLobKernel();

    nvic_iser1.* = 1 << (34 - 32);
    timer0_reload.* = 59;
    timer0_value.* = 59;
    timer0_ctrl.* = (1 << 3) | (1 << 0);
    while (shared.timer0_irqs < 2) {
        asm volatile ("wfi");
    }
    timer0_ctrl.* = 0;
}

fn releaseAndHandshakeCm55s() void {
    if (scu_cm55s_state.* != 0 or scu_cm55s_cpuwait.* != 1 or shared.cm55s_boot_seq != 0) {
        Default_Handler();
    }

    nvic_iser0.* = 1 << 7;
    scu_cm55s_initsvtor.* = 0x3400_0000;
    scu_cm55s_state.* = 1;
    scu_cm55s_cpuwait.* = 0;

    while (shared.cm55s_boot_seq < 1) {
        asm volatile ("nop");
    }

    while (mboxMutex(0).* == 0) {}
    mboxShare(0).* = 0x4D35_3501;
    mboxMutex(0).* = 1;
    mbox_s_trig.* = 1;

    while (shared.cm55m_mbox_irqs == 0) {
        asm volatile ("wfi");
    }

    if (mboxShare(1).* == 0x5335_3502 and shared_ns.cm55s_boot_seq >= 2) {
        atomicInc(&shared.excl_counter);
        shared.magic = 0x4858_4D35;
        shared.status = 1;
        uart0Puts("HX6538 M55 DUAL PASS\n");
    }
}

export fn Reset_Handler() callconv(.c) noreturn {
    initMemory();
    probeCoreAndIdau();

    uart0Init();
    if (uart0_cpr.* == 0x0001_0422) {
        uart0Puts("HX6538 M55 DUAL BOOT\n");
    }

    probeU55AndTimer();
    releaseAndHandshakeCm55s();
    @call(.never_inline, hx_done_park, .{});
}
