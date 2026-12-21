import { ChangeDetectionStrategy, Component, computed, inject, signal } from '@angular/core';
import { Router } from '@angular/router';
import { Core } from 'ra8-rpc-client';
import { RpcConnectionStore } from '../../core/rpc/rpc-connection.store';
import { BoardStore } from '../../core/stores/board.store';
import { BuildStore } from '../../core/stores/build.store';
import { RecentElfStore, readWorkspaceFileFully } from '../../core/stores/recent-elf.store';
import { WorkspaceStore } from '../../core/stores/workspace.store';

@Component({
  selector: 'app-drawer-build-panel',
  changeDetection: ChangeDetectionStrategy.OnPush,
  template: `
    <div class="build-panel" data-testid="drawer-build-panel">
      <div class="build-toolbar">
        <label class="step-label" title="Optional zig build step name">
          <span>Target</span>
          <input
            type="text"
            class="step-input mono"
            data-testid="drawer-build-step-input"
            placeholder="default"
            [value]="build.step()"
            [disabled]="build.isBuilding()"
            (input)="onStepInput($event)"
            (keydown.enter)="onBuild()"
          />
        </label>

        @if (!build.isBuilding()) {
          <button
            type="button"
            class="run-btn"
            data-testid="drawer-build-run-btn"
            [disabled]="!canTriggerBuild()"
            (click)="onBuild()"
          >
            Build
          </button>
        } @else {
          <button
            type="button"
            class="run-btn is-danger"
            data-testid="drawer-build-cancel-btn"
            (click)="onCancel()"
          >
            Cancel
          </button>
        }

        <button
          type="button"
          class="clear-btn"
          data-testid="drawer-build-clear-btn"
          [disabled]="build.logs().length === 0"
          (click)="build.clearLogs()"
        >
          Clear
        </button>

        <span
          class="status-pill mono"
          data-allow-11px
          [class.is-ok]="build.status() === 'succeeded'"
          [class.is-fail]="build.status() === 'failed'"
          [class.is-live]="build.status() === 'building'"
          data-testid="drawer-build-status"
        >
          {{ statusLabel() }}
        </span>
      </div>

      @if (build.builtArtifactPath(); as elfPath) {
        @if (!build.isBuilding()) {
          <div class="artifact-bar" data-testid="build-artifact-bar">
            <span class="artifact-name mono" [title]="elfPath">{{ artifactBaseName(elfPath) }}</span>
            <button
              type="button"
              class="run-btn is-primary"
              data-testid="build-load-elf-btn"
              [disabled]="loadingElf() || rpc.observeOnly()"
              (click)="loadBuiltElf(elfPath)"
            >
              {{ loadingElf() ? 'Loading…' : 'Load Built ELF' }}
            </button>
            <button
              type="button"
              class="clear-btn"
              data-testid="build-inspect-elf-btn"
              (click)="inspectBuiltElf(elfPath)"
            >
              Inspect &amp; Options…
            </button>
          </div>
        }
      }

      @if (!build.hasBuildCap()) {
        <div class="build-empty" data-testid="drawer-build-unavailable">
          Connect a native daemon started with <code class="mono">ra8_emulator serve --workspace &lt;dir&gt;</code>
          to run <code class="mono">zig build</code> and stream output here. Browser-only workspaces cannot run
          the host Zig compiler.
        </div>
      } @else if (build.logs().length === 0) {
        <div class="build-empty" data-testid="drawer-build-empty">
          No build output yet. Run Build to invoke the workspace compiler and stream stdout, stderr, and diagnostics here.
        </div>
      } @else {
        <div class="build-log mono" role="log" data-testid="drawer-build-log">
          @for (entry of build.logs(); track entry.id) {
            <div
              class="log-line"
              [class.is-stderr]="entry.kind === 'stderr'"
              [class.is-diag]="entry.kind === 'diagnostic'"
              [class.is-status]="entry.kind === 'status'"
            >
              {{ entry.text }}
            </div>
          }
        </div>
      }
    </div>
  `,
  styles: [
    `
      :host {
        display: flex;
        flex-direction: column;
        height: 100%;
        min-height: 0;
      }
      .build-panel {
        display: flex;
        flex-direction: column;
        height: 100%;
        min-height: 0;
      }
      .build-toolbar {
        display: flex;
        align-items: center;
        flex-wrap: wrap;
        gap: 8px;
        padding: 6px 12px;
        border-bottom: 1px solid var(--es-divider);
        background: var(--es-chrome-deep);
        flex-shrink: 0;
      }
      .step-label {
        display: inline-flex;
        align-items: center;
        gap: 6px;
        font-size: 12px;
        color: var(--es-text-secondary);
      }
      .step-input {
        width: 110px;
        padding: 3px 6px;
        border: 1px solid var(--es-border);
        border-radius: var(--es-radius-sm);
        background: var(--es-canvas);
        color: var(--es-text-primary);
        font-size: 12px;
      }
      .run-btn,
      .clear-btn {
        border: 1px solid var(--es-border);
        border-radius: var(--es-radius-sm);
        padding: 3px 10px;
        font-size: 12px;
        cursor: pointer;
        background: var(--es-interactive);
        color: var(--es-text-primary);
      }
      .run-btn:disabled,
      .clear-btn:disabled {
        opacity: 0.45;
        cursor: not-allowed;
      }
      .run-btn.is-danger {
        border-color: var(--es-signal-fault);
        color: var(--es-signal-fault);
      }
      .run-btn.is-primary {
        border-color: var(--es-signal-cursor);
        color: var(--es-text-primary);
      }
      .artifact-bar {
        display: flex;
        align-items: center;
        gap: 8px;
        padding: 5px 12px;
        border-bottom: 1px solid var(--es-divider);
        background: var(--es-chrome);
        flex-shrink: 0;
      }
      .artifact-name {
        font-size: 12px;
        color: var(--es-text-secondary);
        margin-right: auto;
        overflow: hidden;
        text-overflow: ellipsis;
        white-space: nowrap;
      }
      .status-pill {
        margin-left: auto;
        font-size: 11px;
        padding: 2px 7px;
        border-radius: var(--es-radius-full);
        background: var(--es-interactive);
        color: var(--es-text-secondary);
      }
      .status-pill.is-live {
        color: var(--es-signal-cursor);
      }
      .status-pill.is-ok {
        color: var(--es-signal-ok, #6cc08b);
      }
      .status-pill.is-fail {
        color: var(--es-signal-fault);
      }
      .build-empty {
        padding: 14px 16px;
        font-size: 12px;
        color: var(--es-text-muted);
      }
      .build-log {
        flex: 1;
        min-height: 0;
        overflow: auto;
        padding: 8px 12px;
        font-size: 12px;
        line-height: 1.5;
      }
      .log-line {
        white-space: pre-wrap;
        word-break: break-word;
        color: var(--es-text-primary);
      }
      .log-line.is-stderr,
      .log-line.is-diag {
        color: var(--es-signal-fault);
      }
      .log-line.is-status {
        color: var(--es-text-secondary);
      }
    `,
  ],
})
export class DrawerBuildPanelComponent {
  protected readonly build = inject(BuildStore);
  protected readonly rpc = inject(RpcConnectionStore);
  private readonly router = inject(Router);
  private readonly board = inject(BoardStore);
  private readonly workspace = inject(WorkspaceStore);
  private readonly recentElf = inject(RecentElfStore);

  protected readonly loadingElf = signal<boolean>(false);

  protected readonly canTriggerBuild = computed(
    () => this.build.hasBuildCap() && !this.rpc.observeOnly()
  );

  protected readonly statusLabel = computed(() => {
    const state = this.build.status();
    if (state === 'building') return 'building';
    if (state === 'succeeded') return 'succeeded';
    if (state === 'failed') return 'failed';
    if (state === 'canceled') return 'canceled';
    return 'idle';
  });

  protected artifactBaseName(path: string): string {
    const parts = path.split(/[\\/]/);
    return parts[parts.length - 1] || path;
  }

  protected async loadBuiltElf(elfPath: string): Promise<void> {
    if (this.loadingElf() || this.rpc.observeOnly()) return;
    this.loadingElf.set(true);
    try {
      const bytes = await readWorkspaceFileFully(this.workspace, elfPath);
      if (!bytes) {
        this.rpc.pushToast(`Could not read built ELF: ${elfPath}`, 'fault');
        return;
      }
      const fileName = this.artifactBaseName(elfPath);
      const ok = await this.board.loadElfFile(fileName, bytes, Core.Cpu0);
      if (!ok) return;
      await this.recentElf.recordLoadedElf({
        fileName,
        core: Core.Cpu0,
        wsUrl: this.rpc.serverUrl(),
        handle: null,
        workspacePath: elfPath,
        bytes,
      });
      await this.router.navigateByUrl('/debug');
    } finally {
      this.loadingElf.set(false);
    }
  }

  protected inspectBuiltElf(elfPath: string): void {
    void this.router.navigate(['/open'], { queryParams: { file: elfPath } });
  }

  protected onStepInput(event: Event): void {
    const target = event.target as HTMLInputElement | null;
    this.build.step.set(target?.value ?? '');
  }

  protected onBuild(): void {
    void this.build.startBuild(this.build.step());
  }

  protected onCancel(): void {
    void this.build.cancelBuild();
  }
}
