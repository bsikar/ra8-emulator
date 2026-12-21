import {
  ChangeDetectionStrategy,
  Component,
  ElementRef,
  computed,
  effect,
  inject,
  output,
  signal,
  viewChild,
} from '@angular/core';
import { canPickLocalDirectory } from '../../core/stores/local-workspace.service';
import { type EditorTab, WorkspaceEditorStore } from '../../core/stores/workspace-editor.store';
import { type ExplorerDialogKind, WorkspaceExplorerStore } from '../../core/stores/workspace-explorer.store';
import { BuildStore } from '../../core/stores/build.store';
import { WorkspaceStore } from '../../core/stores/workspace.store';
import { VimStore } from '../../core/vim/vim.store';
import { formatByteSize } from '../bundles/bundle-summary';
import { formatShortcut } from '../../shell/command-mode.store';
import { SectionKickerComponent } from '../../shared/ui/section-kicker.component';
import { StatusDotComponent } from '../../shared/ui/status-dot.component';
import { TonalButtonComponent } from '../../shared/ui/tonal-button.component';
import { CodeEditorComponent } from './code-editor/code-editor.component';
import type { CodeDiagnosticMarker } from './code-editor/code-editor-gutters';
import { lintSourceSyntax } from './code-editor/code-editor-syntax-lint';

@Component({
  selector: 'app-editor-surface',
  changeDetection: ChangeDetectionStrategy.OnPush,
  imports: [SectionKickerComponent, StatusDotComponent, TonalButtonComponent, CodeEditorComponent],
  template: `
    <section class="ed-surface" data-testid="editor-surface">
      @if (editor.tabs().length > 0) {
        <div #tabbarEl class="ed-tabbar" role="tablist" aria-label="Open files" data-testid="editor-tabbar">
          @for (tab of editor.tabs(); track tab.path) {
            <div
              class="ed-tab"
              role="tab"
              [class.is-active]="editor.activeTabPath() === tab.path"
              [attr.aria-selected]="editor.activeTabPath() === tab.path"
              [attr.data-testid]="'editor-tab-' + tab.path"
            >
              <button type="button" class="ed-tab-select mono" (click)="editor.selectTab(tab.path)">
                <span>{{ tab.name }}</span>
                @if (tab.dirty) {
                  <span
                    class="dirty-dot"
                    title="Unsaved changes"
                    data-testid="editor-tab-dirty"
                  ></span>
                }
              </button>
              <button
                type="button"
                class="ed-tab-close"
                [attr.aria-label]="'Close ' + tab.name"
                [attr.data-testid]="'editor-tab-close-' + tab.path"
                (click)="editor.requestCloseTab(tab.path)"
              >
                ×
              </button>
            </div>
          }
        </div>
      }

      @if (editor.pendingClosePath(); as closePath) {
        <div class="ed-error-strip" role="alertdialog" aria-label="Unsaved changes" data-testid="editor-unsaved-confirm-dialog">
          <span class="mono">Unsaved changes in {{ closePath }}. Save before closing?</span>
          <div style="display:flex;gap:8px;margin-left:auto">
            <button type="button" class="es-ghost-link" data-testid="editor-unsaved-save-btn" (click)="saveAndClose(closePath)">Save &amp; Close</button>
            <button type="button" class="es-ghost-link" data-testid="editor-unsaved-discard-btn" (click)="editor.closeTab(closePath)">Discard</button>
            <button type="button" class="es-ghost-link" data-testid="editor-unsaved-cancel-btn" (click)="editor.pendingClosePath.set(null)">Cancel</button>
          </div>
        </div>
      }

      @if (editor.fileError(); as err) {
        <div class="ed-error-strip" role="alert" data-testid="editor-file-error">
          <span class="ed-error-dot" aria-hidden="true"></span>
          <span class="mono">{{ err }}</span>
          <button type="button" class="es-ghost-link" (click)="editor.fileError.set(null)">Dismiss</button>
        </div>
      }

      @if (editor.activeTab(); as tab) {
        <div class="ed-breadcrumb-bar" data-testid="editor-breadcrumb-bar">
          <div class="ed-crumb-left">
            <span class="ed-path mono" data-testid="editor-active-path">{{ breadcrumbText(tab) }}</span>
            <span class="es-meta">·</span>
            <span class="es-meta" data-testid="editor-active-language">{{ tab.language }}</span>
            <span class="es-meta">·</span>
            <span class="es-meta mono">{{ formatSize(tab.sizeBytes) }}</span>
            @if (tab.kind === 'text') {
              <span class="es-meta">·</span>
              <span class="es-meta mono">{{ lineCount() }} {{ lineCount() === 1 ? 'line' : 'lines' }}</span>
              @if (vim.enabled()) {
                <span class="es-meta">·</span>
                <span class="es-meta mono" data-testid="editor-vim-status">{{ vimModeLabel() }} · Ln {{ cursorPos().line }}, Col {{ cursorPos().col }}</span>
              }
            }
          </div>

          <div class="ed-crumb-actions">
            @if (tab.kind === 'text') {
              @if (tab.saving) {
                <app-status-dot tone="cursor" label="Saving…" />
              } @else if (tab.dirty) {
                <app-status-dot tone="cursor" label="Modified" data-testid="editor-dirty-status" />
              } @else {
                <app-status-dot tone="nominal" label="Saved" data-testid="editor-saved-status" />
              }

              @if (tab.dirty) {
                <button
                  type="button"
                  class="es-ghost-link"
                  data-testid="editor-revert-btn"
                  (click)="confirmRevert()"
                >
                  Revert
                </button>
              }

              <app-tonal-button
                testId="editor-save-btn"
                [disabled]="!tab.dirty || tab.saving"
                (pressed)="editor.saveTab(tab.path)"
              >
                <span>Save</span>
                <kbd class="es-kbd" data-allow-11px>{{ saveChordLabel }}</kbd>
              </app-tonal-button>
            } @else if (tab.kind === 'elf') {
              <app-tonal-button
                testId="editor-open-elf-btn"
                (pressed)="inspectElf.emit(tab.path)"
              >
                Open in Artifact Inspector
              </app-tonal-button>
            }
          </div>
        </div>

        @if (tab.saveError; as saveErr) {
          <div class="ed-error-strip" role="alert" data-testid="editor-save-error">
            <span class="ed-error-dot" aria-hidden="true"></span>
            <span class="mono">{{ saveErr }}</span>
            @if (saveErr.includes('changed on disk')) {
              <div style="display:flex;gap:8px;margin-left:auto">
                <button type="button" class="es-ghost-link" data-testid="editor-reload-disk-btn" (click)="editor.reloadTab(tab.path)">Reload from disk</button>
                <button type="button" class="es-ghost-link" data-testid="editor-force-save-btn" (click)="editor.saveTab(tab.path, true)">Overwrite</button>
              </div>
            }
          </div>
        }

        @if (tab.kind === 'text') {
          <div class="ed-code-wrap" data-testid="editor-text-view">
            <app-code-editor
              data-testid="editor-textarea"
              [content]="tab.content"
              [path]="tab.path"
              [language]="tab.language"
              [readOnly]="false"
              [diagnostics]="activeDiagnostics()"
              [jumpToLine]="activeJumpLine()"
              [ariaLabel]="'Edit ' + tab.path"
              (contentChange)="editor.updateActiveContent($event)"
              (save)="editor.saveTab(tab.path)"
              (cursorChange)="cursorPos.set($event)"
              (vimModeChange)="vimModeLabel.set($event)"
              (jumpHandled)="editor.pendingJumpLine.set(null)"
            />
          </div>
        } @else if (tab.kind === 'binary') {
          <div class="ed-placeholder" data-testid="editor-binary-notice">
            <div class="ed-placeholder-card">
              <app-section-kicker label="BINARY FILE" />
              <div class="es-title">{{ tab.name }} is a binary file</div>
              <p class="es-meta">
                Non-editable binary content detected at <span class="mono">{{ tab.path }}</span>
                ({{ formatSize(tab.sizeBytes) }}).
              </p>
            </div>
          </div>
        } @else {
          <div class="ed-placeholder" data-testid="editor-elf-notice">
            <div class="ed-placeholder-card">
              <app-section-kicker label="FIRMWARE ARTIFACT" />
              <div class="es-title">{{ tab.name }}</div>
              @if (tab.elfSummary; as elf) {
                <p class="es-meta mono">
                  ARM32 ELF · Entry {{ elf.entryHex }} · {{ elf.symbolCount }} symbols ·
                  {{ elf.hasDebugInfo ? 'DWARF present' : 'Stripped' }}
                </p>
              }
              <div class="ed-placeholder-actions">
                <app-tonal-button
                  testId="editor-inspect-elf-cta"
                  (pressed)="inspectElf.emit(tab.path)"
                >
                  Inspect &amp; Load Firmware
                </app-tonal-button>
              </div>
            </div>
          </div>
        }
      } @else {
        <div class="ed-placeholder" data-testid="editor-empty-state">
          <div class="ed-placeholder-card">
            <app-section-kicker label="WORKSPACE EDITOR" />
            <div class="es-title">
              {{ workspace.activeWorkspace()?.name || (editor.local.mode() !== 'none' ? editor.local.name() : (workspace.hasWorkspaceCap() ? 'Workspace Ready' : 'No Workspace Open')) }}
            </div>
            <p class="es-meta">
              @if (workspace.hasWorkspaceCap() || editor.local.mode() !== 'none') {
                Select a file from the explorer, create a new file, or stage an optional firmware image.
              } @else {
                Open a scratch Zig project right in the browser, mount a local folder, or attach a <span class="mono">--workspace</span> daemon.
              }
            </p>
            <div class="ed-placeholder-actions">
              @if (workspace.hasWorkspaceCap() || editor.local.mode() !== 'none') {
                <app-tonal-button testId="editor-empty-new-file-btn" (pressed)="requestNew('new-file')">
                  + New File
                </app-tonal-button>
                @if (workspace.hasWorkspaceCap()) {
                  <app-tonal-button testId="editor-empty-new-folder-btn" (pressed)="requestNew('new-folder')">
                    + New Folder
                  </app-tonal-button>
                }
                <app-tonal-button testId="editor-empty-open-btn" (pressed)="openArtifactInspector.emit()">
                  Load ELF…
                </app-tonal-button>
              } @else {
                <app-tonal-button testId="editor-empty-scratch-btn" (pressed)="editor.openScratchWorkspace()">
                  Open Scratch Zig Project
                </app-tonal-button>
                @if (canPickLocalDir) {
                  <app-tonal-button testId="editor-empty-folder-btn" (pressed)="editor.openLocalFolderWorkspace()">
                    Open Local Folder…
                  </app-tonal-button>
                }
                <app-tonal-button testId="editor-empty-open-btn" (pressed)="openArtifactInspector.emit()">
                  Open File / Stage ELF…
                </app-tonal-button>
              }
            </div>
          </div>
        </div>
      }
    </section>
  `,
  styleUrl: './editor-surface.component.css',
})
export class EditorSurfaceComponent {
  protected readonly editor = inject(WorkspaceEditorStore);
  private readonly explorer = inject(WorkspaceExplorerStore);
  protected readonly build = inject(BuildStore);
  protected readonly workspace = inject(WorkspaceStore);
  protected readonly vim = inject(VimStore);

  public readonly inspectElf = output<string>();
  public readonly openArtifactInspector = output<void>();

  private readonly tabbarEl = viewChild<ElementRef<HTMLElement>>('tabbarEl');

  protected readonly saveChordLabel = formatShortcut({ mod: true, key: 's' });
  protected readonly canPickLocalDir = canPickLocalDirectory();
  protected readonly cursorPos = signal<{ line: number; col: number }>({ line: 1, col: 1 });
  protected readonly vimModeLabel = signal<string>('VIM: NORMAL');

  protected readonly lineCount = computed<number>(() => {
    const tab = this.editor.activeTab();
    if (!tab || tab.kind !== 'text') return 1;
    return Math.max(1, tab.content.split('\n').length);
  });

  protected readonly activeDiagnostics = computed<readonly CodeDiagnosticMarker[]>(() => {
    const tab = this.editor.activeTab();
    if (!tab || tab.kind !== 'text') return [];
    const compiler = this.build.problemsForPath(tab.path);
    const live = lintSourceSyntax(tab.content, tab.path, tab.language);
    if (compiler.length === 0) return live;
    const taken = new Set(compiler.map((p) => p.line));
    return [...compiler, ...live.filter((m) => !taken.has(m.line))];
  });

  protected readonly activeJumpLine = computed<number | null>(() => {
    const jump = this.editor.pendingJumpLine();
    const active = this.editor.activeTab();
    if (!jump || !active || active.kind !== 'text' || active.path !== jump.path) return null;
    return jump.line;
  });

  constructor() {
    effect(() => {
      const path = this.editor.activeTabPath();
      if (!path) return;
      queueMicrotask(() => {
        const el = this.tabbarEl()?.nativeElement.querySelector('.ed-tab.is-active');
        if (el && typeof el.scrollIntoView === 'function') el.scrollIntoView({ inline: 'nearest', block: 'nearest' });
      });
    });
  }

  protected breadcrumbText(tab: EditorTab): string {
    return tab.path.split('/').join(' / ');
  }

  protected formatSize(bytes: number): string {
    return formatByteSize(bytes);
  }

  protected requestNew(kind: ExplorerDialogKind): void {
    this.explorer.requestDialog({ kind, targetPath: '', targetKind: 'root' });
  }

  protected confirmRevert(): void {
    if (typeof window !== 'undefined' && typeof window.confirm === 'function') {
      if (!window.confirm('Discard unsaved edits and revert to the last saved version?')) return;
    }
    this.editor.revertActiveTab();
  }

  protected async saveAndClose(path: string): Promise<void> {
    if (await this.editor.saveTab(path)) this.editor.closeTab(path);
  }
}
