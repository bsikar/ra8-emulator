import { ChangeDetectionStrategy, Component, inject } from '@angular/core';
import type { CustodianBoardEntry } from 'ra8-rpc-client';
import { RpcConnectionStore } from '../../core/rpc/rpc-connection.store';
import { CustodianStore } from '../../core/stores/custodian.store';
import { YieldTakeoverModalComponent } from './yield-takeover-modal.component';

@Component({
  selector: 'app-lab-drawer',
  changeDetection: ChangeDetectionStrategy.OnPush,
  imports: [YieldTakeoverModalComponent],
  template: `
    @if (custodian.hasCustodianCap() && custodian.drawerOpen()) {
      <div class="lab-backdrop" (click)="custodian.closeDrawer()">
        <aside
          class="lab-drawer"
          role="dialog"
          aria-label="Bench Custodian Lab Drawer"
          data-testid="lab-bench-drawer"
          (click)="$event.stopPropagation()"
        >
          <div class="lab-head">
            <span class="lab-title">LAB BENCHES</span>
            <div class="lab-head-actions">
              <button
                type="button"
                class="es-ghost-link"
                data-testid="lab-refresh-btn"
                [disabled]="custodian.busy()"
                (click)="custodian.refreshOverview()"
              >
                Refresh
              </button>
              <button
                type="button"
                class="es-ghost-link"
                data-testid="lab-close-btn"
                (click)="custodian.closeDrawer()"
              >
                Close
              </button>
            </div>
          </div>

          @if (custodian.errorMessage(); as err) {
            <div class="lab-err mono">{{ err }}</div>
          }

          <div class="lab-list">
            @if (custodian.boards().length === 0) {
              <div class="lab-empty mono">No bench custodian boards reported.</div>
            }
            @for (board of custodian.boards(); track board.board_id) {
              <div class="lab-card" [attr.data-testid]="'lab-board-' + board.board_id">
                <div class="lab-card-head">
                  <span class="lab-board-id mono">{{ board.board_id }}</span>
                  <span class="lab-state mono">{{ boardState(board) }}</span>
                </div>
                <div class="lab-meta mono">
                  Holder: {{ boardHolder(board) }}
                </div>
                <div class="lab-card-actions">
                  <button
                    type="button"
                    class="lab-btn is-primary"
                    data-testid="lab-takeover-btn"
                    [disabled]="rpc.observeOnly() || custodian.busy()"
                    (click)="custodian.openTakeover(board.board_id)"
                  >
                    Takeover
                  </button>
                  @if (custodian.activeLease()?.board_id === board.board_id) {
                    <button
                      type="button"
                      class="lab-btn"
                      data-testid="lab-release-btn"
                      [disabled]="rpc.observeOnly() || custodian.busy()"
                      (click)="custodian.releaseLease(board.board_id)"
                    >
                      Release
                    </button>
                  }
                </div>
                @if (board.waiters?.length) {
                  <div class="lab-waiters">
                    @for (waiter of board.waiters ?? []; track waiter.waiter_id ?? waiter.id ?? $index) {
                      <div class="lab-waiter-row mono">
                        <span>{{ waiter.who ?? waiter.owner ?? waiter.waiter_id ?? 'waiter' }}</span>
                        <button
                          type="button"
                          class="es-ghost-link"
                          data-testid="lab-cancel-wait-btn"
                          [disabled]="rpc.observeOnly() || custodian.busy()"
                          (click)="cancelWaiter(board, waiter.waiter_id ?? waiter.id ?? '')"
                        >
                          Cancel Wait
                        </button>
                      </div>
                    }
                  </div>
                }
              </div>
            }
          </div>
        </aside>
      </div>
    }
    <app-yield-takeover-modal />
  `,
  styles: [`
    .lab-backdrop { position: fixed; inset: 0; background: rgba(0, 0, 0, 0.45); display: flex; justify-content: flex-end; z-index: 85; }
    .lab-drawer { width: min(380px, 94vw); height: 100%; background: var(--surface-1, #0d1117); border-left: 1px solid var(--border-subtle, #30363d); color: var(--text-primary, #e6edf3); padding: 14px; display: flex; flex-direction: column; gap: 12px; overflow-y: auto; }
    .lab-head { display: flex; align-items: center; justify-content: space-between; }
    .lab-title { font-size: 11px; font-weight: 700; letter-spacing: 0.08em; color: var(--text-muted, #8b949e); }
    .lab-head-actions { display: flex; gap: 8px; }
    .lab-list { display: flex; flex-direction: column; gap: 10px; }
    .lab-empty { font-size: 12px; color: var(--text-muted, #8b949e); padding: 12px 0; }
    .lab-err { font-size: 11px; color: #ffa198; padding: 6px 8px; border-radius: 4px; background: rgba(248, 81, 73, 0.12); }
    .lab-card { padding: 10px; border-radius: 6px; border: 1px solid var(--border-subtle, #30363d); background: var(--surface-2, #161b22); display: flex; flex-direction: column; gap: 6px; }
    .lab-card-head { display: flex; justify-content: space-between; align-items: center; }
    .lab-board-id { font-size: 12px; font-weight: 600; }
    .lab-state { font-size: 11px; color: var(--accent, #58a6ff); }
    .lab-meta { font-size: 11px; color: var(--text-muted, #8b949e); }
    .lab-card-actions { display: flex; gap: 8px; margin-top: 4px; }
    .lab-btn { height: 26px; padding: 0 10px; border-radius: 4px; border: 1px solid var(--border-subtle, #30363d); background: var(--surface-1, #0d1117); color: var(--text-primary, #e6edf3); font-size: 11px; cursor: pointer; }
    .lab-btn.is-primary { border-color: var(--accent, #58a6ff); color: var(--accent, #58a6ff); }
    .lab-btn:disabled { opacity: 0.45; cursor: not-allowed; }
    .lab-waiters { display: flex; flex-direction: column; gap: 4px; padding-top: 6px; border-top: 1px solid var(--border-subtle, #21262d); }
    .lab-waiter-row { display: flex; justify-content: space-between; align-items: center; font-size: 11px; }
  `],
})
export class LabDrawerComponent {
  protected readonly rpc = inject(RpcConnectionStore);
  protected readonly custodian = inject(CustodianStore);

  protected boardState(board: CustodianBoardEntry): string {
    return board.state ?? board.status ?? (board.lease || board.lease_id ? 'leased' : 'free');
  }

  protected boardHolder(board: CustodianBoardEntry): string {
    return board.lease?.holder ?? board.lease?.owner ?? board.holder ?? board.owner ?? 'unclaimed';
  }

  protected cancelWaiter(board: CustodianBoardEntry, waiterId: string): void {
    if (!waiterId) return;
    void this.custodian.cancelWait(board.board_id, waiterId, board.version ?? 0);
  }
}
