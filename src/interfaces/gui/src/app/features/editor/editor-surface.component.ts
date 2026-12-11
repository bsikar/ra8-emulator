import {
  ChangeDetectionStrategy,
  Component,
  ElementRef,
  computed,
  effect,
  inject,
  output,
  viewChild,
} from '@angular/core';
import { type EditorTab, WorkspaceEditorStore } from '../../core/stores/workspace-editor.store';
import { WorkspaceStore } from '../../core/stores/workspace.store';
import { formatByteSize } from '../bundles/bundle-summary';
import { formatShortcut } from '../../shell/command-mode.store';
import { SectionKickerComponent } from '../../shared/ui/section-kicker.component';
import { StatusDotComponent } from '../../shared/ui/status-dot.component';
import { TonalButtonComponent } from '../../shared/ui/tonal-button.component';

@Component({
  selector: 'app-editor-surface',
  changeDetection: ChangeDetectionStrategy.OnPush,
  imports: [SectionKickerComponent, StatusDotComponent, TonalButtonComponent],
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
              <span class="es-meta mono">{{ lineNumbers().length }} lines</span>
            }
          </div>

          <div class="ed-crumb-actions">
            @if (tab.kind === 'text') {
              @if (tab.saving) {
                <app-status-dot tone="cursor" label="Saving..." />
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
                  (click)="editor.revertActiveTab()"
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
            <div #gutterEl class="ed-gutter mono" aria-hidden="true">
              @for (num of lineNumbers(); track num) {
                <div class="ed-gutter-line">{{ num }}</div>
              }
            </div>
            <textarea
              #textareaEl
              class="ed-textarea mono"
              data-testid="editor-textarea"
              spellcheck="false"
              wrap="off"
              [attr.aria-label]="'Edit ' + tab.path"
              [value]="tab.content"
              (input)="onTextareaInput($event)"
              (scroll)="syncGutterScroll()"
              (keydown)="onTextareaKeyDown($event)"
            ></textarea>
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
              {{ workspace.activeWorkspace()?.name || (workspace.hasWorkspaceCap() ? 'Workspace Ready' : 'No Workspace Open') }}
            </div>
            <p class="es-meta">
              @if (workspace.hasWorkspaceCap()) {
                Select a file from the explorer, create a new file, or stage an optional firmware image.
              } @else {
                Create or open a workspace directory to browse and edit project files.
              }
            </p>
            <div class="ed-placeholder-actions">
              <app-tonal-button testId="editor-empty-open-btn" (pressed)="openArtifactInspector.emit()">
                Open File / Stage ELF...
              </app-tonal-button>
            </div>
          </div>
        </div>
      }
    </section>
  `,
  styles: [
    `
      :host { display: block; height: 100%; min-height: 0; min-width: 0; }
      .ed-surface { display: flex; flex-direction: column; height: 100%; min-width: 0; background: var(--es-canvas); }
      .ed-tabbar { display: flex; align-items: stretch; height: 34px; background: var(--es-chrome); border-bottom: 1px solid var(--es-border); overflow-x: auto; flex-shrink: 0; }
      .ed-tab { display: inline-flex; align-items: center; border-right: 1px solid var(--es-border); border-bottom: 1px solid transparent; background: var(--es-chrome); flex-shrink: 0; }
      .ed-tab.is-active { background: var(--es-canvas); border-bottom-color: var(--es-signal-cursor); }
      .ed-tab-select { display: inline-flex; align-items: center; gap: 6px; height: 100%; padding: 0 8px 0 12px; border: 0; background: transparent; color: var(--es-text-muted); font-size: 12px; cursor: pointer; }
      .ed-tab.is-active .ed-tab-select { color: var(--es-text-primary); }
      .dirty-dot { width: 6px; height: 6px; border-radius: 9999px; background: var(--es-signal-cursor); flex-shrink: 0; }
      .ed-tab-close { width: 22px; height: 22px; margin-right: 4px; border: 0; border-radius: var(--es-radius-sm); background: transparent; color: var(--es-text-muted); font-size: 13px; cursor: pointer; line-height: 1; }
      .ed-tab-close:hover { background: var(--es-interactive); color: var(--es-text-primary); }
      .ed-breadcrumb-bar { display: flex; align-items: center; justify-content: space-between; gap: 12px; padding: 6px 14px; border-bottom: 1px solid var(--es-divider); background: var(--es-canvas); flex-shrink: 0; flex-wrap: wrap; }
      .ed-crumb-left, .ed-crumb-actions { display: inline-flex; align-items: center; gap: 8px; min-width: 0; }
      .ed-path { font-size: 12px; color: var(--es-text-secondary); overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
      .ed-error-strip { display: flex; align-items: center; gap: 8px; padding: 7px 14px; border-bottom: 1px solid var(--es-divider); background: var(--es-chrome-deep); color: var(--es-signal-fault); font-size: 12px; flex-shrink: 0; }
      .ed-error-dot { width: 6px; height: 6px; border-radius: 9999px; background: var(--es-signal-fault); flex-shrink: 0; }
      .ed-code-wrap { display: flex; flex: 1; min-height: 0; min-width: 0; overflow: hidden; background: var(--es-canvas); }
      .ed-gutter { width: 52px; flex-shrink: 0; padding: 12px 10px 12px 6px; text-align: right; color: var(--es-code-gutter); background: var(--es-chrome-deep); border-right: 1px solid var(--es-divider); font-size: var(--es-code-font-size, 13px); line-height: 20px; overflow: hidden; user-select: none; }
      .ed-gutter-line { height: 20px; }
      .ed-textarea { flex: 1; min-width: 0; min-height: 0; resize: none; border: 0; outline: none; margin: 0; padding: 12px 16px; background: var(--es-canvas); color: var(--es-text-primary); font-size: var(--es-code-font-size, 13px); line-height: 20px; tab-size: 2; overflow: auto; }
      .ed-placeholder { flex: 1; display: flex; align-items: center; justify-content: center; padding: 28px; }
      .ed-placeholder-card { width: min(460px, 100%); background: var(--es-container); border: 1px solid var(--es-border); border-radius: var(--es-radius-xl); padding: 20px; display: flex; flex-direction: column; gap: 10px; }
      .ed-placeholder-card p { margin: 0; }
      .ed-placeholder-actions { display: flex; align-items: center; gap: 8px; padding-top: 4px; }
    `,
  ],
})
export class EditorSurfaceComponent {
  protected readonly editor = inject(WorkspaceEditorStore);
  protected readonly workspace = inject(WorkspaceStore);

  public readonly inspectElf = output<string>();
  public readonly openArtifactInspector = output<void>();

  private readonly tabbarEl = viewChild<ElementRef<HTMLElement>>('tabbarEl');
  private readonly textareaEl = viewChild<ElementRef<HTMLTextAreaElement>>('textareaEl');
  private readonly gutterEl = viewChild<ElementRef<HTMLDivElement>>('gutterEl');

  protected readonly saveChordLabel = formatShortcut({ mod: true, key: 's' });

  protected readonly lineNumbers = computed<number[]>(() => {
    const tab = this.editor.activeTab();
    if (!tab || tab.kind !== 'text') return [1];
    const count = Math.max(1, tab.content.split('\n').length);
    return Array.from({ length: count }, (_, idx) => idx + 1);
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

    effect(() => {
      const jump = this.editor.pendingJumpLine();
      const active = this.editor.activeTab();
      if (!jump || !active || active.path !== jump.path || active.kind !== 'text') return;
      queueMicrotask(() => {
        const area = this.textareaEl()?.nativeElement;
        if (!area) return;
        const lines = active.content.split('\n');
        const targetIdx = Math.max(0, Math.min(lines.length - 1, jump.line - 1));
        let charOffset = 0;
        for (let i = 0; i < targetIdx; i++) charOffset += (lines[i]?.length ?? 0) + 1;
        area.focus();
        area.setSelectionRange(charOffset, charOffset);
        area.scrollTop = Math.max(0, targetIdx * 20 - 80);
        this.syncGutterScroll();
        this.editor.pendingJumpLine.set(null);
      });
    });
  }

  protected breadcrumbText(tab: EditorTab): string {
    return tab.path.split('/').join(' / ');
  }

  protected formatSize(bytes: number): string {
    return formatByteSize(bytes);
  }

  protected onTextareaInput(event: Event): void {
    if (event.target instanceof HTMLTextAreaElement) {
      this.editor.updateActiveContent(event.target.value);
    }
  }

  protected async saveAndClose(path: string): Promise<void> {
    if (await this.editor.saveTab(path)) this.editor.closeTab(path);
  }

  protected syncGutterScroll(): void {
    const area = this.textareaEl()?.nativeElement;
    const gutter = this.gutterEl()?.nativeElement;
    if (area && gutter) gutter.scrollTop = area.scrollTop;
  }

  protected onTextareaKeyDown(event: KeyboardEvent): void {
    if ((event.metaKey || event.ctrlKey) && event.key.toLowerCase() === 's') {
      event.preventDefault();
      event.stopPropagation();
      void this.editor.saveTab();
      return;
    }
    if (event.key === 'Tab' && event.target instanceof HTMLTextAreaElement) {
      event.preventDefault();
      const el = event.target;
      const start = el.selectionStart;
      const end = el.selectionEnd;
      const next = `${el.value.slice(0, start)}  ${el.value.slice(end)}`;
      el.value = next;
      el.setSelectionRange(start + 2, start + 2);
      this.editor.updateActiveContent(next);
    }
  }
}
