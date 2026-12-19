import { ChangeDetectionStrategy, Component, computed, inject, signal } from '@angular/core';
import { Core, type CoverageFileEntry } from 'ra8-rpc-client';
import { RpcConnectionStore } from '../../core/rpc/rpc-connection.store';
import { ProfileStore } from '../../core/stores/profile.store';
import { SectionKickerComponent } from '../../shared/ui/section-kicker.component';
import { formatHex32 } from '../../shared/utils/hex';
import { ProfileViewService } from './profile-view.service';

export interface CoverageLineRowView {
  line: number;
  hits: number;
  branchSummary: string | null;
}

@Component({
  selector: 'app-profile-coverage-pane',
  changeDetection: ChangeDetectionStrategy.OnPush,
  imports: [SectionKickerComponent],
  templateUrl: './profile-coverage-pane.component.html',
  styleUrl: './profile-coverage-pane.component.css',
})
export class ProfileCoveragePaneComponent {
  protected readonly rpc = inject(RpcConnectionStore);
  protected readonly profile = inject(ProfileStore);
  private readonly view = inject(ProfileViewService);

  protected readonly fileFilter = signal<string>('');
  protected readonly expandedPaths = signal<ReadonlySet<string>>(new Set());

  protected readonly coreLabel = computed(() =>
    this.view.activeCaptureCore() === Core.Cpu1 ? 'CPU1 · Cortex-M33' : 'CPU0 · Cortex-M85'
  );

  protected readonly filteredFiles = computed<CoverageFileEntry[]>(() => {
    const snap = this.profile.coverage();
    if (!snap) return [];
    const q = this.fileFilter().trim().toLowerCase();
    if (!q) return snap.files;
    return snap.files.filter(
      (f) => f.path.toLowerCase().includes(q) || f.functions.some((fn) => fn.name.toLowerCase().includes(q))
    );
  });

  protected onFilterInput(event: Event): void {
    if (event.target instanceof HTMLInputElement) {
      this.fileFilter.set(event.target.value);
    }
  }

  protected isExpanded(filePath: string): boolean {
    return this.expandedPaths().has(filePath);
  }

  protected toggleExpand(filePath: string): void {
    this.expandedPaths.update((prev) => {
      const next = new Set(prev);
      if (next.has(filePath)) next.delete(filePath);
      else next.add(filePath);
      return next;
    });
  }

  protected pct(hit: number, found: number): number {
    if (found <= 0) return 0;
    return Math.min(100, Math.max(0, (hit * 100) / found));
  }

  protected clampPct(value: number): number {
    return Math.min(100, Math.max(0, value));
  }

  protected barTone(percentage: number): string {
    if (percentage >= 80) return 'is-nominal';
    if (percentage < 50) return 'is-fault';
    return '';
  }

  protected hexAddr(addr: number): string {
    return formatHex32(addr);
  }

  protected lineRowsFor(file: CoverageFileEntry): CoverageLineRowView[] {
    const branchesByLine = new Map<number, { taken: number; notTaken: number; count: number }>();
    for (const br of file.branches) {
      const cur = branchesByLine.get(br.line) ?? { taken: 0, notTaken: 0, count: 0 };
      cur.taken += br.taken;
      cur.notTaken += br.not_taken;
      cur.count += 1;
      branchesByLine.set(br.line, cur);
    }
    return [...file.lines]
      .sort((a, b) => a.line - b.line)
      .map((ln) => {
        const br = branchesByLine.get(ln.line);
        const branchSummary = br ? `BR T:${br.taken} / NT:${br.notTaken}` : null;
        return { line: ln.line, hits: ln.hits, branchSummary };
      });
  }

  protected refresh(): void {
    void this.profile.refreshCoverage(this.view.activeCaptureCore());
  }

  protected reset(): void {
    void this.profile.resetCoverage(this.view.activeCaptureCore());
  }
}
