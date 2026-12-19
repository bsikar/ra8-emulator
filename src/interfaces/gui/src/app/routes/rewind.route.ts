import { ChangeDetectionStrategy, Component, effect, inject, signal } from '@angular/core';
import { RpcConnectionStore } from '../core/rpc/rpc-connection.store';
import { RewindStore } from '../core/stores/rewind.store';
import { RewindBranchSidebarComponent } from '../features/rewind/rewind-branch-sidebar.component';
import { RewindDagCanvasComponent } from '../features/rewind/rewind-dag-canvas.component';
import { RewindDiffPaneComponent } from '../features/rewind/rewind-diff-pane.component';
import { type RewindBookmark } from '../features/rewind/rewind-model';
import { RewindTransportBarComponent } from '../features/rewind/rewind-transport-bar.component';
import { SectionKickerComponent } from '../shared/ui/section-kicker.component';
import { SplitPaneComponent } from '../shared/ui/split-pane.component';
import { TonalButtonComponent } from '../shared/ui/tonal-button.component';

@Component({
  selector: 'app-rewind-route',
  changeDetection: ChangeDetectionStrategy.OnPush,
  imports: [
    SplitPaneComponent,
    SectionKickerComponent,
    TonalButtonComponent,
    RewindTransportBarComponent,
    RewindBranchSidebarComponent,
    RewindDagCanvasComponent,
    RewindDiffPaneComponent,
  ],
  template: `
    <div class="rewind-shell">
      @if (rewind.historySupported()) {
        <app-rewind-transport-bar (bookmarkCreated)="onBookmarkCreated($event)" />
        <div class="rewind-body">
          <app-split-pane primarySize="280px" persistKey="rewind-left" [minPrimaryPx]="220" [minSecondaryPx]="400">
            <app-rewind-branch-sidebar pane-primary [bookmarks]="bookmarks()" />
            <app-split-pane pane-secondary direction="vertical" primarySize="52%" persistKey="rewind-right-v" [minPrimaryPx]="180" [minSecondaryPx]="180">
              <app-rewind-dag-canvas
                pane-primary
                [bookmarks]="bookmarks()"
                [pointASelected]="pointA()"
                [pointBSelected]="pointB()"
                (diffPairRequested)="onDiffPairRequested($event)"
              />
              <app-rewind-diff-pane
                pane-secondary
                [pointA]="pointA()"
                [pointB]="pointB()"
                (pointsChanged)="onPointsChanged($event)"
              />
            </app-split-pane>
          </app-split-pane>
        </div>
      } @else {
        <div class="rewind-empty-wrap" data-testid="rewind-empty-state">
          <div class="rewind-empty-card">
            <app-section-kicker label="EXECUTION BRANCHES" />
            <h2 class="rewind-empty-title">Time-Travel History Not Enabled</h2>
            <p class="es-meta rewind-empty-desc">
              Start the native emulator daemon with <span class="mono">--history</span> to record deterministic checkpoints,
              branch timelines, and state diffs.
            </p>
            <code class="rewind-cmd mono" data-testid="rewind-history-cmd">{{ historyCmd }}</code>
            <div class="rewind-empty-actions">
              <app-tonal-button testId="rewind-copy-cmd-btn" (pressed)="copyHistoryCommand()">
                {{ copied() ? 'Copied Command' : 'Copy --history Command' }}
              </app-tonal-button>
            </div>
          </div>
        </div>
      }
    </div>
  `,
  styles: [
    `
      :host { display: block; height: 100%; min-height: 0; min-width: 0; }
      .rewind-shell { display: flex; flex-direction: column; height: 100%; min-width: 0; background: var(--es-canvas); }
      .rewind-body { flex: 1; min-height: 0; min-width: 0; }
      .rewind-empty-wrap { flex: 1; display: grid; place-items: center; padding: 24px; }
      .rewind-empty-card {
        width: min(560px, 100%);
        background: var(--es-container);
        border: 1px solid var(--es-border);
        border-radius: var(--es-radius-xl);
        padding: 24px;
        display: flex;
        flex-direction: column;
        gap: 12px;
      }
      .rewind-empty-title { margin: 0; font-size: 16px; font-weight: 500; color: var(--es-text-primary); }
      .rewind-empty-desc { margin: 0; line-height: 1.5; }
      .rewind-cmd {
        display: block;
        padding: 10px 12px;
        border: 1px solid var(--es-border);
        border-radius: var(--es-radius-md);
        background: var(--es-chrome);
        color: var(--es-text-secondary);
        font-size: 12px;
        overflow-x: auto;
        white-space: nowrap;
      }
      .rewind-empty-actions { display: flex; gap: 8px; padding-top: 4px; }
    `,
  ],
})
export class RewindRouteComponent {
  private readonly rpc = inject(RpcConnectionStore);
  protected readonly rewind = inject(RewindStore);

  protected readonly bookmarks = this.rewind.bookmarks;
  protected readonly pointA = signal<string>('0');
  protected readonly pointB = signal<string>('latest');
  protected readonly copied = signal<boolean>(false);
  protected readonly historyCmd = 'ra8_emulator serve --history ./history.dir <firmware.elf>';

  constructor() {
    effect(() => {
      if (this.rpc.isConnected()) void this.rewind.refreshBranches();
    });
  }

  protected copyHistoryCommand(): void {
    if (typeof navigator !== 'undefined' && navigator.clipboard?.writeText) {
      void navigator.clipboard.writeText(this.historyCmd);
    }
    this.copied.set(true);
    this.rpc.pushToast('Copied --history launch command', 'neutral');
    setTimeout(() => this.copied.set(false), 1800);
  }

  protected onBookmarkCreated(bm: RewindBookmark): void {
    this.rewind.addBookmark(bm);
  }

  protected onPointsChanged(evt: { pointA: string; pointB: string }): void {
    this.pointA.set(evt.pointA);
    this.pointB.set(evt.pointB);
  }

  protected onDiffPairRequested(evt: { pointA: string; pointB: string }): void {
    this.pointA.set(evt.pointA);
    this.pointB.set(evt.pointB);
    if (this.rpc.isConnected()) {
      void this.rewind.compareDiff(evt.pointA, evt.pointB);
    }
  }
}
