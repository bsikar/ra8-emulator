import { ChangeDetectionStrategy, Component, inject, signal } from '@angular/core';
import { formatByteSize } from '../../features/bundles/bundle-summary';
import { LaunchIconComponent } from '../../features/launch/launch-icons.component';
import { TonalButtonComponent } from '../../shared/ui/tonal-button.component';
import { Core } from 'ra8-rpc-client';
import { Router } from '@angular/router';
import { BoardStore } from '../../core/stores/board.store';
import { WasmSessionService } from '../../core/wasm/wasm-session.service';
import { OfflineElfBufferStore } from './offline-elf-buffer.store';

@Component({
  selector: 'app-start-offline-panel',
  changeDetection: ChangeDetectionStrategy.OnPush,
  imports: [LaunchIconComponent, TonalButtonComponent],
  template: `
    @if (buffer.bufferedElf(); as entry) {
      <section class="offline-panel" role="status" aria-live="polite" data-testid="offline-elf-panel">
        <div class="offline-head">
          <div class="offline-title-row">
            @if (buffer.retrying() || buffer.status() === 'loading') {
              <span class="spinner" aria-hidden="true" data-testid="offline-elf-spinner"></span>
            }
            <div>
              <p class="offline-title">
                @if (buffer.status() === 'loading') {
                  Loading <span class="mono">{{ entry.fileName }}</span>
                } @else {
                  Buffered <span class="mono">{{ entry.fileName }}</span>
                }
                <span class="es-meta">({{ sizeLabel(entry.bytes.length) }})</span>
              </p>
              <p class="es-meta offline-sub">
                @if (buffer.status() === 'timeout') {
                  {{ buffer.errorDetail() }}
                } @else if (buffer.status() === 'loading') {
                  Connected — loading firmware and halting at main...
                } @else {
                  Waiting for local daemon at <span class="mono">{{ entry.targetUrl }}</span> ·
                  retrying every 2s ({{ buffer.remainingSeconds() }}s left)
                }
              </p>
            </div>
          </div>

          <div class="offline-actions">
            @if (buffer.status() !== 'loading') {
              <app-tonal-button testId="offline-elf-run-wasm-btn" [active]="true" (pressed)="runBufferedInWasm()">
                Run in Browser (WASM)
              </app-tonal-button>
              <app-tonal-button variant="ghost" testId="offline-elf-retry-btn" (pressed)="buffer.retryNow()">
                Retry Now
              </app-tonal-button>
            }
            <button
              type="button"
              class="es-ghost-link"
              data-testid="offline-elf-cancel-btn"
              (click)="buffer.cancel()"
            >
              Cancel
            </button>
          </div>
        </div>

        @if (buffer.status() !== 'loading') {
          <div class="cmd-row">
            <code class="cmd-code mono" data-testid="offline-elf-cmd">{{ buffer.command }}</code>
            <button
              type="button"
              class="copy-btn"
              data-testid="offline-elf-copy-btn"
              (click)="copyCommand()"
            >
              <app-launch-icon name="copy" [size]="14" />
              <span>{{ copied() ? 'Copied' : 'Copy' }}</span>
            </button>
          </div>
        }
      </section>
    }
  `,
  styles: [
    `
      .offline-panel {
        background: var(--es-container);
        border: 1px solid var(--es-signal-cursor);
        border-radius: var(--es-radius-xl);
        padding: 16px 20px;
        display: flex;
        flex-direction: column;
        gap: 12px;
      }
      .offline-head {
        display: flex;
        align-items: center;
        justify-content: space-between;
        flex-wrap: wrap;
        gap: 12px;
      }
      .offline-title-row {
        display: flex;
        align-items: center;
        gap: 12px;
        min-width: 0;
      }
      .offline-title,
      .offline-sub {
        margin: 0;
      }
      .offline-title {
        font-size: 13px;
        font-weight: 500;
        color: var(--es-text-primary);
      }
      .offline-actions {
        display: inline-flex;
        align-items: center;
        gap: 8px;
      }
      .spinner {
        width: 16px;
        height: 16px;
        border-radius: 9999px;
        border: 2px solid var(--es-border-strong);
        border-top-color: var(--es-signal-cursor);
        animation: start-spin 0.9s linear infinite;
        flex-shrink: 0;
      }
      @keyframes start-spin {
        to {
          transform: rotate(360deg);
        }
      }
      .cmd-row {
        display: flex;
        align-items: center;
        justify-content: space-between;
        gap: 12px;
        padding: 8px 12px;
        background: var(--es-chrome);
        border: 1px solid var(--es-border);
        border-radius: var(--es-radius-md);
      }
      .cmd-code {
        font-size: 12px;
        color: var(--es-text-secondary);
        overflow-x: auto;
        white-space: nowrap;
      }
      .copy-btn {
        display: inline-flex;
        align-items: center;
        gap: 6px;
        border: 1px solid var(--es-border-strong);
        border-radius: var(--es-radius);
        background: var(--es-interactive);
        color: var(--es-text-primary);
        font-family: var(--font-sans);
        font-size: 12px;
        padding: 4px 10px;
        cursor: pointer;
        flex-shrink: 0;
      }
      .copy-btn:hover {
        background: var(--es-interactive-high);
      }
    `,
  ],
})
export class StartOfflinePanelComponent {
  protected readonly buffer = inject(OfflineElfBufferStore);
  private readonly wasm = inject(WasmSessionService);
  private readonly board = inject(BoardStore);
  private readonly router = inject(Router);
  protected readonly copied = signal<boolean>(false);

  protected async runBufferedInWasm(): Promise<void> {
    const entry = this.buffer.bufferedElf();
    if (!entry) return;
    this.buffer.cancel();
    const ok = await this.wasm.connectWasm();
    if (!ok) return;
    const loaded = await this.board.loadElfFile(entry.fileName, entry.bytes, Core.Cpu0, { breakAtMain: false });
    if (loaded) await this.router.navigateByUrl('/debug');
  }

  protected sizeLabel(bytes: number): string {
    return formatByteSize(bytes);
  }

  protected async copyCommand(): Promise<void> {
    if (typeof navigator !== 'undefined' && navigator.clipboard?.writeText) {
      try {
        await navigator.clipboard.writeText(this.buffer.command);
        this.copied.set(true);
        setTimeout(() => this.copied.set(false), 1800);
        return;
      } catch (err) {
        void err;
      }
    }
    this.rpcFallbackCopy();
  }

  private rpcFallbackCopy(): void {
    if (typeof document === 'undefined') return;
    const area = document.createElement('textarea');
    area.value = this.buffer.command;
    area.style.position = 'fixed';
    area.style.opacity = '0';
    document.body.appendChild(area);
    area.select();
    try {
      document.execCommand('copy');
      this.copied.set(true);
      setTimeout(() => this.copied.set(false), 1800);
    } catch (err) {
      void err;
    } finally {
      area.remove();
    }
  }
}
