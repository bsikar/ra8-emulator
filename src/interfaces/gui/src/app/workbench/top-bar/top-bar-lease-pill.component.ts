import { ChangeDetectionStrategy, Component, computed, inject } from '@angular/core';
import { RpcConnectionStore } from '../../core/rpc/rpc-connection.store';
import { CustodianStore } from '../../core/stores/custodian.store';

function formatRemaining(secs: number): string {
  const m = Math.floor(secs / 60);
  const s = secs % 60;
  return `${m}:${String(s).padStart(2, '0')}`;
}

@Component({
  selector: 'app-top-bar-lease-pill',
  changeDetection: ChangeDetectionStrategy.OnPush,
  template: `
    @if (custodian.hasCustodianCap()) {
      <div class="tb-lease-group">
        <button
          type="button"
          class="tb-chip tb-lab-btn"
          [class.is-active]="custodian.drawerOpen()"
          data-testid="topbar-lab-btn"
          title="Open Bench Custodian Drawer"
          (click)="custodian.toggleDrawer()"
        >
          <span class="tb-chip-kicker">LAB</span>
          <span>{{ custodian.boards().length || 0 }} Boards</span>
        </button>

        @if (custodian.activeLease(); as lease) {
          <div class="tb-lease-pill" data-testid="topbar-lease-pill">
            <span class="tb-lease-board mono">{{ lease.board_id }}</span>
            <span class="tb-lease-ttl mono" data-testid="lease-ttl">{{ ttlLabel() }}</span>
            <button
              type="button"
              class="tb-lease-action"
              data-testid="lease-extend-btn"
              [disabled]="rpc.observeOnly() || custodian.busy()"
              (click)="custodian.extendLease(lease.board_id, 900)"
            >
              +15m
            </button>
            <button
              type="button"
              class="tb-lease-action is-release"
              data-testid="lease-release-btn"
              [disabled]="rpc.observeOnly() || custodian.busy()"
              (click)="custodian.releaseLease(lease.board_id)"
            >
              Release
            </button>
          </div>
        }
      </div>
    }
  `,
  styles: [`
    .tb-lease-group { display: inline-flex; align-items: center; gap: 6px; -webkit-app-region: no-drag; }
    .tb-lab-btn { display: inline-flex; align-items: center; gap: 5px; height: 24px; padding: 0 8px; border-radius: 5px; border: 1px solid var(--border-subtle, #2d3440); background: var(--surface-2, #171b22); color: var(--text-primary, #e6edf3); font-size: 11px; cursor: pointer; }
    .tb-lab-btn.is-active { border-color: var(--accent, #58a6ff); }
    .tb-chip-kicker { color: var(--text-muted, #8b949e); font-weight: 600; letter-spacing: 0.05em; }
    .tb-lease-pill { display: inline-flex; align-items: center; gap: 6px; height: 24px; padding: 0 6px 0 8px; border-radius: 5px; border: 1px solid var(--accent, #58a6ff); background: rgba(88, 166, 255, 0.12); color: var(--text-primary, #e6edf3); font-size: 11px; }
    .tb-lease-board { font-weight: 600; }
    .tb-lease-ttl { color: var(--accent, #58a6ff); }
    .tb-lease-action { height: 18px; padding: 0 6px; border-radius: 3px; border: 1px solid var(--border-subtle, #30363d); background: var(--surface-1, #0d1117); color: var(--text-primary, #e6edf3); font-size: 10px; cursor: pointer; }
    .tb-lease-action:disabled { opacity: 0.45; cursor: not-allowed; }
    .tb-lease-action.is-release { border-color: rgba(248, 81, 73, 0.5); color: #ffa198; }
  `],
})
export class TopBarLeasePillComponent {
  protected readonly rpc = inject(RpcConnectionStore);
  protected readonly custodian = inject(CustodianStore);
  protected readonly ttlLabel = computed(() => formatRemaining(this.custodian.remainingSeconds()));
}
