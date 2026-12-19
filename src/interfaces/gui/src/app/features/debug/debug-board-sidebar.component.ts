import { ChangeDetectionStrategy, Component, inject, signal } from '@angular/core';
import { RpcConnectionStore } from '../../core/rpc/rpc-connection.store';
import { ConsoleStore } from '../../core/stores/console.store';
import { SectionKickerComponent } from '../../shared/ui/section-kicker.component';
import { BoardLivePanelComponent } from '../../workbench/board-live-panel/board-live-panel.component';
import { WorkbenchLayoutStore } from '../../workbench/workbench-layout.store';

@Component({
  selector: 'app-debug-board-sidebar',
  changeDetection: ChangeDetectionStrategy.OnPush,
  imports: [SectionKickerComponent, BoardLivePanelComponent],
  template: `
    <div class="board-side">
      <section class="panel-sec">
        <app-board-live-panel [compact]="true" />
      </section>

      <section class="uart-sec">
        <div class="sec-head">
          <app-section-kicker label="SERIAL · UART" />
          <button
            type="button"
            class="console-btn"
            data-testid="debug-open-console-drawer"
            (click)="openConsoleDrawer()"
          >
            Open Console
          </button>
        </div>
        <form class="tx-form" (submit)="onTxSubmit($event)">
          <input
            type="text"
            class="tx-input mono"
            data-testid="debug-serial-tx-input"
            [value]="txDraft()"
            (input)="onTxInput($event)"
            placeholder="Send command to SCI8..."
          />
          <button type="submit" class="sw-btn" [disabled]="!rpc.isConnected() || rpc.observeOnly()">Send</button>
        </form>
      </section>
    </div>
  `,
  styles: [
    `
      .board-side { display: flex; flex-direction: column; height: 100%; min-width: 0; }
      .panel-sec { padding: 10px 12px; border-bottom: 1px solid var(--es-border); }
      .uart-sec { padding: 10px 12px; display: flex; flex-direction: column; gap: 8px; }
      .sec-head { display: flex; align-items: center; justify-content: space-between; gap: 8px; }
      .sw-btn, .console-btn { border: 1px solid var(--es-border); background: var(--es-interactive); color: var(--es-text-primary); border-radius: var(--es-radius-sm); font-size: 12px; padding: 2px 8px; cursor: pointer; }
      .console-btn { background: transparent; color: var(--es-text-secondary); }
      .sw-btn:disabled { opacity: 0.45; cursor: not-allowed; }
      .tx-form { display: flex; gap: 6px; }
      .tx-input { flex: 1; min-width: 0; background: var(--es-chrome-deep); border: 1px solid var(--es-border); border-radius: var(--es-radius-sm); color: var(--es-text-primary); font-size: 12px; padding: 3px 7px; outline: none; }
      .tx-input:focus { border-color: var(--es-text-kicker); }
    `,
  ],
})
export class DebugBoardSidebarComponent {
  protected readonly rpc = inject(RpcConnectionStore);
  private readonly console = inject(ConsoleStore);
  private readonly layout = inject(WorkbenchLayoutStore);

  protected readonly txDraft = signal<string>('');

  protected openConsoleDrawer(): void {
    this.layout.openBottomDrawer('console');
  }

  protected onTxInput(event: Event): void {
    this.txDraft.set((event.target as HTMLInputElement).value);
  }

  protected async onTxSubmit(event: Event): Promise<void> {
    event.preventDefault();
    const text = this.txDraft().trim();
    if (!text) return;
    this.txDraft.set('');
    if (event.target instanceof HTMLFormElement) event.target.reset();
    await this.console.sendInput(text);
  }
}
