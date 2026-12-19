//! Flat wire structs for host and guest device telemetry (RA8EMU-1241, RA8EMU-1414).

/// Exact encoded byte length of `MetricsReport` (zero padding, little-endian).
pub const metrics_report_bytes: usize = 184;

/// Host process health, simulated guest device metrics, and hardware profiling counters.
/// All fields are serialized sequentially without padding per codec rules.
pub const MetricsReport = struct {
    // Bytes 0..31: Host and dual-core load/RAM telemetry (RA8EMU-1241).
    host_cpu_percent: u32 = 0, // offset 0 (4B)
    host_rss_mb: u32 = 0, // offset 4 (4B)
    host_threads: u32 = 0, // offset 8 (4B)
    cpu0_load_percent: u8 = 0, // offset 12 (1B)
    cpu0_pinned: u8 = 0, // offset 13 (1B)
    cpu0_ram_used_bytes: u32 = 0, // offset 14 (4B)
    cpu0_ram_total_bytes: u32 = 0, // offset 18 (4B)
    cpu1_load_percent: u8 = 0, // offset 22 (1B)
    cpu1_pinned: u8 = 0, // offset 23 (1B)
    cpu1_ram_used_bytes: u32 = 0, // offset 24 (4B)
    cpu1_ram_total_bytes: u32 = 0, // offset 28 (4B)

    // Bytes 32..55: Bus / DMAC contention counters (RA8EMU-1414).
    dma_transfers: u64 = 0, // offset 32 (8B)
    dma_stall_cycles: u64 = 0, // offset 40 (8B)
    bus_contention_cycles: u64 = 0, // offset 48 (8B)

    // Bytes 56..135: NVIC IRQ latency count, max, and 8 power-of-2 cycle buckets.
    irq_count: u64 = 0, // offset 56 (8B)
    irq_max_latency_cycles: u64 = 0, // offset 64 (8B)
    irq_latency_bucket_0: u64 = 0, // offset 72 (8B): <8 cycles
    irq_latency_bucket_1: u64 = 0, // offset 80 (8B): 8..15 cycles
    irq_latency_bucket_2: u64 = 0, // offset 88 (8B): 16..31 cycles
    irq_latency_bucket_3: u64 = 0, // offset 96 (8B): 32..63 cycles
    irq_latency_bucket_4: u64 = 0, // offset 104 (8B): 64..127 cycles
    irq_latency_bucket_5: u64 = 0, // offset 112 (8B): 128..255 cycles
    irq_latency_bucket_6: u64 = 0, // offset 120 (8B): 256..511 cycles
    irq_latency_bucket_7: u64 = 0, // offset 128 (8B): >=512 cycles

    // Bytes 136..151: Ethos-U55 NPU cycle counters.
    npu_active_cycles: u64 = 0, // offset 136 (8B)
    npu_stall_cycles: u64 = 0, // offset 144 (8B)

    // Bytes 152..183: Per-core MSP and PSP stack high-water marks.
    cpu0_msp_lowest_sp: u32 = 0, // offset 152 (4B)
    cpu0_msp_max_used_bytes: u32 = 0, // offset 156 (4B)
    cpu0_psp_lowest_sp: u32 = 0, // offset 160 (4B)
    cpu0_psp_max_used_bytes: u32 = 0, // offset 164 (4B)
    cpu1_msp_lowest_sp: u32 = 0, // offset 168 (4B)
    cpu1_msp_max_used_bytes: u32 = 0, // offset 172 (4B)
    cpu1_psp_lowest_sp: u32 = 0, // offset 176 (4B)
    cpu1_psp_max_used_bytes: u32 = 0, // offset 180 (4B)
};
