import { ChangeDetectionStrategy, Component, OnInit, computed, effect, inject, signal } from '@angular/core';
import { type TargetEntry } from 'ra8-rpc-client';
import { RpcConnectionStore } from '../core/rpc/rpc-connection.store';
import { BuildStore } from '../core/stores/build.store';
import { RecentElfStore } from '../core/stores/recent-elf.store';
import { TargetsStore, targetKeyFor } from '../core/stores/targets.store';
import { SectionKickerComponent } from '../shared/ui/section-kicker.component';
import { TonalButtonComponent } from '../shared/ui/tonal-button.component';

@Component({
  selector: 'app-targets-route',
  changeDetection: ChangeDetectionStrategy.OnPush,
  imports: [SectionKickerComponent, TonalButtonComponent],
  template: `
    <section class="targets-page" data-testid="targets-route">
      <header class="targets-header">
        <div>
          <app-section-kicker label="TARGETS & PHYSICAL HARDWARE" />
          <h1 class="targets-title">Target Probes &amp; Flash</h1>
          <p class="es-meta">Active run target: <strong class="mono">{{ targets.activeTargetLabel() }}</strong></p>
        </div>
        <app-tonal-button testId="targets-refresh-btn" [disabled]="!targets.hasTargetsCap() || targets.loading()" (pressed)="targets.refresh()">
          {{ targets.loading() ? 'Scanning...' : 'Refresh Probes' }}
        </app-tonal-button>
      </header>

      <div class="targets-grid">
        <article class="target-card" [class.is-selected]="targets.selectedKey() === 'local'" data-testid="target-card-local">
          <div class="card-top">
            <div>
              <div class="card-name">Local Emulator</div>
              <div class="es-meta mono">deterministic in-process Cortex-M85</div>
            </div>
            <span class="badge mono" data-allow-11px>{{ targets.selectedKey() === 'local' ? 'selected' : 'ready' }}</span>
          </div>
          <div class="cap-row">
            <span class="cap-pill" data-allow-11px>emulation</span>
            <span class="cap-pill" data-allow-11px>rewind</span>
            <span class="cap-pill" data-allow-11px>debug</span>
          </div>
          <div class="card-actions">
            <app-tonal-button testId="target-select-local-btn" (pressed)="targets.selectTarget('local')">
              Use Local Emulator
            </app-tonal-button>
          </div>
        </article>

        @for (entry of targets.targets(); track keyOf(entry)) {
          <article class="target-card" [class.is-selected]="targets.selectedKey() === keyOf(entry)" data-testid="target-card">
            <div class="card-top">
              <div>
                <div class="card-name">{{ entry.target.vendor }} {{ entry.target.model }}</div>
                <div class="es-meta mono">{{ entry.target.board_id }} · {{ entry.target.transport }}</div>
              </div>
              <span class="badge mono" data-allow-11px [class.is-reserved]="entry.reserved">
                {{ entry.reserved ? 'reserved' : entry.target.connection }}
              </span>
            </div>
            <div class="es-meta mono">Probe: {{ entry.target.probe_id }} · Host: {{ entry.target.host_id }}</div>
            <div class="cap-row">
              @if (entry.target.capabilities.flash) { <span class="cap-pill" data-allow-11px>flash</span> }
              @if (entry.target.capabilities.hardware_debug) { <span class="cap-pill" data-allow-11px>hw-debug</span> }
              @if (entry.target.capabilities.build) { <span class="cap-pill" data-allow-11px>build</span> }
              @if (entry.target.capabilities.npu) { <span class="cap-pill" data-allow-11px>npu</span> }
            </div>
            <div class="card-actions">
              <app-tonal-button (pressed)="targets.selectTarget(keyOf(entry))">Select</app-tonal-button>
              @if (!entry.reserved) {
                <app-tonal-button (pressed)="targets.reserve(entry)">Reserve</app-tonal-button>
              } @else {
                <app-tonal-button (pressed)="targets.release()">Release</app-tonal-button>
              }
              @for (op of entry.target.operations; track op) {
                <button type="button" class="op-btn mono" (click)="targets.perform(entry, op)">{{ op }}</button>
              }
            </div>
          </article>
        }
      </div>

      @if (!targets.hasTargetsCap()) {
        <div class="notice-card" data-testid="targets-unavailable-notice">
          Physical board discovery requires starting the daemon with
          <code class="mono">ra8_emulator serve --targets</code>.
        </div>
      }

      @if (targets.selectedTarget(); as active) {
        <section class="flash-card" data-testid="targets-flash-panel">
          <app-section-kicker label="FLASH ELF TO TARGET" />
          <div class="flash-controls">
            <label class="ctrl-row">
              <span class="es-meta">Built firmware path in workspace</span>
              <input
                type="text"
                class="text-input mono"
                data-testid="targets-receipt-input"
                placeholder="zig-out/bin/app.elf"
                [value]="receiptPath()"
                (input)="onReceiptInput($event)"
              />
            </label>
            <label class="ctrl-row">
              <span class="es-meta">Or upload local ELF</span>
              <input type="file" accept=".elf" data-testid="targets-file-input" (change)="onFileSelected($event)" />
            </label>
            <div class="check-row">
              <label><input type="checkbox" [checked]="resetAfter()" (change)="resetAfter.set(!resetAfter())" /> Reset after flash</label>
              <label><input type="checkbox" [checked]="attachUart()" (change)="attachUart.set(!attachUart())" /> Open serial console after flashing</label>
            </div>
            <app-tonal-button
              testId="targets-flash-btn"
              [disabled]="!canFlash()"
              (pressed)="flashSelected(active)"
            >
              {{ targets.flashing() ? 'Flashing...' : 'Flash Selected Target' }}
            </app-tonal-button>
          </div>
          @if (targets.flashStage() || targets.progressLog().length > 0) {
            <div class="progress-bar-wrap">
              <div class="progress-fill" [style.width.%]="targets.flashProgressPct()"></div>
            </div>
            <div class="progress-log mono" data-testid="targets-progress-log">
              @for (line of targets.progressLog(); track $index) { <div>{{ line }}</div> }
            </div>
          }
        </section>
      }
    </section>
  `,
  styles: [
    `
      :host { display: block; height: 100%; overflow: auto; }
      .targets-page { max-width: 1040px; margin: 0 auto; padding: 20px; display: flex; flex-direction: column; gap: 16px; }
      .targets-header { display: flex; align-items: flex-start; justify-content: space-between; gap: 12px; flex-wrap: wrap; }
      .targets-title { margin: 4px 0; font-size: 20px; color: var(--es-text-primary); }
      .targets-grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(290px, 1fr)); gap: 12px; }
      .target-card, .flash-card, .notice-card {
        border: 1px solid var(--es-border); border-radius: var(--es-radius-md);
        background: var(--es-container); padding: 14px; display: flex; flex-direction: column; gap: 10px;
      }
      .target-card.is-selected { border-color: var(--es-signal-cursor); }
      .card-top { display: flex; justify-content: space-between; align-items: flex-start; gap: 8px; }
      .card-name { font-weight: 600; color: var(--es-text-primary); }
      .badge, .cap-pill { font-size: 11px; padding: 2px 7px; border-radius: var(--es-radius-full); background: var(--es-interactive); color: var(--es-text-secondary); }
      .cap-row, .card-actions, .check-row { display: flex; flex-wrap: wrap; gap: 6px; align-items: center; }
      .op-btn { border: 1px solid var(--es-border); background: transparent; color: var(--es-text-secondary); border-radius: var(--es-radius-sm); padding: 4px 8px; font-size: 12px; cursor: pointer; }
      .flash-controls { display: flex; flex-direction: column; gap: 10px; }
      .ctrl-row { display: flex; flex-direction: column; gap: 4px; }
      .text-input { padding: 6px 8px; border: 1px solid var(--es-border); border-radius: var(--es-radius-sm); background: var(--es-canvas); color: var(--es-text-primary); }
      .progress-bar-wrap { height: 6px; background: var(--es-chrome-deep); border-radius: var(--es-radius-full); overflow: hidden; }
      .progress-fill { height: 100%; background: var(--es-signal-cursor); transition: width 150ms ease; }
      .progress-log { max-height: 150px; overflow: auto; font-size: 12px; color: var(--es-text-secondary); }
    `,
  ],
})
export class TargetsRouteComponent implements OnInit {
  protected readonly targets = inject(TargetsStore);
  private readonly rpc = inject(RpcConnectionStore);
  private readonly build = inject(BuildStore);
  private readonly recentElf = inject(RecentElfStore);

  private receiptManuallyEdited = false;
  protected readonly receiptPath = signal<string>('');
  protected readonly uploadedBytes = signal<Uint8Array | null>(null);
  protected readonly resetAfter = signal<boolean>(true);
  protected readonly attachUart = signal<boolean>(true);

  protected readonly canFlash = computed(
    () =>
      !this.targets.flashing() &&
      !this.rpc.observeOnly() &&
      (this.uploadedBytes() !== null || this.receiptPath().trim().length > 0)
  );

  constructor() {
    effect(() => {
      const candidate = this.recentElf.activeSource()?.workspacePath || this.build.builtArtifactPath() || '';
      if (!this.receiptManuallyEdited && candidate) {
        this.receiptPath.set(candidate);
      }
    });
  }

  public ngOnInit(): void {
    const wsPath = this.recentElf.activeSource()?.workspacePath || this.build.builtArtifactPath() || '';
    if (wsPath) this.receiptPath.set(wsPath);
    if (this.targets.hasTargetsCap()) void this.targets.refresh();
  }

  protected keyOf(entry: TargetEntry): string {
    return targetKeyFor(entry);
  }

  protected onReceiptInput(event: Event): void {
    this.receiptManuallyEdited = true;
    const target = event.target as HTMLInputElement | null;
    this.receiptPath.set(target?.value ?? '');
  }

  protected async onFileSelected(event: Event): Promise<void> {
    const input = event.target as HTMLInputElement | null;
    const file = input?.files?.[0];
    if (!file) {
      this.uploadedBytes.set(null);
      return;
    }
    this.uploadedBytes.set(new Uint8Array(await file.arrayBuffer()));
  }

  protected async flashSelected(entry: TargetEntry): Promise<void> {
    const opts = { reset: this.resetAfter(), uart: this.attachUart() };
    const bytes = this.uploadedBytes();
    if (bytes) {
      await this.targets.flashElfBytes(entry, bytes, opts);
      return;
    }
    const receipt = this.receiptPath().trim();
    if (receipt) await this.targets.flashWorkspaceReceipt(entry, receipt, opts);
  }
}
