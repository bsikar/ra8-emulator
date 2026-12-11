import { ChangeDetectionStrategy, Component, inject, output } from '@angular/core';
import { WorkspaceEditorStore } from '../../core/stores/workspace-editor.store';
import { SectionKickerComponent } from '../../shared/ui/section-kicker.component';

@Component({
  selector: 'app-editor-sidebar-search',
  changeDetection: ChangeDetectionStrategy.OnPush,
  imports: [SectionKickerComponent],
  template: `
    <div class="sb-head">
      <app-section-kicker label="SEARCH WORKSPACE" />
    </div>
    <form class="sb-search-box" (submit)="submitSearch($event)">
      <input
        type="text"
        class="sb-line-input mono"
        data-testid="editor-search-input"
        placeholder="Find across files..."
        aria-label="Search workspace files"
        [value]="editor.searchQuery()"
        (input)="onSearchInput($event)"
      />
      <div class="sb-search-opts">
        <button
          type="button"
          class="sb-pill"
          [class.is-active]="editor.searchRegex()"
          [attr.aria-pressed]="editor.searchRegex()"
          data-testid="editor-search-regex"
          (click)="toggleRegex()"
        >
          Regex
        </button>
        <button
          type="button"
          class="sb-pill"
          [class.is-active]="!editor.searchCaseInsensitive()"
          [attr.aria-pressed]="!editor.searchCaseInsensitive()"
          data-testid="editor-search-case"
          (click)="toggleCase()"
        >
          Match Case
        </button>
        <button type="submit" class="sb-pill" data-testid="editor-search-submit">Find</button>
      </div>
    </form>

    @if (editor.searchError(); as err) {
      <div class="sb-error" role="alert" data-testid="editor-search-error">{{ err }}</div>
    }

    <div class="sb-scroll" data-testid="editor-search-results">
      @if (editor.searchLoading()) {
        <div class="sb-empty">Searching...</div>
      } @else {
        @if (editor.searchResult(); as res) {
          <div class="sb-search-meta es-meta">
            {{ res.matchCount }} {{ res.matchCount === 1 ? 'match' : 'matches' }} in {{ res.fileCount }} {{ res.fileCount === 1 ? 'file' : 'files' }}
            @if (res.skippedBinary > 0) {
              <span>· {{ res.skippedBinary }} binary skipped</span>
            }
          </div>
          @for (group of res.results; track group.path) {
            <div class="sr-file mono">{{ group.path }}</div>
            @for (m of group.matches; track m.line + ':' + m.column) {
              <button
                type="button"
                class="sr-match"
                (click)="openMatch.emit({ path: group.path, line: m.line })"
              >
                <span class="sr-loc mono">{{ m.line }}:{{ m.column }}</span>
                <span class="sr-preview mono">{{ m.preview }}</span>
              </button>
            }
          } @empty {
            <div class="sb-empty">No matches found.</div>
          }
        } @else {
          <div class="sb-empty">Enter text or a regular expression to search workspace files.</div>
        }
      }
    </div>
  `,
  styles: [
    `
      :host { display: flex; flex-direction: column; flex: 1; min-height: 0; font-size: 12px; }
      .sb-head { padding: 8px 10px; border-bottom: 1px solid var(--es-divider); }
      .sb-search-box { display: flex; flex-direction: column; gap: 6px; padding: 6px 10px; border-bottom: 1px solid var(--es-divider); }
      .sb-search-opts { display: flex; align-items: center; gap: 5px; }
      .sb-line-input { flex: 1; min-width: 0; border: 0; border-bottom: 1px solid var(--es-border); background: transparent; color: var(--es-text-primary); font-size: 12px; padding: 4px 2px; outline: none; }
      .sb-line-input:focus { border-bottom-color: var(--es-text-kicker); }
      .sb-pill { border: 1px solid var(--es-border); border-radius: var(--es-radius); background: var(--es-container); color: var(--es-text-secondary); font-size: 12px; padding: 2px 7px; height: 24px; cursor: pointer; }
      .sb-pill:hover { background: var(--es-interactive); color: var(--es-text-primary); }
      .sb-pill.is-active { background: var(--es-interactive-high); border-color: var(--es-signal-cursor); color: var(--es-text-primary); }
      .sb-error { padding: 8px 12px; color: var(--es-signal-fault); border-bottom: 1px solid var(--es-divider); }
      .sb-scroll { flex: 1; min-height: 0; overflow-y: auto; padding: 4px 0; }
      .sb-empty { padding: 14px 12px; color: var(--es-text-muted); }
      .sb-search-meta { padding: 6px 12px; }
      .sr-file { padding: 6px 12px 2px; color: var(--es-text-primary); overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
      .sr-match { display: flex; align-items: baseline; gap: 8px; width: 100%; border: 0; background: transparent; color: var(--es-text-secondary); font-size: 12px; text-align: left; padding: 3px 12px 3px 20px; cursor: pointer; }
      .sr-match:hover { background: var(--es-interactive); color: var(--es-text-primary); }
      .sr-loc { color: var(--es-text-muted); flex-shrink: 0; }
      .sr-preview { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
    `,
  ],
})
export class EditorSidebarSearchComponent {
  protected readonly editor = inject(WorkspaceEditorStore);
  public readonly openMatch = output<{ path: string; line: number }>();

  protected onSearchInput(event: Event): void {
    if (event.target instanceof HTMLInputElement) this.editor.searchQuery.set(event.target.value);
  }

  protected submitSearch(event: Event): void {
    event.preventDefault();
    void this.editor.runSearch();
  }

  protected toggleRegex(): void {
    this.editor.searchRegex.update((v) => !v);
    if (this.editor.searchQuery().trim()) void this.editor.runSearch();
  }

  protected toggleCase(): void {
    this.editor.searchCaseInsensitive.update((v) => !v);
    if (this.editor.searchQuery().trim()) void this.editor.runSearch();
  }
}
