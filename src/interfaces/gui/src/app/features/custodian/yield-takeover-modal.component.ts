import { ChangeDetectionStrategy, Component, inject, signal } from '@angular/core';
import { CustodianStore } from '../../core/stores/custodian.store';

@Component({
  selector: 'app-yield-takeover-modal',
  changeDetection: ChangeDetectionStrategy.OnPush,
  template: `
    @if (custodian.takeoverBoard(); as boardId) {
      <div class="yt-backdrop" (click)="custodian.closeTakeover()">
        <div
          class="yt-modal"
          role="dialog"
          aria-modal="true"
          aria-label="Reserve Shared Board"
          data-testid="yield-takeover-modal"
          (click)="$event.stopPropagation()"
        >
          <div class="yt-head">
            <span class="yt-title">Reserve Shared Board</span>
            <span class="mono yt-board">{{ boardId }}</span>
          </div>

          <label class="yt-field">
            <span class="yt-label">Duration</span>
            <select
              class="es-select mono"
              data-testid="takeover-duration-select"
              [value]="durationSec()"
              (change)="onDurationChange($event)"
            >
              <option value="1200">20 minutes (Default)</option>
              <option value="2400">40 minutes</option>
              <option value="3600">60 minutes</option>
            </select>
          </label>

          <label class="yt-field">
            <span class="yt-label">Reason</span>
            <input
              type="text"
              class="es-input"
              data-testid="takeover-why-input"
              [value]="why()"
              placeholder="Interactive debugging session"
              (input)="onWhyInput($event)"
            />
          </label>

          <label class="yt-check">
            <input
              type="checkbox"
              data-testid="takeover-halt-checkbox"
              [checked]="haltPreservedHuman()"
              (change)="onHaltToggle($event)"
            />
            <span>Pause &amp; save the current user&#39;s session before taking over</span>
          </label>

          @if (custodian.errorMessage(); as err) {
            <div class="yt-error mono">{{ err }}</div>
          }

          <div class="yt-actions">
            <button
              type="button"
              class="es-ghost-link"
              data-testid="takeover-cancel-btn"
              (click)="custodian.closeTakeover()"
            >
              Cancel
            </button>
            <button
              type="button"
              class="yt-confirm"
              data-testid="takeover-confirm-btn"
              [disabled]="custodian.busy()"
              (click)="confirm(boardId)"
            >
              Reserve Board
            </button>
          </div>
        </div>
      </div>
    }
  `,
  styles: [`
    .yt-backdrop { position: fixed; inset: 0; background: rgba(0, 0, 0, 0.55); display: flex; align-items: center; justify-content: center; z-index: 95; }
    .yt-modal { width: min(400px, 92vw); padding: 16px; border-radius: 8px; border: 1px solid var(--border-subtle, #30363d); background: var(--surface-1, #0d1117); color: var(--text-primary, #e6edf3); display: flex; flex-direction: column; gap: 12px; box-shadow: 0 16px 40px rgba(0, 0, 0, 0.5); }
    .yt-head { display: flex; justify-content: space-between; align-items: center; }
    .yt-title { font-size: 13px; font-weight: 600; }
    .yt-board { font-size: 12px; color: var(--accent, #58a6ff); }
    .yt-field { display: flex; flex-direction: column; gap: 4px; font-size: 12px; }
    .yt-label { color: var(--text-muted, #8b949e); }
    .yt-check { display: flex; align-items: center; gap: 8px; font-size: 12px; cursor: pointer; }
    .yt-error { color: #ffa198; font-size: 12px; padding: 6px 8px; border-radius: 4px; background: rgba(248, 81, 73, 0.12); }
    .yt-actions { display: flex; justify-content: flex-end; gap: 8px; margin-top: 4px; }
    .yt-confirm { height: 28px; padding: 0 14px; border-radius: 5px; border: 1px solid var(--accent, #58a6ff); background: var(--accent, #58a6ff); color: #0b0f14; font-size: 12px; font-weight: 600; cursor: pointer; }
    .yt-confirm:disabled { opacity: 0.5; cursor: not-allowed; }
  `],
})
export class YieldTakeoverModalComponent {
  protected readonly custodian = inject(CustodianStore);
  protected readonly durationSec = signal<number>(1200);
  protected readonly why = signal<string>('interactive debug');
  protected readonly haltPreservedHuman = signal<boolean>(true);

  protected onDurationChange(event: Event): void {
    const val = Number((event.target as HTMLSelectElement).value);
    if (Number.isFinite(val) && val > 0) this.durationSec.set(val);
  }

  protected onWhyInput(event: Event): void {
    this.why.set((event.target as HTMLInputElement).value);
  }

  protected onHaltToggle(event: Event): void {
    this.haltPreservedHuman.set((event.target as HTMLInputElement).checked);
  }

  protected confirm(boardId: string): void {
    void this.custodian.takeBoard(boardId, this.durationSec(), this.why().trim() || 'interactive debug', this.haltPreservedHuman());
  }
}
