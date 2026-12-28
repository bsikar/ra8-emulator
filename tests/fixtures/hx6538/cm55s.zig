//! Source-built bare-metal CM55S fixture for the Himax HX6538 (`hx6538`)
//! dual-Cortex-M55 machine profile.

const scb_cpuid: *const volatile u32 = @ptrFromInt(0xE000_ED00);
const scb_cpacr: *volatile u32 = @ptrFromInt(0xE000_ED88);
const nvic_iser0: *volatile u32 = @ptrFromInt(0xE000_E100);

const mbox_s_status: *const volatile u32 = @ptrFromInt(0x5400_A010);
const mbox_s_clr: *volatile u32 = @ptrFromInt(0x5400_A018);
const mbox_m_trig: *volatile u32 = @ptrFromInt(0x5400_A004);

const shared_base: u32 = 0x3408_0000;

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

extern var _sidata: u32;
extern var _sdata: u32;
extern var _edata: u32;
extern var _sbss: u32;
extern var _ebss: u32;
extern const _estack: u32;

const Entry = ?*const anyopaque;

export const vector_table: [24]Entry linksection(".isr_vector") = blk: {
    var v: [24]Entry = @splat(null);
    v[0] = &_estack;
    v[1] = &Reset_Handler;
    v[2] = &Default_Handler;
    v[3] = &Default_Handler;
    v[4] = &Default_Handler;
    v[5] = &Default_Handler;
    v[6] = &Default_Handler;
    v[7] = &Default_Handler;
    v[11] = &Default_Handler;
    v[12] = &Default_Handler;
    v[14] = &Default_Handler;
    v[15] = &Default_Handler;
    v[16 + 7] = &Mailbox_Handler;
    break :blk v;
};

fn mboxShare(n: u32) *volatile u32 {
    return @ptrFromInt(0x5400_A100 + n * 4);
}

fn mboxMutex(n: u32) *volatile u32 {
    return @ptrFromInt(0x5400_A200 + n * 4);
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

export fn Mailbox_Handler() callconv(.c) void {
    const status = mbox_s_status.*;
    mbox_s_clr.* = status;
    shared.cm55s_mbox_irqs += 1;
    while (mboxMutex(0).* == 0) {}
    if (mboxShare(0).* == 0x4D35_3501) {
        mboxShare(1).* = 0x5335_3502;
        shared.cm55s_boot_seq = 2;
        atomicInc(&shared.excl_counter);
    }
    mboxMutex(0).* = 1;
    mbox_m_trig.* = 2;
}

export fn cm55s_idle_loop() callconv(.c) noreturn {
    while (true) {
        shared.cm55s_loop_ticks += 1;
        asm volatile ("nop" ::: .{ .memory = true });
    }
}

export fn Default_Handler() callconv(.c) noreturn {
    while (true) {
        asm volatile ("wfi");
    }
}

export fn Reset_Handler() callconv(.c) noreturn {
    const sdata: [*]u32 = @ptrCast(&_sdata);
    const edata: [*]u32 = @ptrCast(&_edata);
    const sidata: [*]const u32 = @ptrCast(&_sidata);
    const data_len = @intFromPtr(edata) - @intFromPtr(sdata);
    for (0..data_len / 4) |i| sdata[i] = sidata[i];

    const sbss: [*]u32 = @ptrCast(&_sbss);
    const ebss: [*]u32 = @ptrCast(&_ebss);
    const bss_len = @intFromPtr(ebss) - @intFromPtr(sbss);
    for (0..bss_len / 4) |i| sbss[i] = 0;

    scb_cpacr.* |= 0xF << 20;
    asm volatile ("dsb\nisb" ::: .{ .memory = true });

    shared.cm55s_cpuid = scb_cpuid.*;
    nvic_iser0.* = 1 << 7;
    shared.cm55s_boot_seq = 1;

    while (shared.cm55s_mbox_irqs == 0) {
        asm volatile ("wfi");
    }
    @call(.never_inline, cm55s_idle_loop, .{});
}
