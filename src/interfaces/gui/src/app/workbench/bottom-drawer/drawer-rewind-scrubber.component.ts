import { ChangeDetectionStrategy, Component, computed, inject } from '@angular/core';
import { RpcConnectionStore } from '../../core/rpc/rpc-connection.store';
import { RewindViewportStore } from '../../core/stores/rewind-viewport.store';
import { RewindStore } from '../../core/stores/rewind.store';

@Component({
  selector: 'app-drawer-rewind-scrubber',
  changeDetection: ChangeDetectionStrategy.OnPush,
  template: `
    <div class="scrubber-shell" data-testid="drawer-rewind-scrubber">
      <div class="scrubber-row">
        <button
          type="button"
          class="step-back-btn"
          data-testid="drawer-rewind-step-back-btn"
          [disabled]="!canModify()"
          (click)="onStepBack()"
        >
          Step Back
        </button>

        <input
          type="range"
          class="round-slider"
          data-testid="drawer-rewind-slider"
          [min]="bounds().min"
          [max]="bounds().max"
          [value]="cursorRound()"
          [disabled]="!canScrub()"
          aria-label="Rewind round scrubber"
          (change)="onSliderChange($event)"
        />

        <span class="readout mono" data-testid="drawer-rewind-readout">
          Branch {{ activeBranch() }} · Step {{ cursorRound() }} / {{ bounds().max }} ({{ checkpointCount() }} checkpoints)
        </span>
      </div>

      @if (checkpoints().length > 0) {
        <div class="cp-strip" data-testid="drawer-rewind-checkpoints">
          @for (cp of checkpoints(); track cp.id) {
            <button
              type="button"
              class="cp-chip mono"
              [class.is-cursor]="cp.r.toString() === cursorRound()"
              [disabled]="!canModify()"
              (click)="seekRound(cp.r)"
            >
              Checkpoint #{{ cp.id }} &#64; {{ cp.r }}
            </button>
          }
        </div>
      }
    </div>
  `,
  styles: [
    `
      .scrubber-shell {
        display: flex;
        flex-direction: column;
        gap: 6px;
        padding: 8px 12px;
        border-bottom: 1px solid var(--es-divider);
        background: var(--es-chrome-deep);
      }
      .scrubber-row {
        display: flex;
        align-items: center;
        gap: 10px;
        flex-wrap: wrap;
      }
      .step-back-btn,
      .cp-chip {
        border: 1px solid var(--es-border);
        border-radius: var(--es-radius-sm);
        background: var(--es-interactive);
        color: var(--es-text-primary);
        padding: 3px 9px;
        font-size: 12px;
        cursor: pointer;
      }
      .step-back-btn:disabled,
      .cp-chip:disabled {
        opacity: 0.45;
        cursor: not-allowed;
      }
      .cp-chip.is-cursor {
        border-color: var(--es-signal-cursor);
        color: var(--es-signal-cursor);
      }
      .round-slider {
        flex: 1;
        min-width: 140px;
        accent-color: var(--es-signal-cursor);
      }
      .readout {
        font-size: 12px;
        color: var(--es-text-secondary);
        white-space: nowrap;
      }
      .cp-strip {
        display: flex;
        flex-wrap: wrap;
        gap: 6px;
      }
    `,
  ],
})
export class DrawerRewindScrubberComponent {
  protected readonly rewind = inject(RewindStore);
  protected readonly rewindViewport = inject(RewindViewportStore);
  private readonly rpc = inject(RpcConnectionStore);

  protected readonly canModify = computed(
    () => this.rpc.isConnected() && this.rpc.sessionLoaded() && !this.rpc.observeOnly()
  );

  protected readonly bounds = computed(() => {
    const vp = this.rewindViewport.viewport();
    if (vp) {
      const min = Number(vp.viewportStartR);
      const max = Math.max(min, Number(vp.totalEndR || vp.viewportEndR));
      return { min, max };
    }
    const active = this.rewind.branches().find((b) => b.isLive) ?? this.rewind.branches()[0] ?? null;
    const min = active ? (active.parent === active.id ? 0 : Number(active.forkR)) : 0;
    const max = active ? Math.max(min, Number(active.recordedEndR)) : 0;
    return { min, max };
  });

  protected readonly canScrub = computed(
    () => this.canModify() && this.bounds().max > this.bounds().min
  );

  protected readonly activeBranch = computed(() => {
    const vp = this.rewindViewport.viewport();
    if (vp) return vp.cursor.branch;
    const active = this.rewind.branches().find((b) => b.isLive) ?? this.rewind.branches()[0] ?? null;
    return active?.id ?? 0;
  });

  protected readonly cursorRound = computed(() => {
    const vp = this.rewindViewport.viewport();
    if (vp && vp.hasHistory) return vp.cursor.r.toString();
    return String(this.bounds().max);
  });

  protected readonly checkpoints = computed(() => this.rewindViewport.viewport()?.checkpoints ?? []);
  protected readonly checkpointCount = computed(() => this.checkpoints().length);

  protected onStepBack(): void {
    void this.rewindViewport.stepBack();
  }

  protected onSliderChange(event: Event): void {
    const input = event.target as HTMLInputElement | null;
    if (!input) return;
    const parsed = Number.parseInt(input.value, 10);
    if (!Number.isFinite(parsed) || parsed < 0) return;
    void this.rewind.seekPoint(this.activeBranch(), parsed);
  }

  protected seekRound(round: bigint): void {
    void this.rewind.seekPoint(this.activeBranch(), round);
  }
}
