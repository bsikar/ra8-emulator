import { TestBed } from '@angular/core/testing';
import { Core, type MetricsReport } from 'ra8-rpc-client';
import { RpcConnectionStore } from '../../../src/app/core/rpc/rpc-connection.store';
import { ExecutionStore } from '../../../src/app/core/stores/execution.store';
import { ProfileStore } from '../../../src/app/core/stores/profile.store';
import { ProfileMetricsSidebarComponent } from '../../../src/app/features/profile/profile-metrics-sidebar.component';

const SAMPLE_METRICS: MetricsReport = {
  hostCpuPercent: 28,
  hostRssMb: 142,
  hostThreads: 4,
  cpu0LoadPercent: 64,
  cpu0Pinned: 1,
  cpu0RamUsedBytes: 16_384,
  cpu0RamTotalBytes: 65_536,
  cpu1LoadPercent: 18,
  cpu1Pinned: 0,
  cpu1RamUsedBytes: 8_192,
  cpu1RamTotalBytes: 32_768,
  dmaTransfers: 480n,
  dmaStallCycles: 96n,
  busContentionCycles: 34n,
  irqCount: 320n,
  irqMaxLatencyCycles: 192n,
  irqLatencyBuckets: [20n, 60n, 100n, 80n, 40n, 15n, 5n, 0n],
  npuActiveCycles: 75_000n,
  npuStallCycles: 25_000n,
  cpu0MspLowestSp: 0x2000_1800,
  cpu0MspMaxUsedBytes: 2048,
  cpu0PspLowestSp: 0x2000_0080,
  cpu0PspMaxUsedBytes: 4096,
  cpu1MspLowestSp: 0x2001_0e00,
  cpu1MspMaxUsedBytes: 512,
  cpu1PspLowestSp: 0x2001_0040,
  cpu1PspMaxUsedBytes: 1536,
};

describe('ProfileMetricsSidebarComponent', () => {
  it('renders extended 184B metrics (DMA, IRQ histogram, Ethos-U55 NPU, MSP/PSP HWM), stack alerts, and sparklines', () => {
    TestBed.configureTestingModule({});
    const rpc = TestBed.inject(RpcConnectionStore);
    const execution = TestBed.inject(ExecutionStore);
    const profile = TestBed.inject(ProfileStore);
    rpc.connectionState.set('connected');
    execution.cpu1Attached.set(true);

    profile.metrics.set(SAMPLE_METRICS);
    profile.hostCpuHistory.set([18, 28]);
    profile.hostRssHistory.set([136, 142]);
    profile.pacingRatio.set(0.24);
    profile.cpu0Stack.set({
      core: Core.Cpu0, msp: 0x2000_2000, psp: 0x2000_0400, lowMsp: 0x2000_1800,
      lowPsp: 0x2000_0080, hasStack: true, base: 0x2000_0000, size: 0x2000, overflow: 0,
    });
    profile.cpu1Stack.set({
      core: Core.Cpu1, msp: 0x2001_1000, psp: 0x2001_0100, lowMsp: 0x2001_0e00,
      lowPsp: 0x2001_0040, hasStack: true, base: 0x2001_0000, size: 0x1000, overflow: 0,
    });

    const fixture = TestBed.createComponent(ProfileMetricsSidebarComponent);
    fixture.detectChanges();
    const el: HTMLElement = fixture.nativeElement;
    expect(el.textContent).toContain('METRICS & STACKS');
    expect(el.textContent).toContain('142 MiB');
    expect(el.textContent).toContain('CPU1 PSP');
    expect(el.textContent).toContain('Near PSPLIM');
    expect(el.querySelector('[data-testid="profile-cpu0-psp-alert"]')).not.toBeNull();
    expect(el.querySelector('[data-testid="profile-cpu1-psp-alert"]')).not.toBeNull();
    expect(el.querySelector('[data-testid="profile-pacing-alert"]')?.textContent).toContain('<0.35x');
    expect(el.querySelector('[data-testid="profile-pinned-alert"]')?.textContent).toContain('CPU0 Pinned');
    expect(el.querySelector('[data-testid="profile-cpu-sparkline"] polyline')).not.toBeNull();
    expect(el.querySelector('[data-testid="profile-rss-sparkline"] polyline')).not.toBeNull();

    const dma = el.querySelector('[data-testid="profile-dma-section"]');
    expect(dma?.textContent).toContain('480');
    expect(dma?.textContent).toContain('96 cyc');
    expect(dma?.textContent).toContain('34 cyc');

    const irq = el.querySelector('[data-testid="profile-irq-section"]');
    expect(irq?.textContent).toContain('320');
    expect(irq?.textContent).toContain('max 192 cyc');
    expect(el.querySelectorAll('[data-testid="profile-irq-histogram"] .irq-col').length).toBe(8);

    const npu = el.querySelector('[data-testid="profile-npu-section"]');
    expect(npu?.textContent).toContain('75.0% active');
    expect(npu?.textContent).toContain('25.0%');

    const hwm = el.querySelector('[data-testid="profile-hw-stack-hwm"]');
    expect(hwm?.textContent).toContain('0x20001800');
    expect(hwm?.textContent).toContain('2.0 KiB');
    expect(hwm?.textContent).toContain('0x20010040');
  });
});
