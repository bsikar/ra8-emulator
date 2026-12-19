import { ChangeDetectionStrategy, Component, computed, inject } from '@angular/core';
import { Router } from '@angular/router';
import { type BuildProblem } from '../../core/stores/build-diagnostics';
import { BuildStore } from '../../core/stores/build.store';
import { WorkspaceEditorStore } from '../../core/stores/workspace-editor.store';
import { lintSourceSyntax } from '../../features/editor/code-editor/code-editor-syntax-lint';

export function collectMergedProblems(
  compilerProblems: readonly BuildProblem[],
  editor: WorkspaceEditorStore
): BuildProblem[] {
  const taken = new Set(compilerProblems.map((p) => `${p.path}:${p.line}`));
  const merged = [...compilerProblems];
  for (const tab of editor.tabs()) {
    if (tab.kind !== 'text') continue;
    for (const marker of lintSourceSyntax(tab.content, tab.path, tab.language)) {
      const key = `${tab.path}:${marker.line}`;
      if (taken.has(key)) continue;
      taken.add(key);
      merged.push({
        path: tab.path,
        line: marker.line,
        col: marker.col ?? 1,
        severity: marker.severity,
        message: marker.message,
      });
    }
  }
  return merged;
}

@Component({
  selector: 'app-drawer-problems-panel',
  changeDetection: ChangeDetectionStrategy.OnPush,
  template: `
    <div class="problems-panel" data-testid="drawer-problems-panel">
      @if (problems().length === 0) {
        <div class="problems-empty" data-testid="drawer-problems-empty">
          No compiler errors or warnings. Run a build to inspect structured diagnostics.
        </div>
      } @else {
        <div class="problems-summary mono" data-testid="drawer-problems-summary">
          {{ errorCount() }} {{ errorCount() === 1 ? 'error' : 'errors' }} ·
          {{ warningCount() }} {{ warningCount() === 1 ? 'warning' : 'warnings' }}@if (noteCount() > 0) {
            · {{ noteCount() }} {{ noteCount() === 1 ? 'note' : 'notes' }}
          }
        </div>
        <div class="problems-list" role="list">
          @for (item of problems(); track item.path + ':' + item.line + ':' + item.col + ':' + item.severity + ':' + $index) {
            <button
              type="button"
              class="problem-row"
              role="listitem"
              [class.is-warning]="item.severity === 'warning'"
              [class.is-note]="item.severity === 'note'"
              data-testid="drawer-problem-item"
              (click)="openProblem(item)"
            >
              <span class="sev-badge mono" data-allow-11px>{{ item.severity }}</span>
              <span class="loc mono">{{ item.path }}:{{ item.line }}:{{ item.col }}</span>
              <span class="msg">{{ item.message }}</span>
            </button>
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
      .problems-panel {
        flex: 1;
        min-height: 0;
        overflow: auto;
      }
      .problems-empty {
        padding: 14px 16px;
        font-size: 12px;
        color: var(--es-text-muted);
      }
      .problems-summary {
        padding: 4px 12px;
        font-size: 12px;
        color: var(--es-text-muted);
        border-bottom: 1px solid var(--es-divider);
        background: var(--es-chrome-deep);
      }
      .problems-list {
        display: flex;
        flex-direction: column;
      }
      .problem-row {
        display: flex;
        align-items: baseline;
        gap: 10px;
        width: 100%;
        text-align: left;
        border: 0;
        border-bottom: 1px solid var(--es-divider);
        background: transparent;
        color: var(--es-text-primary);
        padding: 6px 12px;
        font-size: 12px;
        cursor: pointer;
      }
      .problem-row:hover {
        background: var(--es-interactive);
      }
      .sev-badge {
        flex-shrink: 0;
        text-transform: uppercase;
        font-size: 11px;
        padding: 1px 6px;
        border-radius: var(--es-radius-sm);
        background: rgba(217, 119, 108, 0.16);
        color: var(--es-signal-fault);
      }
      .problem-row.is-warning .sev-badge {
        background: rgba(230, 179, 92, 0.16);
        color: var(--es-signal-warn, #e6b35c);
      }
      .problem-row.is-note .sev-badge {
        background: var(--es-interactive);
        border: 1px solid var(--es-border);
        color: var(--es-text-muted);
      }
      .loc {
        flex-shrink: 0;
        color: var(--es-text-secondary);
      }
      .msg {
        min-width: 0;
        color: var(--es-text-primary);
      }
    `,
  ],
})
export class DrawerProblemsPanelComponent {
  protected readonly build = inject(BuildStore);
  private readonly editor = inject(WorkspaceEditorStore);
  private readonly router = inject(Router);

  protected readonly problems = computed(() => collectMergedProblems(this.build.problems(), this.editor));
  protected readonly errorCount = computed(() => this.problems().filter((p) => p.severity === 'error').length);
  protected readonly warningCount = computed(() => this.problems().filter((p) => p.severity === 'warning').length);
  protected readonly noteCount = computed(() => this.problems().filter((p) => p.severity === 'note').length);

  protected async openProblem(problem: BuildProblem): Promise<void> {
    await this.editor.openFile(problem.path);
    this.editor.pendingJumpLine.set({ path: problem.path, line: problem.line });
    await this.router.navigateByUrl('/editor');
  }
}
