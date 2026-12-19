import { ChangeDetectionStrategy, Component, computed, inject } from '@angular/core';
import { RpcConnectionStore } from '../../core/rpc/rpc-connection.store';
import { DebugStore } from '../../core/stores/debug.store';
import { ExecutionStore } from '../../core/stores/execution.store';
import { ProfileStore } from '../../core/stores/profile.store';
import { SectionKickerComponent } from '../../shared/ui/section-kicker.component';
import { StatusDotComponent } from '../../shared/ui/status-dot.component';
import { formatStackSummary } from '../../shared/utils/stack-math';
import {
  buildIrqHistogram,
  computeNpuUtilization,
  computePspDisplay,
  formatCompactCount,
  formatHwStackHwm,
  toSparklinePoints,
} from './profile-metrics-format';

@Component({
  selector: 'app-profile-metrics-sidebar',
  changeDetection: ChangeDetectionStrategy.OnPush,
  imports: [SectionKickerComponent, StatusDotComponent],
  templateUrl: './profile-metrics-sidebar.component.html',
  styleUrl: './profile-metrics-sidebar.component.css',
})
export class ProfileMetricsSidebarComponent {
  protected readonly rpc = inject(RpcConnectionStore);
  protected readonly execution = inject(ExecutionStore);
  protected readonly profile = inject(ProfileStore);
  private readonly debug = inject(DebugStore);

  protected readonly pacingLabel = computed(() => {
    const r = this.profile.pacingRatio();
    return r === null ? '--' : `${r.toFixed(2)}x`;
  });

  protected readonly pacingBottleneck = computed(() => {
    const r = this.profile.pacingRatio();
    return r !== null && r < 0.35;
  });

  protected readonly pinnedAlertLabel = computed<string | null>(() => {
    const m = this.profile.metrics();
    if (!m) return null;
    if (m.cpu0Pinned && m.cpu1Pinned) return 'CPU0 & CPU1 Pinned';
    if (m.cpu0Pinned) return 'CPU0 Pinned';
    if (m.cpu1Pinned) return 'CPU1 Pinned';
    return null;
  });

  protected readonly cpuSparkPoints = computed(() => toSparklinePoints(this.profile.hostCpuHistory(), 100));
  protected readonly rssSparkPoints = computed(() => toSparklinePoints(this.profile.hostRssHistory(), 64));

  protected readonly irqHistogram = computed(() => {
    const m = this.profile.metrics();
    return m ? buildIrqHistogram(m.irqLatencyBuckets) : [];
  });

  protected readonly npuStats = computed(() => {
    const m = this.profile.metrics();
    return m
      ? computeNpuUtilization(m.npuActiveCycles, m.npuStallCycles)
      : computeNpuUtilization(0n, 0n);
  });

  protected readonly showCpu1Hwm = computed(() => {
    const m = this.profile.metrics();
    if (!m) return false;
    return (
      this.execution.cpu1Attached() ||
      m.cpu1MspLowestSp > 0 ||
      m.cpu1MspMaxUsedBytes > 0 ||
      m.cpu1PspLowestSp > 0 ||
      m.cpu1PspMaxUsedBytes > 0
    );
  });

  protected readonly cpu0Summary = computed(() => formatStackSummary(this.profile.cpu0Stack()));
  protected readonly cpu1Summary = computed(() => formatStackSummary(this.profile.cpu1Stack()));
  protected readonly cpu0Psp = computed(() =>
    computePspDisplay(this.profile.cpu0Stack(), this.debug.cpu0Registers()['psplim'])
  );
  protected readonly cpu1Psp = computed(() =>
    computePspDisplay(this.profile.cpu1Stack(), this.debug.cpu1Registers()['psplim'])
  );

  protected formatRam(usedBytes: number, totalBytes: number): string {
    const usedKb = Math.round(usedBytes / 1024);
    if (totalBytes <= 0) return `${usedKb} KiB`;
    return `${usedKb} / ${Math.round(totalBytes / 1024)} KiB`;
  }

  protected isNonZero(value: bigint): boolean {
    return value > 0n;
  }

  protected formatCount(value: bigint): string {
    return formatCompactCount(value);
  }

  protected formatHwm(lowestSp: number, maxUsedBytes: number): string {
    return formatHwStackHwm(lowestSp, maxUsedBytes);
  }

  protected refreshNow(): void {
    void this.profile.refreshMetrics();
    void this.profile.refreshStacks(this.execution.cpu1Attached());
  }
}
